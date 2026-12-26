// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import Foundation
import GlimmerEngine

/// Pure binary protocol codec for the Valve Steam Controller (2nd generation, "Triton").
/// Supports wired USB (`0x1302`), BLE (`0x1303`), Proteus puck (`0x1304`), and Nereid dongle (`0x1305`).
enum SteamTritonProtocol {
    static let vendorID = 0x28DE
    static let wiredProductID = 0x1302
    static let bleProductID = 0x1303
    static let proteusPuckProductID = 0x1304
    static let nereidDongleProductID = 0x1305

    static let supportedProductIDs: [Int] = [
        wiredProductID, bleProductID, proteusPuckProductID, nereidDongleProductID
    ]

    /// Input report IDs (`ETritonReportIDTypes`).
    static let stateReportID: UInt8 = 0x42
    static let batteryReportID: UInt8 = 0x43
    static let bleStateReportID: UInt8 = 0x45
    static let wirelessStatusXReportID: UInt8 = 0x46
    static let timestampStateReportID: UInt8 = 0x47
    static let wirelessStatusReportID: UInt8 = 0x79

    /// Feature & output report IDs and sizes.
    static let featureReportID: UInt8 = 0x01
    static let featureReportLength = 64
    static let setSettingsCommand: UInt8 = 0x87
    static let settingLizardMode: UInt8 = 0x09
    static let settingIMUMode: UInt8 = 0x30
    static let lizardModeOff: UInt16 = 0x0000
    static let lizardModeOn: UInt16 = 0x0001
    static let imuModeOff: UInt16 = 0x0000
    static let imuModeRawAccelGyro: UInt16 = 0x0018 // raw accel (0x08) | raw gyro (0x10)

    static let rumbleOutputReportID: UInt8 = 0x80
    static let rumbleOutputReportLength = 10
    static let hapticPulseOutputReportID: UInt8 = 0x81
    static let hapticCommandOutputReportID: UInt8 = 0x82
    static let hapticToneOutputReportID: UInt8 = 0x83
    static let hapticLogSweepOutputReportID: UInt8 = 0x84
    static let hapticScriptOutputReportID: UInt8 = 0x85

    /// Hardware wireless status values (`ETritonWirelessState`).
    static let wirelessDisconnected: UInt8 = 1
    static let wirelessConnected: UInt8 = 2

    /// Minimum payload sizes including the leading report ID byte.
    static let stateReportMinLength = 46          // 1 + TritonMTUNoQuat_t (45 bytes)
    static let timestampStateReportMinLength = 46 // 1 + TritonMTUNoQuat32TS_t (45 bytes)
    static let batteryReportMinLength = 3         // 1 + chargeState + batteryLevel
    static let wirelessStatusMinLength = 2        // 1 + state

    /// Triton button bitmasks (`TritonButtons` in SDL3 `SDL_hidapi_steam_triton.c`).
    enum ButtonBit {
        static let a: UInt32 = 0x0000_0001
        static let b: UInt32 = 0x0000_0002
        static let x: UInt32 = 0x0000_0004
        static let y: UInt32 = 0x0000_0008
        static let qam: UInt32 = 0x0000_0010
        static let r3: UInt32 = 0x0000_0020
        static let view: UInt32 = 0x0000_0040
        static let r4: UInt32 = 0x0000_0080
        static let r5: UInt32 = 0x0000_0100
        static let rb: UInt32 = 0x0000_0200
        static let dpadDown: UInt32 = 0x0000_0400
        static let dpadRight: UInt32 = 0x0000_0800
        static let dpadLeft: UInt32 = 0x0000_1000
        static let dpadUp: UInt32 = 0x0000_2000
        static let menu: UInt32 = 0x0000_4000
        static let l3: UInt32 = 0x0000_8000
        static let steam: UInt32 = 0x0001_0000
        static let l4: UInt32 = 0x0002_0000
        static let l5: UInt32 = 0x0004_0000
        static let lb: UInt32 = 0x0008_0000
        static let rightStickTouch: UInt32 = 0x0010_0000
        static let rightPadTouch: UInt32 = 0x0020_0000
        static let rightPadClick: UInt32 = 0x0040_0000
        static let rightTriggerClick: UInt32 = 0x0080_0000
        static let leftStickTouch: UInt32 = 0x0100_0000
        static let leftPadTouch: UInt32 = 0x0200_0000
        static let leftPadClick: UInt32 = 0x0400_0000
        static let leftTriggerClick: UInt32 = 0x0800_0000
        static let rightGripTouch: UInt32 = 0x1000_0000
        static let leftGripTouch: UInt32 = 0x2000_0000
    }

