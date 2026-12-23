//
//  KnownRadioStore.swift
//  dewalt-sound-kit
//

import Foundation

/// Stores the platform transport identifier of the last radio that completed authorization.
/// The authorization code itself remains in the platform credential store.
struct KnownRadioStore {

    private static let key = "com.novem.DeWaltSound.lastAuthorizedPeripheral"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func radioID() -> UUID? {
        guard let value = defaults.string(forKey: Self.key) else { return nil }
        return UUID(uuidString: value)
    }

    func save(_ radioID: UUID) {
        defaults.set(radioID.uuidString, forKey: Self.key)
        #if os(Linux)
        // The headless service can exit before Foundation flushes its defaults.
        defaults.synchronize()
        #endif
    }
}
