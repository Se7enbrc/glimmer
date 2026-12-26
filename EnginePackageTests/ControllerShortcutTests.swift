// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import Foundation
@testable import GlimmerEngine
import os
import Testing

struct ControllerShortcutTests {
    private let available = Set(ControllerMappedButton.allCases.map { ControllerLayoutSource.button($0) })

    @Test(arguments: ControllerShortcutAction.allCases)
    func completeShortcutIsCapturedImmediatelyButAnAbandonedHoldDoesNotFire(action: ControllerShortcutAction) throws {
        let config = try ControllerLayoutConfiguration(layout: nil, shortcuts: nil, available: available)
        var gesture = ControllerShortcutGesture(stop: config.stop, stats: config.stats)
        let chord = action == .stop ? config.stop : config.stats
        let full = ControllerMappingSample(buttons: chord.buttons)
        let partial = ControllerMappingSample(buttons: chord.buttons & ~ControllerMappedButton.rightShoulder.rawValue)
        #expect(gesture.update(partial, at: 10) == nil)
        #expect(gesture.suppressing == nil)
        #expect(gesture.update(full, at: 10.1) == nil)
        #expect(gesture.suppressing?.removing(from: full).buttons == 0)
        #expect(gesture.latched == nil)
        #expect(gesture.update(partial, at: 10.2) == nil)
        #expect(gesture.suppressing == nil)
        #expect(gesture.deadline == nil)
        #expect(gesture.update(.init(), at: 11) == nil)
    }

