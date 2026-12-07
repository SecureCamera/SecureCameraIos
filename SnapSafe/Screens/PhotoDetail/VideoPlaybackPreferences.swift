//
//  VideoPlaybackPreferences.swift
//  SnapSafe
//

import Foundation

/// Single source of truth for video playback preferences (auto-play and mute),
/// shared by the Settings toggle and the video player so their defaults cannot
/// drift apart.
enum VideoPlaybackPreferences {
    /// `UserDefaults` / `@AppStorage` key for the auto-play toggle.
    static let autoPlayKey = "autoPlayVideos"

    /// Value used until the user changes the toggle.
    static let autoPlayDefault = true

    /// Whether videos should start playing when their page appears.
    static func isAutoPlayEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: autoPlayKey) as? Bool ?? autoPlayDefault
    }

    /// `UserDefaults` key for the mute state shared by every video.
    static let mutedKey = "videoPlaybackMuted"

    /// Value used until the user mutes a video.
    static let mutedDefault = false

    /// Whether videos should play muted. Persisted so the choice applies to every
    /// video, including after the app is backgrounded or relaunched.
    static func isMuted(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: mutedKey) as? Bool ?? mutedDefault
    }

    static func setMuted(_ muted: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(muted, forKey: mutedKey)
    }
}