    struct State: Sendable {
        let buttons: Int32
        let analog: GamepadAnalog
        let leftPad: DualTouchpadContact
        let rightPad: DualTouchpadContact
        let motion: ControllerMotionSample
    }

    struct Battery: Equatable, Sendable {
        let state: UInt8
        let percent: UInt8
    }

    enum Event: Sendable {
        case state(State)
        case battery(Battery)
        case wireless(connected: Bool)
    }

    static func isDongle(productID: Int) -> Bool {
        productID == proteusPuckProductID || productID == nereidDongleProductID
    }

    static func isSupported(vendorID: Int, productID: Int) -> Bool {
        vendorID == Self.vendorID && supportedProductIDs.contains(productID)
    }

    /// Wire arrival metadata matching `moonlight-common-c` (`LI_CTYPE_STEAM`) and `Sunshine#5773`.
    static let arrival: ControllerArrival = {
        let buttons: Int32 = StreamProtocol.A_FLAG | StreamProtocol.B_FLAG
            | StreamProtocol.X_FLAG | StreamProtocol.Y_FLAG
            | StreamProtocol.UP_FLAG | StreamProtocol.DOWN_FLAG
            | StreamProtocol.LEFT_FLAG | StreamProtocol.RIGHT_FLAG
            | StreamProtocol.LB_FLAG | StreamProtocol.RB_FLAG
            | StreamProtocol.PLAY_FLAG | StreamProtocol.BACK_FLAG
            | StreamProtocol.LS_CLK_FLAG | StreamProtocol.RS_CLK_FLAG
            | StreamProtocol.SPECIAL_FLAG | StreamProtocol.MISC_FLAG
            | StreamProtocol.PADDLE1_FLAG | StreamProtocol.PADDLE2_FLAG
            | StreamProtocol.PADDLE3_FLAG | StreamProtocol.PADDLE4_FLAG
            | StreamProtocol.STEAM_LEFT_TOUCHPAD_FLAG | StreamProtocol.STEAM_RIGHT_TOUCHPAD_FLAG
            | StreamProtocol.STEAM_LEFT_TRIGGER_CLICK_FLAG | StreamProtocol.STEAM_RIGHT_TRIGGER_CLICK_FLAG
            | StreamProtocol.STEAM_LEFT_STICK_TOUCH_FLAG | StreamProtocol.STEAM_RIGHT_STICK_TOUCH_FLAG
            | StreamProtocol.STEAM_LEFT_GRIP_TOUCH_FLAG | StreamProtocol.STEAM_RIGHT_GRIP_TOUCH_FLAG
        let caps = UInt16(StreamProtocol.LI_CCAP_ANALOG_TRIGGERS
            | StreamProtocol.LI_CCAP_RUMBLE
            | StreamProtocol.LI_CCAP_TOUCHPAD
            | StreamProtocol.LI_CCAP_DUAL_TOUCHPAD
            | StreamProtocol.LI_CCAP_HAPTICS
            | StreamProtocol.LI_CCAP_ACCEL
            | StreamProtocol.LI_CCAP_GYRO
            | StreamProtocol.LI_CCAP_BATTERY_STATE)
        return ControllerArrival(type: UInt8(StreamProtocol.LI_CTYPE_STEAM),
                                 supportedButtons: UInt32(bitPattern: buttons),
                                 caps: caps)
    }()

