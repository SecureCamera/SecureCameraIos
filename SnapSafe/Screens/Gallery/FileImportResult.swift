//
//  FileImportResult.swift
//  SnapSafe
//

import Foundation

/// Outcome of importing a batch of files from the Files app.
struct FileImportResult: Equatable {
    /// Files that were encrypted and stored.
    var imported = 0
    /// Supported files that could not be read or stored.
    var failed = 0
    /// Files whose type is not a supported image or video.
    var skipped = 0

    /// A user-facing explanation when not everything was imported, else `nil`.
    var problemSummary: String? {
        guard failed > 0 || skipped > 0 else { return nil }
        var parts = ["Imported \(imported) item\(imported == 1 ? "" : "s")."]
        if failed > 0 { parts.append("\(failed) could not be imported.") }
        if skipped > 0 { parts.append("\(skipped) skipped (only photos and videos are supported).") }
        return parts.joined(separator: " ")
    }
}
