// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import Foundation
import GameController
import GlimmerEngine
import IOKit
import IOKit.hid

/// Discovers Valve Steam Controller (2nd gen, "Triton") HID interfaces on macOS and
/// coordinates controller attachment, rumble routing, and GameController deduplication.
@MainActor
final class SteamTritonManager {
    static let shared = SteamTritonManager()
    private var manager: IOHIDManager?
    private var clients = 0
    private(set) var devices: [UInt64: SteamTritonDevice] = [:]
    private var slots: [UInt8: SteamTritonDevice] = [:]
    nonisolated private static let hapticLock = NSLock()
    nonisolated(unsafe) private static var hapticSlots: [UInt8: SteamTritonDevice] = [:]
    private var slotAssignedAt: [UInt8: UInt64] = [:]
    private var pendingRumble: [UInt8: (low: UInt16, high: UInt16)] = [:]
    private var rumbleFlushScheduled = false

    var onAttach: ((SteamTritonDevice) -> Void)?
    var onDetach: ((SteamTritonDevice) -> Void)?

    var hasConnectedDevices: Bool { devices.values.contains(where: \.isConnected) }

    private init() {}

    func retain() {
        clients += 1
        guard clients == 1 else { return }
        // Create a fresh IOHIDManager on every retain: closing and re-opening the same
        // IOHIDManager instance on macOS does not re-fire matching callbacks for already-plugged
        // USB devices, causing subsequent streams in the same app session to miss the Puck.
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        manager = mgr
        let matches = SteamTritonProtocol.supportedProductIDs.map {
            [kIOHIDVendorIDKey: SteamTritonProtocol.vendorID, kIOHIDProductIDKey: $0]
        }
        IOHIDManagerSetDeviceMatchingMultiple(mgr, matches as CFArray)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(mgr, Self.matched, context)
        IOHIDManagerRegisterDeviceRemovalCallback(mgr, Self.removed, context)
        scheduleManager(mgr)
        let result = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        Diag.notice("Steam Triton HID manager open: \(result)", "Controller")
        if result == kIOReturnSuccess, let existing = IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice> {
            for device in existing { add(device) }
        }
    }

