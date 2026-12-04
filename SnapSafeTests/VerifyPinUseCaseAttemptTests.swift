//
//  VerifyPinUseCaseAttemptTests.swift
//  SnapSafeTests
//

import XCTest
import Mockable
@testable import SnapSafe

private enum TestError: Error, Equatable {
    case transient
}

/// How `verifyPin` counts attempts: before the PIN is evaluated, once, and
/// consumed by a correct PIN. See docs/tla/FINDINGS.md.
@MainActor
final class VerifyPinUseCaseAttemptTests: XCTestCase {

    // MARK: - The attempt is counted before it is evaluated (docs/tla/FINDINGS.md, design decision 1)

    /// Records the order in which collaborators are called.
    private final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ event: String) { lock.lock(); items.append(event); lock.unlock() }
        var events: [String] { lock.lock(); defer { lock.unlock() }; return items }
    }

    private func makeUseCase(
        settings: SettingsDataSource,
        pinRepo: PinRepository,
        scheme: EncryptionScheme = PassThroughEncryptionScheme()
    ) -> (VerifyPinUseCase, AuthorizationRepository) {
        let passthrough = PassThroughEncryptionScheme()
        let authRepo = AuthorizationRepository(settings: settings, encryptionScheme: passthrough, clock: SystemClock())
        let imageRepo = SecureImageRepository(thumbnailCache: ThumbnailCache(), encryptionScheme: passthrough)
        let sut = VerifyPinUseCase(
            authRepository: authRepo,
            imageRepository: imageRepo,
            pinRepository: pinRepo,
            encryptionScheme: scheme,
            authorizePinUseCase: AuthorizePinUseCase(authRepository: authRepo, pinRepository: pinRepo)
        )
        return (sut, authRepo)
    }

    func test_verifyPin_countsTheAttemptBeforeEvaluatingThePin() async throws {
        // If the PIN is judged first, a kill between the judgement and the counter
        // write gives a free guess.
        let log = EventLog()

        let pinRepo = MockPinRepository()
        given(pinRepo).hasPoisonPillPin().willReturn(false)
        given(pinRepo).getHashedPin().willReturn(nil)
        given(pinRepo).verifySecurityPin(.any).willProduce { _ in
            log.add("evaluate")
            return false
        }

        let settings = MockSettingsDataSource()
        given(settings).getFailedPinAttempts().willReturn(0)
        given(settings).setLastFailedAttemptTimestamp(.any).willReturn()
        given(settings).incrementFailedPinAttempts().willProduce {
            log.add("count")
            return 1
        }

        let (sut, _) = makeUseCase(settings: settings, pinRepo: pinRepo)
        _ = await sut.verifyPin("0000")

        XCTAssertEqual(log.events, ["count", "evaluate"], "order of count/evaluate was \(log.events)")
    }

    func test_verifyPin_onInvalidPin_countsTheAttemptExactlyOnce() async throws {
        let pinRepo = MockPinRepository()
        given(pinRepo).hasPoisonPillPin().willReturn(false)
        given(pinRepo).getHashedPin().willReturn(nil)
        given(pinRepo).verifySecurityPin(.any).willReturn(false)

        let settings = MockSettingsDataSource()
        given(settings).getFailedPinAttempts().willReturn(3)
        given(settings).setLastFailedAttemptTimestamp(.any).willReturn()
        given(settings).incrementFailedPinAttempts().willReturn(4)

        let (sut, _) = makeUseCase(settings: settings, pinRepo: pinRepo)
        let result = await sut.verifyPin("0000")

        verify(settings).incrementFailedPinAttempts().called(.once)
        guard case .invalidPin(let count) = result else { return XCTFail("Expected .invalidPin, got \(result)") }
        XCTAssertEqual(count, 4, "result carries \(count), expected the reserved count 4")
    }

    func test_verifyPin_onCorrectPin_leavesTheCounterAtZero() async throws {
        // The reserved attempt is consumed by the success reset, not left behind.
        let pin = "1234"
        let hashedPin = HashedPin(hash: "h", salt: "s")
        let pinRepo = MockPinRepository()
        given(pinRepo).hasPoisonPillPin().willReturn(false)
        given(pinRepo).getHashedPin().willReturn(hashedPin)
        given(pinRepo).verifySecurityPin(.value(pin)).willReturn(true)

        let settings = UserDefaultsSettingsDataSource(userDefaults: .inMemoryForTesting())
        await settings.setFailedPinAttempts(4)
        let (sut, _) = makeUseCase(settings: settings, pinRepo: pinRepo)

        let result = await sut.verifyPin(pin)

        guard case .success = result else { return XCTFail("Expected .success, got \(result)") }
        let count = await settings.getFailedPinAttempts()
        XCTAssertEqual(count, 0, "counter after a correct PIN is \(count), expected 0")
    }

    func test_verifyPin_whenKeyDerivationFailsAfterCorrectPin_doesNotBurnAnAttempt() async throws {
        let pin = "1234"
        let hashedPin = HashedPin(hash: "h", salt: "s")
        let pinRepo = MockPinRepository()
        given(pinRepo).hasPoisonPillPin().willReturn(false)
        given(pinRepo).getHashedPin().willReturn(hashedPin)
        given(pinRepo).verifySecurityPin(.value(pin)).willReturn(true)

        let scheme = MockEncryptionScheme()
        given(scheme).deriveAndCacheKey(plainPin: .any, hashedPin: .any).willThrow(TestError.transient)

        let settings = UserDefaultsSettingsDataSource(userDefaults: .inMemoryForTesting())
        await settings.setFailedPinAttempts(2)
        let (sut, _) = makeUseCase(settings: settings, pinRepo: pinRepo, scheme: scheme)

        let result = await sut.verifyPin(pin)

        guard case .failure = result else { return XCTFail("Expected .failure, got \(result)") }
        let count = await settings.getFailedPinAttempts()
        XCTAssertEqual(count, 0, "a transient failure after a correct PIN left the counter at \(count), expected 0")
    }
}
