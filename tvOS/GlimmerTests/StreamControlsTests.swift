// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import Foundation
import GlimmerEngine
import Testing

@testable import Glimmer_tvOS

@MainActor
private func controlsLaunch() -> StreamLaunch {
    let identity = IdentityManager(defaultsSuite: nil,
                                   supportBase: FileManager.default.temporaryDirectory
                                       .appendingPathComponent("glimmer-tests-\(UUID().uuidString)"),
                                   protectedDataAvailable: { true })
    let server = ServerInfo(address: "pc.invalid", uniqueId: "test-pc", serverName: "Test PC")
    return StreamLaunch(network: NetworkClient(server: server, identity: identity, deviceName: "Apple TV"),
                        pcID: server.uniqueId, pcName: server.serverName, appID: 1, appName: "Test game")
}

@MainActor
private final class PlaybackRecorder {
    let sessionID = UUID()
    var focusCalls: [Bool] = []
    var connections: (@MainActor (Bool) -> Void)?

    var playback: StreamPlayback {
        StreamPlayback(id: sessionID, events: AsyncStream { _ in }, start: {}, stop: {},
                       focusInput: { [self] in focusCalls.append($0) },
                       observeControllers: { [self] handler in connections = handler })
    }
}

@MainActor
@Test("Menu toggles the overlay, and input focus follows the controls")
func toggleControlsDuringStreaming() {
    let recorder = PlaybackRecorder()
    let model = StreamSessionModel(launch: controlsLaunch(), makePlayback: { _, _, _ in recorder.playback })
    model.start(surface: StreamSurfaceView())
    recorder.connections?(true)
    #expect(model.phase == .connecting)
    // Menu during connect must not hide the only way back out of the stream.
    model.toggleControls()
    #expect(model.controlsVisible)
    model.receive(StreamSession.Update(sessionID: recorder.sessionID, attemptID: UUID(), event: .firstFrame))
    #expect(model.phase == .streaming)
    // A controller connected during connecting takes input over as soon as frames start.
    #expect(!model.controlsVisible)
    #expect(recorder.focusCalls.last == true)
    model.toggleControls()
    #expect(model.controlsVisible)
    #expect(recorder.focusCalls.last == false)
    model.toggleControls()
    #expect(!model.controlsVisible)
    #expect(recorder.focusCalls.last == true)
}
