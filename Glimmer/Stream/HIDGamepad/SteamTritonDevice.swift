// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import Foundation
import GlimmerEngine
import IOKit.hid

/// One native Valve Steam Controller (2nd gen, "Triton") HID interface.
/// Captures raw vendor reports on `HIDInputThread`, disables Lizard Mode while active,
/// and bridges buttons, sticks, triggers, dual trackpads, gyro/accel, battery, and rumble.
final class SteamTritonDevice: @unchecked Sendable {
    let device: IOHIDDevice
    let id: UInt64
    let productID: Int
    let name: String
    let isDongle: Bool

    private static let reportBufferCapacity = 64
    private let lock = NSLock()
    /// Stable heap buffer owned for the device's lifetime so `IOHIDDeviceRegisterInputReportCallback`
    /// never holds a pointer that escapes a Swift array closure.
    private let reportBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    private var opened = false
    private var connected = false
    private var sensorsEnabled = false
    private var latestState: SteamTritonProtocol.State?
    private var latestBattery: SteamTritonProtocol.Battery?
    private var latestMotion: ControllerMotionSample?
    private var stateHandler: (@Sendable (SteamTritonProtocol.State, TimeInterval) -> Void)?
    private var motionHandler: (@Sendable (ControllerMotionSample) -> Void)?
    private var connectionHandler: (@Sendable (Bool) -> Void)?
    private var maintenanceTimer: DispatchSourceTimer?
    private var rumbleTimer: DispatchSourceTimer?
    private var rumbleLow: UInt16 = 0
    private var rumbleHigh: UInt16 = 0
    private var loggedOutputReportSuccess = false
    private var loggedOutputReportErrors: Set<Int32> = []

    init(device: IOHIDDevice, id: UInt64, productID: Int, name: String) {
        self.device = device
        self.id = id
        self.productID = productID
        self.name = name
        self.isDongle = SteamTritonProtocol.isDongle(productID: productID)
        // Wired / BLE devices are connected as soon as the HID device appears; dongles wait for wireless state.
        self.connected = !isDongle
    }

    deinit {
        reportBuffer.deallocate()
    }

    var isConnected: Bool { lock.withLock { connected } }
    var state: SteamTritonProtocol.State? { lock.withLock { latestState } }

    func setConnectionHandler(_ handler: (@Sendable (Bool) -> Void)?) {
        lock.withLock { connectionHandler = handler }
    }

    func setStateHandler(_ handler: (@Sendable (SteamTritonProtocol.State, TimeInterval) -> Void)?) {
        lock.withLock { stateHandler = handler }
    }

    var motionCapture: ControllerMotionCapture {
        ControllerMotionCapture(
            hasAcceleration: true,
            hasRotation: true,
            read: { [weak self] in self?.lock.withLock { self?.latestMotion } },
            setHandler: { [weak self] handler in
                self?.lock.withLock { self?.motionHandler = handler }
            },
            setSensorsActive: { [weak self] enabled in
                self?.setSensorsEnabled(enabled)
            }
        )
    }

    var batteryCapture: ControllerBatteryCapture {
        ControllerBatteryCapture { [weak self] in
            guard let reading = self?.lock.withLock({ self?.latestBattery }) else { return nil }
            let state: ControllerBatterySample.State = switch Int32(reading.state) {
            case StreamProtocol.LI_BATTERY_STATE_DISCHARGING: .discharging
            case StreamProtocol.LI_BATTERY_STATE_CHARGING: .charging
            case StreamProtocol.LI_BATTERY_STATE_FULL: .full
            default: .unknown
            }
            return ControllerBatterySample(state: state, level: Float(reading.percent) / 100.0)
        }
    }

