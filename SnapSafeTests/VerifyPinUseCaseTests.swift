//
//  VerifyPinUseCaseTests.swift
//  SnapSafeTests
//
//  Created by Claude on 9/11/25.
//

import XCTest
import FactoryKit
import Mockable
@testable import SnapSafe

private enum TestError: Error, Equatable {
    case transient
}

/// An encryption scheme with a real in-memory key cache, whose key derivation can
/// run a hook first. The hook stands in for something happening while the
/// (slow, Argon2-based) derivation is in flight, such as the session being locked.
private final class LockableKeyScheme: EncryptionScheme, @unchecked Sendable {
    nonisolated(unsafe) var onDerive: (() async -> Void)?
    nonisolated(unsafe) private(set) var keyIsCached = false

    func deriveAndCacheKey(plainPin: String, hashedPin: HashedPin) async throws {
        await onDerive?()
        keyIsCached = true
    }

    func evictKey() async { keyIsCached = false }

    func encryptToFile(plain: Data, targetFile: URL) async throws {}
    func encryptToFile(plain: Data, keyBytes: Data, targetFile: URL) async throws {}
    func encrypt(plain: Data, keyBytes: Data) async throws -> Data { plain }
    func encryptWithKeyAlias(plain: Data, keyAlias: String) async throws -> Data { plain }
    func decryptWithKeyAlias(encrypted: Data, keyAlias: String) async throws -> Data { encrypted }
    func decryptFile(_ encryptedFile: URL) async throws -> Data { Data() }
    func getDerivedKey() async throws -> Data { Data() }
    func deriveKey(plainPin: String, hashedPin: HashedPin) async throws -> Data { Data() }
    func createKey(plainPin: String, hashedPin: HashedPin) async throws {}
    func securityFailureReset() async { keyIsCached = false }
    func activatePoisonPill(oldPin: HashedPin?) {}
}

@MainActor
final class VerifyPinUseCaseTests: XCTestCase {

    func test_verifyPin_returnsRetryableFailure_whenKeyDerivationThrows() async throws {
        let pin = "1234"
        let hashedPin = HashedPin(hash: "h", salt: "s")

        let pinRepo = MockPinRepository()
        given(pinRepo).hasPoisonPillPin().willReturn(false)
        given(pinRepo).verifyPoisonPillPin(.value(pin)).willReturn(false)
        given(pinRepo).getHashedPin().willReturn(hashedPin)
        given(pinRepo).verifySecurityPin(.value(pin)).willReturn(true)

        let settings = MockSettingsDataSource()
        given(settings).getFailedPinAttempts().willReturn(0)
        given(settings).setFailedPinAttempts(.value(0)).willReturn()
        given(settings).setLastFailedAttemptTimestamp(.any).willReturn()
        given(settings).incrementFailedPinAttempts().willReturn(1)

        let throwingScheme = MockEncryptionScheme()
        given(throwingScheme)
            .deriveAndCacheKey(plainPin: .value(pin), hashedPin: .value(hashedPin))
            .willThrow(TestError.transient)

        let passthrough = PassThroughEncryptionScheme()
        let authRepo = AuthorizationRepository(
            settings: settings,
            encryptionScheme: passthrough,
            clock: SystemClock()
        )
        let imageRepo = SecureImageRepository(
            thumbnailCache: ThumbnailCache(),
            encryptionScheme: passthrough
        )
        let authorizePinUseCase = AuthorizePinUseCase(
            authRepository: authRepo,
            pinRepository: pinRepo
        )

        let sut = VerifyPinUseCase(
            authRepository: authRepo,
            imageRepository: imageRepo,
            pinRepository: pinRepo,
            encryptionScheme: throwingScheme,
            authorizePinUseCase: authorizePinUseCase,
            securityResetUseCase: WipeSpy().useCase
        )

        let result = await sut.verifyPin(pin)

        switch result {
        case .failure(let error):
            XCTAssertEqual(error as? TestError, .transient)
        case .success, .invalidPin, .lockedOut:
            XCTFail("Expected .failure(.transient), got \(result)")
        }
    }

    // MARK: - Session state after a correct PIN (docs/tla/FINDINGS.md, design decision 4)

