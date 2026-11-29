// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import Foundation
import GlimmerEngine
import Observation

@MainActor
@Observable
final class LauncherModel {
    struct PairingPrompt: Identifiable {
        let id = UUID()
        let name: String
        let pin: String
    }

    @MainActor
    struct Calls {
        var savedPCs: () throws -> [SavedPC]
        var prepare: (ServerInfo, Bool) async throws -> PreparedPC
        var pair: (PreparedPC, String) async throws -> PreparedPC
        var apps: (PreparedPC) async throws -> [HostApp]
        var remember: (PreparedPC) throws -> [SavedPC]
        var lastConnectedPCID: () -> String? = { nil }
        var forget: (String) throws -> [SavedPC] = { _ in throw LauncherServices.Failure.unavailable }
    }

    private(set) var savedPCs: [SavedPC] = []
    private(set) var discovered: [HostDiscovery.Discovered] = []
    private(set) var apps: [HostApp] = []
    private(set) var selectedName: String?
    private(set) var pairing: PairingPrompt?
    private(set) var pendingForget: SavedPC?
    private(set) var forgetFailure: String?
    private(set) var selection: SavedPC?
    private(set) var stream: StreamLaunch?
    var selected: PreparedPC?
    var busy = false
    var discoveryDenied = false
    var message: String?
    var active = false
    var canForgetPC: Bool { active && !busy }
    var generation: UInt64 = 0
    var operation: Task<Void, Never>?
    let calls: Calls?
    private let discovery = HostDiscovery()
    private var discoveryTask: Task<Void, Never>?
    private var discoveryRun: UInt64?

    convenience init(services: LauncherServices?) {
        self.init(calls: services.map { services in
            Calls(savedPCs: { try services.savedPCs() },
                  prepare: { try await services.prepare(server: $0, saved: $1) },
                  pair: { try await services.pair($0, pin: $1) },
                  apps: { try await $0.network.appList() },
                  remember: { try services.remember($0) },
                  lastConnectedPCID: { services.lastConnectedPCID() },
                  forget: { try services.forget($0) })
        })
    }

    init(calls: Calls?) {
        self.calls = calls
        if calls == nil { message = "Glimmer couldn't open its storage. Close the app and try again." }
    }

    static func make() -> LauncherModel {
        do {
            let base = PersistentStorage.supportRoot()
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            return LauncherModel(services: LauncherServices(base: base))
        } catch { return LauncherModel(services: nil) }
    }

    func availabilityChanged(active: Bool) {
        self.active = active
        if active {
            refreshSavedPCs()
            startDiscovery()
            selectInitialPCIfNeeded()
        } else {
            pendingForget = nil
            stopDiscovery()
            cancelOperation()
            // Apple TV has no background streaming; the StreamView releases input as it goes away.
            stream = nil
        }
    }

    func start(_ app: HostApp) {
        guard active, !busy, let pc = selected else { return }
        stream = StreamLaunch(network: pc.network, pcID: pc.server.uniqueId, pcName: pc.server.serverName,
                              appID: app.id, appName: app.name)
    }

    func endStream() { stream = nil }

    func selectInitialPCIfNeeded() {
        guard active, !busy, selectedName == nil else { return }
        let remembered = savedPCs.first { $0.id == calls?.lastConnectedPCID() }
        if let pc = remembered ?? (savedPCs.count == 1 ? savedPCs.first : nil) { select(pc) }
    }

    func select(_ pc: SavedPC) { select(server: pc.server, saved: true) }

    func select(address: String) {
        guard let address = PCAddress.parse(address) else { return }
        if let saved = savedPCs.first(where: { $0.address.caseInsensitiveCompare(address) == .orderedSame }) {
            select(saved)
        } else {
            select(server: ServerInfo(address: address, uniqueId: "", serverName: address), saved: false)
        }
    }

