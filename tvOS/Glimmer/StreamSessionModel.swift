// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import GlimmerEngine
import Observation
import OSLog

@MainActor
@Observable
final class StreamSessionModel {
    private static let log = Logger(subsystem: "io.ugfugl.Glimmer", category: "Stream.Session")

    enum Phase: Equatable {
        case idle, connecting, streaming, reconnecting, stopping, ended(String)

        var isEnded: Bool {
            if case .ended = self { return true }
            return false
        }
    }

    static let guideStartNoticeText = "Hold Menu for Guide & stream controls"
    static let defaultStartNoticeDuration: Duration = .seconds(5)

    private(set) var phase: Phase = .idle
    private(set) var controlsVisible = true
    private(set) var controllerConnected = false
    private(set) var startNotice: String?
    private(set) var canStart = true
    private(set) var diagnosticCode: String?
    private(set) var quittingGame = false
    private(set) var shouldDismiss = false
    var presentationEnded: (() -> Void)?
    var inputCaptureChanged: ((Bool) -> Void)?
    var inputFocused: Bool { phase == .streaming && !controlsVisible && controllerConnected }
    nonisolated let launch: StreamLaunch
    private let makePlayback: @MainActor (StreamLaunch, StreamSurfaceView,
        @escaping @MainActor @Sendable () -> Void) throws -> StreamPlayback
    private let startNoticeDuration: Duration
    private weak var pendingSurface: StreamSurfaceView?
    private var playback: StreamPlayback?
    private var eventTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?
    private var stopTask: Task<Void, Never>?
    private var startNoticeTask: Task<Void, Never>?
    private var lastControlsController: ControllerRegistration?
    private var startNoticeShown = false
    private var endingMessage: String?
    private var endingCode: String?
    private var hasReceivedVideo = false
    private var stopRequested = false
    private var dismissWhenStopped = false

    init(launch: StreamLaunch,
         startNoticeDuration: Duration = StreamSessionModel.defaultStartNoticeDuration,
         makePlayback: @escaping @MainActor (StreamLaunch, StreamSurfaceView,
            @escaping @MainActor @Sendable () -> Void) throws -> StreamPlayback = StreamPlayback.make) {
        self.launch = launch
        self.startNoticeDuration = startNoticeDuration
        self.makePlayback = makePlayback
    }

    func start(surface: StreamSurfaceView) {
        pendingSurface = surface
        guard canStart, phase == .idle, stopTask == nil else { return }
        let playback: StreamPlayback
        do {
            playback = try makePlayback(launch, surface) { [weak self] in self?.synchronizeInputFocus() }
        } catch {
            let code = StreamSessionFailureCopy.prepareCode(error)
            Self.log.error("Stream playback preparation failed (\(code, privacy: .public)): \(error, privacy: .public)")
            diagnosticCode = code
            phase = .ended("Couldn't prepare this display. Close the stream and try again.")
            presentationEnded?()
            return
        }
        self.playback = playback
        phase = .connecting
        playback.observeControllers? { [weak self] connected in self?.connectionChanged(connected) }
        eventTask = Task { [weak self] in
            for await event in playback.events {
                guard !Task.isCancelled, let self else { return }
                self.receive(event)
            }
        }
        startTask = Task { [weak self] in
            do {
                try await playback.start()
            } catch {
                guard let self, !self.stopRequested else { return }
                let detail = StreamSessionFailureCopy.connection(error, pcName: self.launch.pcName)
                Self.log.error("Stream start failed (\(detail.code, privacy: .public)): \(error, privacy: .public)")
                self.endingMessage = detail.message
                self.endingCode = detail.code
                self.complete()
            }
        }
    }

    private func connectionChanged(_ connected: Bool) {
        guard !phase.isEnded, controllerConnected != connected else { return }
        controllerConnected = connected
        if !connected { lastControlsController = nil }
        if phase == .streaming {
            controlsVisible = !connected
            if connected { showStartNoticeIfNeeded() } else { dismissStartNotice() }
        }
        synchronizeInputFocus()
    }

    func showControls(from controller: ControllerRegistration? = nil) {
        lastControlsController = controller
        dismissStartNotice()
        controlsVisible = true
        synchronizeInputFocus()
    }

    func resumeInput() {
        guard canStart, phase == .streaming, controllerConnected else { return }
        controlsVisible = false
        synchronizeInputFocus()
    }

    func sendGuide() {
        guard canStart, phase == .streaming, controllerConnected else { return }
        let target = lastControlsController
        lastControlsController = nil
        dismissStartNotice()
        resumeInput()
        playback?.sendGuide?(target)
    }

    private func showStartNoticeIfNeeded() {
        guard !startNoticeShown, controllerConnected, phase == .streaming, !controlsVisible else { return }
        startNoticeShown = true
        startNotice = Self.guideStartNoticeText
        startNoticeTask?.cancel()
        let duration = startNoticeDuration
        startNoticeTask = Task { [weak self] in
            if duration > .zero {
                try? await Task.sleep(for: duration)
            }
            guard !Task.isCancelled, let self else { return }
            self.startNotice = nil
            self.startNoticeTask = nil
        }
    }