    /// Builds a use case whose PIN is correct and whose key derivation either
    /// succeeds or throws, and returns it with the repository that owns the session flag.
    private struct Harness {
        let sut: VerifyPinUseCase
        let authRepo: AuthorizationRepository
        let pinRepo: MockPinRepository
        let settings: MockSettingsDataSource
        let scheme: MockEncryptionScheme
        let wipe: WipeSpy
    }

    private func makeCorrectPinUseCase(
        pin: String,
        derivationThrows: Bool,
        persistedFailedAttempts: Int = 0,
        scheme customScheme: EncryptionScheme? = nil
    ) -> Harness {
        let hashedPin = HashedPin(hash: "h", salt: "s")

        let pinRepo = MockPinRepository()
        given(pinRepo).hasPoisonPillPin().willReturn(false)
        given(pinRepo).getHashedPin().willReturn(hashedPin)
        given(pinRepo).verifySecurityPin(.value(pin)).willReturn(true)

        let settings = MockSettingsDataSource()
        given(settings).getFailedPinAttempts().willReturn(persistedFailedAttempts)
        given(settings).setFailedPinAttempts(.value(0)).willReturn()
        given(settings).setLastFailedAttemptTimestamp(.any).willReturn()
        given(settings).incrementFailedPinAttempts().willReturn(persistedFailedAttempts + 1)

        let scheme = MockEncryptionScheme()
        if derivationThrows {
            given(scheme)
                .deriveAndCacheKey(plainPin: .value(pin), hashedPin: .value(hashedPin))
                .willThrow(TestError.transient)
        } else {
            given(scheme)
                .deriveAndCacheKey(plainPin: .value(pin), hashedPin: .value(hashedPin))
                .willReturn()
        }

        let passthrough = PassThroughEncryptionScheme()
        let authRepo = AuthorizationRepository(
            settings: settings,
            encryptionScheme: passthrough,
            clock: SystemClock()
        )
        let imageRepo = SecureImageRepository(
            thumbnailCache: ThumbnailCache(),
            encryptionScheme: passthrough
        )
        let wipe = WipeSpy()
        let sut = VerifyPinUseCase(
            authRepository: authRepo,
            imageRepository: imageRepo,
            pinRepository: pinRepo,
            encryptionScheme: customScheme ?? scheme,
            authorizePinUseCase: AuthorizePinUseCase(authRepository: authRepo, pinRepository: pinRepo),
            securityResetUseCase: wipe.useCase
        )
        return Harness(sut: sut, authRepo: authRepo, pinRepo: pinRepo, settings: settings, scheme: scheme, wipe: wipe)
    }

    private func currentlyAuthorized(_ authRepo: AuthorizationRepository) -> Bool? {
        var value: Bool?
        let subscription = authRepo.isAuthorized.sink { value = $0 }
        subscription.cancel()
        return value
    }

    func test_verifyPin_whenKeyDerivationFails_leavesSessionUnauthorized() async throws {
        // Otherwise the app reacts to "authorized" and navigates in while the
        // sheet reports a retryable error, with no key to decrypt anything.
        let harness = makeCorrectPinUseCase(pin: "1234", derivationThrows: true)
        let (sut, authRepo) = (harness.sut, harness.authRepo)

        let result = await sut.verifyPin("1234")

        guard case .failure = result else { return XCTFail("Expected .failure, got \(result)") }
        XCTAssertEqual(currentlyAuthorized(authRepo), false)
    }

    func test_verifyPin_whenKeyDerivationSucceeds_authorizesSession() async throws {
        let harness = makeCorrectPinUseCase(pin: "1234", derivationThrows: false)
        let (sut, authRepo) = (harness.sut, harness.authRepo)

        let result = await sut.verifyPin("1234")

        guard case .success = result else { return XCTFail("Expected .success, got \(result)") }
        XCTAssertEqual(currentlyAuthorized(authRepo), true)
    }

    // MARK: - Session locked while the key is being derived (docs/tla/FINDINGS.md, design decision 4)

