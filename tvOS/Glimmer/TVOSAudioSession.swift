// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import AVFAudio
import AudioToolbox
import Foundation
import GlimmerEngine
import OSLog

// The lock serializes session calls, leases and notification state. No render callback enters this object.
final class TVOSAudioSession: @unchecked Sendable {
    struct Route: Sendable {
        let label: String
        let uid: String?
        let sampleRate: Double
        let channels: Int
        let latency: Double
        let bufferDuration: Double
        var ports: String = "unknown"

        var isUsable: Bool {
            sampleRate.isFinite && sampleRate > 0 && channels > 0 && latency.isFinite && latency >= 0
                && bufferDuration.isFinite && bufferDuration > 0
        }
    }

    struct Calls {
        var configure: (Double) throws -> Void = { rate in
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setPreferredSampleRate(rate)
            // Low-latency playback: the stream drives the display, so audio must not queue deep.
            try session.setPreferredIOBufferDuration(0.005)
        }
        var activate: () throws -> Void = { try AVAudioSession.sharedInstance().setActive(true) }
        var deactivate: () throws -> Void = {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        var route: () -> Route = {
            let session = AVAudioSession.sharedInstance()
            let outputs = session.currentRoute.outputs
            return Route(label: outputs.map(\.portName).joined(separator: ", "),
                         uid: outputs.isEmpty ? nil : outputs.map(\.uid).joined(separator: ","),
                         sampleRate: session.sampleRate, channels: session.outputNumberOfChannels,
                         latency: session.outputLatency, bufferDuration: session.ioBufferDuration,
                         ports: outputs.map { $0.portType.rawValue }.joined(separator: ","))
        }
    }

    struct Lease {
        let route: Route
        let generation: UInt64
    }

    let lock = NSLock()
    let calls: Calls
    let notifications: NotificationCenter
    var routeTokens: [NSObjectProtocol] = []
    var deviceTokens: [NSObjectProtocol] = []
    var generation: UInt64 = 0
    var routeListener: (@Sendable (UInt64) -> Void)?
    var deviceListener: (@Sendable (UInt64) -> Void)?
    var interrupted = false
    var servicesLost = false
    var active = false
    var configured = false
    var wantsPlayback = false
    var leases = 0
    static let log = Logger(subsystem: "io.ugfugl.Glimmer", category: "Stream.Audio")

    init(calls: Calls = Calls(), notifications: NotificationCenter = .default) {
        self.calls = calls
        self.notifications = notifications
    }

    deinit {
        for token in routeTokens + deviceTokens { notifications.removeObserver(token) }
        if active { deactivate() }
    }

    func acquire(sampleRate: Double) throws -> Lease {
        try lock.withLock {
            wantsPlayback = true
            guard !interrupted, !servicesLost else {
                throw AudioOutput.Failure(status: kAudioUnitErr_CannotDoInCurrentContext)
            }
            do {
                if !configured { try calls.configure(sampleRate); configured = true }
                if !active { try calls.activate(); active = true }
                let route = calls.route()
                guard route.isUsable else { throw AudioOutput.Failure(status: kAudioUnitErr_FormatNotSupported) }
                Self.log.info("Audio session active at \(route.sampleRate, privacy: .public) Hz")
                leases += 1
                return Lease(route: route, generation: generation)
            } catch {
                if leases == 0, active { deactivate() }
                throw error
            }
        }
    }

    // Interruption-ended is not guaranteed. Let setActive arbitrate a fresh attempt after recovery.
    func prepareForRecovery() {
        lock.withLock {
            guard wantsPlayback else { return }
            generation &+= 1
            active = false
            interrupted = false
            servicesLost = false
            configured = false
        }
    }

    func release() {
        lock.withLock {
            leases -= 1
            if leases == 0, !wantsPlayback, active { deactivate() }
        }
    }

    func withPlayback<T>(generation: UInt64, unavailable: T, _ body: () -> T) -> T {
        lock.withLock {
            guard wantsPlayback, active, !interrupted, !servicesLost, generation == self.generation else {
                return unavailable
            }
            return body()
        }
    }

    func sampleRoute() -> AudioRoute {
        lock.withLock {
            let route = calls.route()
            return AudioRoute(label: route.label, uid: route.uid)
        }
    }

