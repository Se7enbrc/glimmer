// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

//
//  AppModel+Streaming.swift
//
//  The stream session lifecycle: launch entry points, the one teardown, engine
//  events and connect cancel. Config lives in AppModel+Streaming+Config.swift,
//  failure copy in AppModel+StreamFailure.swift.
//

import GlimmerEngine
import Foundation
import AppKit
import AudioToolbox
import CoreAudio
import GameController
import SwiftUI
import Observation
import ServiceManagement
import os.log

extension AppModel {

    /// Every launcher entry shares the same running-app decision, including a live local stream.
    func requestStream(app: LibraryApp, on host: Host) {
        if isStreaming, let active = lastLaunchAttempt, active.host.id == host.id {
            if active.app.id == app.id { resumeStreamWindow(); return }
            pendingTakeover = PendingTakeover(app: app, host: host, occupantApp: active.app.name,
                                               occupantID: active.app.id)
            presentTakeoverAlertIfNeeded()
            return
        }
        if readinessReason(for: host) == nil, let running = runningApp(on: host) {
            if running.id == app.id { stream(app: app, on: host, continuing: true); return }
            pendingTakeover = PendingTakeover(app: app, host: host, occupantApp: running.name,
                                               occupantID: running.id)
            presentTakeoverAlertIfNeeded()
            return
        }
        stream(app: app, on: host)
    }

    /// The app a launch would quit: nil when the PC is free, and `.some(nil)`
    /// when it runs an app it didn't name.
    static func occupant(of state: HostLiveStatus.State) -> String?? {
        switch state {
        case .streamingApp(let name): name
        case .streamingUnknownApp: .some(nil)
        default: nil
        }
    }

    /// Stop only local media before the engine executes the one approved replacement.
    func confirmPendingTakeover() {
        guard let pending = pendingTakeover else { return }
        pendingTakeover = nil
        let ending = nativeStreamTask
        Task {
            if let session = nativeSession { await session.disconnectLeavingGameRunning() }
            await ending?.value
            stream(app: pending.app, on: pending.host, takeoverAuthorized: pending.occupantID == nil,
                   approvedOccupant: pending.occupantID, useScreenSize: pending.useScreenSize)
        }
    }

    /// The per-launch UI state, reset at every start. The click anchors live
    /// here too: the engine's own clock starts after HTTPS + window build, so
    /// only the click can answer "did the user wait > 400 ms".
    private func armLaunchState(app: LibraryApp, host: Host) {
        cancelPendingCommandStream()
        endedContinuation = nil
        hostPolling.establishedHostID = nil
        lastLaunchAttempt = (app, host)
        streamRoute.monitor(address: Self.routeAddress(host))
        Self.connectClickedAt = Date()
        ConnectTimingTelemetry.shared.resetForNewSession()
        ConnectTimingTelemetry.shared.anchorClick()
        Self.connectCapsuleShown = false
        Self.connectCancelRequested = false
        isReconnecting = false
        statsOverlayShown = showStreamStats
        StreamHistory.shared.reset()
        streamPhase = .connecting(stage: "Connecting to \(host.displayName)…")
        nativeStreamError = nil
        nativeHDRActive = false
        // Unmount a toast still in its hold from the last session, so the next
        // stream end mounts a fresh one with a full hold.
        streamEndedToastVisible = false
    }

    /// Retry repeats the last requested launch, not the hero target.
    func retryLastLaunch() {
        guard let attempt = lastLaunchAttempt else { streamHeroApp(); return }
        requestStream(app: attempt.app, on: attempt.host)
    }

