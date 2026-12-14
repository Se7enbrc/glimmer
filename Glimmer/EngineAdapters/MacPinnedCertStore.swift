// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import Foundation
import GlimmerEngine

extension PinnedCertStore {
    private static func usesDataProtectionKeychain(defaults: UserDefaults, base: URL?) -> Bool {
        base == nil && defaults === PersistentStorage.defaults
            && !PersistentStorage.isTesting
            && KeychainStore.isDataProtectionAvailable()
    }

    static func load(forHostID hostID: String, defaults: UserDefaults = PersistentStorage.defaults,
                     base: URL? = nil, resolveBase: (URL?) throws -> URL = URL.supportRoot,
                     keychain: KeychainStore? = nil) -> String? {
        let activeKeychain = keychain ?? (usesDataProtectionKeychain(defaults: defaults, base: base) ? .system : nil)
        if let activeKeychain {
            if let root = try? resolveBase(base) {
                return try? load(forHostID: hostID, keychain: activeKeychain,
                                 service: KeychainStore.macPinnedHostsService,
                                 legacyDefaults: defaults, legacyBase: root,
                                 protectedDataAvailable: { true })
            }
            if let existing = try? load(forHostID: hostID, keychain: activeKeychain,
                                        service: KeychainStore.macPinnedHostsService,
                                        protectedDataAvailable: { true }) {
                return existing
            }
            let legacy = defaults.string(forKey: key(for: hostID))
            return legacy?.isEmpty == false ? legacy : nil
        }
        guard let root = try? resolveBase(base) else {
            let legacy = defaults.string(forKey: key(for: hostID))
            return legacy?.isEmpty == false ? legacy : nil
        }
        return try? loadAvailable(forHostID: hostID, defaults: defaults, base: root)
    }

    static func store(pem: String, forHostID hostID: String,
                      defaults: UserDefaults = PersistentStorage.defaults, base: URL? = nil,
                      keychain: KeychainStore? = nil) throws {
        let activeKeychain = keychain ?? (usesDataProtectionKeychain(defaults: defaults, base: base) ? .system : nil)
        if let activeKeychain {
            if let root = try? URL.supportRoot(base: base) {
                try store(pem: pem, forHostID: hostID, keychain: activeKeychain,
                          service: KeychainStore.macPinnedHostsService,
                          legacyDefaults: defaults, legacyBase: root,
                          protectedDataAvailable: { true })
            } else {
                try store(pem: pem, forHostID: hostID, keychain: activeKeychain,
                          service: KeychainStore.macPinnedHostsService,
                          protectedDataAvailable: { true })
            }
            return
        }
        try storeAvailable(pem: pem, forHostID: hostID, defaults: defaults, base: URL.supportRoot(base: base))
    }

    static func delete(forHostID hostID: String, defaults: UserDefaults = PersistentStorage.defaults, base: URL? = nil,
                       resolveBase: (URL?) throws -> URL = URL.supportRoot,
                       keychain: KeychainStore? = nil) throws {
        let activeKeychain = keychain ?? (usesDataProtectionKeychain(defaults: defaults, base: base) ? .system : nil)
        if let activeKeychain {
            if let root = try? resolveBase(base) {
                try delete(forHostID: hostID, keychain: activeKeychain,
                           service: KeychainStore.macPinnedHostsService,
                           legacyDefaults: defaults, legacyBase: root,
                           protectedDataAvailable: { true })
            } else {
                try delete(forHostID: hostID, keychain: activeKeychain,
                           service: KeychainStore.macPinnedHostsService,
                           protectedDataAvailable: { true })
            }
            return
        }
        try delete(forHostID: hostID, defaults: defaults, base: resolveBase(base), protectedDataAvailable: { true })
    }
}