    private func dismissStartNotice() {
        startNoticeTask?.cancel()
        startNoticeTask = nil
        startNotice = nil
    }

    func toggleControls() {
        if controlsVisible {
            resumeInput()
        } else {
            showControls()
        }
    }

    func stop(message: String? = nil) {
        stopRequested = true
        guard stopTask == nil, !phase.isEnded else { return }
        endingMessage = message ?? "Disconnected from \(launch.pcName)."
        guard let playback else { complete(); return }
        phase = .stopping
        synchronizeInputFocus()
        stopTask = Task {
            await playback.stop()
            complete()
            stopTask = nil
        }
    }

    func quitGame() {
        guard stopTask == nil, !phase.isEnded, let quit = playback?.quit else { return }
        quittingGame = true
        stopRequested = true
        dismissWhenStopped = true
        phase = .stopping
        synchronizeInputFocus()
        stopTask = Task {
            do {
                try await quit()
            } catch {
                dismissWhenStopped = false
                endingMessage = StreamFailureCopy.quitUnconfirmed(launch.appName, pc: launch.pcName)
            }
            quittingGame = false
            complete()
            stopTask = nil
        }
    }

    func disconnect() {
        dismissWhenStopped = true
        stop()
    }

    /// Leaving the foreground releases held controls at once; Apple TV has no background streaming.
    func availabilityChanged(active: Bool) {
        canStart = active
        if !active { playback?.focusInput?(false) }
        guard !phase.isEnded, phase != .stopping else { return }
        if active, phase == .idle, let surface = pendingSurface {
            start(surface: surface)
            return
        }
        var visibility = VideoDecoder.PresentationVisibility(reason: .sceneAvailability)
        visibility.appActive = active
        visibility.background = !active
        playback?.setVisible?(active, visibility)
        if !active, phase != .idle { stop(message: "Disconnected from \(launch.pcName).") }
    }

    func receive(_ update: StreamSession.Update) {
        guard playback?.id == update.sessionID, !phase.isEnded else { return }
        if case .stopped = update.event { if !quittingGame { complete() }; return }
        guard phase != .stopping else { return }
        switch update.event {
        case .firstFrame:
            handleStreamReady(firstFrame: true)
        case .reconnected:
            handleStreamReady(firstFrame: false)
        case .reconnecting:
            phase = .reconnecting
            synchronizeInputFocus()
        case .connectionTerminated(let code, let error):
            let detail = error.map { StreamSessionFailureCopy.connection($0, pcName: launch.pcName) }
                ?? StreamSessionFailureCopy.termination(code: code, hasReceivedVideo: hasReceivedVideo,
                                                        pcName: launch.pcName)
            Self.log.error("Stream terminated (\(detail.code, privacy: .public))")
            endingMessage = detail.message
            endingCode = detail.code
            phase = .stopping
            synchronizeInputFocus()
        case .stageFailed(let name, let errorCode):
            let detail = StreamSessionFailureCopy.stageFailed(name: name, code: errorCode, pcName: launch.pcName)
            Self.log.error("Stream stage failed (\(detail.code, privacy: .public))")
            endingMessage = detail.message
            endingCode = detail.code
        case .input(let event):
            receiveInput(event)
        default:
            break
        }
    }

    private func handleStreamReady(firstFrame: Bool) {
        if firstFrame { hasReceivedVideo = true }
        phase = .streaming
        // A controller connected during connecting must hand input over as frames start.
        if controllerConnected { controlsVisible = false }
        synchronizeInputFocus()
        if firstFrame { showStartNoticeIfNeeded() }
    }

    private func receiveInput(_ event: StreamInput.Event) {
        switch event {
        case .stopRequested: stop()
        case .controlsRequested(let registration): showControls(from: registration)
        default: break
        }
    }

    private func complete() {
        if phase.isEnded {
            if let endingMessage { phase = .ended(endingMessage) }
            if let endingCode { diagnosticCode = endingCode }
            return
        }
        diagnosticCode = endingCode
        phase = .ended(endingMessage ?? "Disconnected from \(launch.pcName).")
        if dismissWhenStopped { shouldDismiss = true }
        presentationEnded?()
        controllerConnected = false
        lastControlsController = nil
        startNoticeShown = false
        dismissStartNotice()
        hasReceivedVideo = false
        pendingSurface = nil
        synchronizeInputFocus()
        playback = nil
        startTask = nil
        eventTask?.cancel()
        eventTask = nil
    }

    private func synchronizeInputFocus() {
        let focused = inputFocused
        playback?.focusInput?(focused)
        inputCaptureChanged?(focused)
    }
}

enum StreamSessionFailureCopy {
    struct Detail: Equatable {
        let message: String
        let code: String
    }

