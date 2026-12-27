// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

//
//  GlimmerIntentsTests.swift
//
//  Shortcuts and Siri: which app a spoken name picks, what counts as a change
//  to the PCs Siri knows by name, when Stream from PC probes first, and why
//  Wake PC failed.
//

@testable import GlimmerEngine
import Foundation
import Testing
@testable import Glimmer

struct GlimmerIntentsTests {
    private let settings = IsolatedDefaults()

    @Test func builtAppIncludesTheShortcutsMetadata() throws {
        let directory = try #require(Bundle.main.url(forResource: "Metadata", withExtension: "appintents"))
        let data = try Data(contentsOf: directory.appendingPathComponent("extract.actionsdata"))
        let metadata = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let actions = try #require(metadata["actions"] as? [String: Any])
        for name in ["StreamIntent", "WakePCIntent", "StopStreamingIntent", "QuitAppOnPCIntent"] {
            #expect(actions[name] != nil, "The built app must expose \(name) to Shortcuts")
        }
    }

    private func pc(id: String = "pc-1", customName: String? = nil, apps: [String]) -> Glimmer.Host {
        Glimmer.Host(id: id, name: "DESKTOP-7Q2", customName: customName, localAddress: nil, manualAddress: nil,
                     apps: apps.enumerated().map { LibraryApp(id: $0.offset + 1, name: $0.element, hdr: false, hidden: false) },
                     lastConnected: nil, serverCertPEM: nil, appVersion: nil, macAddress: nil)
    }

    @Test func spokenAppNameIgnoresCaseAccentsAndSpaces() {
        let host = pc(apps: ["Desktop", "Steam Big Picture", "Pokémon"])
        #expect(host.app(named: "steam big picture")?.name == "Steam Big Picture")
        #expect(host.app(named: "  Desktop ")?.name == "Desktop")
        #expect(host.app(named: "pokemon")?.name == "Pokémon")
    }

    @Test func exactNameWinsOverACaseOnlyMatch() {
        #expect(pc(apps: ["STEAM", "Steam"]).app(named: "Steam")?.id == 2)
    }

    @Test func unknownAppNameFindsNothing() {
        #expect(pc(apps: ["Desktop"]).app(named: "Steam") == nil)
    }

    @Test func siriKnowsThePCByTheNameShownInGlimmer() {
        #expect(PCEntity(host: pc(customName: "Living Room", apps: ["Desktop"])).name == "Living Room")
        #expect(PCEntity(host: pc(apps: ["Desktop"])).name == "DESKTOP-7Q2")
    }

    @Test func renameChangesWhatSiriKnowsButAReloadDoesNot() {
        let known = Set([PCEntity(host: pc(apps: ["Desktop"]))])
        #expect(Set([PCEntity(host: pc(apps: ["Desktop", "Steam"]))]) == known)
        #expect(Set([PCEntity(host: pc(customName: "Den", apps: ["Desktop"]))]) != known)
    }

    @Test func streamingThePCAgainMeansTheLiveStream() {
        let host = pc(apps: ["Desktop", "Steam"])
        let live = (app: host.apps[1], host: host)
        #expect(AppModel.isLiveStream(nil, on: host, live: live))
        #expect(AppModel.isLiveStream(host.app(named: "steam"), on: host, live: live))
    }

    @Test func anotherPCOrAppIsNotTheLiveStream() {
        let host = pc(apps: ["Desktop", "Steam"])
        let live = (app: host.apps[1], host: host)
        #expect(!AppModel.isLiveStream(host.app(named: "Desktop"), on: host, live: live))
        #expect(!AppModel.isLiveStream(nil, on: pc(id: "pc-2", apps: ["Steam"]), live: live))
        #expect(!AppModel.isLiveStream(nil, on: host, live: nil))
    }

