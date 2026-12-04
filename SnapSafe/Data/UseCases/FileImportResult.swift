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

    /// Whether anything failed or was skipped.
    var hasProblems: Bool { failed > 0 || skipped > 0 }
}
