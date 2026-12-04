//
//  ImportProblem.swift
//  SnapSafe
//

import Foundation
import SwiftUI

/// Why a Files import needs to tell the user something.
enum ImportProblem: Equatable {
    /// The system file picker failed before any file was chosen.
    case couldNotOpenFiles
    /// The import ran, but some files failed or were skipped.
    case partial(FileImportResult)

    /// The text for the alert. Localised here, in the view layer, not in the model.
    var message: Text {
        switch self {
        case .couldNotOpenFiles:
            return Text("The selected files could not be opened.")
        case .partial(let result):
            var sentences = [AttributedString(localized: "Imported ^[\(result.imported) item](inflect: true).")]
            if result.failed > 0 {
                sentences.append(AttributedString(localized: "\(result.failed) could not be imported."))
            }
            if result.skipped > 0 {
                sentences.append(
                    AttributedString(localized: "\(result.skipped) skipped (only photos and videos are supported).")
                )
            }
            let joined = sentences.reduce(into: AttributedString()) { text, sentence in
                if !text.characters.isEmpty { text.append(AttributedString(" ")) }
                text.append(sentence)
            }
            return Text(joined)
        }
    }
}
