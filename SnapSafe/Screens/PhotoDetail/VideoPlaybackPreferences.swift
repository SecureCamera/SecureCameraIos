//
//  VideoPlaybackPreferences.swift
//  SnapSafe
//

import Foundation

/// Single source of truth for the video auto-play preference, shared by the
/// Settings toggle and the video player so their defaults cannot drift apart.
enum VideoPlaybackPreferences {
    /// `UserDefaults` / `@AppStorage` key for the auto-play toggle.
    static let autoPlayKey = "autoPlayVideos"

    /// Value used until the user changes the toggle.
    static let autoPlayDefault = true

    /// Whether videos should start playing when their page appears.
    static func isAutoPlayEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: autoPlayKey) as? Bool ?? autoPlayDefault
    }
}
