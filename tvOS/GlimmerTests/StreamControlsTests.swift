// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import Foundation
import GlimmerEngine
import Testing
import UIKit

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
    var guideCalls: [ControllerRegistration?] = []
    var connections: (@MainActor (Bool) -> Void)?

    var playback: StreamPlayback {
        StreamPlayback(id: sessionID, events: AsyncStream { _ in }, start: {}, stop: {},
                       focusInput: { [self] in focusCalls.append($0) },
                       sendGuide: { [self] in guideCalls.append($0) },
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

@MainActor
@Test("Stream surface waits for a window scene before firing onWindowAttached")
func surfaceWaitsForWindowAttachment() throws {
    let surface = StreamSurfaceView()
    var readyCount = 0
    surface.onWindowAttached = { _ in readyCount += 1 }

    // Detached view must not fire onWindowAttached on layout or explicit readiness checks.
    surface.layoutSubviews()
    surface.notifyIfReady()
    #expect(readyCount == 0)

    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.addSubview(surface)
    #expect(readyCount >= 1)
    surface.removeFromSuperview()
}

@MainActor
@Test("Deferred surface starts once scene availability becomes active")
func deferredSurfaceStartsWhenActive() {
    let recorder = PlaybackRecorder()
    let model = StreamSessionModel(launch: controlsLaunch(), makePlayback: { _, _, _ in recorder.playback })
    let surface = StreamSurfaceView()

    model.availabilityChanged(active: false)
    model.start(surface: surface)
    #expect(model.phase == .idle)

    model.availabilityChanged(active: true)
    #expect(model.phase == .connecting)
}

@MainActor
@Test("Failure copy surfaces diagnostic codes for prepare, stage, and termination failures")
func failureDiagnosticCodes() {
    let detachedModel = StreamSessionModel(launch: controlsLaunch())
    detachedModel.start(surface: StreamSurfaceView())
    #expect(detachedModel.phase.isEnded)
    #expect(detachedModel.diagnosticCode == "display-unavailable")

    let recorder = PlaybackRecorder()
    let model = StreamSessionModel(launch: controlsLaunch(), makePlayback: { _, _, _ in recorder.playback })
    model.start(surface: StreamSurfaceView())
    model.receive(StreamSession.Update(sessionID: recorder.sessionID, attemptID: UUID(),
                                       event: .stageFailed(name: "rtsp", errorCode: -5)))
    model.receive(StreamSession.Update(sessionID: recorder.sessionID, attemptID: UUID(), event: .stopped))
    #expect(model.phase.isEnded)
    #expect(model.diagnosticCode == "stage-rtsp (-5)")
}

@MainActor
@Test("Disconnect waits for playback teardown to complete before dismissing")
func disconnectWaitsForTeardownBeforeDismissing() async {
    let sessionID = UUID()
    let (stopStarted, markStarted) = AsyncStream.makeStream(of: Void.self)
    let (stopGate, releaseStop) = AsyncStream.makeStream(of: Void.self)
    let playback = StreamPlayback(
        id: sessionID,
        events: AsyncStream { _ in },
        start: {},
        stop: {
            markStarted.yield()
            markStarted.finish()
            var iterator = stopGate.makeAsyncIterator()
            _ = await iterator.next()
        }
    )
    let model = StreamSessionModel(launch: controlsLaunch(), makePlayback: { _, _, _ in playback })
    model.start(surface: StreamSurfaceView())
    model.receive(StreamSession.Update(sessionID: sessionID, attemptID: UUID(), event: .firstFrame))

    model.disconnect()
    #expect(model.phase == .stopping)
    #expect(!model.shouldDismiss)

    var startedIterator = stopStarted.makeAsyncIterator()
    _ = await startedIterator.next()
    #expect(!model.shouldDismiss)

    releaseStop.finish()
    while !model.phase.isEnded { await Task.yield() }
    #expect(model.shouldDismiss)
}

@MainActor
@Test("GCEventViewController disables controller UI interaction during gameplay and never dismisses on Menu")
func controllerUserInteractionFollowsStreamFocus() {
    let recorder = PlaybackRecorder()
    let model = StreamSessionModel(launch: controlsLaunch(), makePlayback: { _, _, _ in recorder.playback })
    var dismissed = 0
    let controller = TVOSStreamViewController(model: model, onDismiss: { dismissed += 1 })
    controller.loadViewIfNeeded()

    #expect(controller.controllerUserInteractionEnabled)
    model.start(surface: controller.surface)
    recorder.connections?(true)
    model.receive(StreamSession.Update(sessionID: recorder.sessionID, attemptID: UUID(), event: .firstFrame))

    // Streaming with a controller focused: UIKit must not synthesize Menu/Back from B.
    #expect(model.inputFocused)
    #expect(!controller.controllerUserInteractionEnabled)

    // Menu press opens controls instead of dismissing the stream, re-enabling controller UI navigation.
    controller.handleMenuPress()
    #expect(dismissed == 0)
    #expect(model.controlsVisible)
    #expect(controller.controllerUserInteractionEnabled)

    // Menu press while controls are open resumes gameplay and disables controller UI interaction again.
    controller.handleMenuPress()
    #expect(dismissed == 0)
    #expect(!model.controlsVisible)
    #expect(!controller.controllerUserInteractionEnabled)

    // Only once the stream has ended does Menu dismiss the view.
    model.receive(StreamSession.Update(sessionID: recorder.sessionID, attemptID: UUID(), event: .stopped))
    #expect(model.phase.isEnded)
    #expect(controller.controllerUserInteractionEnabled)
    controller.handleMenuPress()
    #expect(dismissed == 1)
}

@MainActor
@Test("Start notice explains how to reach Guide and auto-dismisses")
func startNoticeShowsOnFirstFrameAndAutoDismisses() async {
    let recorder = PlaybackRecorder()
    let model = StreamSessionModel(launch: controlsLaunch(), startNoticeDuration: .milliseconds(20),
                                   makePlayback: { _, _, _ in recorder.playback })
    model.start(surface: StreamSurfaceView())
    recorder.connections?(true)
    #expect(model.startNotice == nil)

    model.receive(StreamSession.Update(sessionID: recorder.sessionID, attemptID: UUID(), event: .firstFrame))
    #expect(model.startNotice == StreamSessionModel.guideStartNoticeText)

    try? await Task.sleep(for: .milliseconds(60))
    #expect(model.startNotice == nil)

    // Reconnecting must not flash the start notice a second time in the same stream.
    model.receive(StreamSession.Update(sessionID: recorder.sessionID, attemptID: UUID(), event: .reconnecting))
    model.receive(StreamSession.Update(sessionID: recorder.sessionID, attemptID: UUID(), event: .reconnected))
    #expect(model.startNotice == nil)
}

private final class NullVideoSink: VideoSink {
    let capabilities: Int32 = 0
    func setup(videoFormat: Int32, width: Int32, height: Int32, redrawRate: Int32) -> Int32 { 0 }
    func start() {}
    func stop() {}
    func cleanup() {}
    func submitDecodeUnit(_ unit: DecodeUnit) -> Int32 { 0 }
}

@MainActor
@Test("Guide action resumes stream input and pulses Guide on the requesting controller")
func sendGuideResumesInputAndTargetsController() async throws {
    let recorder = PlaybackRecorder()
    let model = StreamSessionModel(launch: controlsLaunch(), startNoticeDuration: .seconds(60),
                                   makePlayback: { _, _, _ in recorder.playback })
    model.start(surface: StreamSurfaceView())
    recorder.connections?(true)
    model.receive(StreamSession.Update(sessionID: recorder.sessionID, attemptID: UUID(), event: .firstFrame))
    #expect(model.startNotice == StreamSessionModel.guideStartNoticeText)

    let connection = StreamConnection(video: NullVideoSink(), onEvent: { _, _ in })
    let registration = try #require(connection.input.registerController(
        ControllerDescriptor(kind: .xbox, supportedButtons: [.a, .menu, .home], capabilities: [.analogTriggers])))
    model.receive(StreamSession.Update(sessionID: recorder.sessionID, attemptID: UUID(),
                                       event: .input(.controlsRequested(registration))))
    #expect(model.controlsVisible)
    #expect(model.startNotice == nil)
    #expect(recorder.focusCalls.last == false)

    model.sendGuide()
    #expect(!model.controlsVisible)
    #expect(model.inputFocused)
    #expect(recorder.focusCalls.last == true)
    #expect(recorder.guideCalls == [registration])
    await connection.stop()
}

@Test("tvOS app declares Game Mode support in Info.plist")
func tvOSDeclaresGameModeSupport() {
    #expect(Bundle.main.object(forInfoDictionaryKey: "LSSupportsGameMode") as? Bool == true)
}
