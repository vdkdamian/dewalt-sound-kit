//
//  AuthorizationCodeStoreError.swift
//  dewalt-radio-kit
//
//  Created by Damian Van de Kauter on 13/10/2026.
//

import Foundation

public enum AuthorizationCodeStoreError: Error {
    
    case keychain(OSStatus)
}

extension AuthorizationCodeStoreError: LocalizedError {
    
    public var errorDescription: String? {
        switch self {
        case let .keychain(status):
            "Keychain operation failed (status \(status))."
        }
    }
}
