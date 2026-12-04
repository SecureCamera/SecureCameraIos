//
//  SecurityWipeSteps.swift
//  SnapSafe
//

import Foundation

/// The independent stages of a security wipe, in the roles they play.
///
/// `SecurityResetUseCase` decides the order. Keeping the stages as closures lets
/// tests record that order without the real keychain, files or settings.
struct SecurityWipeSteps {
    /// Destroys key material (hardware keys and DEKs). After this, any data left
    /// on disk can no longer be decrypted.
    let destroyKeys: () async -> Void
    /// Deletes photos, videos, thumbnails and their caches.
    let deleteMedia: () async -> Void
    /// Erases the PIN record, failed-attempt counter and intro state.
    let eraseSettings: () async -> Void
}
