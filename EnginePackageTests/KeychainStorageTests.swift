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

    @Test("Data Protection Keychain query sets kSecUseDataProtectionKeychain and avoids legacy login keychain")
    func dataProtectionQueryAttributes() {
        let query = KeychainStore.dataProtectionQuery(service: KeychainStore.macIdentityService,
                                                      account: KeychainStore.identityAccount)
        #expect(query[kSecUseDataProtectionKeychain as String] as? Bool == true)
        #expect(query[kSecClass as String] as? String == kSecClassGenericPassword as String)
        #expect(query[kSecAttrService as String] as? String == KeychainStore.macIdentityService)
        #expect(query[kSecAttrAccount as String] as? String == KeychainStore.identityAccount)
    }

    @Test("File-backed identity migrates into Data Protection Keychain and removes only identity files")
    func identityMigratesFromFileStoreToKeychain() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("glimmer-kc-mig-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let suiteName = "io.ugfugl.Glimmer.test.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        // Seed a legacy file-backed identity.
        let fileManager = IdentityManager(defaultsSuite: suiteName, supportBase: tmp, protectedDataAvailable: { true })
        let expectedUID = try await fileManager.uniqueID()
        let expectedCert = try await fileManager.clientCertPEM()
        let expectedKey = try await fileManager.clientKeyPEM()

        // Plant an unrelated leftover file that Glimmer must never delete (#138).
        let legacyLeftover = tmp.appendingPathComponent("Glimmer/identity.keychain")
        try Data("keep-me".utf8).write(to: legacyLeftover)

        // Migrate into Keychain.
        let keychain = KeychainStore.inMemory()
        let migrated = IdentityManager(keychain: keychain, service: KeychainStore.macIdentityService,
                                       defaultsSuite: suiteName, legacySupportBase: tmp)
        #expect(try await migrated.uniqueID() == expectedUID)
        #expect(try await migrated.clientCertPEM() == expectedCert)
        #expect(try await migrated.clientKeyPEM() == expectedKey)

        // Subsequent load with no legacy path reads straight from Keychain.
        let pureKeychain = IdentityManager(keychain: keychain, service: KeychainStore.macIdentityService)
        #expect(try await pureKeychain.uniqueID() == expectedUID)
        #expect(try await pureKeychain.clientCertPEM() == expectedCert)
        #expect(try await pureKeychain.clientKeyPEM() == expectedKey)

        // The 3 FileIdentityStore files were removed after verified readback, while unrelated files remain.
        #expect(try FileIdentityStore.read(account: IdentityManager.accountCert, base: tmp) == nil)
        #expect(try FileIdentityStore.read(account: IdentityManager.accountKey, base: tmp) == nil)
        #expect(try FileIdentityStore.read(account: IdentityManager.accountUID, base: tmp) == nil)
        #expect(FileManager.default.fileExists(atPath: legacyLeftover.path))
    }

    @Test("Keychain write failure during identity migration preserves legacy files on disk")
    func identityMigrationWriteFailurePreservesLegacyFiles() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("glimmer-kc-fail-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let suiteName = "io.ugfugl.Glimmer.test.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let fileManager = IdentityManager(defaultsSuite: suiteName, supportBase: tmp, protectedDataAvailable: { true })
        _ = try await fileManager.uniqueID()

        let failure = KeychainStorageError(status: errSecInteractionNotAllowed, operation: "add")
        let failingKeychain = KeychainStore(
            read: { _, _ in nil },
            add: { _, _, _ in throw failure },
            upsert: { _, _, _ in throw failure },
            delete: { _, _ in })
        let migrated = IdentityManager(keychain: failingKeychain, service: KeychainStore.macIdentityService,
                                       defaultsSuite: suiteName, legacySupportBase: tmp)
        await #expect(throws: failure) { try await migrated.uniqueID() }

        // Legacy files must still be intact for retry.
        #expect(try FileIdentityStore.read(account: IdentityManager.accountCert, base: tmp) != nil)
        #expect(try FileIdentityStore.read(account: IdentityManager.accountKey, base: tmp) != nil)
        #expect(try FileIdentityStore.read(account: IdentityManager.accountUID, base: tmp) != nil)
    }

    @Test("Pinned certs migrate from file store to Keychain, clean up legacy copy, and survive write failure")
    func pinnedCertMigrationAndFallback() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("glimmer-pin-mig-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let suiteName = "io.ugfugl.Glimmer.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        // Seed legacy file pin.
        try PinnedCertStore.store(pem: "LEGACY-PEM", forHostID: "pc-mig", defaults: defaults, base: tmp,
                                  protectedDataAvailable: { true })

        // If Keychain write fails, load still returns legacy PEM and keeps legacy file intact.
        let writeFail = KeychainStorageError(status: errSecInteractionNotAllowed, operation: "add")
        let failingStore = KeychainStore(
            read: { _, _ in nil },
            add: { _, _, _ in throw writeFail },
            upsert: { _, _, _ in throw writeFail },
            delete: { _, _ in })
        #expect(try PinnedCertStore.load(forHostID: "pc-mig", keychain: failingStore,
                                         service: KeychainStore.macPinnedHostsService,
                                         legacyDefaults: defaults, legacyBase: tmp) == "LEGACY-PEM")
        #expect(try PinnedCertStore.load(forHostID: "pc-mig", defaults: defaults, base: tmp,
                                         protectedDataAvailable: { true }) == "LEGACY-PEM")

        // When Keychain succeeds, legacy file is migrated and cleaned up.
        let keychain = KeychainStore.inMemory()
        #expect(try PinnedCertStore.load(forHostID: "pc-mig", keychain: keychain,
                                         service: KeychainStore.macPinnedHostsService,
                                         legacyDefaults: defaults, legacyBase: tmp) == "LEGACY-PEM")
        #expect(try PinnedCertStore.load(forHostID: "pc-mig", keychain: keychain,
                                         service: KeychainStore.macPinnedHostsService) == "LEGACY-PEM")
        #expect(try PinnedCertStore.load(forHostID: "pc-mig", defaults: defaults, base: tmp,
                                         protectedDataAvailable: { true }) == nil)

        // Store removes any stale legacy pin; delete removes from both Keychain and legacy.
        try PinnedCertStore.store(pem: "STALE-PEM", forHostID: "pc-mig", defaults: defaults, base: tmp,
                                  protectedDataAvailable: { true })
        try PinnedCertStore.store(pem: "NEW-PEM", forHostID: "pc-mig", keychain: keychain,
                                  service: KeychainStore.macPinnedHostsService,
                                  legacyDefaults: defaults, legacyBase: tmp)
        #expect(try PinnedCertStore.load(forHostID: "pc-mig", keychain: keychain,
                                         service: KeychainStore.macPinnedHostsService) == "NEW-PEM")
        #expect(try PinnedCertStore.load(forHostID: "pc-mig", defaults: defaults, base: tmp,
                                         protectedDataAvailable: { true }) == nil)

        try PinnedCertStore.delete(forHostID: "pc-mig", keychain: keychain,
                                   service: KeychainStore.macPinnedHostsService,
                                   legacyDefaults: defaults, legacyBase: tmp)
        #expect(try PinnedCertStore.load(forHostID: "pc-mig", keychain: keychain,
                                         service: KeychainStore.macPinnedHostsService) == nil)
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
