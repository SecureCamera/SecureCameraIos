//
//  VerifyPinUseCase.swift
//  SnapSafe
//
//  Created by Claude on 9/11/25.
//

import Foundation
import Logging

/// Outcome of a PIN verification attempt.
///
/// `failure` is reserved for transient, retryable errors (e.g. I/O while reading
/// the wrapped DEK, or `errSecInteractionNotAllowed` if the device locks mid-flow).
/// It is intentionally distinct from `invalidPin` so the UI can offer a retry
/// without burning a failed-attempt against the user.
enum PinVerificationResult: Sendable {
    case success
    /// The PIN did not match. Carries the authoritative post-increment failed
    /// attempt count from the repository (the single writer), so the caller
    /// never re-derives or re-writes it from stale local state (M1).
    case invalidPin(failedAttempts: Int)
    /// The failed-attempt budget is spent. The wipe has been started (or is
    /// already running) by the use case; the caller only reflects the state.
    case lockedOut
    case failure(Error)
}

final class VerifyPinUseCase: @unchecked Sendable {
    private let authRepo: AuthorizationRepository
    private let imageRepo: SecureImageRepository
    private let pinRepository: PinRepository
    private let encryptionScheme: EncryptionScheme
    private let authorizePinUseCase: AuthorizePinUseCase
    private let securityResetUseCase: SecurityResetUseCase
    
    init(
        authRepository: AuthorizationRepository,
        imageRepository: SecureImageRepository,
        pinRepository: PinRepository,
        encryptionScheme: EncryptionScheme,
        authorizePinUseCase: AuthorizePinUseCase,
        securityResetUseCase: SecurityResetUseCase
    ) {
        self.authRepo = authRepository
        self.imageRepo = imageRepository
        self.pinRepository = pinRepository
        self.encryptionScheme = encryptionScheme
        self.authorizePinUseCase = authorizePinUseCase
        self.securityResetUseCase = securityResetUseCase
    }
    
    /// Verifies a PIN and handles poison pill activation if detected.
    /// - Parameter pin: The PIN to verify.
    /// - Returns: `.success` when the PIN is correct and the key is derived and cached,
    ///   `.invalidPin` when the PIN does not match, or `.failure(error)` when a
    ///   transient/retryable error occurs (e.g. key derivation I/O or hardware
    ///   transient failure). Callers should surface `.failure` as a retryable error
    ///   without counting it as a failed attempt.
    func verifyPin(_ pin: String) async -> PinVerificationResult {
        // Enforce the lockout where the PIN is checked, from the persisted
        // counter (level-triggered), not only from the UI's reaction to the
        // attempt that crossed the limit. Once the limit is reached a wipe is
        // due or running, and a correct guess in that window must neither
        // unlock nor reset the counter that says the wipe is due. The wipe is
        // (re)started here, which also finishes one that was interrupted; a wipe
        // already in flight is joined, not duplicated. Nothing is evaluated: not
        // the poison pill, not the PIN.
        let persistedAttempts = await authRepo.getFailedAttempts()
        let limit = await AuthorizationRepository.MAX_FAILED_ATTEMPTS
        if persistedAttempts >= limit {
            Logger.security.critical("PIN verification refused: failed-attempt limit already reached", metadata: [
                "attemptCount": .stringConvertible(persistedAttempts)
            ])
            securityResetUseCase.startReset()
            return .lockedOut
        }

        // Count this attempt before evaluating the PIN, and wait until the count
        // is on disk. Evaluating first and counting afterwards lets a process
        // kill in between give a free guess (the guess is judged but never
        // counted). A correct PIN consumes the reservation: authorizePin resets
        // the counter, and key derivation happens after that, so a transient
        // failure later does not leave an attempt burned.
        let attemptNumber = await authRepo.incrementFailedAttempts()

        // Check for poison pill PIN first. Short-circuit on hasPoisonPillPin
        // so we don't run a second Argon2 verification each attempt and don't
        // leak a timing oracle revealing whether a poison pill is configured.
        if await pinRepository.hasPoisonPillPin(),
           await pinRepository.verifyPoisonPillPin(pin) {
            Logger.security.warning("Poison pill PIN detected - activating poison pill mode")

            // Order matters. Everything that can fail is done first, while no
            // real data has been touched. Only then is real data destroyed, and
            // the last step (making the pill PIN the active PIN) is a plain
            // settings write that cannot fail. If the order were destroy-then-swap,
            // a failing swap would leave the real data gone and the app saying
            // "Invalid PIN", which reveals that the pill fired.
            let oldHashedPin = await pinRepository.getHashedPin()

            if let activation = await pinRepository.preparePoisonPillActivation() {
                encryptionScheme.activatePoisonPill(oldPin: oldHashedPin)
                await imageRepo.activatePoisonPill()
                await pinRepository.commitPoisonPillActivation(activation)
            } else {
                Logger.security.error("Poison pill could not be prepared: nothing was deleted")
            }

            Logger.security.info("Poison pill handling finished")
        }

        // Attempt regular PIN authorization
        let hashedPin = await authorizePinUseCase.authorizePin(pin)
        guard let hashedPin else {
            // The attempt was already counted above. Return that authoritative
            // count so the caller never writes it a second time (M1).
            Logger.security.warning("PIN verification failed - invalid PIN provided")
            if attemptNumber >= limit {
                Logger.security.critical("Maximum failed PIN attempts reached, starting security reset", metadata: [
                    "attemptCount": .stringConvertible(attemptNumber)
                ])
                securityResetUseCase.startReset()
                return .lockedOut
            }
            return .invalidPin(failedAttempts: attemptNumber)
        }

        do {
            try await encryptionScheme.deriveAndCacheKey(plainPin: pin, hashedPin: hashedPin)
        } catch {
            Logger.security.error("Key derivation failed after valid PIN", metadata: [
                "error": .string(String(describing: error))
            ])
            // authorizePin() already marked the session authorized. Without a
            // key that state is false: the app would navigate in and have
            // nothing to decrypt with. Undo it so the retryable error is the
            // only visible outcome.
            await authRepo.revokeAuthorization()
            return .failure(error)
        }

        // Key derivation is slow, and the session was authorized before it
        // started. If the session was locked meanwhile (e.g. the app was
        // backgrounded), invalidateSession() evicted a key that was not cached
        // yet, and the derivation above has just cached it behind the lock
        // screen. Check again now and evict it. A lock that lands after this
        // point evicts the key itself.
        if !(await authRepo.isSessionAuthorized) {
            Logger.security.warning("Session was locked during key derivation: evicting the freshly cached key")
            await encryptionScheme.evictKey()
            return .failure(CancellationError())
        }

        Logger.security.info("PIN verification successful")
        return .success
    }
}
