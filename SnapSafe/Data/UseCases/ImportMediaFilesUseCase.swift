//
//  ImportMediaFilesUseCase.swift
//  SnapSafe
//

import Foundation
import UniformTypeIdentifiers

/// Imports photos and videos picked from the Files app (security-scoped URLs).
///
/// Storage is injected as closures so the file handling can be tested without
/// the encryption stack. Originals are never modified or deleted.
@MainActor
final class ImportMediaFilesUseCase {
    /// Encrypts and stores a plaintext video at a URL the use case owns.
    private let importVideo: (URL) async -> Bool
    /// Stores image data as a new photo.
    private let importImage: (Data) async -> Bool

    init(
        importVideo: @escaping (URL) async -> Bool,
        importImage: @escaping (Data) async -> Bool
    ) {
        self.importVideo = importVideo
        self.importImage = importImage
    }

    convenience init(imageRepository: SecureImageRepository, clock: Clock) {
        self.init(
            importVideo: { await imageRepository.importVideo(from: $0) },
            importImage: { await imageRepository.importImage(data: $0, timestamp: clock.now) }
        )
    }

    /// Imports every URL in order, reporting progress (0...1) before each file and at the end.
    func importFiles(_ urls: [URL], onProgress: (Float) -> Void) async -> FileImportResult {
        var result = FileImportResult()

        for (index, url) in urls.enumerated() {
            onProgress(Float(index) / Float(urls.count))

            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }

            let type = UTType(filenameExtension: url.pathExtension)
            if type?.conforms(to: .movie) == true {
                await importMovie(at: url, into: &result)
            } else if type?.conforms(to: .image) == true {
                await importPhoto(at: url, into: &result)
            } else {
                result.skipped += 1
            }
        }

        onProgress(1)
        return result
    }

    private func importMovie(at url: URL, into result: inout FileImportResult) async {
        guard let copy = await Self.copyToTemporaryFile(url) else {
            result.failed += 1
            return
        }
        let stored = await importVideo(copy)
        try? FileManager.default.removeItem(at: copy)
        if stored { result.imported += 1 } else { result.failed += 1 }
    }

    private func importPhoto(at url: URL, into result: inout FileImportResult) async {
        guard let data = await Self.readData(url) else {
            result.failed += 1
            return
        }
        if await importImage(data) { result.imported += 1 } else { result.failed += 1 }
    }

    /// Copies off the main actor; videos can be large.
    @concurrent
    private static func copyToTemporaryFile(_ url: URL) async -> URL? {
        let ext = url.pathExtension.isEmpty ? "mov" : url.pathExtension
        let destination = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString)
            .appendingPathExtension(ext)
        do {
            try FileManager.default.copyItem(at: url, to: destination)
            return destination
        } catch {
            return nil
        }
    }

    @concurrent
    private static func readData(_ url: URL) async -> Data? {
        try? Data(contentsOf: url)
    }
}