    func test_verifyPin_whenSessionIsLockedDuringKeyDerivation_doesNotLeaveTheKeyCached() async throws {
        // The session is authorized before the key is derived. If it is locked
        // meanwhile (app backgrounded), invalidateSession() evicts a key that is
        // not cached yet, and the derivation then caches it behind the lock screen.
        let scheme = LockableKeyScheme()
        let harness = makeCorrectPinUseCase(pin: "1234", derivationThrows: false, scheme: scheme)
        scheme.onDerive = { [authRepo = harness.authRepo] in await authRepo.revokeAuthorization() }

        let result = await harness.sut.verifyPin("1234")

        guard case .failure = result else { return XCTFail("Expected .failure, got \(result)") }
        XCTAssertEqual(currentlyAuthorized(harness.authRepo), false)
        XCTAssertFalse(scheme.keyIsCached, "no decryption key may stay in memory behind the lock screen")
    }

    func test_verifyPin_whenSessionStaysAuthorizedDuringKeyDerivation_keepsTheKey() async throws {
        let scheme = LockableKeyScheme()
        let harness = makeCorrectPinUseCase(pin: "1234", derivationThrows: false, scheme: scheme)

        let result = await harness.sut.verifyPin("1234")

        guard case .success = result else { return XCTFail("Expected .success, got \(result)") }
        XCTAssertEqual(currentlyAuthorized(harness.authRepo), true)
        XCTAssertTrue(scheme.keyIsCached)
    }

    // MARK: - Lockout is enforced where the PIN is checked (docs/tla/FINDINGS.md, design decision 2)

    func test_verifyPin_atAttemptLimit_refusesEvenTheCorrectPin_withoutEvaluatingAnything() async throws {
        // A wipe is due (or running). A correct guess in that window must not
        // unlock, must not reset the counter that says the wipe is due, and must
        // not even be compared with the stored PIN.
        let limit = AuthorizationRepository.MAX_FAILED_ATTEMPTS
        let harness = makeCorrectPinUseCase(pin: "1234", derivationThrows: false, persistedFailedAttempts: limit)

        let result = await harness.sut.verifyPin("1234")

        guard case .lockedOut = result else { return XCTFail("Expected .lockedOut, got \(result)") }
        await harness.wipe.waitUntilStarted()
        XCTAssertEqual(harness.wipe.started, 1, "wipe started \(harness.wipe.started) times, expected exactly once")
        XCTAssertEqual(currentlyAuthorized(harness.authRepo), false)
        verify(harness.pinRepo).verifySecurityPin(.any).called(.never)
        verify(harness.pinRepo).hasPoisonPillPin().called(.never)
        verify(harness.scheme).deriveAndCacheKey(plainPin: .any, hashedPin: .any).called(.never)
        verify(harness.settings).setFailedPinAttempts(.any).called(.never)
        verify(harness.settings).incrementFailedPinAttempts().called(.never)
    }

    func test_verifyPin_aboveAttemptLimit_isAlsoRefused() async throws {
        let over = AuthorizationRepository.MAX_FAILED_ATTEMPTS + 3
        let harness = makeCorrectPinUseCase(pin: "1234", derivationThrows: false, persistedFailedAttempts: over)

        let result = await harness.sut.verifyPin("1234")

        guard case .lockedOut = result else { return XCTFail("Expected .lockedOut, got \(result)") }
        verify(harness.pinRepo).verifySecurityPin(.any).called(.never)
    }

    func test_verifyPin_oneBelowAttemptLimit_stillEvaluatesNormally() async throws {
        let harness = makeCorrectPinUseCase(
            pin: "1234",
            derivationThrows: false,
            persistedFailedAttempts: AuthorizationRepository.MAX_FAILED_ATTEMPTS - 1
        )

        let result = await harness.sut.verifyPin("1234")

        guard case .success = result else { return XCTFail("Expected .success, got \(result)") }
        XCTAssertEqual(currentlyAuthorized(harness.authRepo), true)
        XCTAssertEqual(harness.wipe.started, 0, "a correct PIN below the limit started \(harness.wipe.started) wipes")
    }