    @Test(arguments: [0.1, 0.75, 1, 1.999, 2, 2.001, 3])
    func menuNeedsADeliberateHoldWhileMouseModeKeepsItsShorterHold(seconds: Double) {
        for opensMenu in [false, true] {
            var state = ControllerMouseState()
            let duration = opensMenu ? ControllerMouseState.menuHoldSeconds : ControllerMouseState.holdSeconds
            #expect(state.update(buttons: Int32(ControllerMappedButton.menu.rawValue), analog: InputCore.neutral,
                chordHeld: false, now: 10, toggleOnHold: !opensMenu, holdSeconds: duration) == false)
            let toggled = state.update(buttons: 0, analog: InputCore.neutral, chordHeld: false,
                now: 10 + seconds, toggleOnHold: !opensMenu, holdSeconds: duration)
            #expect(toggled == (seconds > (opensMenu ? 2 : 0.75)))
            #expect(state.isMouse == (!opensMenu && seconds > 0.75))
        }
    }

    @Test func recordingsRequireThreePhysicalButtonsAndRejectBothConflictDirections() {
        var value = ControllerLayoutShortcuts()
        #expect(value.recordingProblem(for: .stop, available: available) == nil)
        #expect(value.recordingProblem(for: .stats, available: available) == nil)
        value.stats = [.button(.leftStick), .button(.rightStick)]
        #expect(value.recordingProblem(for: .stats, available: available) != nil)
        value.stats = value.stop.subtracting([.button(.menu)])
        #expect(value.recordingProblem(for: .stats, available: available) != nil)
        value.stats = value.stop.union([.button(.a)])
        #expect(value.recordingProblem(for: .stats, available: available) != nil)
        value.stats = [.button(.a), .button(.b), .axis(.leftX)]
        #expect(value.recordingProblem(for: .stats, available: available) != nil)
        value.stats = [.button(.a), .button(.b), .button(.home)]
        #expect(value.recordingProblem(for: .stats, available: available) != nil)
    }

    @Test func commonGamePairsWarnWithoutRejectingAnIntentionalChord() {
        #expect(ControllerLayoutShortcuts.warning(for: ControllerLayoutShortcuts.defaultStats) != nil)
        #expect(ControllerLayoutShortcuts.warning(for: ControllerLayoutShortcuts.fixedStop) != nil)
        #expect(ControllerLayoutShortcuts.warning(for: [.button(.leftShoulder), .trigger(.right), .button(.a)]) == nil)
    }

    @Test func defaultStatsUsesShouldersAndSticksWithoutConflictingWithStop() {
        let shortcuts = ControllerLayoutShortcuts()
        #expect(shortcuts.stats == [.button(.leftShoulder), .button(.rightShoulder),
                                    .button(.leftStick), .button(.rightStick)])
        #expect(shortcuts.hasConflict == false)
        for action in ControllerShortcutAction.allCases {
            #expect(shortcuts.recordingProblem(for: action, available: available) == nil)
            var conflict = shortcuts
            conflict[action] = shortcuts[action == .stop ? .stats : .stop]
            #expect(conflict.recordingProblem(for: action, available: available) != nil)
            conflict[action].insert(.button(.a))
            #expect(conflict.recordingProblem(for: action, available: available) != nil)
        }
    }

    @Test(arguments: [
        [ControllerMappedButton.options, .leftStick, .rightStick],
        [.a, .rightStick], [.a, .b], [.menu, .rightStick], [.up, .leftStick], [.options, .left]
    ])
    func sameThumbButtonsWarnWithoutBlockingSave(buttons: [ControllerMappedButton]) {
        let chord = Set(buttons.map { ControllerLayoutSource.button($0) }).union([.trigger(.left), .trigger(.right)])
        #expect(ControllerLayoutShortcuts.warning(for: chord)?.contains("thumb") == true)
        let shortcuts = ControllerLayoutShortcuts(stats: chord)
        #expect(shortcuts.recordingProblem(for: .stats,
            available: available.union([.trigger(.left), .trigger(.right)])) == nil)
    }

    @Test func defaultChordsUseAtMostOneButtonPerThumbAndRetainGameWarnings() {
        for chord in [ControllerLayoutShortcuts.defaultStats, ControllerLayoutShortcuts.fixedStop] {
            #expect(ControllerLayoutShortcuts.warning(for: chord)?.contains("thumb") == false)
            #expect(ControllerLayoutShortcuts.warning(for: chord)?.contains("Some games") == true)
        }
    }

    @Test func explicitlySavedPreviousStatsDefaultIsPreserved() throws {
        let previous = ControllerLayoutShortcuts(stats: [.button(.options), .button(.leftStick), .button(.rightStick)])
        let decoded = try JSONDecoder().decode(ControllerLayoutShortcuts.self, from: JSONEncoder().encode(previous))
        #expect(decoded == previous)
        #expect(decoded.stats != ControllerLayoutShortcuts.defaultStats)
        try decoded.validate(available: available)
        try decoded.validate(available: [.button(.a), .button(.b)])
        #expect(decoded.hasConflict == false)
    }

    @Test func oldStopChoiceSurvivesAndNewStatsDefaultIsOnlyUsedWhenMissing() throws {
        let old = ControllerLayoutShortcuts(stop: [.button(.a), .button(.b)])
        let data = try JSONEncoder().encode(old)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "stats")
        let decoded = try JSONDecoder().decode(ControllerLayoutShortcuts.self,
            from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded.stop == old.stop)
        #expect(decoded.stats == ControllerLayoutShortcuts.defaultStats)
        let chosen = ControllerLayoutShortcuts(stats: [.button(.a), .button(.x), .button(.menu)])
        #expect(try JSONDecoder().decode(ControllerLayoutShortcuts.self,
            from: JSONEncoder().encode(chosen)) == chosen)
    }

    @Test func globalLegacyChoicesRemainExplicitUntilReset() throws {
        let name = "legacy-chord.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(ControllerLayoutShortcuts.savedGlobal(in: defaults) == nil)
        defaults.set("none", forKey: "controllerQuitChord")
        #expect(ControllerLayoutShortcuts.savedGlobal(in: defaults)?.stop.isEmpty == true)
        defaults.set("l3r3", forKey: "controllerQuitChord")
        let saved = try #require(ControllerLayoutShortcuts.savedGlobal(in: defaults))
        #expect(saved.stop == [.button(.leftStick), .button(.rightStick)])
        #expect(saved.hasConflict)
        let config = try ControllerLayoutConfiguration(layout: nil, shortcuts: saved, available: available)
        #expect(config.stats.buttons == 0 && config.stop.buttons != 0)
        defaults.set("custom", forKey: "controllerQuitChord")
        defaults.set(Data("[\"faceDown\",\"l1\",\"r2\"]".utf8), forKey: "customControllerChord")
        #expect(ControllerLayoutShortcuts.savedGlobal(in: defaults)?.stop
                == [.button(.a), .button(.leftShoulder), .trigger(.right)])
        SettingsReset.reset(defaults: defaults)
        #expect(ControllerLayoutShortcuts.savedGlobal(in: defaults) == nil)
    }

    @Test func holdFiresAtThresholdAndSuppressesUntilEveryButtonReleases() throws {
        let config = try ControllerLayoutConfiguration(layout: nil, shortcuts: nil, available: available)
        var gesture = ControllerShortcutGesture(stop: config.stop, stats: config.stats)
        let full = ControllerMappingSample(buttons: config.stats.buttons)
        #expect(gesture.update(full, at: 10) == nil)
        #expect(gesture.suppressing?.removing(from: full).buttons == 0)
        #expect(gesture.update(full, at: 10.39) == nil)
        #expect(gesture.suppressing?.removing(from: full).buttons == 0)
        #expect(gesture.update(full, at: 10.4) == .stats)
        #expect(gesture.suppressing?.removing(from: full).buttons == 0)
        #expect(gesture.update(.init(buttons: ControllerMappedButton.leftStick.rawValue), at: 10.5) == nil)
        #expect(gesture.suppressing != nil)
        #expect(gesture.update(.init(), at: 10.6) == nil)
        #expect(gesture.update(.init(), at: 10.7) == nil)
        #expect(gesture.suppressing == nil)
    }

    @Test func releaseThatCompletesTheHoldAlsoRearmsTheNextPress() throws {
        let config = try ControllerLayoutConfiguration(layout: nil, shortcuts: nil, available: available)
        var gesture = ControllerShortcutGesture(stop: config.stop, stats: config.stats)
        let full = ControllerMappingSample(buttons: config.stats.buttons)
        #expect(gesture.update(full, at: 10) == nil)
        #expect(gesture.update(.init(), at: 10.4) == .stats)
        #expect(gesture.latched == nil)
        #expect(gesture.update(full, at: 11) == nil)
        #expect(gesture.deadline == 11.4)
    }

    @Test func timerOvertakingACapturedReportCannotRearmAHeldShortcut() throws {
        let config = try ControllerLayoutConfiguration(layout: nil, shortcuts: nil, available: available)
        var gesture = ControllerShortcutGesture(stop: config.stop, stats: config.stats)
        let full = ControllerMappingSample(buttons: config.stats.buttons)
        #expect(gesture.update(full, at: 10) == nil)
        #expect(gesture.update(full, at: 10.4) == .stats)
        #expect(gesture.update(full, at: 10.399) == nil)
        #expect(gesture.latched == .stats)
        #expect(gesture.update(full, at: 10.5) == nil)
        #expect(gesture.update(full, at: 11) == nil)
        #expect(gesture.update(.init(), at: 11.1) == nil)
    }

    @Test func shortHoldsAndCancellationNeverFire() throws {
        let config = try ControllerLayoutConfiguration(layout: nil, shortcuts: nil, available: available)
        var gesture = ControllerShortcutGesture(stop: config.stop, stats: config.stats)
        #expect(gesture.update(.init(buttons: config.stop.buttons), at: 10) == nil)
        #expect(gesture.update(.init(), at: 10.3) == nil)
        #expect(gesture.update(.init(buttons: config.stop.buttons), at: 12) == nil)
        gesture.reset()
        #expect(gesture.update(.init(), at: 13) == nil)
        #expect(gesture.update(.init(buttons: config.stop.buttons), at: 14) == nil)
        #expect(gesture.update(.init(), at: .nan) == nil)
        #expect(gesture.deadline == nil)
    }

    private final class PulseBackend: StreamingBackend {
        var supportsControllerModel: Bool { false }
        struct Event: Equatable {
            let slot: Int16
            let buttons: Int32
        }
        let events = OSAllocatedUnfairLock(initialState: [Event]())
        func sendMultiController(num: Int16, mask: Int16, buttons: Int32, analog: GamepadAnalog) -> Int32 {
            events.withLock { $0.append(Event(slot: num, buttons: buttons)) }
            return 0
        }
        func sendControllerArrival(num: UInt8, mask: UInt16, type: UInt8,
                                   supportedButtons: UInt32, caps: UInt16) -> Int32 { 0 }
        func startConnection(server: BackendServerInfo, config: BackendStreamConfig) throws {}
        func stopConnection() {}
        func interruptConnection() {}
        func attachVideoSink(_ sink: VideoSink) {}
        func attachAudioSink(_ sink: NativeAudioSink) {}
        func estimatedRtt() -> (rttMs: Double, varianceMs: Double)? { nil }
        func requestIdrFrame() {}
        func hdrMetadata() -> HdrMetadata? { nil }
        func launchUrlQueryParameters() -> String { "" }
        func stageName(for stage: Int32) -> String { "" }
        func sendKeyboard(keyCode: Int16, action: Int8, modifiers: Int8, flags: Int8) -> Int32 { 0 }
        func sendMouseButton(action: Int8, button: Int32) -> Int32 { 0 }
        func sendMouseMove(dx: Int16, dy: Int16) -> Int32 { 0 }
        func sendMousePosition(x: Int16, y: Int16, refW: Int16, refH: Int16) -> Int32 { 0 }
        func sendScroll(_ amount: Int16) -> Int32 { 0 }
        func sendHScroll(_ amount: Int16) -> Int32 { 0 }
        func sendControllerTouch(num: UInt8, eventType: UInt8, touchpadIndex: UInt8,
                                 pointerId: UInt32, x: Float, y: Float, pressure: Float) -> Int32 { 0 }
        func sendControllerMotion(num: UInt8, motionType: UInt8, x: Float, y: Float, z: Float) -> Int32 { 0 }
        func sendUtf8Text(_ text: String) -> Int32 { 0 }
    }

    @Test func pulseControllerButtonPrefersHomeCapableControllerAndReleasesCleanly() async throws {
        let backend = PulseBackend()
        let input = StreamInput(backend: backend, emit: { _ in })
        let remote = try #require(input.registerController(
            ControllerDescriptor(kind: .nintendo, supportedButtons: [.a, .menu], capabilities: [])))
        let gamepad = try #require(input.registerController(
            ControllerDescriptor(kind: .xbox, supportedButtons: [.a, .menu, .home], capabilities: [.analogTriggers])))
        input.activate(true)
        input.setFocused(true, suppressHeldControls: false)

        // With no explicit registration, pulse prefers the controller that advertises `.home` over the remote.
        let pulse = try #require(input.pulseControllerButton(.home, holdDuration: .milliseconds(10)))
        await pulse.value
        let recorded = backend.events.withLock { $0 }
        #expect(recorded == [
            PulseBackend.Event(slot: Int16(gamepad.slot), buttons: StreamProtocol.SPECIAL_FLAG),
            PulseBackend.Event(slot: Int16(gamepad.slot), buttons: 0)
        ])

        // An explicit registration targets that controller directly.
        backend.events.withLock { $0.removeAll() }
        let targeted = try #require(input.pulseControllerButton(.home, for: remote, holdDuration: .zero))
        await targeted.value
        let targetedEvents = backend.events.withLock { $0 }
        #expect(targetedEvents == [
            PulseBackend.Event(slot: Int16(remote.slot), buttons: StreamProtocol.SPECIAL_FLAG),
            PulseBackend.Event(slot: Int16(remote.slot), buttons: 0)
        ])
    }
}