    /// Table mapping hardware button bits to Moonlight/Sunshine wire button flags.
    private static let buttonMap: [(UInt32, Int32)] = [
        (ButtonBit.a, StreamProtocol.A_FLAG),
        (ButtonBit.b, StreamProtocol.B_FLAG),
        (ButtonBit.x, StreamProtocol.X_FLAG),
        (ButtonBit.y, StreamProtocol.Y_FLAG),
        (ButtonBit.dpadUp, StreamProtocol.UP_FLAG),
        (ButtonBit.dpadDown, StreamProtocol.DOWN_FLAG),
        (ButtonBit.dpadLeft, StreamProtocol.LEFT_FLAG),
        (ButtonBit.dpadRight, StreamProtocol.RIGHT_FLAG),
        (ButtonBit.lb, StreamProtocol.LB_FLAG),
        (ButtonBit.rb, StreamProtocol.RB_FLAG),
        // Valve's Triton hardware bit names are inverted relative to Xbox/SDL:
        // 0x0040 (TRITON_LBUTTON_VIEW) is the physical Start/3-bars button, and
        // 0x4000 (TRITON_LBUTTON_MENU) is the physical Back/View button (SDL3 SDL_hidapi_steam_triton.c).
        (ButtonBit.view, StreamProtocol.PLAY_FLAG),
        (ButtonBit.menu, StreamProtocol.BACK_FLAG),
        (ButtonBit.l3, StreamProtocol.LS_CLK_FLAG),
        (ButtonBit.r3, StreamProtocol.RS_CLK_FLAG),
        (ButtonBit.steam, StreamProtocol.SPECIAL_FLAG),
        (ButtonBit.qam, StreamProtocol.MISC_FLAG),
        (ButtonBit.r4, StreamProtocol.PADDLE1_FLAG),
        (ButtonBit.l4, StreamProtocol.PADDLE2_FLAG),
        (ButtonBit.r5, StreamProtocol.PADDLE3_FLAG),
        (ButtonBit.l5, StreamProtocol.PADDLE4_FLAG),
        (ButtonBit.leftPadClick, StreamProtocol.STEAM_LEFT_TOUCHPAD_FLAG),
        (ButtonBit.rightPadClick, StreamProtocol.STEAM_RIGHT_TOUCHPAD_FLAG),
        (ButtonBit.leftTriggerClick, StreamProtocol.STEAM_LEFT_TRIGGER_CLICK_FLAG),
        (ButtonBit.rightTriggerClick, StreamProtocol.STEAM_RIGHT_TRIGGER_CLICK_FLAG),
        (ButtonBit.leftStickTouch, StreamProtocol.STEAM_LEFT_STICK_TOUCH_FLAG),
        (ButtonBit.rightStickTouch, StreamProtocol.STEAM_RIGHT_STICK_TOUCH_FLAG),
        (ButtonBit.leftGripTouch, StreamProtocol.STEAM_LEFT_GRIP_TOUCH_FLAG),
        (ButtonBit.rightGripTouch, StreamProtocol.STEAM_RIGHT_GRIP_TOUCH_FLAG)
    ]

    static func mapButtons(_ raw: UInt32) -> Int32 {
        buttonMap.reduce(Int32(0)) { flags, entry in
            (raw & entry.0) != 0 ? (flags | entry.1) : flags
        }
    }

    static func decode(report: UnsafeBufferPointer<UInt8>) -> Event? {
        guard let reportID = report.first else { return nil }
        switch reportID {
        case stateReportID, bleStateReportID:
            return decodeState(report, padOffset: 18, imuSampleOffset: 34)
        case timestampStateReportID:
            return decodeState(report, padOffset: 20, imuSampleOffset: 34)
        case batteryReportID:
            return decodeBattery(report)
        case wirelessStatusReportID, wirelessStatusXReportID:
            return decodeWireless(report)
        default:
            return nil
        }
    }

    static func decode(report: [UInt8]) -> Event? {
        report.withUnsafeBufferPointer { decode(report: $0) }
    }

