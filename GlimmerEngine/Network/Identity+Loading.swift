// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io
// SPDX-FileCopyrightText: Moonlight Game Streaming Project contributors

import Foundation
import os.log
import Security

extension IdentityManager {

    func load() throws -> Identity {
        guard protectedDataAvailable() else { throw IdentityStorageError.unavailable }
        if let cached { return cached }
        switch backing {
        case let .file(storageRoot, defaults, migrateIdentity):
            guard let defaults else { throw IdentityStorageError.defaultsUnavailable }
            return try FileIdentityStore.withExclusiveAccess(base: storageRoot()) {
                try loadUncached(defaults: defaults, storageRoot: storageRoot, migrateIdentity: migrateIdentity)
            }
        case let .keychain(store, service, account, legacy):
            return try loadFromKeychain(store: store, service: service, account: account, legacy: legacy)
        }
    }

    private func loadFromKeychain(store: KeychainStore, service: String, account: String,
                                  legacy: LegacyMigration?) throws -> Identity {
        if let existing = try store.read(service, account) {
            let identity = try validatedKeychainIdentity(existing)
            cached = identity
            log.info("Loaded identity from keychain store")
            return identity
        }
        var inheritedUID: String?
        if let legacy {
            let base = try legacy.storageRoot()
            if let migrated = try migrateLegacyToKeychain(store: store, service: service, account: account,
                                                          base: base, defaults: legacy.defaults,
                                                          migrateIdentity: legacy.migrateIdentity,
                                                          inheritedUID: &inheritedUID) {
                return migrated
            }
        }
        log.info("No existing client identity - generating a new one (keychain store)")
        let (certPEM, keyPEM) = try generateKeyPairAndCert()
        let uid = try (inheritedUID?.isEmpty == false ? inheritedUID : nil) ?? generateUniqueID()
        let identity = Identity(uniqueID: uid, certPEM: certPEM, keyPEM: keyPEM)
        do { _ = try PEM.identity(certPEM: identity.certPEM, keyPEM: identity.keyPEM) } catch {
            throw IdentityStorageError.invalidIdentity
        }
        let encoded = try JSONEncoder().encode(identity)
        do {
            try store.add(encoded, service, account)
        } catch IdentityStorageError.alreadyExists {
            guard let winner = try store.read(service, account) else {
                throw IdentityStorageError.incompleteIdentity
            }
            let resolved = try validatedKeychainIdentity(winner)
            cached = resolved
            return resolved
        }
        if let defaults = legacy?.defaults {
            wipeUserDefaultsPlaintext(defaults: defaults)
        }
        cached = identity
        log.info("Wrote freshly-generated identity to keychain store")
        return identity
    }

    private func migrateLegacyToKeychain(store: KeychainStore, service: String, account: String,
                                         base: URL, defaults: UserDefaults?,
                                         migrateIdentity: @Sendable (String?) throws -> AdoptedQtIdentity?,
                                         inheritedUID: inout String?) throws -> Identity? {
        try FileIdentityStore.withExclusiveAccess(base: base) {
            if let existing = try store.read(service, account) {
                let identity = try validatedKeychainIdentity(existing)
                cached = identity
                log.info("Loaded identity from keychain store")
                return identity
            }
            try FileIdentityStore.discardStaging(base: base)
            let legacyIdentity: Identity?
            if let fromFiles = try loadFromFileStore(storageRoot: { base }) {
                legacyIdentity = fromFiles
            } else if let defaults {
                legacyIdentity = try loadLegacyDefaultsOrQt(defaults: defaults,
                                                            migrateIdentity: migrateIdentity,
                                                            inheritedUID: &inheritedUID)
            } else {
                legacyIdentity = nil
            }
            guard let legacyIdentity else { return nil }
            do { _ = try PEM.identity(certPEM: legacyIdentity.certPEM, keyPEM: legacyIdentity.keyPEM) } catch {
                throw IdentityStorageError.invalidIdentity
            }
            let encoded = try JSONEncoder().encode(legacyIdentity)
            do {
                try store.add(encoded, service, account)
            } catch IdentityStorageError.alreadyExists {
                guard let winner = try store.read(service, account) else {
                    throw IdentityStorageError.incompleteIdentity
                }
                let resolved = try validatedKeychainIdentity(winner)
                cached = resolved
                return resolved
            }
            guard try store.read(service, account) == encoded else {
                throw IdentityStorageError.incompleteIdentity
            }
            // Only remove the exact 3 files FileIdentityStore owns; leave any unrelated files untouched.
            FileIdentityStore.delete(account: Self.accountCert, base: base)
            FileIdentityStore.delete(account: Self.accountKey, base: base)
            FileIdentityStore.delete(account: Self.accountUID, base: base)
            if let dir = try? FileIdentityStore.directoryURL(base: base) {
                _ = rmdir(dir.path)
            }
            if let defaults {
                wipeUserDefaultsPlaintext(defaults: defaults)
            }
            cached = legacyIdentity
            log.info("Migrated legacy identity into Data Protection Keychain")
            return legacyIdentity
        }
    }

