//
//  ObfuscatedThumbnailTests.swift
//  SnapSafeTests
//

import Combine
import FactoryKit
import UIKit
import XCTest
@testable import SnapSafe

/// After a photo is obfuscated, every thumbnail of it (on disk, in the shared cache and
/// in the gallery's published dictionary) must show the obfuscated pixels, and users
/// upgrading with older thumbnails on disk must get them regenerated.
@MainActor
final class ObfuscatedThumbnailTests: XCTestCase {

    private var root: URL!
    private var cache: ThumbnailCache!
    private var repository: SecureImageRepository!
    private var storage: PhotoStorageDataSource!
    private let photoName = "photo_20230101_120000_00.jpg"

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        cache = ThumbnailCache()
        repository = SecureImageRepository(
            thumbnailCache: cache,
            encryptionScheme: PassThroughEncryptionScheme(),
            applicationSupportDirectory: root,
            cachesDirectory: root
        )
        storage = PhotoStorageDataSource(
            encryptionScheme: PassThroughEncryptionScheme(), appSupportRoot: root, cachesRoot: root)
    }

    override func tearDown() async throws {
        Container.shared.reset()
        try? FileManager.default.removeItem(at: root)
        repository = nil
        storage = nil
        cache = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func solidJPEG(_ color: UIColor) -> Data {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 200))
        let image = renderer.image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
        }
        return image.jpegData(compressionQuality: 1.0)!
    }

    /// Dominant channel of the image centre: "red", "blue" or "other".
    private func dominantColor(of image: UIImage) -> String {
        guard let cgImage = image.cgImage else { return "other" }
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        context?.draw(cgImage, in: CGRect(x: -CGFloat(cgImage.width) / 2, y: -CGFloat(cgImage.height) / 2,
                                          width: CGFloat(cgImage.width), height: CGFloat(cgImage.height)))
        if pixel[0] > 150, pixel[2] < 100 { return "red" }
        if pixel[2] > 150, pixel[0] < 100 { return "blue" }
        return "other(\(pixel[0]),\(pixel[1]),\(pixel[2]))"
    }

    private func storePhoto(_ data: Data) async throws -> PhotoDef {
        let gallery = await repository.getGalleryDirectory()
        let file = gallery.appending(path: photoName)
        try data.write(to: file)
        return PhotoDef(photoName: photoName, photoFormat: "jpg", photoFile: file)
    }

    private func thumbnailColor(_ data: Data?) -> String {
        guard let data, let image = UIImage(data: data) else { return "none" }
        return dominantColor(of: image)
    }

    // MARK: - Thumbnail cache

    func test_invalidatePhoto_removesTheCachedImage_andPublishesTheName() {
        let photo = PhotoDef(photoName: photoName, photoFormat: "jpg", photoFile: root.appending(path: photoName))
        cache.putThumbnail(photo, UIImage())
        var published: [String] = []
        let subscription = cache.photoInvalidations.sink { published.append($0) }

        cache.invalidatePhoto(photoName)

        XCTAssertNil(cache.getThumbnail(photo), "thumbnail still cached after invalidatePhoto")
        XCTAssertEqual(published, [photoName], "published \(published), expected [\(photoName)]")
        subscription.cancel()
    }

    // MARK: - Repository

    func test_updateImage_makesTheNextThumbnailShowTheNewPixels() async throws {
        let photo = try await storePhoto(solidJPEG(.red))
        let before = thumbnailColor(await repository.readThumbnail(photo))
        XCTAssertEqual(before, "red", "original thumbnail colour was \(before), expected red")

        try await repository.updateImage(photo, newImageData: solidJPEG(.blue))

        let after = thumbnailColor(await repository.readThumbnail(photo))
        XCTAssertEqual(after, "blue", "thumbnail after updateImage was \(after), expected blue")
    }

    func test_updateImage_publishesTheInvalidation_afterTheOldThumbnailFileIsGone() async throws {
        let photo = try await storePhoto(solidJPEG(.red))
        _ = await repository.readThumbnail(photo)
        let thumbnailFile = storage.getThumbnailFile(photo)
        XCTAssertTrue(FileManager.default.fileExists(atPath: thumbnailFile.path), "no thumbnail on disk to replace")

        var fileExistedAtSignal: Bool?
        let subscription = cache.photoInvalidations.sink { _ in
            fileExistedAtSignal = FileManager.default.fileExists(atPath: thumbnailFile.path)
        }
        try await repository.updateImage(photo, newImageData: solidJPEG(.blue))

        XCTAssertEqual(fileExistedAtSignal, false,
                       "old thumbnail file existed when the signal fired: \(String(describing: fileExistedAtSignal))")
        subscription.cancel()
    }

    // MARK: - Upgrade: outdated thumbnails on disk are regenerated

    func test_purgeOutdatedThumbnails_replacesAStaleThumbnailWithOneFromThePhoto() async throws {
        // Simulate an install from before the fix: the photo is blue (obfuscated)
        // but the thumbnail on disk still shows the original red pixels, and no
        // format marker exists.
        let photo = try await storePhoto(solidJPEG(.blue))
        let thumbnailFile = storage.getThumbnailFile(photo)
        try solidJPEG(.red).write(to: thumbnailFile)
        let stale = thumbnailColor(await repository.readThumbnail(photo))
        XCTAssertEqual(stale, "red", "setup: expected the stale thumbnail to be served, got \(stale)")

        await repository.purgeOutdatedThumbnails()

        let fresh = thumbnailColor(await repository.readThumbnail(photo))
        XCTAssertEqual(fresh, "blue", "thumbnail after the upgrade purge was \(fresh), expected blue")
    }

    func test_purgeOutdatedThumbnails_runsOnlyOncePerFormatVersion() async throws {
        let photo = try await storePhoto(solidJPEG(.blue))
        await repository.purgeOutdatedThumbnails()
        _ = await repository.readThumbnail(photo)
        let thumbnailFile = storage.getThumbnailFile(photo)
        let markerAfterFirst = FileManager.default.fileExists(atPath: thumbnailFile.path)
        XCTAssertTrue(markerAfterFirst, "setup: expected a regenerated thumbnail on disk")

        await repository.purgeOutdatedThumbnails()

        XCTAssertTrue(FileManager.default.fileExists(atPath: thumbnailFile.path),
                      "the second purge deleted thumbnails again; it should be a no-op once the marker is current")
    }

    func test_purgeOutdatedThumbnails_runsAgainWhenTheFormatVersionIsBehind() async throws {
        let photo = try await storePhoto(solidJPEG(.blue))
        storage.setThumbnailFormatVersion(SecureImageRepository.thumbnailFormatVersion - 1)
        let thumbnailFile = storage.getThumbnailFile(photo)
        try solidJPEG(.red).write(to: thumbnailFile)

        await repository.purgeOutdatedThumbnails()

        XCTAssertFalse(FileManager.default.fileExists(atPath: thumbnailFile.path),
                       "an older format marker should have triggered a purge")
        XCTAssertEqual(storage.getThumbnailFormatVersion(), SecureImageRepository.thumbnailFormatVersion)
    }

    // MARK: - Gallery view model

    /// The view model clears its media when the (initially locked) session state is first
    /// delivered on the main queue, so let that settle before a test arranges state.
    private func makeGalleryViewModel() async -> MixedMediaGalleryViewModel {
        let settings = UserDefaultsSettingsDataSource(userDefaults: .inMemoryForTesting())
        let scheme = PassThroughEncryptionScheme()
        let auth = AuthorizationRepository(settings: settings, encryptionScheme: scheme, clock: SystemClock())
        let cache = cache!, repository = repository!
        Container.shared.thumbnailCache.register { cache }
        Container.shared.secureImageRepository.register { repository }
        Container.shared.authorizationRepository.register { auth }
        let viewModel = MixedMediaGalleryViewModel()
        try? await Task.sleep(for: .milliseconds(100))
        return viewModel
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    func test_galleryThumbnail_refreshesAfterThePhotoIsObfuscated() async throws {
        let photo = try await storePhoto(solidJPEG(.red))
        let viewModel = await makeGalleryViewModel()
        viewModel.mediaItems = [GalleryMediaItem(mediaItem: photo, encryptionKey: nil)]
        await viewModel.loadThumbnail(for: photo)
        let before = viewModel.photoThumbnails[photoName].map(dominantColor) ?? "none"
        XCTAssertEqual(before, "red", "gallery thumbnail before obfuscation was \(before), expected red")

        // The obfuscation screen saves through the repository.
        try await repository.updateImage(photo, newImageData: solidJPEG(.blue))
        await waitUntil { self.viewModel(viewModel, shows: "blue", for: self.photoName) }

        let after = viewModel.photoThumbnails[photoName].map(dominantColor) ?? "none"
        XCTAssertEqual(after, "blue", "gallery thumbnail after obfuscation was \(after), expected blue")
    }

    private func viewModel(_ viewModel: MixedMediaGalleryViewModel, shows color: String, for name: String) -> Bool {
        viewModel.photoThumbnails[name].map(dominantColor) == color
    }

    func test_galleryThumbnail_ofAPhotoNotInTheListIsJustDropped() async throws {
        let photo = try await storePhoto(solidJPEG(.red))
        let viewModel = await makeGalleryViewModel()
        await viewModel.loadThumbnail(for: photo)
        XCTAssertNotNil(viewModel.photoThumbnails[photoName], "setup: thumbnail should be loaded")

        viewModel.photoThumbnailChanged(photoName)

        XCTAssertNil(viewModel.photoThumbnails[photoName],
                     "a stale entry for a photo outside the list must not survive")
    }
}
