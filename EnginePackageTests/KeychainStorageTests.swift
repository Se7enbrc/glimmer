// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import Foundation
@testable import GlimmerEngine
import Security
import Testing

@Suite("Keychain storage")
struct KeychainStorageTests {
    @Test("Keychain identity persists across manager instances without touching disk")
    func identityRoundTrip() async throws {
        let keychain = KeychainStore.inMemory()
        let first = IdentityManager(keychain: keychain, service: "test.identity", account: "client")
        let uid = try await first.uniqueID()
        let cert = try await first.clientCertPEM()
        let key = try await first.clientKeyPEM()

        let second = IdentityManager(keychain: keychain, service: "test.identity", account: "client")
        #expect(try await second.uniqueID() == uid)
        #expect(try await second.clientCertPEM() == cert)
        #expect(try await second.clientKeyPEM() == key)
    }

    @Test("Keychain read errors propagate without regenerating identity")
    func readErrorDoesNotRegenerate() async throws {
        let failure = KeychainStorageError(status: errSecInteractionNotAllowed, operation: "read")
        let store = KeychainStore(
            read: { _, _ in throw failure },
            add: { _, _, _ in Issue.record("Must not write a new identity after a read failure") },
            upsert: { _, _, _ in },
            delete: { _, _ in })
        let manager = IdentityManager(keychain: store)
        await #expect(throws: failure) { try await manager.uniqueID() }
    }

    @Test("Corrupt or invalid keychain identity is refused rather than replaced")
    func corruptAndInvalidIdentityRefused() async throws {
        let corrupt = KeychainStore.inMemory()
        try corrupt.upsert(Data("not-json".utf8), "test.identity", "client")
        let corruptManager = IdentityManager(keychain: corrupt, service: "test.identity", account: "client")
        await #expect(throws: IdentityStorageError.incompleteIdentity) { try await corruptManager.uniqueID() }

        let invalid = KeychainStore.inMemory()
        let badPayload = #"{"uniqueID":"abc","certPEM":"bad-cert","keyPEM":"bad-key"}"#
        try invalid.upsert(Data(badPayload.utf8), "test.identity", "client")
        let invalidManager = IdentityManager(keychain: invalid, service: "test.identity", account: "client")
        await #expect(throws: IdentityStorageError.invalidIdentity) { try await invalidManager.uniqueID() }
    }

    @Test("Concurrent first-launch race returns the winning keychain identity")
    func firstLaunchRaceReturnsWinner() async throws {
        let backed = KeychainStore.inMemory()
        let winner = IdentityManager(keychain: backed, service: "test.identity", account: "client")
        let winnerUID = try await winner.uniqueID()
        let winnerCert = try await winner.clientCertPEM()

        // Simulate a racing manager that initially saw nil on read, then hit alreadyExists on add.
        let sawInitialNil = ManagedFlag()
        let racingStore = KeychainStore(
            read: { service, account in
                if sawInitialNil.claim() { return nil }
                return try backed.read(service, account)
            },
            add: backed.add,
            upsert: backed.upsert,
            delete: backed.delete)
        let loser = IdentityManager(keychain: racingStore, service: "test.identity", account: "client")
        #expect(try await loser.uniqueID() == winnerUID)
        #expect(try await loser.clientCertPEM() == winnerCert)
    }

    @Test("Keychain pinned cert store supports store, load, replace, delete and errors")
    func pinnedCertLifecycle() throws {
        let keychain = KeychainStore.inMemory()
        let service = "test.pins"
        #expect(try PinnedCertStore.load(forHostID: "pc-1", keychain: keychain, service: service) == nil)

        try PinnedCertStore.store(pem: "PEM-1", forHostID: "pc-1", keychain: keychain, service: service)
        #expect(try PinnedCertStore.load(forHostID: "pc-1", keychain: keychain, service: service) == "PEM-1")

        try PinnedCertStore.store(pem: "PEM-2", forHostID: "pc-1", keychain: keychain, service: service)
        #expect(try PinnedCertStore.load(forHostID: "pc-1", keychain: keychain, service: service) == "PEM-2")

        try PinnedCertStore.delete(forHostID: "pc-1", keychain: keychain, service: service)
        #expect(try PinnedCertStore.load(forHostID: "pc-1", keychain: keychain, service: service) == nil)
        // Idempotent delete on absent item.
        try PinnedCertStore.delete(forHostID: "pc-1", keychain: keychain, service: service)

        #expect(throws: IdentityStorageError.unavailable) {
            try PinnedCertStore.load(forHostID: "pc-1", keychain: keychain, service: service,
                                     protectedDataAvailable: { false })
        }
        #expect(throws: StreamError.self) {
            try PinnedCertStore.store(pem: "", forHostID: "pc-1", keychain: keychain, service: service)
        }
    }
}

private final class ManagedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}