    private func loadLegacyDefaultsOrQt(defaults: UserDefaults,
                                        migrateIdentity: @Sendable (String?) throws -> AdoptedQtIdentity?,
                                        inheritedUID: inout String?) throws -> Identity? {
        let legacyKeychainOnly = defaults.integer(forKey: Self.legacyKeychainOnlyFlag) >= 1
        var storedCert: String?
        var storedKey: String?
        var storedID: String?
        if !legacyKeychainOnly {
            storedCert = defaults.string(forKey: IdentityKey.certificate)
            storedKey  = defaults.string(forKey: IdentityKey.privateKey)
            storedID   = defaults.string(forKey: IdentityKey.uniqueID)
        } else {
            storedID = defaults.string(forKey: IdentityKey.uniqueID)
        }
        let hasLegacyIdentity = storedCert != nil || storedKey != nil || storedID != nil
        if hasLegacyIdentity {
            guard let storedCert, !storedCert.isEmpty, let storedKey, !storedKey.isEmpty,
                  let storedID, !storedID.isEmpty else { throw IdentityStorageError.incompleteIdentity }
        }
        if !hasLegacyIdentity, let adopted = try migrateIdentity(storedID) {
            storedCert = adopted.certPEM
            storedKey  = adopted.keyPEM
            storedID   = adopted.uniqueID
        }
        inheritedUID = storedID
        guard let certPEM = storedCert, !certPEM.isEmpty,
              let keyPEM  = storedKey, !keyPEM.isEmpty else {
            return nil
        }
        let uid = try (storedID?.isEmpty == false ? storedID : nil) ?? generateUniqueID()
        return Identity(uniqueID: uid, certPEM: certPEM, keyPEM: keyPEM)
    }

