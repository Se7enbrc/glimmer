// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import Foundation
import GlimmerEngine
import os.log

extension URL {
    /// `~/Library/Application Support`, or `base` when a caller supplies its own root.
    static func supportRoot(base: URL?) throws -> URL {
        PersistentStorage.supportRoot(base: base)
    }
}

extension IdentityManager {
    static let shared = IdentityManager(defaultsSuite: nil, supportBase: nil)
    static let moonlightQtSuiteName = "com.moonlight-stream.Moonlight"

    init(defaultsSuite: String? = nil, supportBase: URL? = nil,
         moonlightQtSuite: String = IdentityManager.moonlightQtSuiteName,
         keychain: KeychainStore? = nil) {
        let storageRoot: @Sendable () throws -> URL = { try URL.supportRoot(base: supportBase) }
        let migrate: @Sendable (String?) throws -> AdoptedQtIdentity? = {
            try Self.adoptMoonlightQtIdentity(suite: moonlightQtSuite, currentID: $0)
        }
        let resolvedKeychain: KeychainStore? = if let keychain {
            keychain
        } else if defaultsSuite == nil, supportBase == nil, !PersistentStorage.isTesting,
                  KeychainStore.isDataProtectionAvailable() {
            KeychainStore.system
        } else {
            nil
        }
        if let resolvedKeychain {
            Logger(subsystem: "io.ugfugl.Glimmer", category: "Stream.Identity")
                .notice("Using Data Protection Keychain for client identity")
            self.init(keychain: resolvedKeychain, service: KeychainStore.macIdentityService,
                      defaultsSuite: defaultsSuite, legacyStorageRoot: storageRoot,
                      migrateIdentity: migrate)
        } else {
            if defaultsSuite == nil, supportBase == nil, !PersistentStorage.isTesting {
                Logger(subsystem: "io.ugfugl.Glimmer", category: "Stream.Identity")
                    .notice("Data Protection Keychain unavailable; using file store for client identity")
            }
            self.init(defaultsSuite: defaultsSuite, storageRoot: storageRoot, migrateIdentity: migrate)
        }
    }

    func aesKey(forPIN pin: String, salt: Data) -> Data {
        Self.aesKey(forPIN: pin, salt: salt)
    }

    private static func adoptMoonlightQtIdentity(suite: String, currentID: String?) throws -> AdoptedQtIdentity? {
        guard !PersistentStorage.isTesting || suite != moonlightQtSuiteName else { return nil }
        guard let moonlight = UserDefaults(suiteName: suite),
              let adopted = try Self.adoptedIdentity(fromMoonlightQt: moonlight,
                                                 currentID: currentID) else {
            return nil
        }
        Logger(subsystem: "io.ugfugl.Glimmer", category: "Stream.Identity").info("""
            Copying moonlight-qt client identity \
            (\(adopted.certPEM.count) byte cert, \(adopted.keyPEM.count) byte key) \
            → file store; source plist left untouched
            """)
        return adopted
    }

    /// Read and validate without modifying the source suite. QSettings stores PEMs as String or Data.
    static func adoptedIdentity(fromMoonlightQt moonlight: UserDefaults,
                                currentID: String?) throws -> AdoptedQtIdentity? {
        func readPEM(_ key: String) -> String? {
            if let str = moonlight.string(forKey: key), !str.isEmpty { return str }
            if let data = moonlight.data(forKey: key),
               let str = String(data: data, encoding: .utf8), !str.isEmpty {
                return str
            }
            return nil
        }

        guard let mCert = readPEM("certificate"), let mKey = readPEM("key") else {
            return nil
        }
        _ = try PEM.identity(certPEM: mCert, keyPEM: mKey)
        let mID = moonlight.string(forKey: "uniqueid")
                 ?? moonlight.data(forKey: "uniqueid").flatMap { String(data: $0, encoding: .utf8) }

        // Preserve the caller's existing ID unless qt offers a non-empty one.
        let resolvedID = (mID?.isEmpty == false) ? mID : currentID
        return AdoptedQtIdentity(certPEM: mCert, keyPEM: mKey, uniqueID: resolvedID)
    }
}