    /// 64-byte feature report (`ID 0x01`) configuring Lizard Mode and IMU reporting.
    static func maintenanceFeatureReport(lizardModeEnabled: Bool, sensorsEnabled: Bool) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: featureReportLength)
        bytes[0] = featureReportID
        bytes[1] = setSettingsCommand
        let lizardValue = lizardModeEnabled ? lizardModeOn : lizardModeOff
        bytes[3] = settingLizardMode
        bytes[4] = UInt8(lizardValue & 0xFF)
        bytes[5] = UInt8((lizardValue >> 8) & 0xFF)
        if sensorsEnabled {
            bytes[2] = 6 // 2 * sizeof(ControllerSetting)
            bytes[6] = settingIMUMode
            bytes[7] = UInt8(imuModeRawAccelGyro & 0xFF)
            bytes[8] = UInt8((imuModeRawAccelGyro >> 8) & 0xFF)
        } else {
            bytes[2] = 3 // 1 * sizeof(ControllerSetting)
        }
        return bytes
    }

    /// 64-byte feature report (`ID 0x01`) toggling IMU streaming without altering Lizard Mode.
    static func sensorsFeatureReport(enabled: Bool) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: featureReportLength)
        bytes[0] = featureReportID
        bytes[1] = setSettingsCommand
        bytes[2] = 3
        let mode = enabled ? imuModeRawAccelGyro : imuModeOff
        bytes[3] = settingIMUMode
        bytes[4] = UInt8(mode & 0xFF)
        bytes[5] = UInt8((mode >> 8) & 0xFF)
        return bytes
    }

    /// 10-byte output report (`ID 0x80`) driving Triton left/right rumble actuators.
    static func rumbleOutputReport(lowFrequency: UInt16, highFrequency: UInt16) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: rumbleOutputReportLength)
        bytes[0] = rumbleOutputReportID
        bytes[4] = UInt8(lowFrequency & 0xFF)
        bytes[5] = UInt8((lowFrequency >> 8) & 0xFF)
        bytes[7] = UInt8(highFrequency & 0xFF)
        bytes[8] = UInt8((highFrequency >> 8) & 0xFF)
        return bytes
    }

    /// Encodes a Sunshine `LI_CONTROLLER_HAPTIC_EFFECT` (0x5505) into its Triton HID output report
    /// (`0x81` pulse, `0x82` command, `0x83` LFO tone, `0x84` log sweep, `0x85` script).
    static func hapticOutputReport(for effect: ControllerHapticEffect) -> [UInt8]? {
        switch effect.kind {
        case StreamProtocol.LI_HAPTIC_EFFECT_PULSE:
            let durationUs = clampUInt16(effect.durationUs > 0 ? UInt32(effect.durationUs) : 0)
            let intervalUs = clampUInt16(effect.intervalUs)
            return [
                hapticPulseOutputReportID, effect.target,
                UInt8(durationUs & 0xFF), UInt8(durationUs >> 8),
                UInt8(intervalUs & 0xFF), UInt8(intervalUs >> 8),
                UInt8(effect.repeatCount & 0xFF), UInt8(effect.repeatCount >> 8)
            ]
        case StreamProtocol.LI_HAPTIC_EFFECT_OFF,
             StreamProtocol.LI_HAPTIC_EFFECT_TICK,
             StreamProtocol.LI_HAPTIC_EFFECT_CLICK,
             StreamProtocol.LI_HAPTIC_EFFECT_RUMBLE,
             StreamProtocol.LI_HAPTIC_EFFECT_NOISE:
            return [hapticCommandOutputReportID, effect.target, effect.kind, UInt8(bitPattern: effect.gainDb)]
        case StreamProtocol.LI_HAPTIC_EFFECT_TONE:
            let durationMs = clampUInt16(effect.durationUs > 0 ? UInt32(effect.durationUs / 1000) : 0)
            return [
                hapticToneOutputReportID, effect.target, UInt8(bitPattern: effect.gainDb),
                UInt8(effect.frequencyHz & 0xFF), UInt8(effect.frequencyHz >> 8),
                UInt8(durationMs & 0xFF), UInt8(durationMs >> 8),
                UInt8(effect.lfoFrequencyHz & 0xFF), UInt8(effect.lfoFrequencyHz >> 8),
                effect.lfoDepthPercent
            ]
        case StreamProtocol.LI_HAPTIC_EFFECT_LOGARITHMIC_SWEEP:
            let durationMs = clampUInt16(effect.durationUs > 0 ? UInt32(effect.durationUs / 1000) : 0)
            return [
                hapticLogSweepOutputReportID, effect.target, UInt8(bitPattern: effect.gainDb),
                UInt8(durationMs & 0xFF), UInt8(durationMs >> 8),
                UInt8(effect.startFrequencyHz & 0xFF), UInt8(effect.startFrequencyHz >> 8),
                UInt8(effect.endFrequencyHz & 0xFF), UInt8(effect.endFrequencyHz >> 8)
            ]
        case StreamProtocol.LI_HAPTIC_EFFECT_SCRIPT:
            return [hapticScriptOutputReportID, effect.target, effect.scriptId, UInt8(bitPattern: effect.gainDb)]
        default:
            return nil
        }
    }

    private static func clampUInt16(_ value: UInt32) -> UInt16 {
        UInt16(min(value, UInt32(UInt16.max)))
    }

    // MARK: - Private decoders

    private static func decodeState(_ report: UnsafeBufferPointer<UInt8>,
                                    padOffset: Int, imuSampleOffset: Int) -> Event? {
        guard report.count >= imuSampleOffset + 12 else { return nil }
        let rawButtons = u32LE(report, 2)
        let leftTrigger = scaleTrigger(i16LE(report, 6))
        let rightTrigger = scaleTrigger(i16LE(report, 8))
        let analog = GamepadAnalog(
            leftTrigger: leftTrigger,
            rightTrigger: rightTrigger,
            leftStickX: i16LE(report, 10),
            leftStickY: i16LE(report, 12),
            rightStickX: i16LE(report, 14),
            rightStickY: i16LE(report, 16)
        )
        let leftPad = decodePad(report, offset: padOffset, touching: (rawButtons & ButtonBit.leftPadTouch) != 0)
        let rightPad = decodePad(report, offset: padOffset + 6, touching: (rawButtons & ButtonBit.rightPadTouch) != 0)
        let motion = decodeMotion(report, offset: imuSampleOffset)
        return .state(State(buttons: mapButtons(rawButtons), analog: analog,
                            leftPad: leftPad, rightPad: rightPad, motion: motion))
    }

    private static func decodePad(_ report: UnsafeBufferPointer<UInt8>,
                                  offset: Int, touching: Bool) -> DualTouchpadContact {
        let rawX = i16LE(report, offset)
        let rawY = i16LE(report, offset + 2)
        let rawPressure = u16LE(report, offset + 4)
        let nx = min(max(Float(rawX) / 65536.0 + 0.5, 0), 1)
        let ny = min(max(-Float(rawY) / 65536.0 + 0.5, 0), 1)
        let pressure = touching ? min(max(Float(rawPressure) / 32768.0, 0), 1) : 0
        return DualTouchpadContact(touching: touching, x: nx, y: ny, pressure: pressure)
    }

    private static func decodeMotion(_ report: UnsafeBufferPointer<UInt8>, offset: Int) -> ControllerMotionSample {
        // SDL Triton convention: ±2G full-scale accel, ±2000 deg/s full-scale gyro; axes mapped (X, Z, -Y).
        let accelScale: Float = 2.0 / 32768.0
        let gyroScale: Float = (2000.0 * .pi / 180.0) / 32768.0
        let ax = Float(i16LE(report, offset)) * accelScale
        let ay = Float(i16LE(report, offset + 2)) * accelScale
        let az = Float(i16LE(report, offset + 4)) * accelScale
        let gx = Float(i16LE(report, offset + 6)) * gyroScale
        let gy = Float(i16LE(report, offset + 8)) * gyroScale
        let gz = Float(i16LE(report, offset + 10)) * gyroScale
        return ControllerMotionSample(acceleration: SIMD3<Float>(ax, az, -ay),
                                      rotation: SIMD3<Float>(gx, gz, -gy))
    }

    private static func decodeBattery(_ report: UnsafeBufferPointer<UInt8>) -> Event? {
        guard report.count >= batteryReportMinLength else { return nil }
        let chargeState = report[1]
        let level = min(report[2], 100)
        let wireState: Int32 = switch chargeState {
        case 1: StreamProtocol.LI_BATTERY_STATE_DISCHARGING
        case 2: StreamProtocol.LI_BATTERY_STATE_CHARGING
        case 4: StreamProtocol.LI_BATTERY_STATE_FULL
        default: StreamProtocol.LI_BATTERY_STATE_UNKNOWN
        }
        return .battery(Battery(state: UInt8(wireState), percent: level))
    }

    private static func decodeWireless(_ report: UnsafeBufferPointer<UInt8>) -> Event? {
        guard report.count >= wirelessStatusMinLength else { return nil }
        switch report[1] {
        case wirelessConnected: return .wireless(connected: true)
        case wirelessDisconnected: return .wireless(connected: false)
        default: return nil
        }
    }

    private static func scaleTrigger(_ raw: Int16) -> UInt8 {
        let clamped = max(0, Int(raw))
        return UInt8(min(255, (clamped * 255) / 32767))
    }

    private static func u16LE(_ report: UnsafeBufferPointer<UInt8>, _ offset: Int) -> UInt16 {
        UInt16(report[offset]) | (UInt16(report[offset + 1]) << 8)
    }

    private static func i16LE(_ report: UnsafeBufferPointer<UInt8>, _ offset: Int) -> Int16 {
        Int16(bitPattern: u16LE(report, offset))
    }

    private static func u32LE(_ report: UnsafeBufferPointer<UInt8>, _ offset: Int) -> UInt32 {
        UInt32(report[offset])
            | (UInt32(report[offset + 1]) << 8)
            | (UInt32(report[offset + 2]) << 16)
            | (UInt32(report[offset + 3]) << 24)
    }
}
