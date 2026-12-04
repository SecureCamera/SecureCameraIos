//
//  SecurityResetUseCase.swift
//  SnapSafe
//
//  Created by Adam Brown on 9/8/25.
//

import Foundation
import Logging

final class SecurityResetUseCase: @unchecked Sendable {
    /// Delete any stranded unencrypted .mov files left from interrupted recordings.
    /// Call this on app startup to ensure no plaintext video data persists.
    static func cleanupStrandedTempVideos() {
        let appSupportPath = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let videosDir = appSupportPath.appendingPathComponent("videos")

        guard FileManager.default.fileExists(atPath: videosDir.path) else { return }

        do {
            let files = try FileManager.default.contentsOfDirectory(at: videosDir, includingPropertiesForKeys: nil)
            let movFiles = files.filter { $0.pathExtension.lowercased() == "mov" }
            for file in movFiles {
                try FileManager.default.removeItem(at: file)
                Logger.security.info("Deleted stranded temp video", metadata: [
                    "file": .string(file.lastPathComponent)
                ])
            }
        } catch {
            Logger.security.error("Failed to clean up temp videos", metadata: [
                "error": .string(error.localizedDescription)
            ])
        }
    }
    
    private let steps: SecurityWipeSteps
    private let lock = NSLock()
    private var inFlight: Task<Void, Never>?

    init(
        authManager: AuthorizationRepository,
        imageRepository: SecureImageRepository,
        encryptionScheme: EncryptionScheme
    ) {
        self.steps = SecurityWipeSteps(
            destroyKeys: { await encryptionScheme.securityFailureReset() },
            deleteMedia: { await imageRepository.securityFailureReset() },
            eraseSettings: { await authManager.securityFailureReset() }
        )
    }

    /// Test seam: supply the wipe stages directly.
    init(steps: SecurityWipeSteps) {
        self.steps = steps
    }

    /// Wipes everything. The order matters because the process can be killed at
    /// any point: keys go first so that anything left on disk is already
    /// unrecoverable, and the PIN record and failed-attempt counter go last
    /// because they are the state a later launch would use to notice an
    /// unfinished wipe.
    func reset() async {
        await startReset().value
    }

    /// Starts the wipe without waiting for it, and returns the running task.
    /// Only one wipe runs at a time: while one is in flight, further calls join
    /// it instead of starting a second. A refused PIN attempt at the limit, a
    /// second wipe request and the settings button can therefore all ask for a
    /// wipe without the stages ever running concurrently.
    @discardableResult
    func startReset() -> Task<Void, Never> {
        lock.lock()
        defer { lock.unlock() }
        if let inFlight { return inFlight }
        let task = Task { [steps] in
            await steps.destroyKeys()
            await steps.deleteMedia()
            await steps.eraseSettings()
            Logger.security.info("Security Reset Complete!")
            self.finishReset()
        }
        inFlight = task
        return task
    }

    private func finishReset() {
        lock.lock()
        inFlight = nil
        lock.unlock()
    }
}