    func stream(app: LibraryApp, on host: Host, takeoverAuthorized: Bool = false,
                approvedOccupant: Int? = nil, continuing: Bool = false, useScreenSize: Bool = false,
                startFormat: ContinuationFormat? = nil) {
        // The process owns one live engine session. A second app must pass through replacement.
        guard !isStreaming else {
            if lastLaunchAttempt?.host.id == host.id { requestStream(app: app, on: host); return }
            Diag.notice("Ignoring stream request (\(app.name) on \(host.displayName, privacy: .private)) "
                + "- a session is already in flight", "Stream")
            return
        }
        LogStore.shared.beginSession()
        Diag.notice("Starting stream → \(host.displayName, privacy: .private) · \(app.name)", "Stream")
        let readiness = hostPolling.readinessTasks[host.id]
        let cfg = continuationConfig(for: host, app: app, continuing: continuing, useScreenSize: useScreenSize,
                                     startFormat: startFormat)
        armLaunchState(app: app, host: host)
        // NB: the "last played" timestamp is intentionally NOT written here.
        // It records when the stream ENDED, not when it started - writing it
        // on start made the launcher's "last played N ago" label tick from
        // the moment a (possibly still-live) session began. The write now
        // lives in the single teardown cleanup site below, gated on
        // `wasStreaming` so it only stamps real sessions.
        isStreaming = true
        // Park awdl0 for the life of the stream - but ONLY off a confirmed-wired
        // route. AWDL contention is a single-radio Wi-Fi problem; on Ethernet,
        // parking awdl0 just disables AirDrop/Continuity system-wide for nothing.
        // Wi-Fi/tunnel/unknown still engage (no-op unless the helper is enabled);
        // cleanupAfterStream releases it on every exit path.
        if hostRoute.routeClass != .wired {
            AWDLHelperManager.shared.suppressForStream()
        }
        // Cancel the chip poller while the stream is up - the native
        // engine reports its own RTT to the stats overlay, and polling
        // /serverinfo concurrently with the RTSP handshake confuses both
        // Sunshine's logs and our own latency story.
        hostStatusTask?.cancel()
        hostStatusTask = nil

        beforeStreamStart()

        recordNativeLaunch(cfg, host: host)
        let info = nativeServerInfo(for: host)
        let initialStatsOverlay = showStreamStats

        let disposition = StreamHostDisposition(leaveGamesRunning: leaveGamesRunning)
        nativeStreamTask = Task { [weak self] in
            guard let self else { return }
            guard !menuStopInProgress else {
                cleanupAfterStream(host: host, caughtError: CancellationError())
                return
            }
            // The Swift-native engine is the only path. Path facts feed the shared bandwidth policy.
            let (session, bandwidth) = await makeNativeSession(
                server: info, disposition: disposition, takeoverAuthorized: takeoverAuthorized,
                approvedOccupant: approvedOccupant, continuing: continuing)
            defer { bandwidth?.stop() }
            if let launch = cfg.bitrateDecision {
                await session.setRouteAskProvider(routeAskProvider(launch: launch, hostID: host.id))
            }
            var caughtError: Error?
            var takeover: TakeoverRequired?
            do {
                try await waitForStreamReadiness(readiness)
                // Provider closures (rather than captured values) so the user
                // can edit either hotkey in Settings while a stream is live
                // and the change takes effect on the next keyDown - no need
                // to restart the stream to see a new chord work. `self` is
                // captured weakly to avoid a cycle with the session.
                let events = try await session.start(
                    server: info, config: cfg, appID: app.id,
                    quitHotkeyProvider: { [weak self] in self?.quitHotkey ?? .defaultQuit },
                    statsHotkeyProvider: { [weak self] in self?.statsHotkey ?? .defaultStats },
                    // Telemetry-bookmark chord (signal 4). Fixed default ⌃B for
                    // now - client-only, consumed in the input path, never
                    // forwarded to the host. (Made user-configurable later if
                    // desired, alongside quit/stats in Settings.)
                    bookmarkHotkeyProvider: { .defaultBookmark },
                    releasePointerHotkeyProvider: { [weak self] in
                        self?.releasePointerHotkey ?? .defaultReleasePointer
                    },
                    releaseInputHotkeyProvider: { [weak self] in self?.releaseInputHotkey ?? .defaultReleaseInput },
                    miniPlayerHotkeyProvider: { [weak self] in self?.miniPlayerHotkey ?? .defaultMiniPlayer },
                    pasteTextHotkeyProvider: { [weak self] in self?.pasteTextHotkey ?? .defaultPasteText },
                    initialStatsOverlay: initialStatsOverlay,
                    initialStatsCorner: streamStatsCorner,
                    // Provider closure so a Settings preset/checkbox
                    // change during a live stream takes effect on the
                    // next 1Hz overlay tick. Resolves through
                    // `effectiveStatsRows` (preset → curated set, or
                    // custom → user toggles); the weak-self collapse to
                    // the Extended default is a defensive fallback.
                    statsRowsProvider: { [weak self] in
                        self?.effectiveStatsRows ?? StatsOverlayDefaults.extendedRows
                    },
                    statsThresholdsProvider: { [weak self] in
                        self?.statsThresholds ?? .default
                    },
                    controllerQuitChordProvider: { [weak self] in
                        self?.controllerQuitChord ?? .none
                    },
                    customControllerChordProvider: { [weak self] in
                        self?.customControllerChord ?? []
                    },
                    onBackgroundedChanged: { [weak self] in self?.nativeStreamBackgrounded = $0 },
                    onMiniPlayerChanged: { [weak self] in self?.isMiniPlayer = $0 },
                    onCancelConnect: { [weak self] in self?.cancelConnect() }
                )
                for await event in events {
                    // Pass the SESSION's host, not selectedHost: ⌘1-⌘9 / the
                    // toolbar pill can re-select mid-flight, and failure copy
                    // resolved at event time would then blame the wrong PC.
                    await MainActor.run { self.handleNativeEvent(event, host: host) }
                }
            } catch let required as TakeoverRequired {
                takeover = required
            } catch {
                caughtError = error
            }
            await finishStreamSession(session, app: app, host: host, error: caughtError, takeover: takeover)
        }
    }

