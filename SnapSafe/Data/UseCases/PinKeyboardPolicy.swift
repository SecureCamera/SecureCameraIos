//
//  PinKeyboardPolicy.swift
//  SnapSafe
//

import Foundation

/// Decides which keyboard the unlock screen shows.
///
/// The unlock screen never inspects a PIN. Instead, the PIN type is recorded
/// once, when a PIN is created (the only moment the plaintext is available),
/// into the persisted `alphanumericPinEnabled` setting, which unlock reads.
enum PinKeyboardPolicy {

    /// Whether `pin` contains at least one letter.
    static func containsLetter(_ pin: String) -> Bool {
        pin.contains(where: \.isLetter)
    }

    /// Persists that the full keyboard is needed if `pin` contains letters.
    ///
    /// Only ever turns the flag on: the app PIN and the poison-pill PIN share
    /// one unlock field, so a numeric PIN must not hide letters needed by the other.
    static func recordPinType(for pin: String, in settings: SettingsDataSource) async {
        guard containsLetter(pin) else { return }
        await settings.setAlphanumericPinEnabled(true)
    }
}