    @MainActor @Test func requestedPCAppSurvivesASelectionChangeDuringShortcut() throws {
        let requested = pc(id: "requested", apps: ["Desktop", "Steam"])
        let other = pc(id: "other", apps: ["Other Desktop", "Other Game"])
        let model = AppModel(defaults: settings.defaults)
        model.selectedHost = other
        model.hostLiveStatus = HostLiveStatus(hostID: other.id, state: .streamingApp(name: "Other Game"),
                                             capturedAt: Date())

        let target = try #require(model.heroTargetApp(on: requested))

        #expect(requested.apps.contains { $0.id == target.id && $0.name == target.name })
        #expect(model.heroTargetApp?.name == "Other Game")
    }

    @MainActor @Test func shortcutUsesOnlyAFreshRunningAppFromItsRequestedPC() {
        let requested = pc(id: "requested", apps: ["Desktop", "Shortcut Test App"])
        let model = AppModel(defaults: settings.defaults)
        model.hostLiveStatus = HostLiveStatus(hostID: requested.id, state: .streamingApp(name: "Shortcut Test App"),
                                             capturedAt: Date())
        #expect(model.heroTargetApp(on: requested)?.name == "Shortcut Test App")
        model.hostLiveStatus = HostLiveStatus(hostID: requested.id, state: .streamingApp(name: "Shortcut Test App"),
                                             capturedAt: Date(timeIntervalSinceNow: -HostLiveStatus.stale - 1))
        let expected = requested.apps.first { $0.name == model.defaultLaunchApp } ?? requested.apps[0]
        #expect(model.heroTargetApp(on: requested) == expected)
    }

    private func sample(_ state: HostLiveStatus.State = .streamingApp(name: "Steam"), age: TimeInterval,
                        before now: Date) -> HostLiveStatus {
        HostLiveStatus(hostID: "pc-1", state: state, rttMs: 3, sunshineVersion: nil,
                       capturedAt: now.addingTimeInterval(-age))
    }

    @Test func aFreshSampleOfThePCNeedsNoProbe() {
        let now = Date()
        #expect(HostLiveStatus.isFresh(sample(age: 5, before: now), for: "pc-1", at: now))
        #expect(HostLiveStatus.isFresh(sample(.idle, age: HostLiveStatus.stale, before: now), for: "pc-1", at: now))
    }

    @Test func noSampleAnotherPCsOrAnOldOneMeansProbeFirst() {
        let now = Date()
        #expect(!HostLiveStatus.isFresh(nil, for: "pc-1", at: now))
        #expect(!HostLiveStatus.isFresh(sample(age: 5, before: now), for: "pc-2", at: now))
        #expect(!HostLiveStatus.isFresh(sample(age: HostLiveStatus.stale + 1, before: now), for: "pc-1", at: now))
        #expect(!HostLiveStatus.isFresh(sample(.unknown, age: 5, before: now), for: "pc-1", at: now))
    }

    @Test func futureDatedSampleIsNotFresh() {
        let now = Date()
        // capturedAt after `now` (clock skew / corrupted stamp): negative age
        // must not pass as young, or the sample stays "fresh" until the wall
        // clock catches up.
        #expect(!HostLiveStatus.isFresh(sample(age: -3600, before: now), for: "pc-1", at: now))
    }

    @Test func wakePCSaysWhyAWakeFailed() {
        #expect(PCIntentError(.answered, pc: "Den") == nil)
        #expect(PCIntentError(.noMac, pc: "Den") == .noAddress("Den"))
        #expect(PCIntentError(.couldNotSend, pc: "Den") == .notSent)
        #expect(PCIntentError(.noAnswer, pc: "Den") == .noAnswer("Den"))
        #expect(PCIntentError(.sent, pc: "Den") == .noAnswer("Den"))
    }

    /// Quit App on PC reads a failure as the launcher's quit does: a changed
    /// certificate points at Pair Again…, and only a silent PC is unreachable.
    @MainActor @Test func quitAppOnPCNamesACertificateChangeAsOne() {
        let changed = NetworkClient.classifyPairedPathFailure("pinned host cert mismatch", hostName: "Den")
        #expect(AppModel.quitFailureMessage(for: changed, hostName: "Den").contains("Pair Again…"))
        #expect(AppModel.quitFailureMessage(for: StreamError.hostUnreachable("control write failed"), hostName: "Den")
            == AppModel.unreachableMessage("Den"))
    }
}
