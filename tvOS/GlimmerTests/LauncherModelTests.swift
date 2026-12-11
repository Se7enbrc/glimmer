// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import Foundation
import GlimmerEngine
import Security
import Testing

@testable import Glimmer_tvOS

@MainActor
private final class LauncherState {
    var saved: [SavedPC]
    var forgotten: [String] = []
    var prepared: [ServerInfo] = []
    let network: NetworkClient

    init(saved: [SavedPC]) {
        self.saved = saved
        let identity = IdentityManager(defaultsSuite: nil,
                                       supportBase: FileManager.default.temporaryDirectory
                                           .appendingPathComponent("glimmer-tests-\(UUID().uuidString)"),
                                       protectedDataAvailable: { true })
        network = NetworkClient(server: ServerInfo(address: "10.0.0.1", uniqueId: "fixture",
                                                   serverName: "Fixture"),
                                identity: identity, deviceName: "Apple TV")
    }
}

@MainActor
private final class LauncherFixture {
    let state: LauncherState
    private let calls: LauncherModel.Calls
    lazy var model = LauncherModel(calls: calls)

    init(initial: [SavedPC] = []) {
        let box = LauncherState(saved: initial)
        state = box
        calls = LauncherModel.Calls(
            savedPCs: { box.saved },
            prepare: { server, _ in
                box.prepared.append(server)
                var paired = server
                paired.pairStatus = .paired
                paired.serverCertPEM = "pin"
                return PreparedPC(network: box.network, server: paired)
            },
            pair: { pc, _ in
                var server = pc.server
                server.pairStatus = .paired
                return PreparedPC(network: pc.network, server: server)
            },
            apps: { _ in [HostApp(id: 7, name: "Cupertino Racing", hdrCapable: true, hidden: false)] },
            remember: { pc in
                box.saved.append(SavedPC(server: pc.server))
                return box.saved
            },
            lastConnectedPCID: { box.saved.first?.id },
            forget: { id in
                box.forgotten.append(id)
                box.saved.removeAll { $0.id == id }
                return box.saved
            })
    }
}

private func denPC() -> SavedPC {
    SavedPC(server: ServerInfo(address: "10.0.0.5", uniqueId: "pc-1", serverName: "Den PC"))
}

@MainActor
@Test("A single saved PC is prepared on launch, lists apps and keeps it selected")
func selectSavedPC() async throws {
    let fixture = LauncherFixture(initial: [denPC()])
    let model = fixture.model
    // availabilityChanged auto-selects the only saved PC; a second select would re-prepare it.
    model.availabilityChanged(active: true)
    try await waitUntil { model.selected != nil }
    #expect(model.selectedName == "Den PC")
    #expect(model.apps.map(\.name) == ["Cupertino Racing"])
    #expect(fixture.state.prepared.map(\.address) == ["10.0.0.5"])
}

@MainActor
@Test("Selecting an unseen address pairs it and saves the PC")
func selectNewAddress() async throws {
    let fixture = LauncherFixture()
    let model = fixture.model
    model.availabilityChanged(active: true)
    model.select(address: "10.0.0.9")
    try await waitUntil { model.selected != nil }
    #expect(model.pairing == nil)
    #expect(fixture.state.saved.count == 1)
    #expect(model.apps.count == 1)
}

@MainActor
@Test("Forgetting a PC removes it and clears the selection")
func forgetPC() async throws {
    let fixture = LauncherFixture(initial: [denPC()])
    let model = fixture.model
    model.availabilityChanged(active: true)
    let pc = try #require(model.savedPCs.first)
    model.select(pc)
    try await waitUntil { model.selected != nil }
    model.requestForget(pc)
    #expect(model.pendingForget?.id == "pc-1")
    model.confirmForget(pc)
    #expect(fixture.state.forgotten == ["pc-1"])
    #expect(model.savedPCs.isEmpty)
    #expect(model.selected == nil)
    #expect(model.apps.isEmpty)
}

@MainActor
@Test("A backgrounded launcher cannot forget a PC")
func forgetBlockedWhenInactive() {
    let fixture = LauncherFixture(initial: [denPC()])
    let model = fixture.model
    model.availabilityChanged(active: true)
    model.availabilityChanged(active: false)
    model.requestForget(fixture.state.saved[0])
    #expect(model.pendingForget == nil)
}

@MainActor
@Test("Starting an app publishes a stream launch with the app and PC identity")
func startAppLaunchesStream() async throws {
    let fixture = LauncherFixture(initial: [denPC()])
    let model = fixture.model
    model.availabilityChanged(active: true)
    model.select(try #require(model.savedPCs.first))
    try await waitUntil { model.apps.count == 1 }
    model.start(try #require(model.apps.first))
    let launch = try #require(model.stream)
    #expect(launch.appID == 7)
    #expect(launch.pcName == "Den PC")
    model.endStream()
    #expect(model.stream == nil)
}

@MainActor
@Test("LauncherModel.make opens keychain-backed storage without creating Application Support")
func makeOpensStorage() {
    let model = LauncherModel.make()
    #expect(model.storageAvailable)
    #expect(model.message == nil)
}

@MainActor
@Test("Keychain delete failure keeps the PC listed so forget can be retried")
func forgetRetainsPCOnKeychainFailure() throws {
    let suite = "tvos-forget-test-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(try JSONEncoder().encode([denPC()]), forKey: "tvos.savedPCs")

    let failure = KeychainStorageError(status: errSecIO, operation: "delete")
    let failingKeychain = KeychainStore(
        read: { _, _ in nil },
        add: { _, _, _ in },
        upsert: { _, _, _ in },
        delete: { _, _ in throw failure })
    let services = LauncherServices(defaults: defaults, keychain: failingKeychain)

    #expect(throws: failure) { try services.forget("pc-1") }
    #expect(try services.savedPCs().map(\.id) == ["pc-1"])
    #expect(LauncherFailureCopy.message(failure)
        == "Glimmer couldn't open its storage. Close the app and try again.")
}

@MainActor
private func waitUntil(_ condition: @escaping () -> Bool) async throws {
    for _ in 0..<500 where !condition() {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(condition(), "the launcher operation never settled")
}
