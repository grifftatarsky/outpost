import CarpenterKit
import Foundation
import os
import Security

public struct SystemKeychainStore: KeychainStore {
    private let service: String
    private let accessGroup: String?
    private let dial: ProtectionDial

    public init(service: String, accessGroup: String? = nil, protection dial: ProtectionDial = ProtectionDial()) {
        self.service = service
        self.accessGroup = accessGroup
        self.dial = dial
    }

    public func data(for key: KeychainKey) async throws -> Data? {
        try read(key, in: accessGroup)?.data
    }

    static func accessibility(for scope: KeychainScope, protection: StorageProtection) -> CFString {
        switch (scope, protection) {
        case (.device, .afterFirstUnlock): kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        case (.device, .whileUnlocked): kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        case (.synchronized, .afterFirstUnlock): kSecAttrAccessibleAfterFirstUnlock
        case (.synchronized, .whileUnlocked): kSecAttrAccessibleWhenUnlocked
        }
    }

    private struct Found {
        let data: Data
        let synchronized: Bool
        let group: String?
    }

    private func read(_ key: KeychainKey, in group: String?) throws -> Found? {
        var query = match(key, in: group, synchronized: nil)
        query[kSecReturnData as String] = true
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        switch status {
        case errSecSuccess:
            guard let item = result as? [String: Any],
                let data = item[kSecValueData as String] as? Data
            else { return nil }
            return Found(
                data: data,
                synchronized: (item[kSecAttrSynchronizable as String] as? Bool) ?? false,
                group: item[kSecAttrAccessGroup as String] as? String)
        case errSecItemNotFound: return nil
        case errSecMissingEntitlement, errSecNoAccessForItem: return nil
        default: throw KeychainError(status: status)
        }
    }

    public func set(_ data: Data, for key: KeychainKey, scope: KeychainScope) async throws {
        var group = accessGroup
        if case .refused = try write(data, for: key, scope: scope, in: group), accessGroup != nil {
            Diagnostics.sync.error(
                "keychain: the shared access group was refused; filing in the app's own group instead")
            group = nil
            guard case .wrote = try write(data, for: key, scope: scope, in: nil) else {
                throw KeychainError(status: errSecMissingEntitlement)
            }
        }
        delete(key, in: group, synchronized: scope != .synchronized)
    }

    private enum WriteOutcome { case wrote, refused }

    private func write(
        _ data: Data, for key: KeychainKey, scope: KeychainScope, in group: String?
    ) throws -> WriteOutcome {
        let target = match(key, in: group, synchronized: scope == .synchronized)
        let changes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: Self.accessibility(for: scope, protection: dial.current),
        ]

        let updated = SecItemUpdate(target as CFDictionary, changes as CFDictionary)
        switch updated {
        case errSecSuccess: return .wrote
        case errSecItemNotFound: break
        case errSecMissingEntitlement, errSecNoAccessForItem: return .refused
        default: throw KeychainError(status: updated)
        }

