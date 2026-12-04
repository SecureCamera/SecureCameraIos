//
//  FailedAttemptDurabilityTests.swift
//  SnapSafe
//

import Foundation
import XCTest
@testable import SnapSafe

/// The failed-attempt counter is the lockout budget. If it is only in memory (or
/// queued for writing) when the PIN is evaluated, killing the process in that
/// window gives a free guess (docs/tla/FINDINGS.md, design decision 1). So the increment
/// must be on disk before it returns.
final class FailedAttemptDurabilityTests: XCTestCase {

    private var fileURL: URL!

    override func setUp() async throws {
        try await super.setUp()
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("durability-settings-\(UUID().uuidString).json")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: fileURL)
        try await super.tearDown()
    }

    private func counterOnDisk() throws -> Int? {
        let data = try Data(contentsOf: fileURL)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return object?["failedPinAttempts"] as? Int
    }

    func test_incrementFailedPinAttempts_isOnDiskBeforeItReturns() async throws {
        let store = FileBasedSettingsDataSource(fileURL: fileURL)

        // Repeated so a write that merely races the return is caught reliably.
        for expected in 1...25 {
            let returned = await store.incrementFailedPinAttempts()
            let onDisk = try counterOnDisk()
            XCTAssertEqual(returned, expected, "increment returned \(returned), expected \(expected)")
            XCTAssertEqual(
                onDisk, expected,
                "counter on disk is \(String(describing: onDisk)) right after increment #\(expected) returned"
            )
        }
    }

    func test_incrementedCounter_survivesReopeningTheFile() async throws {
        let store = FileBasedSettingsDataSource(fileURL: fileURL)
        _ = await store.incrementFailedPinAttempts()
        _ = await store.incrementFailedPinAttempts()

        // A new instance stands in for the app starting again after a kill.
        let reopened = FileBasedSettingsDataSource(fileURL: fileURL)
        let count = await reopened.getFailedPinAttempts()
        XCTAssertEqual(count, 2, "counter after reopening is \(count), expected 2")
    }
}