    func release() {
        guard clients > 0 else { return }
        clients -= 1
        guard clients == 0 else { return }
        for id in Array(devices.keys) { remove(id) }
        guard let mgr = manager else { return }
        manager = nil
        IOHIDManagerRegisterDeviceMatchingCallback(mgr, nil, nil)
        IOHIDManagerRegisterDeviceRemovalCallback(mgr, nil, nil)
        unscheduleManager(mgr)
        IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    /// True if a macOS `GCController` corresponds to an active native Triton HID device
    /// so `ControllerForwarder` does not attach a duplicate Xbox-style controller slot.
    func ownsGameController(_ gamepad: GCController) -> Bool {
        Self.ownsGameController(vendorName: gamepad.vendorName, productCategory: gamepad.productCategory,
                                connectedDeviceNames: devices.values.filter(\.isConnected).map(\.name),
                                hasConnectedDevices: hasConnectedDevices)
    }

    nonisolated static func ownsGameController(vendorName: String?, productCategory: String,
                                               connectedDeviceNames: [String], hasConnectedDevices: Bool) -> Bool {
        guard hasConnectedDevices else { return false }
        // A bare "valve" vendor substring is too broad: require a Steam-specific
        // brand/category or an exact name match against a connected Triton device.
        let vendor = (vendorName ?? "").lowercased()
        if vendor.contains("steam") || productCategory.lowercased().contains("steam") { return true }
        return connectedDeviceNames.contains { Self.namesMatch(vendorName, $0) }
    }

    /// Steam creates a virtual Xbox 360 pad while the native Triton puck is active.
    /// It is another view of the same controller, not an additional host gamepad.
    func ownsHIDDevice(_ device: IOHIDDevice) -> Bool {
        guard let vendor = (IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? NSNumber)?.intValue,
              let product = (IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? NSNumber)?.intValue else {
            return false
        }
        let transport = ((IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Self.isDuplicateVirtualXbox(hasTriton: hasConnectedDevices,
                                           vendorID: vendor, productID: product, transport: transport)
    }

    nonisolated static let microsoftVendorID = 0x045E
    nonisolated static let xbox360ProductID = 0x028E

    nonisolated static func isDuplicateVirtualXbox(hasTriton: Bool, vendorID: Int, productID: Int,
                                                   transport: String) -> Bool {
        hasTriton && vendorID == Self.microsoftVendorID && productID == Self.xbox360ProductID
            && transport.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "virtual"
    }

    nonisolated static func namesMatch(_ first: String?, _ second: String?) -> Bool {
        guard let first, let second, !first.isEmpty, !second.isEmpty else { return false }
        return first.lowercased() == second.lowercased()
    }

    func register(slot: UInt8, device: SteamTritonDevice) {
        slots[slot] = device
        Self.hapticLock.withLock { Self.hapticSlots[slot] = device }
        slotAssignedAt[slot] = DispatchTime.now().uptimeNanoseconds
        pendingRumble[slot] = nil
    }

    func unregister(slot: UInt8) {
        slots.removeValue(forKey: slot)?.stopRumble()
        Self.hapticLock.withLock { _ = Self.hapticSlots.removeValue(forKey: slot) }
        slotAssignedAt[slot] = nil
        pendingRumble[slot] = nil
    }

    /// Routes host addressable haptics (0x5505) straight to the bound Triton device off-main.
    nonisolated static func sendHapticEffect(slot: UInt16, effect: ControllerHapticEffect) {
        guard slot < 16 else { return }
        let device = hapticLock.withLock { hapticSlots[UInt8(slot)] }
        device?.sendHapticEffect(effect)
    }

    func enqueueRumble(_ values: [UInt8: (low: UInt16, high: UInt16)], submittedAt: [UInt8: UInt64]) {
        for (slot, motors) in values {
            guard let assignedAt = slotAssignedAt[slot], let receivedAt = submittedAt[slot],
                  assignedAt <= receivedAt else { continue }
            pendingRumble[slot] = motors
        }
        guard !pendingRumble.isEmpty, !rumbleFlushScheduled else { return }
        rumbleFlushScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.rumbleFlushScheduled = false
            let pending = self.pendingRumble
            self.pendingRumble.removeAll(keepingCapacity: true)
            for (slot, motors) in pending {
                self.slots[slot]?.setRumble(low: motors.low, high: motors.high)
            }
        }
    }

    func stopRumble() {
        pendingRumble.removeAll(keepingCapacity: true)
        for device in slots.values { device.stopRumble() }
    }

    private func scheduleManager(_ mgr: IOHIDManager) {
        let address = UInt(bitPattern: Unmanaged.passUnretained(mgr).toOpaque())
        HIDInputThread.shared.sync {
            guard let ptr = UnsafeRawPointer(bitPattern: address) else { return }
            let resolved = Unmanaged<IOHIDManager>.fromOpaque(ptr).takeUnretainedValue()
            IOHIDManagerScheduleWithRunLoop(resolved, CFRunLoopGetCurrent(), CFRunLoopMode.commonModes.rawValue)
        }
    }

    private func unscheduleManager(_ mgr: IOHIDManager) {
        let address = UInt(bitPattern: Unmanaged.passUnretained(mgr).toOpaque())
        HIDInputThread.shared.sync {
            guard let ptr = UnsafeRawPointer(bitPattern: address) else { return }
            let resolved = Unmanaged<IOHIDManager>.fromOpaque(ptr).takeUnretainedValue()
            IOHIDManagerUnscheduleFromRunLoop(resolved, CFRunLoopGetCurrent(), CFRunLoopMode.commonModes.rawValue)
        }
    }

    private static let matched: IOHIDDeviceCallback = { context, result, _, device in
        guard result == kIOReturnSuccess, let context else { return }
        let owner = Unmanaged<SteamTritonManager>.fromOpaque(context).takeUnretainedValue()
        let address = UInt(bitPattern: Unmanaged.passRetained(device).toOpaque())
        DispatchQueue.main.async {
            guard let ptr = UnsafeRawPointer(bitPattern: address) else { return }
            owner.add(Unmanaged<IOHIDDevice>.fromOpaque(ptr).takeRetainedValue())
        }
    }

    private static let removed: IOHIDDeviceCallback = { context, _, _, device in
        guard let context else { return }
        let owner = Unmanaged<SteamTritonManager>.fromOpaque(context).takeUnretainedValue()
        let address = UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque())
        DispatchQueue.main.async {
            if let id = owner.devices.first(where: {
                UInt(bitPattern: Unmanaged.passUnretained($0.value.device).toOpaque()) == address
            })?.key { owner.remove(id) }
        }
    }

    private func add(_ device: IOHIDDevice) {
        guard clients > 0 else { return }
        let vendor = (IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? NSNumber)?.intValue ?? 0
        let product = (IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? NSNumber)?.intValue ?? 0
        guard SteamTritonProtocol.isSupported(vendorID: vendor, productID: product) else { return }
        if SteamTritonProtocol.isDongle(productID: product), !Self.isDongleControllerInterface(device) {
            return
        }
        var id: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(IOHIDDeviceGetService(device), &id) == kIOReturnSuccess,
              devices[id] == nil else { return }
        let name = (IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String) ?? "Steam Controller"
        let triton = SteamTritonDevice(device: device, id: id, productID: product, name: name)
        devices[id] = triton
        triton.setConnectionHandler { [weak self, weak triton] connected in
            DispatchQueue.main.async {
                guard let self, let triton, self.devices[triton.id] != nil else { return }
                if connected {
                    self.onAttach?(triton)
                } else {
                    self.onDetach?(triton)
                }
            }
        }
        guard triton.start() else {
            devices.removeValue(forKey: id)
            return
        }
        Diag.notice("Steam Triton interface matched: \(name) (0x\(String(product, radix: 16)))", "Controller")
        if triton.isConnected { onAttach?(triton) }
    }

    private func remove(_ id: UInt64) {
        guard let triton = devices.removeValue(forKey: id) else { return }
        onDetach?(triton)
        triton.stop()
    }

    /// Proteus/Nereid pucks expose 4 controller HID slots on USB interfaces 2...5 (each with
    /// 64-byte feature reports and >= 46-byte input reports); interface 6 is non-controller.
    /// Unknown interface number defaults to true: the report-size gate above is
    /// the primary discriminator, and a missing bInterfaceNumber (rare IORegistry
    /// lookup miss) must not drop every dongle controller. Only a known
    /// out-of-range interface is rejected.
    nonisolated static func isControllerInterfaceNumber(_ iface: Int?) -> Bool {
        guard let iface else { return true }
        return (2...5).contains(iface)
    }

    private static func isDongleControllerInterface(_ device: IOHIDDevice) -> Bool {
        let maxFeature = (IOHIDDeviceGetProperty(device, kIOHIDMaxFeatureReportSizeKey as CFString)
            as? NSNumber)?.intValue ?? 0
        let maxInput = (IOHIDDeviceGetProperty(device, kIOHIDMaxInputReportSizeKey as CFString)
            as? NSNumber)?.intValue ?? 0
        guard maxFeature >= SteamTritonProtocol.featureReportLength,
              maxInput >= SteamTritonProtocol.stateReportMinLength else { return false }
        return isControllerInterfaceNumber(usbInterfaceNumber(of: device))
    }

    private static func usbInterfaceNumber(of device: IOHIDDevice) -> Int? {
        let service = IOHIDDeviceGetService(device)
        guard service != IO_OBJECT_NULL else { return nil }
        let prop = IORegistryEntrySearchCFProperty(
            service, kIOServicePlane, "bInterfaceNumber" as CFString, kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        )
        return (prop as? NSNumber)?.intValue
    }
}
