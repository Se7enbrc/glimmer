// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import Foundation
import os
import Security

public struct KeychainStorageError: Error, Sendable, Equatable {
    public let status: OSStatus
    public let operation: String

    public init(status: OSStatus, operation: String) {
        self.status = status
        self.operation = operation
    }
}

/// Device-bound Data Protection Keychain persistence (`kSecUseDataProtectionKeychain`)
/// across macOS, iOS, and tvOS. Never touches the legacy macOS `login.keychain-db`.
public struct KeychainStore: Sendable {
    public typealias Read = @Sendable (_ service: String, _ account: String) throws -> Data?
    public typealias Add = @Sendable (_ data: Data, _ service: String, _ account: String) throws -> Void
    public typealias Upsert = @Sendable (_ data: Data, _ service: String, _ account: String) throws -> Void
    public typealias Delete = @Sendable (_ service: String, _ account: String) throws -> Void

    public static let identityService = "io.ugfugl.Glimmer.tvos.identity"
    public static let identityAccount = "client-identity"
    public static let pinnedHostsService = "io.ugfugl.Glimmer.tvos.pinned-hosts"
    public static let macIdentityService = "io.ugfugl.Glimmer.identity"
    public static let macPinnedHostsService = "io.ugfugl.Glimmer.pinned-hosts"
    public static let iosIdentityService = "io.ugfugl.Glimmer.ios.identity"
    public static let iosPinnedHostsService = "io.ugfugl.Glimmer.ios.pinned-hosts"

    public let read: Read
    public let add: Add
    public let upsert: Upsert
    public let delete: Delete

    public init(read: @escaping Read, add: @escaping Add, upsert: @escaping Upsert, delete: @escaping Delete) {
        self.read = read
        self.add = add
        self.upsert = upsert
        self.delete = delete
    }

    /// Base query targeting the modern Data Protection Keychain (never legacy `login.keychain-db`).
    package static func dataProtectionQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true
        ]
    }

    /// True when the process is entitled to use the Data Protection Keychain.
    /// Always true on iOS, tvOS, and Developer-ID-signed macOS builds with a provisioning profile;
    /// false on unsigned ad-hoc macOS Debug builds or `swift test` (`errSecMissingEntitlement`).
    public static func isDataProtectionAvailable() -> Bool {
        var query = dataProtectionQuery(service: "io.ugfugl.Glimmer.probe", account: "entitlement-check")
        query[kSecReturnAttributes as String] = false
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return status == errSecItemNotFound || status == errSecSuccess
    }

    public static let system = KeychainStore(
        read: { service, account in
            var query = dataProtectionQuery(service: service, account: account)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess else {
                throw KeychainStorageError(status: status, operation: "read")
            }
            guard let data = result as? Data else {
                throw KeychainStorageError(status: errSecInternalError, operation: "read")
            }
            return data
        },
        add: { data, service, account in
            var attributes = dataProtectionQuery(service: service, account: account)
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            attributes[kSecValueData as String] = data
            let status = SecItemAdd(attributes as CFDictionary, nil)
            if status == errSecDuplicateItem {
                throw IdentityStorageError.alreadyExists
            }
            guard status == errSecSuccess else {
                throw KeychainStorageError(status: status, operation: "add")
            }
        },
        upsert: { data, service, account in
            let query = dataProtectionQuery(service: service, account: account)
            let update: [String: Any] = [
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                kSecValueData as String: data
            ]
            let updateStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
            if updateStatus == errSecSuccess { return }
            guard updateStatus == errSecItemNotFound else {
                throw KeychainStorageError(status: updateStatus, operation: "update")
            }
            var attributes = query
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            attributes[kSecValueData as String] = data
            let addStatus = SecItemAdd(attributes as CFDictionary, nil)
            if addStatus == errSecDuplicateItem {
                let retryStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
                guard retryStatus == errSecSuccess else {
                    throw KeychainStorageError(status: retryStatus, operation: "update")
                }
                return
            }
            guard addStatus == errSecSuccess else {
                throw KeychainStorageError(status: addStatus, operation: "add")
            }
        },
        delete: { service, account in
            let query = dataProtectionQuery(service: service, account: account)
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw KeychainStorageError(status: status, operation: "delete")
            }
        })

    /// Thread-safe in-memory store for unit tests.
    public static func inMemory(initial: [String: Data] = [:]) -> KeychainStore {
        let storage = OSAllocatedUnfairLock(initialState: initial)
        let key: @Sendable (String, String) -> String = { "\($0)\u{0}\($1)" }
        return KeychainStore(
            read: { service, account in
                storage.withLock { $0[key(service, account)] }
            },
            add: { data, service, account in
                try storage.withLock { state in
                    let compound = key(service, account)
                    if state[compound] != nil { throw IdentityStorageError.alreadyExists }
                    state[compound] = data
                }
            },
            upsert: { data, service, account in
                storage.withLock { $0[key(service, account)] = data }
            },
            delete: { service, account in
                storage.withLock { _ = $0.removeValue(forKey: key(service, account)) }
            })
    }
}
