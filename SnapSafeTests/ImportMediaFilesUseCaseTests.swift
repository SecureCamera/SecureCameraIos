//
//  ImportMediaFilesUseCaseTests.swift
//  SnapSafe
//

import XCTest
@testable import SnapSafe

/// Records what the importer hands to the storage layer.
@MainActor
private final class RecordingSink {
    var videoURLs: [URL] = []
    var videoExistedAtCall: [Bool] = []
    var imageData: [Data] = []
    var videoResult = true
    var imageResult = true

    func makeImporter() -> ImportMediaFilesUseCase {
        ImportMediaFilesUseCase(
            importVideo: { [self] url in
                videoURLs.append(url)
                videoExistedAtCall.append(FileManager.default.fileExists(atPath: url.path))
                return videoResult
            },
            importImage: { [self] data in
                imageData.append(data)
                return imageResult
            }
        )
    }
}

@MainActor
final class ImportMediaFilesUseCaseTests: XCTestCase {

    private var directory: URL!
    private var sink: RecordingSink!

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appending(path: "ImportMediaFilesUseCaseTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        sink = RecordingSink()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    private func makeFile(_ name: String, contents: Data = Data([1, 2, 3])) throws -> URL {
        let url = directory.appending(path: name)
        try contents.write(to: url)
        return url
    }

    func testImportsImageFileAsData() async throws {
        let payload = Data([9, 8, 7, 6])
        let url = try makeFile("photo.jpg", contents: payload)

        let result = await sink.makeImporter().importFiles([url]) { _ in }

        XCTAssertEqual(sink.imageData, [payload])
        XCTAssertEqual(result, FileImportResult(imported: 1, failed: 0, skipped: 0))
    }

    func testImportsVideoFromACopyAndDeletesTheCopy() async throws {
        let url = try makeFile("clip.mov")

        let result = await sink.makeImporter().importFiles([url]) { _ in }

        XCTAssertEqual(sink.videoURLs.count, 1)
        XCTAssertNotEqual(sink.videoURLs.first, url, "must not hand out the user's original file")
        XCTAssertEqual(sink.videoExistedAtCall, [true])
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(sink.videoURLs.first).path),
                       "temp copy must be removed afterwards")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "original must be left untouched")
        XCTAssertEqual(result.imported, 1)
    }

    func testUnsupportedTypesAreSkipped() async throws {
        let url = try makeFile("notes.txt")

        let result = await sink.makeImporter().importFiles([url]) { _ in }

        XCTAssertTrue(sink.imageData.isEmpty)
        XCTAssertTrue(sink.videoURLs.isEmpty)
        XCTAssertEqual(result, FileImportResult(imported: 0, failed: 0, skipped: 1))
    }

    func testStorageFailuresAreCounted() async throws {
        sink.imageResult = false
        sink.videoResult = false
        let image = try makeFile("a.png")
        let video = try makeFile("b.mp4")

        let result = await sink.makeImporter().importFiles([image, video]) { _ in }

        XCTAssertEqual(result, FileImportResult(imported: 0, failed: 2, skipped: 0))
    }

    func testUnreadableFileCountsAsFailure() async {
        let missing = directory.appending(path: "gone.jpg")

        let result = await sink.makeImporter().importFiles([missing]) { _ in }

        XCTAssertEqual(result, FileImportResult(imported: 0, failed: 1, skipped: 0))
    }

    func testMixedBatchAndProgress() async throws {
        let urls = [try makeFile("a.heic"), try makeFile("b.txt"), try makeFile("c.mov")]
        var reported: [Float] = []

        let result = await sink.makeImporter().importFiles(urls) { reported.append($0) }

        XCTAssertEqual(result, FileImportResult(imported: 2, failed: 0, skipped: 1))
        XCTAssertEqual(reported, [0, Float(1) / 3, Float(2) / 3, 1])
    }

    func testHasProblemsOnlyWhenSomethingFailedOrWasSkipped() {
        XCTAssertFalse(FileImportResult(imported: 3, failed: 0, skipped: 0).hasProblems)
        XCTAssertTrue(FileImportResult(imported: 2, failed: 1, skipped: 0).hasProblems)
        XCTAssertTrue(FileImportResult(imported: 0, failed: 0, skipped: 2).hasProblems)
    }
}