    private func recordNativeLaunch(_ config: StreamConfig, host: Host) {
        activeContinuationFormat = config.continuationFormat
        prepareMenuBarDetails(width: config.width, height: config.height, fps: config.fps)
        Diag.info("Show the stream: \(config.displayMode.displayName.lowercased()) - requesting "
            + "\(config.width)x\(config.height) at \(config.fps) Hz", "Stream")
        SessionReceiptStore.markStreamStart(hostId: host.id, width: config.width, height: config.height,
                                           refreshHz: config.fps)
    }

    /// A stop during readiness must not start a session when the shared check eventually finishes.
    func waitForStreamReadiness(_ readiness: Task<Void, Never>?) async throws {
        await readiness?.value
        try Task.checkCancellation()
        guard !menuStopInProgress, !Self.connectCancelRequested, !hostPollingPausedForSleep else {
            throw CancellationError()
        }
    }

    private func finishStreamSession(_ session: StreamSession, app: LibraryApp, host: Host,
                                     error: Error?, takeover: TakeoverRequired?) async {
        await session.stop()
        if let takeover {
            let occupant = host.apps.first(where: { $0.id == takeover.appID })?.name
            pendingTakeover = PendingTakeover(app: app, host: host, occupantApp: occupant, occupantID: takeover.appID)
            isStreaming = false
        }
        let ended = (error as? RunningAppFailure) == .ended
        cleanupAfterStream(host: host, caughtError: ended ? nil : error)
        if ended {
            nativeStreamError = nil
            endedContinuation = EndedContinuation(host: host, app: app,
                format: continuationHistory.previous(pc: host.id, app: app.id))
        }
        if takeover != nil { presentTakeoverAlertIfNeeded() }
    }

