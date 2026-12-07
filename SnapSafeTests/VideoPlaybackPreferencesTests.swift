//
//  VideoPlaybackPreferencesTests.swift
//  SnapSafe
//

import XCTest
@testable import SnapSafe

/// Guards the auto-play preference against the settings toggle and the
/// player disagreeing about the default for users who never touched it.
final class VideoPlaybackPreferencesTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "VideoPlaybackPreferencesTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testAutoPlayIsEnabledWhenNeverConfigured() {
        // Regression: Settings shows the toggle as On by default, so the
        // player must auto-play when the key has never been written.
        XCTAssertNil(defaults.object(forKey: VideoPlaybackPreferences.autoPlayKey))
        XCTAssertTrue(VideoPlaybackPreferences.isAutoPlayEnabled(in: defaults))
    }

    func testAutoPlayDefaultMatchesSettingsToggleDefault() {
        XCTAssertTrue(VideoPlaybackPreferences.autoPlayDefault)
    }

    func testAutoPlayHonoursExplicitFalse() {
        defaults.set(false, forKey: VideoPlaybackPreferences.autoPlayKey)
        XCTAssertFalse(VideoPlaybackPreferences.isAutoPlayEnabled(in: defaults))
    }

    func testAutoPlayHonoursExplicitTrue() {
        defaults.set(true, forKey: VideoPlaybackPreferences.autoPlayKey)
        XCTAssertTrue(VideoPlaybackPreferences.isAutoPlayEnabled(in: defaults))
    }

    func testMutedDefaultsToFalseWhenNeverSet() {
        XCTAssertFalse(VideoPlaybackPreferences.isMuted(in: defaults))
    }

    func testMutedPersistsAcrossReads() {
        VideoPlaybackPreferences.setMuted(true, in: defaults)
        XCTAssertTrue(VideoPlaybackPreferences.isMuted(in: defaults))
        VideoPlaybackPreferences.setMuted(false, in: defaults)
        XCTAssertFalse(VideoPlaybackPreferences.isMuted(in: defaults))
    }
}