    private func validatedKeychainIdentity(_ data: Data) throws -> Identity {
        let identity: Identity
        do {
            identity = try JSONDecoder().decode(Identity.self, from: data)
        } catch {
            throw IdentityStorageError.incompleteIdentity
        }
        guard !identity.certPEM.isEmpty, !identity.keyPEM.isEmpty,
              !identity.uniqueID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw IdentityStorageError.incompleteIdentity
        }
        do { _ = try PEM.identity(certPEM: identity.certPEM, keyPEM: identity.keyPEM) } catch {
            throw IdentityStorageError.invalidIdentity
        }
        return identity
    }

    private func loadUncached(defaults: UserDefaults,
                              storageRoot: @Sendable () throws -> URL,
                              migrateIdentity: @Sendable (String?) throws -> AdoptedQtIdentity?) throws -> Identity {

        try FileIdentityStore.discardStaging(base: storageRoot())
        // Files are authoritative even when preferences were reset or restored separately.
        if let identity = try loadFromFileStore(storageRoot: storageRoot) {
            cached = identity
            defaults.set(Self.fileStorageVersion, forKey: Self.fileStorageFlag)
            log.info("Loaded identity from file store")
            return identity
        }

        // The keychain-era flag means the earliest plaintext defaults were already wiped.
        let legacyKeychainOnly = defaults.integer(forKey: Self.legacyKeychainOnlyFlag) >= 1

        var storedCert: String?
        var storedKey: String?
        var storedID: String?

        if !legacyKeychainOnly {
            storedCert = defaults.string(forKey: IdentityKey.certificate)
            storedKey  = defaults.string(forKey: IdentityKey.privateKey)
            storedID   = defaults.string(forKey: IdentityKey.uniqueID)
        } else {
            // Even with the flag set, an opaque uniqueID might still live
            // in UserDefaults from an even earlier build. Preserve it.
            storedID = defaults.string(forKey: IdentityKey.uniqueID)
        }

        // The shell may copy a legacy identity. It validates PEMs and never modifies the source suite.
        let hasLegacyIdentity = storedCert != nil || storedKey != nil || storedID != nil
        if hasLegacyIdentity {
            guard let storedCert, !storedCert.isEmpty, let storedKey, !storedKey.isEmpty,
                  let storedID, !storedID.isEmpty else { throw IdentityStorageError.incompleteIdentity }
        }
        let needsMigration = !hasLegacyIdentity
        if needsMigration, let adopted = try migrateIdentity(storedID) {
            storedCert = adopted.certPEM
            storedKey  = adopted.keyPEM
            storedID   = adopted.uniqueID
        }

        // -----------------------------------------------------------------
        // Either we have a usable PEM pair from steps 3/4, or we go to step 5.
        // -----------------------------------------------------------------
        if let certPEM = storedCert, !certPEM.isEmpty,
           let keyPEM  = storedKey, !keyPEM.isEmpty {
            let uid: String
            if let stored = storedID, !stored.isEmpty {
                uid = stored
            } else {
                uid = try generateUniqueID()
            }
            let identity = Identity(uniqueID: uid, certPEM: certPEM, keyPEM: keyPEM)
            try writeIdentityToFileStore(identity, storageRoot: storageRoot)
            wipeUserDefaultsPlaintext(defaults: defaults)
            defaults.set(Self.fileStorageVersion, forKey: Self.fileStorageFlag)
            cached = identity
            log.info("Migrated identity from UserDefaults plaintext to file store")
            return identity
        }

        // -----------------------------------------------------------------
        // Step 5 - fresh install. Generate, file-store, done.
        // -----------------------------------------------------------------
        log.info("No existing client identity - generating a new one (file store)")
        let (certPEM, keyPEM) = try generateKeyPairAndCert()
        let uid: String
        if let stored = storedID, !stored.isEmpty {
            uid = stored
        } else {
            uid = try generateUniqueID()
        }
        let identity = Identity(uniqueID: uid, certPEM: certPEM, keyPEM: keyPEM)
        try writeIdentityToFileStore(identity, storageRoot: storageRoot)
        wipeUserDefaultsPlaintext(defaults: defaults)
        defaults.set(Self.fileStorageVersion, forKey: Self.fileStorageFlag)
        cached = identity
        log.info("Wrote freshly-generated identity to file store")
        return identity
    }

    package struct AdoptedQtIdentity: Sendable {
        package let certPEM: String
        package let keyPEM: String
        package let uniqueID: String?
        package init(certPEM: String, keyPEM: String, uniqueID: String?) {
            self.certPEM = certPEM
            self.keyPEM = keyPEM
            self.uniqueID = uniqueID
        }
    }

    // MARK: File store (current backend)

    /// Established bytes are never repaired or replaced, including an orphaned client ID.
    func loadFromFileStore(storageRoot: () throws -> URL) throws -> Identity? {
        let base = try storageRoot()
        guard try FileIdentityStore.hasStoredFiles(base: base) else { return nil }
        let certData = try FileIdentityStore.read(account: Self.accountCert, base: base)
        let keyData = try FileIdentityStore.read(account: Self.accountKey, base: base)
        let uidData = try FileIdentityStore.read(account: Self.accountUID, base: base)
        guard let certData, let keyData, let uidData,
              let certPEM = String(data: certData, encoding: .utf8), !certPEM.isEmpty,
              let keyPEM = String(data: keyData, encoding: .utf8), !keyPEM.isEmpty,
              let uid = String(data: uidData, encoding: .utf8),
              !uid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw IdentityStorageError.incompleteIdentity
        }
        do { _ = try PEM.identity(certPEM: certPEM, keyPEM: keyPEM) } catch {
            throw IdentityStorageError.invalidIdentity
        }
        return Identity(uniqueID: uid, certPEM: certPEM, keyPEM: keyPEM)
    }

    /// Publish the entire validated identity at once, leaving failed creation only in staging.
    func writeIdentityToFileStore(_ identity: Identity, storageRoot: () throws -> URL) throws {
        do { _ = try PEM.identity(certPEM: identity.certPEM, keyPEM: identity.keyPEM) } catch {
            throw IdentityStorageError.invalidIdentity
        }
        try FileIdentityStore.publish(identity, base: storageRoot())
    }

    // MARK: UserDefaults plaintext cleanup

    /// Remove any plaintext PEMs left in UserDefaults. The uniqueID is
    /// wiped too - once we're in file-store mode the only authoritative copy
    /// lives on disk. Idempotent: removing missing keys is a no-op.
    func wipeUserDefaultsPlaintext(defaults: UserDefaults) {
        defaults.removeObject(forKey: IdentityKey.certificate)
        defaults.removeObject(forKey: IdentityKey.privateKey)
        defaults.removeObject(forKey: IdentityKey.uniqueID)
        // Force a synchronous flush to disk so a process crash between
        // here and natural CFPreferences flush doesn't leave the plaintext
        // PEM on the platter.
        defaults.synchronize()
    }
}