    func deactivate() {
        do {
            try calls.deactivate()
            active = false
            configured = false
            Self.log.debug("tvOS audio session inactive")
        } catch {
            Self.log.error("audio session deactivation failed: \(error.localizedDescription, privacy: .private)")
        }
    }

    func installRouteListener(queue: DispatchQueue, id: String, changed: @escaping @Sendable (UInt64) -> Void) {
        lock.withLock {
            removeRouteListenerLocked()
            routeListener = changed
            _ = id
            let events = Self.operationQueue(on: queue)
            routeTokens.append(notifications.addObserver(forName: AVAudioSession.routeChangeNotification,
                                                         object: nil, queue: events) { [weak self] _ in
                guard let self else { return }
                let generation = self.lock.withLock { self.generation }
                changed(generation)
            })
        }
    }

    func removeRouteListener(id: String) {
        lock.withLock { removeRouteListenerLocked() }
    }

    private func removeRouteListenerLocked() {
        routeListener = nil
        for token in routeTokens { notifications.removeObserver(token) }
        routeTokens.removeAll()
    }

    func installDeviceListeners(queue: DispatchQueue, changed: @escaping @Sendable (UInt64) -> Void) {
        lock.withLock {
            guard deviceListener == nil else { return }
            deviceListener = changed
            let events = Self.operationQueue(on: queue)
            for name in [AVAudioSession.interruptionNotification, AVAudioSession.mediaServicesWereResetNotification] {
                deviceTokens.append(notifications.addObserver(forName: name, object: nil,
                                                               queue: events) { [weak self] note in
                    guard let self else { return }
                    if name == AVAudioSession.mediaServicesWereResetNotification {
                        self.lock.withLock {
                            self.servicesLost = true
                            self.generation &+= 1
                        }
                    } else if Self.isInterruptionEnd(note) {
                        self.prepareForRecovery()
                    } else {
                        self.lock.withLock { self.interrupted = true }
                    }
                    let generation = self.lock.withLock { self.generation }
                    changed(generation)
                })
            }
        }
    }

    func removeDeviceListeners() {
        lock.withLock {
            deviceListener = nil
            for token in deviceTokens { notifications.removeObserver(token) }
            deviceTokens.removeAll()
        }
    }

    private static func operationQueue(on queue: DispatchQueue) -> OperationQueue {
        let operations = OperationQueue()
        operations.underlyingQueue = queue
        return operations
    }

    private static func isInterruptionEnd(_ note: Notification) -> Bool {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return false }
        return AVAudioSession.InterruptionType(rawValue: raw) == .ended
    }
}

// The platform retains only session state; each AudioOutput exclusively retains its own graph.
enum TVOSAudio {
    static func platform(environment: @escaping @Sendable () -> AudioEnvironment,
                         session: TVOSAudioSession = TVOSAudioSession(),
                         outputCalls: TVOSAudioOutput.Calls = TVOSAudioOutput.Calls()) -> AudioPlatform {
        AudioPlatform(makeOutput: { format in
            guard format.channelCount == 2 else {
                throw AudioOutput.Failure(status: kAudioUnitErr_FormatNotSupported)
            }
            let lease = try session.acquire(sampleRate: format.sampleRate)
            let graph = TVOSAudioOutput(channels: Int(format.channelCount), session: session, lease: lease,
                                        calls: outputCalls)
            try graph.configure(format: format)
            return graph.sharedOutput
        }, sampleRoute: { session.sampleRoute() }, installRouteListener: { queue, id, changed in
            session.installRouteListener(queue: queue, id: id, changed: changed)
        }, removeRouteListener: { session.removeRouteListener(id: $0) }, installDeviceListeners: { queue, changed in
            session.installDeviceListeners(queue: queue, changed: changed)
        }, removeDeviceListeners: { session.removeDeviceListeners() }, captureVolume: {
            // Apple TV volume lives on the receiver; report the route so the overlay can label it.
            { AudioOutputVolume(volume: nil, muted: nil, routeChanged: false) }
        }, environment: environment, prepareForRecovery: { session.prepareForRecovery() })
    }
}