    /// The single teardown cleanup for stream(app:on:). Main-actor by class
    /// isolation; named so the entry path stays readable and the cleanup
    /// stays one site - never duplicate any of this elsewhere (a second
    /// "cleanup" is how zombie state is made).
    private func cleanupAfterStream(host: Host, caughtError: Error?) {
        if caughtError != nil { rejectPictureTrial() }
        let cancelled = Self.connectWasCancelled(by: caughtError, cancelRequested: Self.connectCancelRequested)
        if cancelled {
            // start()'s throw is the user's stop arriving, not a failure to report.
            self.log.info("Connect cancelled by user - suppressing the failure banner")
            self.nativeStreamError = nil
        } else if let caughtError {
            let hostName = host.displayName
            // The raw NSError tail goes to the log and to Diag (the in-app viewer
            // and pasted logs never see os.Logger); the banner gets one sentence.
            let localized = (caughtError as NSError).localizedDescription
            self.log.error("Stream start failed for \(hostName, privacy: .private): \(localized, privacy: .private)")
            Diag.error("Stream start failed for \(hostName, privacy: .private): \(localized, privacy: .private)", "Stream")
            self.showStreamFailure(Self.connectFailure(for: caughtError, hostName: hostName), on: host)
        }
        // M3: do NOT unconditionally clear nativeStreamError here. A host-side
        // "ended unexpectedly" terminate (code != 0) already set the banner on
        // the event loop, and this single teardown runs for BOTH a clean quit
        // and that host error - unconditionally nilling wiped the banner before
        // it ever rendered (host crash / power-loss / watchdog stall looked
        // identical to a clean quit, and Retry went dead). Leaving an already-set
        // banner in place lets it survive; a clean quit set it to nil up above
        // (line 273 at stream start) so nothing stale leaks through.
        let wasStreaming = self.isStreaming
        self.streamPhase = .idle
        self.isStreaming = false
        // Restore awdl0 (AirDrop/Continuity) now the stream is down - covers the
        // clean-stop, error, and user-cancel paths since this is the single
        // teardown site. No-op if the helper was never engaged.
        AWDLHelperManager.shared.releaseForStream()
        self.nativeStreamBackgrounded = false
        self.isMiniPlayer = false
        self.nativeSession = nil
        streamRoute.monitor(address: nil)
        self.menuStopInProgress = false
        self.isReconnecting = false
        self.menuDetails = nil
        self.menuResolution = nil
        // Disconnect beat (#3) - surface the "Stream ended" toast on
        // the launcher only when we actually had a live session.
        // Skipping the toast on the connection-failure path (where
        // wasStreaming is true but the user already sees a
        // ConnectBanner error explaining what happened) would lose
        // the acknowledgement; the toast is intentionally redundant
        // with the banner because the banner reads as "still trying"
        // and the toast reads as "we're done here".
        if wasStreaming {
            // Build + stash the session receipt BEFORE the toast flag
            // flips so the toast's first render already carries its
            // quiet line. nil for short (<5 min) sessions and dead
            // connects - the toast stays a single line for those.
            self.lastSessionReceipt = SessionReceiptStore.finalizeSession(defaults: self.settingsDefaults)
            // One INFO either way - in testing the receipt write was
            // log-silent (stash vs skip was indistinguishable in any
            // artifact), so adjudicating the ≥5-min gate took a
            // UserDefaults spelunk. One grep now.
            if let receipt = self.lastSessionReceipt {
                Diag.info("Session receipt stashed - \(receipt.summaryLine) · "
                    + "\(receipt.width)x\(receipt.height)@\(receipt.refreshHz)", "Stream")
            } else {
                Diag.info("Session receipt skipped - never went live or under the "
                    + "5-minute stash threshold", "Stream")
            }
            // A cancelled connect never streamed: no "Stream ended", and the PC
            // keeps its place in the list (and its ⌘N shortcut).
            if !cancelled {
                self.streamEndedToastVisible = true
                // "Last played" is the stream-END time, read back as `Host.lastConnected`
                // for the "last played N ago" label and the PC order. A failed connect
                // stamps its attempt too, by design.
                self.recordLastPlayed(hostID: host.id, defaults: self.hostsDefaults)
            }
        }
        // An established session holds the chip through transient misses, even when its pre-stream sample is stale.
        beginHostReadiness(for: host, afterStream: true)
        self.restartHostStatusPolling(afterStream: true)
        NSApp.activate()
        if let main = NSApp.windows.first(where: {
            $0.identifier?.rawValue == "main" || $0.title == "Glimmer"
        }) {
            main.makeKeyAndOrderFront(nil)
        }
        afterStreamEnd()
    }

