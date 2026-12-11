// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import Foundation
import GlimmerEngine
import os.log
import UIKit

struct SavedPC: Codable, Identifiable, Sendable {
    let id: String
    let name: String
    let address: String
    let httpPort: Int
    let httpsPort: Int

    init(server: ServerInfo) {
        id = server.uniqueId
        name = server.serverName
        address = server.address
        httpPort = server.httpPort
        httpsPort = server.httpsPort
    }

    var server: ServerInfo {
        var server = ServerInfo(address: address, uniqueId: id, serverName: name)
        server.httpPort = httpPort
        server.httpsPort = httpsPort
        return server
    }
}

struct PreparedPC: Sendable {
    let network: NetworkClient
    let server: ServerInfo
}

// Apple TV has no writable Application Support; keep identity and pins in the Keychain.
@MainActor
final class LauncherServices {
    enum Failure: Error { case unavailable, missingPin, invalidIdentity }
    private let defaults: UserDefaults
    private let keychain: KeychainStore
    private let pinnedHostsService: String
    private let identity: IdentityManager
    private let deviceName: String
    private static let savedKey = "tvos.savedPCs"
    private static let lastConnectedKey = "tvos.lastConnectedPCID"

    init(defaults: UserDefaults = PersistentStorage.defaults,
         keychain: KeychainStore = .system,
         identityService: String = KeychainStore.identityService,
         pinnedHostsService: String = KeychainStore.pinnedHostsService,
         deviceName: String = UIDevice.current.name) {
        self.defaults = defaults
        self.keychain = keychain
        self.pinnedHostsService = pinnedHostsService
        self.deviceName = deviceName
        identity = IdentityManager(keychain: keychain, service: identityService,
                                   protectedDataAvailable: { true })
    }

    func savedPCs() throws -> [SavedPC] {
        guard let data = defaults.data(forKey: Self.savedKey) else { return [] }
        return try JSONDecoder().decode([SavedPC].self, from: data)
    }

    func lastConnectedPCID() -> String? {
        defaults.string(forKey: Self.lastConnectedKey)
    }

    func forget(_ id: String) throws -> [SavedPC] {
        let remaining = try savedPCs().filter { $0.id != id }
        let encoded = try JSONEncoder().encode(remaining)
        // Keep the PC listed if its trust cannot be removed, so recovery can be retried.
        try PinnedCertStore.delete(forHostID: id, keychain: keychain, service: pinnedHostsService,
                                   protectedDataAvailable: { true })
        defaults.set(encoded, forKey: Self.savedKey)
        if defaults.string(forKey: Self.lastConnectedKey) == id {
            defaults.removeObject(forKey: Self.lastConnectedKey)
        }
        return remaining
    }

    func prepare(server: ServerInfo, saved: Bool) async throws -> PreparedPC {
        var server = server
        if !server.uniqueId.isEmpty { server.serverCertPEM = try loadPin(server.uniqueId) }
        if saved && server.serverCertPEM == nil { throw Failure.missingPin }
        var network = makeNetwork(server)
        var fetched = try await network.fetchServerInfo(
            requiredUniqueId: server.serverCertPEM == nil ? nil : server.uniqueId)
        try Task.checkCancellation()
        guard !fetched.uniqueId.isEmpty else { throw Failure.invalidIdentity }
        if server.serverCertPEM == nil, let pin = try loadPin(fetched.uniqueId) {
            fetched.serverCertPEM = pin
            network = makeNetwork(fetched)
            fetched = try await network.fetchServerInfo(requiredUniqueId: fetched.uniqueId)
        }
        try Task.checkCancellation()
        return PreparedPC(network: network, server: fetched)
    }

    func pair(_ pc: PreparedPC, pin: String) async throws -> PreparedPC {
        // A failed pinned connection never authorizes replacement by a fresh pairing.
        guard try loadPin(pc.server.uniqueId) == nil else { throw Failure.missingPin }
        let paired = try await PairingClient(network: pc.network, server: pc.server)
            .pair(pin: pin, expectedUniqueId: pc.server.uniqueId)
        try Task.checkCancellation()
        guard paired.pairStatus == .paired, let pem = paired.serverCertPEM else { throw Failure.invalidIdentity }
        guard try loadPin(paired.uniqueId) == nil else { throw Failure.missingPin }
        // Recovery must be available even if the app list or pin write fails afterward.
        _ = try savePC(paired)
        try PinnedCertStore.store(pem: pem, forHostID: paired.uniqueId, keychain: keychain,
                                  service: pinnedHostsService, protectedDataAvailable: { true })
        return PreparedPC(network: pc.network, server: paired)
    }

    func remember(_ pc: PreparedPC) throws -> [SavedPC] {
        guard pc.server.pairStatus == .paired, try loadPin(pc.server.uniqueId) != nil else {
            throw Failure.missingPin
        }
        let saved = try savePC(pc.server)
        defaults.set(pc.server.uniqueId, forKey: Self.lastConnectedKey)
        return saved
    }

    private func savePC(_ server: ServerInfo) throws -> [SavedPC] {
        var saved = try savedPCs().filter { $0.id != server.uniqueId }
        saved.append(SavedPC(server: server))
        saved.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        defaults.set(try JSONEncoder().encode(saved), forKey: Self.savedKey)
        return saved
    }

    private func loadPin(_ id: String) throws -> String? {
        try PinnedCertStore.load(forHostID: id, keychain: keychain, service: pinnedHostsService,
                                 protectedDataAvailable: { true })
    }

    private func makeNetwork(_ server: ServerInfo) -> NetworkClient {
        NetworkClient(server: server, identity: identity, deviceName: deviceName)
    }
}

enum LauncherFailureCopy {
    private static let log = Logger(subsystem: "io.ugfugl.Glimmer", category: "Launcher")

    static func storageMessage(_ error: Error, action: String) -> String {
        log.error("Storage failure during \(action, privacy: .public): \(String(describing: error), privacy: .public)")
        return "Glimmer couldn't \(action). Close the app and try again."
    }

    static func message(_ error: Error, pcName: String = "the PC") -> String {
        if let keychainError = error as? KeychainStorageError {
            let op = keychainError.operation
            log.error("Keychain \(op, privacy: .public) failed with OSStatus \(keychainError.status)")
            return "Glimmer couldn't open its storage. Close the app and try again."
        }
        if StreamFailure.connection(error) == .identityNeedsRestore {
            return StreamFailureCopy.identityNeedsRestore(pcName)
        }
        if case LauncherServices.Failure.missingPin = error {
            return "Glimmer couldn't use its saved pairing with \(pcName). Forget the PC and pair again."
        }
        guard let error = error as? StreamError else {
            return "Couldn't connect to \(pcName). Check Sunshine and local network access, then try again."
        }
        switch error {
        case .pairingRejected, .pairingFailed:
            return "Pairing with \(pcName) failed. Check the PIN in Sunshine on the PC and try again."
        case .hostCertChanged:
            return "The identity of \(pcName) has changed. If you reset Sunshine, "
                + "forget the PC and pair again."
        case .sunshineNeedsRestart:
            return "Restart Sunshine on \(pcName), then try connecting again."
        case .gameStreamHost:
            return StreamFailureCopy.needsSunshineMessage(pcName)
        case .hostTimedOut, .hostUnreachable:
            return "Couldn't reach \(pcName). Check Sunshine and the network, then try again."
        default:
            return "Couldn't connect to \(pcName). Check Sunshine and pairing, then try again."
        }
    }
}
