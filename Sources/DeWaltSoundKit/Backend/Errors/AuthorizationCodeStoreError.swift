//
//  AuthorizationCodeStoreError.swift
//  dewalt-sound-kit
//
//  Created by Damian Van de Kauter on 13/10/2026.
//

import Foundation

#if canImport(Security)
import Security
#endif

public enum AuthorizationCodeStoreError: Error {
    #if canImport(Security)
    case keychain(OSStatus)
    #endif
    case storage(String)
}

extension AuthorizationCodeStoreError: LocalizedError {
    
    public var errorDescription: String? {
        switch self {
        #if canImport(Security)
        case let .keychain(status):
            "Keychain operation failed (status \(status))."
        #endif
        case let .storage(message):
            "Authorization storage failed: \(message)"
        }
    }
}