    func select(_ pc: HostDiscovery.Discovered) {
        if let saved = savedPCs.first(where: { $0.address == pc.host && $0.httpPort == pc.port }) {
            select(saved)
            return
        }
        var server = ServerInfo(address: pc.host, uniqueId: "", serverName: pc.displayName)
        server.httpPort = pc.port
        select(server: server, saved: false)
    }

    func requestForget(_ pc: SavedPC) {
        guard canForgetPC, savedPCs.contains(where: { $0.id == pc.id }) else { return }
        forgetFailure = nil
        pendingForget = pc
    }

    func cancelForget() { pendingForget = nil }

    func confirmForget(_ pc: SavedPC) {
        pendingForget = nil
        guard canForgetPC, savedPCs.contains(where: { $0.id == pc.id }), let calls else { return }
        do {
            let remaining = try calls.forget(pc.id)
            if selection?.id == pc.id || selected?.server.uniqueId == pc.id {
                cancelOperation()
                selected = nil
                selection = nil
                selectedName = nil
                apps = []
                message = nil
            }
            savedPCs = remaining
            forgetFailure = nil
        } catch {
            forgetFailure = LauncherFailureCopy.storageMessage(error, action: "forget \(pc.name)")
        }
    }

    func dismissPairing() {
        if pairing != nil { cancelOperation() }
    }

    func cancelOperation() {
        generation &+= 1
        operation?.cancel()
        refreshSavedPCs()
        pairing = nil
        busy = false
    }

    func isCurrent(_ attempt: UInt64) -> Bool { generation == attempt && !Task.isCancelled }

    private func select(server: ServerInfo, saved: Bool) {
        guard active, let calls else { return }
        cancelOperation()
        let attempt = generation
        selected = nil
        selection = saved ? SavedPC(server: server) : nil
        selectedName = server.serverName
        apps = []
        busy = true
        message = nil
        operation = Task {
            do {
                var pc = try await calls.prepare(server, saved)
                guard isCurrent(attempt) else { return }
                if pc.server.isRealGFE {
                    message = StreamFailureCopy.needsSunshineMessage(pc.server.serverName)
                    busy = false
                    return
                }
                if pc.server.pairStatus != .paired || pc.server.serverCertPEM == nil {
                    let pin = String(format: "%04d", Int.random(in: 0...9999))
                    pairing = PairingPrompt(name: pc.server.serverName, pin: pin)
                    pc = try await calls.pair(pc, pin)
                    refreshSavedPCs()
                    guard isCurrent(attempt) else { return }
                    pairing = nil
                }
                let list = try await calls.apps(pc)
                guard isCurrent(attempt) else { return }
                savedPCs = try calls.remember(pc)
                selected = pc
                selection = SavedPC(server: pc.server)
                selectedName = pc.server.serverName
                apps = list.filter { !$0.hidden }
                busy = false
            } catch {
                guard isCurrent(attempt) else { return }
                pairing = nil
                busy = false
                refreshSavedPCs()
                message = LauncherFailureCopy.message(error, pcName: server.serverName)
            }
        }
    }

    private func refreshSavedPCs() {
        guard active else { return }
        do { savedPCs = try calls?.savedPCs() ?? [] } catch {
            message = LauncherFailureCopy.storageMessage(error, action: "read its saved PCs")
        }
    }

    private func startDiscovery() {
        guard discoveryTask == nil, calls != nil else { return }
        discoveryTask = Task { [weak self, discovery] in
            let (updates, run) = await discovery.start()
            guard let self, !Task.isCancelled else { await discovery.stop(run: run); return }
            discoveryRun = run
            for await update in updates {
                guard !Task.isCancelled else { break }
                discovered = update.hosts
                discoveryDenied = update.denied
            }
        }
    }

    private func stopDiscovery() {
        discoveryTask?.cancel()
        discoveryTask = nil
        if let run = discoveryRun {
            discoveryRun = nil
            Task { await discovery.stop(run: run) }
        }
        discovered = []
    }
}
