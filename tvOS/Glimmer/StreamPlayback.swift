// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import AVFoundation
import GlimmerEngine
import UIKit

struct StreamLaunch: Identifiable, Sendable {
    let id = UUID()
    let network: NetworkClient
    let pcID: String
    let pcName: String
    let appID: Int
    let appName: String
}

enum StreamPlaybackFailure: Error {
    case displayUnavailable
}

@MainActor
struct StreamPlayback {
    let id: UUID
    let events: AsyncStream<StreamSession.Update>
    let start: @Sendable () async throws -> Void
    let stop: @Sendable () async -> Void
    var quit: (@Sendable () async throws -> Void)?
    var input: StreamInput?
    var focusInput: (@MainActor (Bool) -> Void)?
    var sendGuide: (@MainActor (ControllerRegistration?) -> Void)?
    var setVisible: (@MainActor (Bool, VideoDecoder.PresentationVisibility) -> Void)?
    var observeControllers: (@MainActor (@escaping @MainActor (Bool) -> Void) -> Void)?

    static func make(launch: StreamLaunch, surface: StreamSurfaceView,
                     quiesce: @escaping @MainActor @Sendable () -> Void) throws -> StreamPlayback {
        guard surface.window?.windowScene?.screen != nil else { throw StreamPlaybackFailure.displayUnavailable }
        let configuration = StreamDefaults.configuration()
        let video = VideoDecoder(configuration: configuration, displayInfo: { [weak surface] in
            guard surface?.window?.windowScene?.screen != nil else { return nil }
            return VideoDisplayInfo(currentHeadroom: 1, potentialHeadroom: 1, name: "Apple TV",
                                    maximumFramesPerSecond: StreamDefaults.fps)
        })
        video.rebuildDisplayLayerHook = { [weak surface, weak video] in
            guard let video else { return nil }
            return surface?.replaceDisplayLayer { video.attach(to: $0) }
        }
        video.attach(to: surface.displayLayer)
        let pcID = launch.pcID
        let audio = AudioDecoder(platform: TVOSAudio.platform(environment: {
            StreamSession.audioEnvironment(host: pcID)
        }))
        let lifetime = PlaybackStartLifetime()
        let bandwidth = BandwidthSignals()
        // The session owns the one StreamInput; the capture binds to it the moment make returns it.
        let capture = ControllerCaptureBox()
        let media = StreamSession.PreparedMedia(video: video, audio: audio,
            quiesce: { capture.value?.setFocused(false); quiesce() },
            finalDispose: {
                lifetime.stop()
                capture.value?.stop()
                bandwidth.stop()
            })
        let (session, input) = StreamSession.make(media: media, network: launch.network,
                                                  hostDisposition: StreamHostDisposition(leaveGamesRunning: true),
                                                  bandwidthInputs: bandwidth.inputs, adaptiveBandwidth: false)
        input.setStopChord(.menuOptionsShoulders)
        input.setControllerMenuOpensControls(true)
        capture.value = TVOSControllerCapture(input: input)
        capture.value?.start()
        return StreamPlayback(id: session.id, events: session.events, start: { @MainActor in
            try lifetime.checkActive()
            let address = await launch.network.destinationAddress()
            try lifetime.checkActive()
            bandwidth.start(host: address)
            do {
                video.startPacing(display: surface.pacerDisplay, configuredFps: Int32(StreamDefaults.fps))
                try await session.start(appID: launch.appID, configuration: configuration)
                // Fixed quality needs launch-time route facts, but no path observation during play.
                bandwidth.stop()
            } catch {
                bandwidth.stop()
                throw error
            }
        }, stop: { @MainActor in lifetime.stop(); await session.disconnectLeavingGameRunning() },
           quit: { @MainActor in
               lifetime.stop()
               await session.disconnectLeavingGameRunning()
               try await StreamSession.quitRunningApp(network: launch.network, expectedAppID: launch.appID)
           }, input: input, focusInput: { focused in capture.value?.setFocused(focused) },
           sendGuide: { registration in _ = input.pulseControllerButton(.home, for: registration) },
           setVisible: { visible, inputs in
               video.setPresentSuppressed(!visible, visibility: inputs, sessionGeneration: session.id)
           }, observeControllers: { handler in capture.value?.observeConnections(handler) })
    }
}

// The capture outlives the make() call; the session's input arrives only when make returns.
@MainActor
private final class ControllerCaptureBox {
    var value: TVOSControllerCapture?
}

// Native startup must not recreate resources after the session's terminal disposal.
@MainActor
private final class PlaybackStartLifetime {
    private var stopped = false
    func stop() { stopped = true }
    func checkActive() throws {
        try Task.checkCancellation()
        if stopped { throw CancellationError() }
    }
}