    /// Handle one engine event for the session streaming `host`. The host is
    /// the SESSION's host captured at stream() entry - never `selectedHost`,
    /// which the ⌘1-⌘9 shortcuts and the toolbar pill can re-point mid-flight
    /// (failure copy resolved at event time then names the wrong machine).
    func handleNativeEvent(_ event: StreamEvent, host: Host) {
        // Stage names are engineering jargon ("Starting RTSP handshake"). Keep
        // them in logs but show the user a friendly "Connecting to <host>..."
        // through the whole handshake.
        let connecting = "Connecting to \(host.displayName)…"
        switch event {
        case .stageStarting:
            // Don't repaint "Connecting…" over the "Cancelling…" a cancel click
            // earned, or over a reconnect's own "Reconnecting to <PC>…".
            if !Self.connectCancelRequested, !isReconnecting { streamPhase = .connecting(stage: connecting) }
        case .stageComplete, .stageFailed:
            // A failed stage only reaches here from a reconnect attempt; the real
            // failure arrives as start()'s throw or the give-up terminate.
            break
        case .connectionEstablished:
            hostPolling.establishedHostID = host.id
            streamPhase = .streaming
            isReconnecting = false
            logConnectHoldAdjudication()
            // Receipt wall-clock starts at the LIVE edge (not the click) so
            // "2h 12m" measures time actually streaming, not handshake.
            // Latched once inside the store - repeat edges are no-ops.
            SessionReceiptStore.markSessionLive()
        case .firstFrame:
            rememberContinuation(on: host)
            noteVideoReceived(from: host)
            if case .connecting = streamPhase { hostPolling.establishedHostID = host.id }
            promoteToStreamingOnFirstFrame()
        case .connectionTerminated(let code, let error):
            rejectPictureTrial()
            streamPhase = .idle
            nativeHDRActive = false
            showStreamEnded(code: code, error: error, host: host)
        // A quality change is named by the stream window's banner; the launcher and menu bar stay live.
        case .waitingForVideo, .adjustingQuality, .sizeChanged: break
        case .reconnecting:
            // The host closed a live session (it likely restarted across a
            // lock/desktop transition) and the engine is silently re-establishing
            // under the frozen last frame. Show "Reconnecting..." - DON'T go .idle,
            // which would snap the launcher back to idle; the stream
            // window stays up holding the frame. Resolves on .reconnected or, if
            // the engine gives up, a real .connectionTerminated.
            streamPhase = .connecting(stage: "Reconnecting to \(host.displayName)…")
            isReconnecting = true
        case .reconnected:
            // Resumed in place. (The fresh .connectionEstablished / .firstFrame
            // edges also promote the phase, so this is belt-and-braces.)
            streamPhase = .streaming
            isReconnecting = false
        case .connectionStatus(let quality):
            // .good / .degraded both leave us in the streaming phase -
            // the stats overlay carries the real-time network signal,
            // and there's no other user-visible surface for "network is
            // slow" copy that distinguishing them would feed.
            _ = quality
            streamPhase = .streaming
        case .hdrModeChanged: break  // intent signal only - see .hdrActive
        case .hdrActive(let active): nativeHDRActive = active
        case .audioFailed:
            // H7: audio receive failed to start - the session is video-only.
            // Non-fatal to the visual stream, so stay in the streaming phase;
            // the failure is already logged + counted at the source.
            break
        case .log, .input, .stopped: break
        }
    }

    /// The banner for a stream that ended on its own. A reconnect that gave up carries its last
    /// attempt's failure and gets the copy and action a failed connect gets (Wake and Connect for a
    /// PC that stopped answering); a bare nonzero code gets the ended-stream toast.
    private func showStreamEnded(code: Int32, error: StreamError?, host: Host) {
        if let error {
            showStreamFailure(Self.connectFailure(for: error, hostName: host.displayName), on: host)
        } else if code != 0 {
            let message = Self.streamEndedMessage(
                code: code, hostName: host.displayName, hasReceivedVideo: hasReceivedVideo(from: host))
            showStreamFailure((message, .other), on: host)
        }
    }

    /// Ground-truth liveness: a decoded/rendered frame proves the stream is up
    /// regardless of whether the one-shot .connectionEstablished edge was
    /// delivered. Promote ONLY out of a connecting phase - never override a
    /// teardown that has already moved us to .idle/.error (a late first-frame
    /// yield racing stop() must not resurrect the streaming phase). This is the
    /// belt-and-suspenders fix for "stuck on Connecting while video is actually
    /// flowing": if .connectionEstablished was lost, the first frame repairs the
    /// transition within ~one frame.
    private func promoteToStreamingOnFirstFrame() {
        guard case .connecting = streamPhase else { return }
        streamPhase = .streaming
        logConnectHoldAdjudication()
        // Same live-edge stamp as .connectionEstablished - whichever edge
        // arrives first starts the receipt clock (store-latched).
        SessionReceiptStore.markSessionLive()
    }