    static func prepareCode(_ error: Error) -> String {
        if let failure = error as? StreamPlaybackFailure {
            switch failure {
            case .displayUnavailable: return "display-unavailable"
            }
        }
        return "prepare-\(type(of: error))"
    }

    static func connection(_ error: Error?, pcName: String) -> Detail {
        guard let error else {
            return Detail(message: "The stream from \(pcName) dropped. Check the network, then connect again.",
                          code: "connection-unknown")
        }
        let reason = StreamFailure.connection(error)
        return Detail(message: connectionMessage(reason, pcName: pcName), code: connectionCode(reason))
    }

    static func stageFailed(name: String, code: Int32, pcName: String) -> Detail {
        Detail(message: "Couldn't start the stream from \(pcName). Check Sunshine on the PC and try again.",
               code: "stage-\(name) (\(code))")
    }

    static func termination(code: Int32, hasReceivedVideo: Bool, pcName: String) -> Detail {
        let reason = StreamFailure.termination(code: code, hasReceivedVideo: hasReceivedVideo)
        let message: String = switch reason {
        case .protectedContent:
            StreamFailureCopy.protectedContentMessage(pcName)
        case .videoDidNotResume:
            "\(pcName) didn't start sending video. Try again."
        case .noVideoTraffic:
            "No video from \(pcName) reached this Apple TV. Make sure the PC's firewall allows UDP port 47998."
        case .noDecodedVideo:
            "Video from \(pcName) arrived but couldn't be decoded. Restart Sunshine on the PC, then try again."
        case .connectionLost:
            "Lost the connection to \(pcName). Check the network, then try again."
        case .frameConversion:
            "\(pcName)'s graphics driver couldn't hand frames to the encoder. "
                + "Update the PC's graphics driver, then try again."
        case .unexpected:
            "The stream from \(pcName) ended unexpectedly (code \(code)). Connect again to try once more."
        }
        return Detail(message: message, code: "terminated (\(code))")
    }

    private static func connectionMessage(_ reason: StreamFailure.ConnectionReason, pcName: String) -> String {
        switch reason {
        case .portsBlocked(let proto, let port):
            StreamFailureCopy.portsBlockedMessage(pcName, proto: proto, port: port)
        case .sunshineRequired:
            StreamFailureCopy.needsSunshineMessage(pcName)
        case .pairing, .pairingRejected, .pairingRequired:
            "Couldn't use the saved pairing with \(pcName). Forget the PC and pair again."
        case .unreachable:
            "Couldn't reach \(pcName). Make sure it's awake and on the same network."
        case .hostTimedOut:
            "\(pcName) took too long to start the app. Check the PC's screen, then try again."
        case .launchRefused, .launchFailed, .takeoverRequired:
            "\(pcName) couldn't start the app. Check the PC's screen, then try again."
        case .sessionFailed, .sunshineNeedsRestart:
            "\(pcName) answered, but the stream couldn't start. Restart Sunshine on the PC, then try again."
        case .decoderFailed:
            "Couldn't start the video decoder for \(pcName). Close the stream and try again."
        case .audioFailed:
            "Couldn't start audio for \(pcName). Check this Apple TV's sound output, then try again."
        case .identityNeedsRestore:
            StreamFailureCopy.identityNeedsRestore(pcName)
        case .security, .invalidSessionKey:
            "A security error stopped the connection to \(pcName). Try again, and pair again if it keeps happening."
        case .cancelled:
            "Disconnected from \(pcName)."
        case .alreadyStarted, .invalidConfiguration:
            "Couldn't connect to \(pcName). Check Sunshine on the PC and try again."
        }
    }

    private static func connectionCode(_ reason: StreamFailure.ConnectionReason) -> String {
        switch reason {
        case .unreachable: "unreachable"
        case .sunshineRequired: "sunshine-required"
        case .pairingRejected: "pairing-rejected"
        case .pairing: "pairing-failed"
        case .pairingRequired: "pairing-required"
        case .hostTimedOut: "host-timed-out"
        case .sunshineNeedsRestart: "sunshine-restart"
        case .launchRefused: "launch-refused"
        case .portsBlocked(let proto, let port): "ports-blocked-\(proto.lowercased())-\(port)"
        case .takeoverRequired(let appID): "takeover-required-\(appID)"
        default: sessionConnectionCode(reason)
        }
    }

    private static func sessionConnectionCode(_ reason: StreamFailure.ConnectionReason) -> String {
        switch reason {
        case .launchFailed: "launch-failed"
        case .sessionFailed: "session-failed"
        case .decoderFailed: "decoder-failed"
        case .audioFailed: "audio-failed"
        case .security: "security-error"
        case .identityNeedsRestore: "identity-restore"
        case .alreadyStarted: "already-started"
        case .invalidConfiguration: "invalid-config"
        case .invalidSessionKey: "invalid-session-key"
        case .cancelled: "cancelled"
        default: "connection-unknown"
        }
    }
}
