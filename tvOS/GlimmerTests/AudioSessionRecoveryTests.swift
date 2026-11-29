// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import AVFAudio
import Foundation
import GlimmerEngine
import Testing

@testable import Glimmer_tvOS

// The lock serializes the counter; notification callbacks run off the test thread.
private final class CallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var configureCount = 0

    func recordConfigure() {
        lock.withLock { configureCount += 1 }
    }

    var configures: Int {
        lock.withLock { configureCount }
    }
}

@Test("Audio recovers after media services were reset instead of failing forever")
func recoversAfterMediaServicesReset() async throws {
    let events = DispatchQueue(label: "audio-recovery-test")
    let center = NotificationCenter()
    let log = CallLog()
    var calls = TVOSAudioSession.Calls()
    calls.configure = { _ in log.recordConfigure() }
    calls.activate = {}
    calls.deactivate = {}
    calls.route = {
        TVOSAudioSession.Route(label: "Test", uid: nil, sampleRate: 48_000, channels: 2,
                               latency: 0.01, bufferDuration: 0.005)
    }
    let session = TVOSAudioSession(calls: calls, notifications: center)
    session.installDeviceListeners(queue: events) { _ in }
    _ = try session.acquire(sampleRate: 48_000)
    center.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
    await withCheckedContinuation { (resume: CheckedContinuation<Void, Never>) in
        events.async { resume.resume() }
    }
    #expect(session.servicesLost)
    #expect(throws: AudioOutput.Failure.self) { _ = try session.acquire(sampleRate: 48_000) }
    session.prepareForRecovery()
    #expect(!session.servicesLost)
    let configuresBefore = log.configures
    _ = try session.acquire(sampleRate: 48_000)
    #expect(log.configures == configuresBefore + 1)
    #expect(session.active)
    session.removeDeviceListeners()
}
