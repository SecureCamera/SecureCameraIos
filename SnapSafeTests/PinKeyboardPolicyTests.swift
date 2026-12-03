//
//  PinKeyboardPolicyTests.swift
//  SnapSafe
//

import XCTest
@testable import SnapSafe

/// The unlock screen picks its keyboard from a stored flag, never from the PIN
/// itself. These tests cover how that flag is written when a PIN is created.
final class PinKeyboardPolicyTests: XCTestCase {

    private var settings: SettingsDataSource!

    override func setUp() async throws {
        try await super.setUp()
        settings = UserDefaultsSettingsDataSource(
            userDefaults: UserDefaults.inMemoryForTesting(),
            sanitizeFileNameDefault: Defaults.sanitizeFileName,
            sanitizeMetadataDefault: Defaults.sanitizeMetadata
        )
    }

    func testAllLetterPinEnablesAlphanumericKeyboard() async {
        await PinKeyboardPolicy.recordPinType(for: "abcdef", in: settings)
        let enabled = await settings.getAlphanumericPinEnabled()
        XCTAssertTrue(enabled)
    }

    func testMixedPinEnablesAlphanumericKeyboard() async {
        await PinKeyboardPolicy.recordPinType(for: "a1b2c3", in: settings)
        let enabled = await settings.getAlphanumericPinEnabled()
        XCTAssertTrue(enabled)
    }

    func testNumericPinLeavesNumericKeyboard() async {
        await PinKeyboardPolicy.recordPinType(for: "804913", in: settings)
        let enabled = await settings.getAlphanumericPinEnabled()
        XCTAssertFalse(enabled)
    }

    func testNumericPinNeverDowngradesAnAlphanumericSetup() async {
        // e.g. a numeric poison-pill PIN created after an alphanumeric app PIN:
        // the unlock screen must still offer letters for the app PIN.
        await PinKeyboardPolicy.recordPinType(for: "letters", in: settings)
        await PinKeyboardPolicy.recordPinType(for: "804913", in: settings)
        let enabled = await settings.getAlphanumericPinEnabled()
        XCTAssertTrue(enabled)
    }

    func testContainsLetterIsUnicodeAware() {
        XCTAssertTrue(PinKeyboardPolicy.containsLetter("12é4"))
        XCTAssertFalse(PinKeyboardPolicy.containsLetter("1234"))
        XCTAssertFalse(PinKeyboardPolicy.containsLetter(""))
    }
}