        let added = SecItemAdd(target.merging(changes) { $1 } as CFDictionary, nil)
        switch added {
        case errSecSuccess: return .wrote
        case errSecMissingEntitlement, errSecNoAccessForItem: return .refused
        default: throw KeychainError(status: added)
        }
    }

    public func protect(as protection: StorageProtection) async throws {
        let wanted = Self.accessibility(for: .device, protection: protection)
        var refused: OSStatus?
        for item in try deviceItems() {
            guard let account = item[kSecAttrAccount as String] as? String,
                item[kSecAttrAccessible as String] as? String != wanted as String
            else { continue }
            let status = SecItemUpdate(
                match(KeychainKey(account), in: item[kSecAttrAccessGroup as String] as? String, synchronized: false)
                    as CFDictionary,
                [kSecAttrAccessible as String: wanted] as CFDictionary)
            if status != errSecSuccess { refused = refused ?? status }
        }
        if let refused { throw KeychainError(status: refused) }
    }

    private func deviceItems() throws -> [[String: Any]] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: false,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess: return result as? [[String: Any]] ?? []
        case errSecItemNotFound: return []
        default: throw KeychainError(status: status)
        }
    }

    private func delete(_ key: KeychainKey, in group: String?, synchronized: Bool) {
        SecItemDelete(match(key, in: group, synchronized: synchronized) as CFDictionary)
    }

    public func remove(_ key: KeychainKey) async throws {
        let status = SecItemDelete(match(key, in: accessGroup, synchronized: false) as CFDictionary)
        guard
            status == errSecSuccess || status == errSecItemNotFound
                || status == errSecMissingEntitlement || status == errSecNoAccessForItem
        else {
            throw KeychainError(status: status)
        }

        if accessGroup != nil {
            SecItemDelete(match(key, in: nil, synchronized: false) as CFDictionary)
        }
    }

    public func removeAll(_ scope: KeychainScope, keeping kept: Set<KeychainKey>) async throws {
        if scope == .device, !kept.isEmpty {
            try removeDeviceItems(keeping: kept)
        } else {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecUseDataProtectionKeychain as String: true,
                kSecAttrSynchronizable as String: scope == .synchronized,
            ]
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw KeychainError(status: status)
            }
        }
        guard scope == .device else { return }
        let hardware = SecItemDelete(
            [kSecClass as String: kSecClassKey, kSecAttrLabel as String: service] as CFDictionary)
        guard hardware == errSecSuccess || hardware == errSecItemNotFound else {
            throw KeychainError(status: hardware)
        }
    }

    private func removeDeviceItems(keeping kept: Set<KeychainKey>) throws {
        var refused: OSStatus?
        for item in try deviceItems() {
            guard let account = item[kSecAttrAccount as String] as? String, !kept.contains(KeychainKey(account))
            else { continue }
            let status = SecItemDelete(
                match(KeychainKey(account), in: item[kSecAttrAccessGroup as String] as? String, synchronized: false)
                    as CFDictionary)
            if status != errSecSuccess, status != errSecItemNotFound { refused = refused ?? status }
        }
        if let refused { throw KeychainError(status: refused) }
    }

    private func match(_ key: KeychainKey, in group: String?, synchronized: Bool?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.rawValue,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: synchronized.map { $0 as Any } ?? kSecAttrSynchronizableAny,
        ]
        if let group { query[kSecAttrAccessGroup as String] = group }
        return query
    }
}

public enum SharedKeychain {
    public static let name = "com.microgpt.carpenter.shared"

    public static let group: String? = {
        guard let prefix = teamPrefix else { return nil }
        let candidate = prefix + name

        let probe: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "carpenter.shared-group-probe",
            kSecAttrAccount as String: "carpenter.shared-group-probe",
            kSecAttrAccessGroup as String: candidate,
            kSecUseDataProtectionKeychain as String: true,
        ]

        let status = SecItemAdd(probe as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem else { return nil }
        SecItemDelete(probe as CFDictionary)
        return candidate
    }()

    private static let teamPrefix: String? = {
        let probe = "carpenter.access-group-probe"
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: probe,
            kSecAttrAccount as String: probe,
            kSecUseDataProtectionKeychain as String: true,
            kSecReturnAttributes as String: true,
        ]

        var result: CFTypeRef?
        var status = SecItemAdd(query as CFDictionary, &result)
        if status == errSecDuplicateItem {
            var lookup = query
            lookup[kSecReturnAttributes as String] = true
            status = SecItemCopyMatching(lookup as CFDictionary, &result)
        }
        guard status == errSecSuccess,
            let attributes = result as? [String: Any],
            let group = attributes[kSecAttrAccessGroup as String] as? String,
            let dot = group.firstIndex(of: ".")
        else { return nil }

        SecItemDelete(query as CFDictionary)
        return String(group[...dot])
    }()
}

public struct KeychainError: Error, Hashable, Sendable {
    public let status: OSStatus

    public var message: String {
        SecCopyErrorMessageString(status, nil) as String? ?? "Keychain error \(status)"
    }
}