    // MARK: - Connect cancel + connect-hold adjudication

    // Static (type-level) storage: extensions can't add instance properties,
    // and these are single-session scratch by construction - the re-entrancy
    // guard in stream() means at most one connect is ever in flight. All
    // three inherit the class's @MainActor isolation.

    /// Wall clock of the most recent stream() entry (the user's CLICK). The
    /// engine's own clock starts after HTTPS + window build, so only this
    /// anchor can adjudicate the 400 ms connect hold. Consumed (nil'd) by
    /// `logConnectHoldAdjudication()` so the verdict logs exactly once.
    private static var connectClickedAt: Date?

    /// Whether the 400 ms-held connecting capsule actually mounted for the
    /// in-flight connect. Ground truth reported by ConnectSurface at the flip
    /// - not inferred from the span, which would assume the launcher was
    /// frontmost and the hold task uncancelled.
    private static var connectCapsuleShown = false

    /// True once the user cancelled the in-flight connect. Read by the
    /// teardown cleanup to suppress the failure banner (a deliberate cancel
    /// is not a failure) and by `.stageStarting` to keep a late stage event
    /// from repainting over "Cancelling…". Reset at every stream() entry.
    private static var connectCancelRequested = false

    /// ConnectSurface calls this when its 400 ms hold elapses and the
    /// connecting capsule mounts - the "shown" half of the adjudication line.
    func noteConnectCapsuleShown() {
        Self.connectCapsuleShown = true
    }

    /// Abort an in-flight connect (the capsule, its ⎋, or ⎋ in the stream window before it is
    /// live) through the session's own stop(), so stream()'s Task stays the one cleanup site;
    /// faking the end state here is how zombie sessions are made.
    func cancelConnect() {
        guard case .connecting = streamPhase, let session = nativeSession else { return }
        guard !Self.connectCancelRequested else { return }  // one stop() is plenty (it's idempotent anyway)
        Self.connectCancelRequested = true
        Diag.notice("User cancelled connect - stopping the in-flight session", "Stream")
        streamPhase = .connecting(stage: "Cancelling…")
        Task { await session.stop() }
    }

    /// One INFO adjudicating the 400 ms connect hold at the live edge: the
    /// click→established span plus whether the capsule mounted. In testing
    /// the suppress-flash promise could not be verified from any artifact
    /// (the engine clock misses HTTPS + window build); this makes the
    /// verdict one grep. No-op when the click anchor was already consumed
    /// (e.g. a duplicate live edge).
    private func logConnectHoldAdjudication() {
        guard let clicked = Self.connectClickedAt else { return }
        Self.connectClickedAt = nil
        let spanMs = Int(Date().timeIntervalSince(clicked) * 1000)
        let capsule = Self.connectCapsuleShown
            ? "capsule shown" : "capsule suppressed (established inside the hold)"
        Diag.info("Connect hold - click→established \(spanMs) ms · \(capsule)", "Stream")
    }

    // MARK: - Stream-ended toast copy

    /// Display line for the stream-ended toast. `summaryLine`'s integer
    /// rounding renders a sub-millisecond wired median as "0 ms median" -
    /// which reads like a broken measurement when it's actually the best
    /// number the link can post. Present those as "<1 ms median"; everything
    /// else passes through unchanged.
    var lastSessionReceiptToastLine: String? {
        guard let receipt = lastSessionReceipt else { return nil }
        guard let rtt = receipt.medianRttMs, Int(rtt.rounded()) < 1 else {
            return receipt.summaryLine
        }
        // The duration is always summaryLine's first " · " segment - reuse it
        // so the duration formatting stays single-sourced in SessionReceipt.
        let duration = receipt.summaryLine.components(separatedBy: " · ").first
            ?? receipt.summaryLine
        return "\(duration) · <1 ms median"
    }
}
