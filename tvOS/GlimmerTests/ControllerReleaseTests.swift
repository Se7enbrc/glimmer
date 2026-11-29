// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import Foundation
import GameController
import GlimmerEngine
import Testing

@testable import Glimmer_tvOS

@MainActor
private final class FocusRecorder {
    var focusCalls: [Bool] = []
    var unsubscribed: Int = 0

    var calls: TVOSControllerCapture.Calls {
        TVOSControllerCapture.Calls(register: { _ in nil },
                                    unregister: { [self] _ in unsubscribed += 1 },
                                    submit: { _, _, _ in },
                                    focus: { [self] value in focusCalls.append(value) })
    }
}

@MainActor
@Test("Stopping the capture releases input focus at once")
func stopReleasesFocus() {
    let recorder = FocusRecorder()
    let capture = TVOSControllerCapture(calls: recorder.calls, readControllers: { [] })
    capture.start()
    capture.setFocused(true)
    #expect(recorder.focusCalls == [true])
    capture.stop()
    #expect(recorder.focusCalls == [true, false])
}

@MainActor
@Test("Losing focus releases input without stopping the capture")
func defocusReleasesInput() {
    let recorder = FocusRecorder()
    let capture = TVOSControllerCapture(calls: recorder.calls, readControllers: { [] })
    capture.start()
    capture.setFocused(true)
    capture.setFocused(false)
    #expect(recorder.focusCalls == [true, false])
    capture.setFocused(true)
    #expect(recorder.focusCalls == [true, false, true])
}

@MainActor
@Test("A stopped capture ignores focus requests and connection updates")
func stoppedCaptureStaysReleased() {
    let recorder = FocusRecorder()
    let capture = TVOSControllerCapture(calls: recorder.calls, readControllers: { [] })
    capture.start()
    capture.stop()
    // stop() releases focus on purpose; only later calls must be ignored.
    recorder.focusCalls.removeAll()
    capture.setFocused(true)
    capture.refresh()
    #expect(recorder.focusCalls.isEmpty)
    var reported: [Bool] = []
    capture.observeConnections { reported.append($0) }
    #expect(reported == [false])
}