    func test_verifyPin_wrongPinThatSpendsTheBudget_startsTheWipeOnce_andReportsLockedOut() async throws {
        let limit = AuthorizationRepository.MAX_FAILED_ATTEMPTS
        // The stored PIN is "1234"; the guess "0000" is wrong and is the last allowed attempt.
        let harness = makeCorrectPinUseCase(pin: "1234", derivationThrows: false, persistedFailedAttempts: limit - 1)
        given(harness.pinRepo).verifySecurityPin(.value("0000")).willReturn(false)

        let result = await harness.sut.verifyPin("0000")

        guard case .lockedOut = result else { return XCTFail("Expected .lockedOut, got \(result)") }
        await harness.wipe.waitUntilStarted()
        XCTAssertEqual(harness.wipe.started, 1, "wipe started \(harness.wipe.started) times, expected exactly once")
    }

    func test_verifyPin_wrongPinBelowTheLimit_doesNotStartAWipe() async throws {
        let harness = makeCorrectPinUseCase(pin: "1234", derivationThrows: false, persistedFailedAttempts: 0)
        given(harness.pinRepo).verifySecurityPin(.value("0000")).willReturn(false)

        let result = await harness.sut.verifyPin("0000")

        guard case .invalidPin = result else { return XCTFail("Expected .invalidPin, got \(result)") }
        XCTAssertEqual(harness.wipe.started, 0, "a wrong PIN below the limit started \(harness.wipe.started) wipes")
    }

    func test_verifyPin_refusedAttemptWhileAWipeIsRunning_doesNotStartASecondWipe() async throws {
        let limit = AuthorizationRepository.MAX_FAILED_ATTEMPTS
        let harness = makeCorrectPinUseCase(pin: "1234", derivationThrows: false, persistedFailedAttempts: limit)
        let held = WipeSpy(held: true)
        let sut = VerifyPinUseCase(
            authRepository: harness.authRepo,
            imageRepository: SecureImageRepository(thumbnailCache: ThumbnailCache(), encryptionScheme: PassThroughEncryptionScheme()),
            pinRepository: harness.pinRepo,
            encryptionScheme: harness.scheme,
            authorizePinUseCase: AuthorizePinUseCase(authRepository: harness.authRepo, pinRepository: harness.pinRepo),
            securityResetUseCase: held.useCase
        )

        _ = await sut.verifyPin("1234")
        await held.waitUntilStarted()
        _ = await sut.verifyPin("1234")
        _ = await sut.verifyPin("1234")
        held.release()

        XCTAssertEqual(held.started, 1, "wipe started \(held.started) times while one was in flight, expected 1")
        XCTAssertEqual(held.peakConcurrency, 1, "peak concurrent wipes was \(held.peakConcurrency), expected 1")
    }

    func test_verifyPin_onInvalidPin_incrementsCounterExactlyOnce_andReturnsNewCount() async throws {
        // M1: the failed-attempt counter must have a single writer (the
        // repository, via incrementFailedAttempts). The use case returns the
        // authoritative new count so the view model never writes it a second
        // time from stale local state.
        let pin = "1234"

        let pinRepo = MockPinRepository()
        given(pinRepo).hasPoisonPillPin().willReturn(false)
        given(pinRepo).verifyPoisonPillPin(.value(pin)).willReturn(false)
        given(pinRepo).getHashedPin().willReturn(nil)
        given(pinRepo).verifySecurityPin(.value(pin)).willReturn(false)

        // Real settings-backed repository so the persisted counter is the
        // single source of truth.
        let settings = UserDefaultsSettingsDataSource(userDefaults: .inMemoryForTesting())
        let passthrough = PassThroughEncryptionScheme()
        let authRepo = AuthorizationRepository(
            settings: settings,
            encryptionScheme: passthrough,
            clock: SystemClock()
        )
        let imageRepo = SecureImageRepository(
            thumbnailCache: ThumbnailCache(),
            encryptionScheme: passthrough
        )
        let authorizePinUseCase = AuthorizePinUseCase(
            authRepository: authRepo,
            pinRepository: pinRepo
        )

        let sut = VerifyPinUseCase(
            authRepository: authRepo,
            imageRepository: imageRepo,
            pinRepository: pinRepo,
            encryptionScheme: passthrough,
            authorizePinUseCase: authorizePinUseCase,
            securityResetUseCase: WipeSpy().useCase
        )

        let result = await sut.verifyPin(pin)

        // Persisted counter incremented exactly once (0 -> 1).
        let persisted = await settings.getFailedPinAttempts()
        XCTAssertEqual(persisted, 1, "Invalid PIN must increment the counter exactly once")

        // Result carries the authoritative new count, sourced from the single
        // increment — the caller must not derive it from stale local state.
        guard case .invalidPin(let count) = result else {
            return XCTFail("Expected .invalidPin, got \(result)")
        }
        XCTAssertEqual(count, 1, "Result must carry the post-increment count")
    }

