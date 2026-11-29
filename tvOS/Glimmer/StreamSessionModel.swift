// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import GlimmerEngine
import Observation

@MainActor
@Observable
final class StreamSessionModel {
    enum Phase: Equatable {
        case idle, connecting, streaming, reconnecting, stopping, ended(String)

        var isEnded: Bool {
            if case .ended = self { return true }
            return false
        }
    }

    private(set) var phase: Phase = .idle
    private(set) var controlsVisible = true
    private(set) var controllerConnected = false
    private(set) var canStart = true
    var presentationEnded: (() -> Void)?
    var inputFocused: Bool { phase == .streaming && !controlsVisible && controllerConnected }
    nonisolated let launch: StreamLaunch
    private let makePlayback: @MainActor (StreamLaunch, StreamSurfaceView,
        @escaping @MainActor @Sendable () -> Void) throws -> StreamPlayback
    private var playback: StreamPlayback?
    private var eventTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?
    private var stopTask: Task<Void, Never>?
    private var endingMessage: String?
    private var stopRequested = false
    private var quittingGame = false

    init(launch: StreamLaunch,
         makePlayback: @escaping @MainActor (StreamLaunch, StreamSurfaceView,
            @escaping @MainActor @Sendable () -> Void) throws -> StreamPlayback = StreamPlayback.make) {
        self.launch = launch
        self.makePlayback = makePlayback
    }

    func start(surface: StreamSurfaceView) {
        guard canStart, phase == .idle, stopTask == nil else { return }
        let playback: StreamPlayback
        do {
            playback = try makePlayback(launch, surface) { [weak self] in self?.synchronizeInputFocus() }
        } catch {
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
                self.endingMessage = StreamSessionFailureCopy.connection(error, pcName: self.launch.pcName)
                self.complete()
            }
        }
    }

    private func connectionChanged(_ connected: Bool) {
        guard !phase.isEnded, controllerConnected != connected else { return }
        controllerConnected = connected
        if phase == .streaming { controlsVisible = !connected }
        synchronizeInputFocus()
    }

    func showControls() {
        controlsVisible = true
        synchronizeInputFocus()
    }

    func resumeInput() {
        guard canStart, phase == .streaming, controllerConnected else { return }
        controlsVisible = false
        synchronizeInputFocus()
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
        phase = .stopping
        synchronizeInputFocus()
        stopTask = Task {
            do {
                try await quit()
            } catch {
                endingMessage = StreamFailureCopy.quitUnconfirmed(launch.appName, pc: launch.pcName)
            }
            quittingGame = false
            complete()
            stopTask = nil
        }
    }

    func disconnect() {
        stop()
    }

    /// Leaving the foreground releases held controls at once; Apple TV has no background streaming.
    func availabilityChanged(active: Bool) {
        canStart = active
        if !active { playback?.focusInput?(false) }
        guard !phase.isEnded, phase != .stopping else { return }
        var visibility = VideoDecoder.PresentationVisibility(reason: .sceneAvailability)
        visibility.appActive = active
        visibility.background = !active
        playback?.setVisible?(active, visibility)
        if !active { stop(message: "Disconnected from \(launch.pcName).") }
    }

    func receive(_ update: StreamSession.Update) {
        guard playback?.id == update.sessionID, !phase.isEnded else { return }
        if case .stopped = update.event { if !quittingGame { complete() }; return }
        guard phase != .stopping else { return }
        switch update.event {
        case .firstFrame, .reconnected:
            phase = .streaming
            // A controller connected during connecting must hand input over as frames start.
            if controllerConnected { controlsVisible = false }
            synchronizeInputFocus()
        case .reconnecting:
            phase = .reconnecting
            synchronizeInputFocus()
        case .connectionTerminated(let code, let error):
            endingMessage = error == nil ? StreamSessionFailureCopy.termination(code: code, pcName: launch.pcName)
                : StreamSessionFailureCopy.connection(error, pcName: launch.pcName)
            phase = .stopping
            synchronizeInputFocus()
        case .stageFailed:
            endingMessage = StreamSessionFailureCopy.connection(nil, pcName: launch.pcName)
        case .input(let event):
            switch event {
            case .stopRequested: stop()
            case .controlsRequested: showControls()
            default: break
            }
        default:
            break
        }
    }

    private func complete() {
        if phase.isEnded {
            if let endingMessage { phase = .ended(endingMessage) }
            return
        }
        phase = .ended(endingMessage ?? "Disconnected from \(launch.pcName).")
        presentationEnded?()
        controllerConnected = false
        synchronizeInputFocus()
        playback = nil
        startTask = nil
        eventTask?.cancel()
        eventTask = nil
    }

    private func synchronizeInputFocus() {
        playback?.focusInput?(inputFocused)
    }
}

enum StreamSessionFailureCopy {
    static func connection(_ error: Error?, pcName: String) -> String {
        if let error, StreamFailure.connection(error).category == .unreachable {
            return "Couldn't reach \(pcName). Make sure it's awake and on the same network."
        }
        return "The stream from \(pcName) dropped. Check the network, then connect again."
    }

    static func termination(code: Int32, pcName: String) -> String {
        "The stream from \(pcName) ended unexpectedly (code \(code)). Connect again to try once more."
    }
}