    @discardableResult
    func start() -> Bool {
        let shouldOpen = lock.withLock { () -> Bool in
            guard !opened else { return false }
            opened = true
            return true
        }
        guard shouldOpen else { return lock.withLock { opened } }

        let address = UInt(bitPattern: Unmanaged.passUnretained(self).toOpaque())
        HIDInputThread.shared.sync {
            guard let ptr = UnsafeRawPointer(bitPattern: address) else { return }
            let me = Unmanaged<SteamTritonDevice>.fromOpaque(ptr).takeUnretainedValue()
            let seizeRC = IOHIDDeviceOpen(me.device, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
            let rc = seizeRC == kIOReturnSuccess
                ? seizeRC
                : IOHIDDeviceOpen(me.device, IOOptionBits(kIOHIDOptionsTypeNone))
            guard rc == kIOReturnSuccess else {
                me.lock.withLock {
                    me.opened = false
                    me.connected = false
                }
                Diag.notice("Steam Triton HID open failed (\(rc)) for \(me.name)", "Controller")
                return
            }
            if seizeRC != kIOReturnSuccess {
                Diag.info("Steam Triton HID seize refused (\(seizeRC)); opened shared for \(me.name)", "Controller")
            }
            IOHIDDeviceScheduleWithRunLoop(me.device, CFRunLoopGetCurrent(), CFRunLoopMode.commonModes.rawValue)
            IOHIDDeviceRegisterInputReportCallback(
                me.device, me.reportBuffer, Self.reportBufferCapacity, Self.inputReportCallback,
                Unmanaged.passUnretained(me).toOpaque()
            )
            if me.isConnected {
                me.sendMaintenance(lizardModeEnabled: false)
            }
        }
        guard lock.withLock({ opened }) else { return false }
        startMaintenanceTimer()
        return true
    }

    func stop() {
        let shouldClose = lock.withLock { () -> Bool in
            guard opened else { return false }
            opened = false
            stateHandler = nil
            motionHandler = nil
            connectionHandler = nil
            rumbleLow = 0
            rumbleHigh = 0
            return true
        }
        stopTimers()
        guard shouldClose else { return }

        let address = UInt(bitPattern: Unmanaged.passUnretained(self).toOpaque())
        HIDInputThread.shared.sync {
            guard let ptr = UnsafeRawPointer(bitPattern: address) else { return }
            let me = Unmanaged<SteamTritonDevice>.fromOpaque(ptr).takeUnretainedValue()
            me.sendRumble(low: 0, high: 0)
            me.sendMaintenance(lizardModeEnabled: true)
            IOHIDDeviceRegisterInputReportCallback(me.device, me.reportBuffer, 0, nil, nil)
            IOHIDDeviceUnscheduleFromRunLoop(me.device, CFRunLoopGetCurrent(), CFRunLoopMode.commonModes.rawValue)
            IOHIDDeviceClose(me.device, IOOptionBits(kIOHIDOptionsTypeNone))
        }
    }

    func setRumble(low: UInt16, high: UInt16) {
        let shouldRun = lock.withLock { () -> Bool in
            rumbleLow = low
            rumbleHigh = high
            return opened && connected
        }
        guard shouldRun else { return }
        sendRumbleAsync(low: low, high: high)
        updateRumbleTimer(active: low != 0 || high != 0)
    }

    func stopRumble() {
        setRumble(low: 0, high: 0)
    }

    func sendHapticEffect(_ effect: ControllerHapticEffect) {
        guard lock.withLock({ opened && connected }),
              let report = SteamTritonProtocol.hapticOutputReport(for: effect) else { return }
        sendOutputReportAsync(report)
    }

    private func setSensorsEnabled(_ enabled: Bool) {
        let shouldSend = lock.withLock { () -> Bool in
            guard sensorsEnabled != enabled else { return false }
            sensorsEnabled = enabled
            return opened && connected
        }
        guard shouldSend else { return }
        let report = SteamTritonProtocol.sensorsFeatureReport(enabled: enabled)
        sendFeatureReportAsync(report)
    }

    private static let inputReportCallback: IOHIDReportCallback = { context, result, _, _, _, report, length in
        guard result == kIOReturnSuccess, let context, length > 0 else { return }
        let me = Unmanaged<SteamTritonDevice>.fromOpaque(context).takeUnretainedValue()
        let buffer = UnsafeBufferPointer(start: report, count: length)
        me.handleReport(buffer)
    }

    private func handleReport(_ buffer: UnsafeBufferPointer<UInt8>) {
        guard let event = SteamTritonProtocol.decode(report: buffer) else { return }
        switch event {
        case .wireless(let nowConnected):
            let (handler, resumeRumble) = lock.withLock {
                () -> ((@Sendable (Bool) -> Void)?, (low: UInt16, high: UInt16)?) in
                guard connected != nowConnected else { return (nil, nil) }
                connected = nowConnected
                if !nowConnected {
                    latestState = nil
                    latestMotion = nil
                    return (connectionHandler, nil)
                }
                let rumble: (UInt16, UInt16)? = (rumbleLow != 0 || rumbleHigh != 0) ? (rumbleLow, rumbleHigh) : nil
                return (connectionHandler, rumble)
            }
            if nowConnected {
                sendMaintenance(lizardModeEnabled: false)
                if let resumeRumble {
                    sendRumble(low: resumeRumble.low, high: resumeRumble.high)
                    updateRumbleTimer(active: true)
                }
            } else {
                updateRumbleTimer(active: false)
            }
            handler?(nowConnected)

        case .battery(let reading):
            lock.withLock { latestBattery = reading }

        case .state(let state):
            let now = ProcessInfo.processInfo.systemUptime
            let (becameConnected, connHandler, sHandler, mHandler, sendMotion) = lock.withLock {
                let became = !connected
                if became { connected = true }
                latestState = state
                latestMotion = state.motion
                return (became, connectionHandler, stateHandler, motionHandler, sensorsEnabled)
            }
            if becameConnected {
                sendMaintenance(lizardModeEnabled: false)
                connHandler?(true)
            }
            sHandler?(state, now)
            if sendMotion { mHandler?(state.motion) }
        }
    }

    // MARK: - Maintenance & rumble timers

    private func startMaintenanceTimer() {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + .seconds(3), repeating: .seconds(3))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let active = self.lock.withLock { self.opened && self.connected }
            guard active else { return }
            let sensors = self.lock.withLock { self.sensorsEnabled }
            let report = SteamTritonProtocol.maintenanceFeatureReport(lizardModeEnabled: false,
                                                                      sensorsEnabled: sensors)
            self.sendFeatureReportAsync(report)
        }
        lock.withLock {
            maintenanceTimer?.cancel()
            maintenanceTimer = timer
        }
        timer.resume()
    }

    private func updateRumbleTimer(active: Bool) {
        lock.withLock {
            if !active {
                rumbleTimer?.cancel()
                rumbleTimer = nil
                return
            }
            guard rumbleTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive))
            timer.schedule(deadline: .now() + .milliseconds(40), repeating: .milliseconds(40))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let (low, high, live) = self.lock.withLock {
                    (self.rumbleLow, self.rumbleHigh, self.opened && self.connected)
                }
                guard live, low != 0 || high != 0 else {
                    self.updateRumbleTimer(active: false)
                    return
                }
                self.sendRumbleAsync(low: low, high: high)
            }
            rumbleTimer = timer
            timer.resume()
        }
    }

    private func stopTimers() {
        lock.withLock {
            maintenanceTimer?.cancel()
            maintenanceTimer = nil
            rumbleTimer?.cancel()
            rumbleTimer = nil
        }
    }

    // MARK: - HID report writes (called on HIDInputThread)

    private func sendMaintenance(lizardModeEnabled: Bool) {
        let sensors = lock.withLock { sensorsEnabled }
        let report = SteamTritonProtocol.maintenanceFeatureReport(lizardModeEnabled: lizardModeEnabled,
                                                                  sensorsEnabled: !lizardModeEnabled && sensors)
        sendFeatureReport(report)
    }

    private func sendFeatureReportAsync(_ report: [UInt8]) {
        let address = UInt(bitPattern: Unmanaged.passRetained(self).toOpaque())
        HIDInputThread.shared.perform {
            guard let ptr = UnsafeRawPointer(bitPattern: address) else { return }
            let me = Unmanaged<SteamTritonDevice>.fromOpaque(ptr).takeRetainedValue()
            guard me.lock.withLock({ me.opened }) else { return }
            me.sendFeatureReport(report)
        }
    }

    private func sendFeatureReport(_ report: [UInt8]) {
        guard !report.isEmpty else { return }
        let reportID = CFIndex(report[0])
        report.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            // For numbered reports (reportID != 0), macOS IOHIDDeviceSetReport expects the full
            // buffer INCLUDING the leading report ID byte (matching hidapi/mac/hid.c).
            _ = IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, reportID, base, buf.count)
        }
    }

    private func sendRumbleAsync(low: UInt16, high: UInt16) {
        sendOutputReportAsync(SteamTritonProtocol.rumbleOutputReport(lowFrequency: low, highFrequency: high))
    }

    private func sendOutputReportAsync(_ report: [UInt8]) {
        let address = UInt(bitPattern: Unmanaged.passRetained(self).toOpaque())
        HIDInputThread.shared.perform {
            guard let ptr = UnsafeRawPointer(bitPattern: address) else { return }
            let me = Unmanaged<SteamTritonDevice>.fromOpaque(ptr).takeRetainedValue()
            guard me.lock.withLock({ me.opened }) else { return }
            me.sendOutputReport(report)
        }
    }

    private func sendRumble(low: UInt16, high: UInt16) {
        sendOutputReport(SteamTritonProtocol.rumbleOutputReport(lowFrequency: low, highFrequency: high))
    }

    private func sendOutputReport(_ report: [UInt8]) {
        guard !report.isEmpty else { return }
        let reportID = CFIndex(report[0])
        let rc: IOReturn = report.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return kIOReturnBadArgument }
            // Numbered HID output reports (0x80..0x85) include the leading report ID byte.
            return IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, reportID, base, buf.count)
        }
        if rc == kIOReturnSuccess {
            if !loggedOutputReportSuccess {
                loggedOutputReportSuccess = true
                let reportHex = String(report[0], radix: 16)
                Diag.info("Steam Triton output report 0x\(reportHex) (\(report.count)B) succeeded for \(name)",
                          "Controller")
            }
        } else if loggedOutputReportErrors.insert(rc).inserted {
            let reportHex = String(report[0], radix: 16)
            let rcHex = String(UInt32(bitPattern: rc), radix: 16)
            Diag.notice("Steam Triton output report 0x\(reportHex) (\(report.count)B) failed (0x\(rcHex)) for \(name)",
                        "Controller")
        }
    }
}