    func test_verifyPin_doesNotInvokePoisonPillVerify_whenNoPoisonPillIsSet() async throws {
        // H5: when hasPoisonPillPin() is false, verifyPoisonPillPin must be
        // short-circuited so we don't run a second Argon2 verification per
        // attempt and don't leak a timing oracle about poison-pill presence.
        let pin = "1234"
        let hashedPin = HashedPin(hash: "h", salt: "s")

        let pinRepo = MockPinRepository()
        given(pinRepo).hasPoisonPillPin().willReturn(false)
        given(pinRepo).verifyPoisonPillPin(.value(pin)).willReturn(false)
        given(pinRepo).getHashedPin().willReturn(hashedPin)
        given(pinRepo).verifySecurityPin(.value(pin)).willReturn(true)

        let settings = MockSettingsDataSource()
        given(settings).getFailedPinAttempts().willReturn(0)
        given(settings).setFailedPinAttempts(.value(0)).willReturn()
        given(settings).setLastFailedAttemptTimestamp(.any).willReturn()
        given(settings).incrementFailedPinAttempts().willReturn(1)

        let scheme = MockEncryptionScheme()
        given(scheme)
            .deriveAndCacheKey(plainPin: .value(pin), hashedPin: .value(hashedPin))
            .willReturn()

        let passthrough = PassThroughEncryptionScheme()
        let authRepo = AuthorizationRepository(
            settings: settings,
            encryptionScheme: passthrough,
            clock: SystemClock()
        )
        let imageRepo = SecureImageRepository(
            thumbnailCache: ThumbnailCache(),
            encryptionScheme: passthrough
        )
        let authorizePinUseCase = AuthorizePinUseCase(
            authRepository: authRepo,
            pinRepository: pinRepo
        )

        let sut = VerifyPinUseCase(
            authRepository: authRepo,
            imageRepository: imageRepo,
            pinRepository: pinRepo,
            encryptionScheme: scheme,
            authorizePinUseCase: authorizePinUseCase,
            securityResetUseCase: WipeSpy().useCase
        )

        _ = await sut.verifyPin(pin)

        verify(pinRepo).hasPoisonPillPin().called(.once)
        verify(pinRepo).verifyPoisonPillPin(.value(pin)).called(.never)
    }

    func testVerifyPinUseCaseCreation() throws {
        // Test that the use case can be created with all dependencies
        // This is a basic smoke test to ensure the class is properly structured

        let authManager = AuthorizationRepository(
            settings: UserDefaultsSettingsDataSource(),
            encryptionScheme: PassThroughEncryptionScheme(),
            clock: SystemClock()
        )

        let imageManager = SecureImageRepository(
            thumbnailCache: ThumbnailCache(),
            encryptionScheme: PassThroughEncryptionScheme()
        )

        let pinRepository = PinRepositoryImpl(
            dataSource: UserDefaultsSettingsDataSource(),
            encryptionScheme: PassThroughEncryptionScheme(),
            deviceInfo: DeviceInfoDataSourceImpl(),
            pinCrypto: PinCryptoImpl()
        )

        let authorizePinUseCase = AuthorizePinUseCase(
            authRepository: authManager,
            pinRepository: pinRepository
        )

        let verifyPinUseCase = VerifyPinUseCase(
            authRepository: authManager,
            imageRepository: imageManager,
            pinRepository: pinRepository,
            encryptionScheme: PassThroughEncryptionScheme(),
            authorizePinUseCase: authorizePinUseCase,
            securityResetUseCase: WipeSpy().useCase
        )

        XCTAssertNotNil(verifyPinUseCase)
    }

    func testVerifyPinUseCaseIntegrationWithDI() throws {
        // Test that the use case can be created via dependency injection
        let verifyPinUseCase = Container.shared.verifyPinUseCase()
        XCTAssertNotNil(verifyPinUseCase)
    }
}
