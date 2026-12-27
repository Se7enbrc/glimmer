// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import Foundation
import GlimmerEngine
import Testing

@testable import Glimmer

@Suite("Steam Controller (Triton) raw-HID protocol")
struct SteamTritonTests {
    @Test("Recognizes only Steam's virtual Xbox duplicate while Triton is active")
    func virtualXboxOwnership() {
        #expect(SteamTritonManager.isDuplicateVirtualXbox(hasTriton: true, vendorID: 0x045E,
                                                           productID: 0x028E, transport: "Virtual"))
        #expect(!SteamTritonManager.isDuplicateVirtualXbox(hasTriton: false, vendorID: 0x045E,
                                                            productID: 0x028E, transport: "Virtual"))
        #expect(!SteamTritonManager.isDuplicateVirtualXbox(hasTriton: true, vendorID: 0x045E,
                                                            productID: 0x028E, transport: "USB"))
        #expect(!SteamTritonManager.isDuplicateVirtualXbox(hasTriton: true, vendorID: 0x045E,
                                                            productID: 0x028F, transport: "Virtual"))
    }

    @Test("Matches GameController and HID names without relying on vendor branding")
    func controllerNameMatching() {
        #expect(SteamTritonManager.namesMatch("Steam Controller Puck", "steam controller puck"))
        #expect(!SteamTritonManager.namesMatch("Xbox 360 Controller", "Steam Controller Puck"))
        #expect(!SteamTritonManager.namesMatch(nil, "Steam Controller Puck"))
    }

    @Test("Dongle interface filter accepts unknown numbers, rejects known non-controller ones")
    func dongleInterfaceNumberFilter() {
        #expect(SteamTritonManager.isControllerInterfaceNumber(nil))
        for iface in 2...5 { #expect(SteamTritonManager.isControllerInterfaceNumber(iface)) }
        for iface in [0, 1, 6, 7] { #expect(!SteamTritonManager.isControllerInterfaceNumber(iface)) }
    }

    @Test("Recognizes all 2026 Steam Controller VID/PID variants and dongle PIDs")
    func vidPidMatching() {
        for pid in [0x1302, 0x1303, 0x1304, 0x1305] {
            #expect(SteamTritonProtocol.isSupported(vendorID: 0x28DE, productID: pid))
        }
        #expect(!SteamTritonProtocol.isSupported(vendorID: 0x28DE, productID: 0x1205))
        #expect(!SteamTritonProtocol.isSupported(vendorID: 0x054C, productID: 0x1304))
        #expect(SteamTritonProtocol.isDongle(productID: 0x1304))
        #expect(SteamTritonProtocol.isDongle(productID: 0x1305))
        #expect(!SteamTritonProtocol.isDongle(productID: 0x1302))
        #expect(!SteamTritonProtocol.isDongle(productID: 0x1303))
    }

    @Test("Maps Triton 0x0040 (view bit) to PLAY_FLAG (Start) and 0x4000 (menu bit) to BACK_FLAG (Select)")
    func menuAndViewButtonMapping() {
        let start = SteamTritonProtocol.mapButtons(SteamTritonProtocol.ButtonBit.view)
        #expect((start & StreamProtocol.PLAY_FLAG) != 0)
        #expect((start & StreamProtocol.BACK_FLAG) == 0)
        let back = SteamTritonProtocol.mapButtons(SteamTritonProtocol.ButtonBit.menu)
        #expect((back & StreamProtocol.BACK_FLAG) != 0)
        #expect((back & StreamProtocol.PLAY_FLAG) == 0)
    }

    @Test("Arrival advertises LI_CTYPE_STEAM, dual touchpad, paddles, and Steam extended buttons")
    func arrivalMetadata() {
        let arrival = SteamTritonProtocol.arrival
        #expect(arrival.type == UInt8(StreamProtocol.LI_CTYPE_STEAM))
        #expect((arrival.caps & UInt16(StreamProtocol.LI_CCAP_DUAL_TOUCHPAD)) != 0)
        #expect((arrival.caps & UInt16(StreamProtocol.LI_CCAP_HAPTICS)) != 0)
        #expect((arrival.caps & UInt16(StreamProtocol.LI_CCAP_TOUCHPAD)) != 0)
        #expect((arrival.caps & UInt16(StreamProtocol.LI_CCAP_ACCEL)) != 0)
        #expect((arrival.caps & UInt16(StreamProtocol.LI_CCAP_GYRO)) != 0)
        #expect((arrival.caps & UInt16(StreamProtocol.LI_CCAP_RUMBLE)) != 0)
        #expect((arrival.caps & UInt16(StreamProtocol.LI_CCAP_BATTERY_STATE)) != 0)
        let buttons = Int32(bitPattern: arrival.supportedButtons)
        for flag in [StreamProtocol.PADDLE1_FLAG, StreamProtocol.PADDLE2_FLAG,
                     StreamProtocol.PADDLE3_FLAG, StreamProtocol.PADDLE4_FLAG,
                     StreamProtocol.STEAM_LEFT_TOUCHPAD_FLAG, StreamProtocol.STEAM_RIGHT_TOUCHPAD_FLAG,
                     StreamProtocol.STEAM_LEFT_TRIGGER_CLICK_FLAG, StreamProtocol.STEAM_RIGHT_TRIGGER_CLICK_FLAG,
                     StreamProtocol.STEAM_LEFT_STICK_TOUCH_FLAG, StreamProtocol.STEAM_RIGHT_STICK_TOUCH_FLAG,
                     StreamProtocol.STEAM_LEFT_GRIP_TOUCH_FLAG, StreamProtocol.STEAM_RIGHT_GRIP_TOUCH_FLAG] {
            #expect((buttons & flag) != 0)
        }
        let packet = InputEncoder.controllerArrival(num: 0, mask: 1, type: arrival.type,
                                                     supportedButtons: arrival.supportedButtons, caps: arrival.caps)
        #expect(packet[9] == UInt8(StreamProtocol.LI_CTYPE_STEAM))
        #expect(Array(packet[10..<12]) == [0x7B, 0x03])
    }

    @Test("Decodes 0x42 state report buttons, paddles, triggers, sticks, dual touchpads, and IMU")
    func decodeStateReport() throws {
        var report = [UInt8](repeating: 0, count: 54)
        report[0] = SteamTritonProtocol.stateReportID
        let rawButtons: UInt32 = SteamTritonProtocol.ButtonBit.a
            | SteamTritonProtocol.ButtonBit.r4
            | SteamTritonProtocol.ButtonBit.l4
            | SteamTritonProtocol.ButtonBit.r5
            | SteamTritonProtocol.ButtonBit.l5
            | SteamTritonProtocol.ButtonBit.leftPadTouch
            | SteamTritonProtocol.ButtonBit.leftPadClick
            | SteamTritonProtocol.ButtonBit.rightPadTouch
            | SteamTritonProtocol.ButtonBit.rightTriggerClick
            | SteamTritonProtocol.ButtonBit.leftGripTouch
        writeU32LE(&report, 2, rawButtons)
        writeI16LE(&report, 6, 32767)   // left trigger full
        writeI16LE(&report, 8, 16384)   // right trigger ~half
        writeI16LE(&report, 10, 12345)  // left stick X
        writeI16LE(&report, 12, -23456) // left stick Y
        writeI16LE(&report, 14, -1000)  // right stick X
        writeI16LE(&report, 16, 2000)   // right stick Y
        writeI16LE(&report, 18, 16384)  // left pad X -> 0.75
        writeI16LE(&report, 20, 16384)  // left pad Y -> 0.25 (top-left origin)
        writeU16LE(&report, 22, 16384)  // left pad pressure -> 0.5
        writeI16LE(&report, 24, -16384) // right pad X -> 0.25
        writeI16LE(&report, 26, -16384) // right pad Y -> 0.75
        writeU16LE(&report, 28, 32768)  // right pad pressure -> 1.0
        writeI16LE(&report, 34, 16384)  // accel X -> +1.0 G
        writeI16LE(&report, 36, -16384) // accel Y -> mapped to -Z (+1.0 G)
        writeI16LE(&report, 38, 8192)   // accel Z -> mapped to +Y (+0.5 G)

        let event = try #require(SteamTritonProtocol.decode(report: report))
        guard case .state(let state) = event else {
            Issue.record("Expected .state event")
            return
        }
        #expect((state.buttons & StreamProtocol.A_FLAG) != 0)
        #expect((state.buttons & StreamProtocol.PADDLE1_FLAG) != 0)
        #expect((state.buttons & StreamProtocol.PADDLE2_FLAG) != 0)
        #expect((state.buttons & StreamProtocol.PADDLE3_FLAG) != 0)
        #expect((state.buttons & StreamProtocol.PADDLE4_FLAG) != 0)
        #expect((state.buttons & StreamProtocol.STEAM_LEFT_TOUCHPAD_FLAG) != 0)
        #expect((state.buttons & StreamProtocol.STEAM_RIGHT_TRIGGER_CLICK_FLAG) != 0)
        #expect((state.buttons & StreamProtocol.STEAM_LEFT_GRIP_TOUCH_FLAG) != 0)
        #expect(state.analog.leftTrigger == 255)
        #expect(state.analog.rightTrigger == 127)
        #expect(state.analog.leftStickX == 12345)
        #expect(state.analog.leftStickY == -23456)
        #expect(state.leftPad.touching)
        #expect(abs(state.leftPad.x - 0.75) < 0.001)
        #expect(abs(state.leftPad.y - 0.25) < 0.001)
        #expect(abs(state.leftPad.pressure - 0.5) < 0.001)
        #expect(state.rightPad.touching)
        #expect(abs(state.rightPad.x - 0.25) < 0.001)
        #expect(abs(state.rightPad.y - 0.75) < 0.001)
        #expect(abs(state.rightPad.pressure - 1.0) < 0.001)
        #expect(abs(state.motion.acceleration.x - 1.0) < 0.001)
        #expect(abs(state.motion.acceleration.y - 0.5) < 0.001)
        #expect(abs(state.motion.acceleration.z - 1.0) < 0.001)
    }

    @Test("Decodes battery (0x43) and wireless status (0x79) reports")
    func decodeBatteryAndWireless() {
        if case .battery(let reading) = SteamTritonProtocol.decode(report: [0x43, 0x02, 85, 0, 0]) {
            #expect(reading == .init(state: UInt8(StreamProtocol.LI_BATTERY_STATE_CHARGING), percent: 85))
        } else {
            Issue.record("Expected .battery event")
        }
        if case .wireless(let connected) = SteamTritonProtocol.decode(report: [0x79, 0x02]) {
            #expect(connected)
        } else {
            Issue.record("Expected .wireless(connected: true)")
        }
        if case .wireless(let connected) = SteamTritonProtocol.decode(report: [0x79, 0x01]) {
            #expect(!connected)
        } else {
            Issue.record("Expected .wireless(connected: false)")
        }
    }

    @Test("Encodes 64-byte Lizard Mode / IMU feature report and 10-byte rumble output report")
    func encodeFeatureAndRumbleReports() {
        let off = SteamTritonProtocol.maintenanceFeatureReport(lizardModeEnabled: false, sensorsEnabled: true)
        #expect(off.count == 64)
        #expect(off[0] == 0x01)
        #expect(off[1] == 0x87)
        #expect(off[2] == 6)
        #expect(off[3] == 0x09 && off[4] == 0x00 && off[5] == 0x00)
        #expect(off[6] == 0x30 && off[7] == 0x18 && off[8] == 0x00)

        let on = SteamTritonProtocol.maintenanceFeatureReport(lizardModeEnabled: true, sensorsEnabled: false)
        #expect(on[2] == 3)
        #expect(on[3] == 0x09 && on[4] == 0x01 && on[5] == 0x00)

        let rumble = SteamTritonProtocol.rumbleOutputReport(lowFrequency: 0x1234, highFrequency: 0x5678)
        #expect(rumble.count == 10)
        #expect(rumble[0] == 0x80)
        #expect(rumble[4] == 0x34 && rumble[5] == 0x12)
        #expect(rumble[7] == 0x78 && rumble[8] == 0x56)
    }

    @Test("Encodes addressable Triton haptic output reports (0x81..0x85)")
    func encodeHapticOutputReports() {
        let pulse = SteamTritonProtocol.hapticOutputReport(for: ControllerHapticEffect(
            target: StreamProtocol.LI_HAPTIC_TARGET_RIGHT,
            kind: StreamProtocol.LI_HAPTIC_EFFECT_PULSE,
            durationUs: 100_000, intervalUs: 500, repeatCount: 3
        ))
        #expect(pulse == [0x81, 0x02, 0xFF, 0xFF, 0xF4, 0x01, 0x03, 0x00])

        let tick = SteamTritonProtocol.hapticOutputReport(for: ControllerHapticEffect(
            target: StreamProtocol.LI_HAPTIC_TARGET_LEFT,
            kind: StreamProtocol.LI_HAPTIC_EFFECT_TICK,
            gainDb: -6
        ))
        #expect(tick == [0x82, 0x01, 0x01, UInt8(bitPattern: Int8(-6))])

        let tone = SteamTritonProtocol.hapticOutputReport(for: ControllerHapticEffect(
            target: StreamProtocol.LI_HAPTIC_TARGET_BOTH,
            kind: StreamProtocol.LI_HAPTIC_EFFECT_TONE,
            gainDb: -3, frequencyHz: 240, durationUs: 50_000, lfoFrequencyHz: 12, lfoDepthPercent: 50
        ))
        #expect(tone == [0x83, 0x03, UInt8(bitPattern: Int8(-3)), 0xF0, 0x00, 0x32, 0x00, 0x0C, 0x00, 50])

        let sweep = SteamTritonProtocol.hapticOutputReport(for: ControllerHapticEffect(
            target: StreamProtocol.LI_HAPTIC_TARGET_RIGHT,
            kind: StreamProtocol.LI_HAPTIC_EFFECT_LOGARITHMIC_SWEEP,
            gainDb: 0, durationUs: 120_000, startFrequencyHz: 80, endFrequencyHz: 320
        ))
        #expect(sweep == [0x84, 0x02, 0x00, 0x78, 0x00, 0x50, 0x00, 0x40, 0x01])

        let script = SteamTritonProtocol.hapticOutputReport(for: ControllerHapticEffect(
            target: StreamProtocol.LI_HAPTIC_TARGET_LEFT,
            kind: StreamProtocol.LI_HAPTIC_EFFECT_SCRIPT,
            gainDb: -2, scriptId: 7
        ))
        #expect(script == [0x85, 0x01, 0x07, UInt8(bitPattern: Int8(-2))])

        #expect(SteamTritonProtocol.hapticOutputReport(for: ControllerHapticEffect(target: 1, kind: 0xFF)) == nil)
    }

    private func writeU16LE(_ buf: inout [UInt8], _ offset: Int, _ value: UInt16) {
        buf[offset] = UInt8(value & 0xFF)
        buf[offset + 1] = UInt8((value >> 8) & 0xFF)
    }

    private func writeI16LE(_ buf: inout [UInt8], _ offset: Int, _ value: Int16) {
        writeU16LE(&buf, offset, UInt16(bitPattern: value))
    }

    private func writeU32LE(_ buf: inout [UInt8], _ offset: Int, _ value: UInt32) {
        buf[offset] = UInt8(value & 0xFF)
        buf[offset + 1] = UInt8((value >> 8) & 0xFF)
        buf[offset + 2] = UInt8((value >> 16) & 0xFF)
        buf[offset + 3] = UInt8((value >> 24) & 0xFF)
    }

    @Test("Ownership requires Steam branding or an exact connected-device name, not bare Valve")
    func ownsGameControllerPredicate() {
        #expect(SteamTritonManager.ownsGameController(vendorName: "Steam Controller", productCategory: "gamepad",
                                                      connectedDeviceNames: [], hasConnectedDevices: true))
        #expect(SteamTritonManager.ownsGameController(vendorName: "Other", productCategory: "steam gamepad",
                                                      connectedDeviceNames: [], hasConnectedDevices: true))
        #expect(SteamTritonManager.ownsGameController(vendorName: "Steam Controller Puck", productCategory: "gamepad",
                                                      connectedDeviceNames: ["Steam Controller Puck"], hasConnectedDevices: true))
        #expect(!SteamTritonManager.ownsGameController(vendorName: "Valve Index Controller", productCategory: "gamepad",
                                                       connectedDeviceNames: ["Steam Controller Puck"], hasConnectedDevices: true))
        #expect(!SteamTritonManager.ownsGameController(vendorName: "Steam Controller", productCategory: "gamepad",
                                                       connectedDeviceNames: [], hasConnectedDevices: false))
    }

    @Test("Virtual Xbox detection uses named constants and trims transport whitespace")
    func virtualXboxTransportTrimming() {
        #expect(SteamTritonManager.microsoftVendorID == 0x045E)
        #expect(SteamTritonManager.xbox360ProductID == 0x028E)
        #expect(SteamTritonManager.isDuplicateVirtualXbox(hasTriton: true, vendorID: 0x045E,
                                                          productID: 0x028E, transport: " virtual "))
    }
}
