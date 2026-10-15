//
//  AuthorizationCodeStore.swift
//  dewalt-sound-kit
//
//  Created by Damian Van de Kauter on 13/10/2026.
//

import Foundation

#if canImport(Security)
import Security
#elseif os(Linux)
import Glibc
#endif

protocol AuthorizationCodeStoring: Sendable {
    func code(for peripheralID: UUID) throws -> String?
    func save(_ code: String, for peripheralID: UUID) throws
    func removeCode(for peripheralID: UUID) throws
}

public struct AuthorizationCodeStore: Sendable, AuthorizationCodeStoring {
    
    private let service = "com.novem.DeWaltSound.authorization"

    public init() {}

    public func code(for peripheralID: UUID) throws -> String? {
        #if canImport(Security)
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
        #elseif os(Linux)
        return try Self.withLinuxStore { $0[peripheralID.uuidString] }
        #else
        throw AuthorizationCodeStoreError.storage("No secure credential store is available.")
        #endif
    }

    public func save(_ code: String, for peripheralID: UUID) throws {
        _ = try RadioCommandEncoder.registerUserCode(code)
        #if canImport(Security)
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
        #elseif os(Linux)
        try Self.withLinuxStore { values in
            values[peripheralID.uuidString] = code
        }
        #else
        throw AuthorizationCodeStoreError.storage("No secure credential store is available.")
        #endif
    }

    public func removeCode(for peripheralID: UUID) throws {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: peripheralID.uuidString,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw AuthorizationCodeStoreError.keychain(status)
        }
        #elseif os(Linux)
        try Self.withLinuxStore { values in
            values.removeValue(forKey: peripheralID.uuidString)
        }
        #else
        throw AuthorizationCodeStoreError.storage("No secure credential store is available.")
        #endif
    }

    #if os(Linux)
    private static let linuxLock = NSLock()

    private static func withLinuxStore<Result>(
        _ operation: (inout [String: String]) throws -> Result
    ) throws -> Result {
        linuxLock.lock()
        defer { linuxLock.unlock() }

        let fileURL = try linuxStoreURL()
        let manager = FileManager.default
        try manager.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        var values: [String: String]
        if manager.fileExists(atPath: fileURL.path) {
            do {
                values = try JSONDecoder().decode(
                    [String: String].self,
                    from: Data(contentsOf: fileURL)
                )
            } catch {
                throw AuthorizationCodeStoreError.storage(
                    "Could not read \(fileURL.path): \(error.localizedDescription)"
                )
            }
        } else {
            values = [:]
        }

        let previous = values
        let result = try operation(&values)
        if values != previous {
            do {
                let data = try JSONEncoder().encode(values)
                try data.write(to: fileURL, options: .atomic)
                guard chmod(fileURL.path, mode_t(0o600)) == 0 else {
                    throw POSIXError(.EACCES)
                }
            } catch {
                throw AuthorizationCodeStoreError.storage(
                    "Could not securely write \(fileURL.path): \(error.localizedDescription)"
                )
            }
        }
        return result
    }

    private static func linuxStoreURL() throws -> URL {
        let environment = ProcessInfo.processInfo.environment
        if let override = environment["DEWALT_SOUND_KIT_STATE_DIRECTORY"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
                .appendingPathComponent("authorization-codes.json")
        }
        if let stateHome = environment["XDG_STATE_HOME"], !stateHome.isEmpty {
            return URL(fileURLWithPath: stateHome, isDirectory: true)
                .appendingPathComponent("dewalt-sound-kit", isDirectory: true)
                .appendingPathComponent("authorization-codes.json")
        }
        if let home = environment["HOME"], !home.isEmpty {
            return URL(fileURLWithPath: home, isDirectory: true)
                .appendingPathComponent(".local/state/dewalt-sound-kit", isDirectory: true)
                .appendingPathComponent("authorization-codes.json")
        }
        throw AuthorizationCodeStoreError.storage(
            "Set HOME, XDG_STATE_HOME, or DEWALT_SOUND_KIT_STATE_DIRECTORY."
        )
    }
    #endif
}
