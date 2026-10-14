//
//  AuthorizationCodeStore.swift
//  dewalt-sound-kit
//
//  Created by Damian Van de Kauter on 13/10/2026.
//

import Foundation
import Security

public struct AuthorizationCodeStore: Sendable {
    
    private let service = "com.novem.DeWaltSound.authorization"

    public init() {}

    public func code(for peripheralID: UUID) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: peripheralID.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess,
              let data = result as? Data,
              let code = String(data: data, encoding: .utf8)
        else {
            throw AuthorizationCodeStoreError.keychain(status)
        }
        return code
    }

    public func save(_ code: String, for peripheralID: UUID) throws {
        _ = try RadioCommandEncoder.registerUserCode(code)
        let account = peripheralID.uuidString
        let lookup: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: Data(code.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]

        let updateStatus = SecItemUpdate(lookup as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else {
            throw AuthorizationCodeStoreError.keychain(updateStatus)
        }

        var insertion = lookup
        insertion.merge(attributes) { _, new in new }
        let addStatus = SecItemAdd(insertion as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw AuthorizationCodeStoreError.keychain(addStatus)
        }
    }

    public func removeCode(for peripheralID: UUID) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: peripheralID.uuidString,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw AuthorizationCodeStoreError.keychain(status)
        }
    }
}
