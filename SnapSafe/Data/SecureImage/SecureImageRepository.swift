//
//  SecureImageRepository.swift
//  SnapSafe
//
//  Created by Claude on 9/7/25.
//

import Foundation
import Logging
import UIKit
import CoreLocation
import CryptoKit
import AVFoundation

actor SecureImageRepository {

    // MARK: - Constants

    // Directory names live on PhotoStorageDataSource; these aliases preserve the
    // existing `SecureImageRepository.<dir>` references (used by tests).
    static let photosDir = PhotoStorageDataSource.photosDir
    static let decoysDir = PhotoStorageDataSource.decoysDir
    static let videosDir = PhotoStorageDataSource.videosDir
    static let videoThumbnailsDir = PhotoStorageDataSource.videoThumbnailsDir
    static let decoyVideoThumbnailsDir = PhotoStorageDataSource.decoyVideoThumbnailsDir
    /// The single source of truth for the maximum number of decoys a user may
    /// have. The limit is shared across photos AND videos combined; the current
    /// total is `numDecoys()`. All add-decoy paths must enforce this constant.
    static let maxDecoyItems = 10
    /// Bump this to make every install discard its on-disk photo thumbnails once
    /// and regenerate them from the stored images. Version 2: thumbnails written
    /// before obfuscated photos reliably refreshed them may not match the photo.
    static let thumbnailFormatVersion = 2

    // MARK: - Dependencies

    nonisolated let thumbnailCache: ThumbnailCache
    private let encryptionScheme: EncryptionScheme
    private let videoEncryptionService: VideoEncryptionServiceProtocol
    private let storage: PhotoStorageDataSource

    // MARK: - Initialization

    init(
        thumbnailCache: ThumbnailCache,
        encryptionScheme: EncryptionScheme,
        videoEncryptionService: VideoEncryptionServiceProtocol = VideoEncryptionService(),
        applicationSupportDirectory: URL? = nil,
        cachesDirectory: URL? = nil
    ) {
        self.thumbnailCache = thumbnailCache
        self.encryptionScheme = encryptionScheme
        self.videoEncryptionService = videoEncryptionService
        let appSupportRoot = applicationSupportDirectory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let cachesRoot = cachesDirectory
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        self.storage = PhotoStorageDataSource(
            encryptionScheme: encryptionScheme, appSupportRoot: appSupportRoot, cachesRoot: cachesRoot)
    }

    // MARK: - Directory Management

    func getGalleryDirectory() -> URL { storage.getGalleryDirectory() }
    func getDecoyDirectory() -> URL { storage.getDecoyDirectory() }
    func getVideosDirectory() -> URL { storage.getVideosDirectory() }
    func getVideoThumbnailsDirectory() -> URL { storage.getVideoThumbnailsDirectory() }
    func getDecoyVideoThumbnailsDirectory() -> URL { storage.getDecoyVideoThumbnailsDirectory() }
    private func getThumbnailsDirectory() -> URL { storage.getThumbnailsDirectory() }

    // MARK: - Security Operations

    func evictKey() async {
        await encryptionScheme.evictKey()
    }

    /// Resets all security-related data when a security failure occurs.
    /// Deletes all images, videos and thumbnails and evicts all in-memory data.
    func securityFailureReset() async {
        deleteAllImages()
        deleteAllVideos()
        deleteAllVideoThumbnails()
        deleteAllDecoyVideoThumbnails()
        clearAllThumbnails()
        await evictKey()
    }

    /// Deletes all images that haven't been flagged as benign
    func activatePoisonPill() async {
        // Delete non-decoy videos first, while the decoy directory is still
        // intact (deleteNonDecoyImages() consumes and removes that directory).
        deleteNonDecoyVideos()
        deleteNonDecoyImages()
        // Video thumbnails are derived from real video frames; destroy them all,
        // then restore the poison-pill-key thumbnails for the surviving decoy
        // videos so they still show a thumbnail in the gallery.
        deleteAllVideoThumbnails()
        restoreDecoyVideoThumbnails()
        clearAllThumbnails()
        await evictKey()
    }

    /// Deletes every video file, decoy or not.
    func deleteAllVideos() {
        let videosDir = getVideosDirectory()
        guard FileManager.default.fileExists(atPath: videosDir.path) else { return }

        do {
            let files = try FileManager.default.contentsOfDirectory(at: videosDir, includingPropertiesForKeys: nil)
            for file in files {
                try FileManager.default.removeItem(at: file)
            }
            Logger.security.info("Deleted all video files during security reset", metadata: [
                "count": .stringConvertible(files.count)
            ])
        } catch {
            Logger.security.error("Failed to delete video files during security reset", metadata: [
                "error": .string(error.localizedDescription)
            ])
        }
    }

    /// Discards every on-disk photo thumbnail once per `thumbnailFormatVersion`.
    /// Thumbnails are a cache: each is rebuilt from its photo on first use, so a
    /// thumbnail that no longer matches its photo (for example one left from before
    /// an obfuscation save) cannot survive an app update. Needs no key; cheap when
    /// the marker is current.
    func purgeOutdatedThumbnails() {
        guard storage.getThumbnailFormatVersion() != Self.thumbnailFormatVersion else { return }
        Logger.storage.info("Regenerating photo thumbnails for the current thumbnail format")
        clearAllThumbnails()
        storage.setThumbnailFormatVersion(Self.thumbnailFormatVersion)
    }

    private func clearAllThumbnails() {
        let thumbnailsDir = getThumbnailsDirectory()
        do {
            try FileManager.default.removeItem(at: thumbnailsDir)
        } catch {
            Logger.storage.error("Failed to remove thumbnailsDir: \(error.localizedDescription)")
        }
        thumbnailCache.clear()
    }

    // MARK: - Image Operations

    private func decryptFile(_ encryptedFile: URL) async throws -> Data {
        try await storage.decryptFile(encryptedFile)
    }

    private func encryptAndSaveImage(_ imageData: Data, tempFile: URL, targetFile: URL) async throws {
        try await storage.encryptAndSaveImage(imageData, tempFile: tempFile, targetFile: targetFile)
    }

    /// Saves a captured image to the gallery
    func saveImage(
        _ image: CapturedImage,
        location: CLLocation?,
        applyRotation: Bool,
        quality: CGFloat = 0.9
    ) async throws -> PhotoDef {
        let dir = getGalleryDirectory()

        // Create directory if it doesn't exist
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        // Generate filename
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyyMMdd_HHmmss_SS"
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        let filename = "photo_\(dateFormatter.string(from: image.timestamp)).jpg"

        let photoFile = dir.appendingPathComponent(filename)
        let tempFile = dir.appendingPathComponent("\(filename).tmp")

        // Process image
        var processedImage = image.sensorBitmap
        if applyRotation {
            processedImage = ImageProcessing.rotateImage(image.sensorBitmap, degrees: image.rotationDegrees)
        }

        // Compress to JPEG
        guard let jpegData = ImageProcessing.compressImageToJpeg(processedImage, quality: quality) else {
            throw ImageRepositoryError.compressionFailed
        }

        // Apply metadata
        let updatedData = ImageProcessing.applyImageMetadata(jpegData, location: location, applyRotation: applyRotation, rotationDegrees: image.rotationDegrees)

        // Encrypt and save
        try await encryptAndSaveImage(updatedData, tempFile: tempFile, targetFile: photoFile)

        return PhotoDef(photoName: filename, photoFormat: "jpg", photoFile: photoFile)
    }

    /// Reads and decrypts an image file, returning raw JPEG data
    func readImage(_ photo: PhotoDef) async throws -> Data {
        return try await storage.decryptFile(photo.photoFile)
    }

    /// Decrypts and returns JPEG data
    func decryptJpg(_ photo: PhotoDef) async throws -> Data {
        return try await decryptFile(photo.photoFile)
    }

    // MARK: - Thumbnail Operations

    /// Reads or creates a thumbnail for the given photo, returning raw JPEG data
    func readThumbnail(_ photo: PhotoDef) async -> Data? {
        let thumbFile = storage.getThumbnailFile(photo)

        if FileManager.default.fileExists(atPath: thumbFile.path) {
            do {
                return try await storage.decryptFile(thumbFile)
            } catch {
                Logger.storage.error("Failed to decrypt thumbnail", metadata: [
                    "photoName": .string(photo.photoName),
                    "error": .string(String(describing: error))
                ])
                return nil
            }
        }

        guard FileManager.default.fileExists(atPath: photo.photoFile.path) else { return nil }

        do {
            let fullData = try await storage.decryptFile(photo.photoFile)
            guard let thumbnailData = ImageProcessing.createThumbnailData(fromJPEGData: fullData) else { return nil }
            // Reentrancy note: two concurrent calls for the same photo may both create the
            // thumbnail file; the last write wins and both return valid data.
            try await storage.encryptToFile(thumbnailData, targetFile: thumbFile)
            return thumbnailData
        } catch {
            Logger.storage.error("Failed to create thumbnail", metadata: [
                "photoName": .string(photo.photoName),
                "error": .string(String(describing: error))
            ])
            return nil
        }
    }

    // MARK: - Photo Management

    /// Gets all photos in the gallery
    func getPhotos() -> [PhotoDef] {
        let dir = getGalleryDirectory()

        guard FileManager.default.fileExists(atPath: dir.path) else {
            return []
        }

        do {
            let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            return files
                .filter { $0.hasDirectoryPath == false }
                .map { file in
                    let name = file.lastPathComponent
                    let format = file.pathExtension.isEmpty ? "jpg" : file.pathExtension
                    return PhotoDef(photoName: name, photoFormat: format, photoFile: file)
                }
                .sorted { $0.photoName > $1.photoName } // Sort by name (newest first)
        } catch {
            Logger.storage.error("Failed to get photos", metadata: [
                "directory": .string(dir.path),
                "error": .string(String(describing: error))
            ])
            return []
        }
    }

    /// Deletes a single image
    @discardableResult
    func deleteImage(_ photoDef: PhotoDef, deleteDecoy: Bool = true) -> Bool {
        thumbnailCache.evictThumbnail(photoDef)

        if deleteDecoy && isDecoyPhoto(photoDef) {
            try? FileManager.default.removeItem(at: storage.getDecoyFile(photoDef))
        }

        let thumbnailFile = storage.getThumbnailFile(photoDef)
        try? FileManager.default.removeItem(at: thumbnailFile)

        if FileManager.default.fileExists(atPath: photoDef.photoFile.path) {
            do {
                try FileManager.default.removeItem(at: photoDef.photoFile)
                return true
            } catch {
                return false
            }
        }

        return false
    }

    /// Deletes multiple images
    @discardableResult
    func deleteImages(_ photos: [PhotoDef], deleteDecoy: Bool = true) -> Bool {
        return photos.allSatisfy { deleteImage($0, deleteDecoy: deleteDecoy) }
    }

    /// Deletes all images
    func deleteAllImages(deleteDecoy: Bool = true) {
        let photos = getPhotos()
        deleteImages(photos, deleteDecoy: deleteDecoy)
    }

    /// Deletes all non-decoy images and restores decoys
    func deleteNonDecoyImages() {
        let galleryDir = getGalleryDirectory()
        let thumbnailsDir = getThumbnailsDirectory()

        // Remove all current images and thumbnails
        try? FileManager.default.removeItem(at: galleryDir)
        try? FileManager.default.removeItem(at: thumbnailsDir)

        // Recreate directories
        try? FileManager.default.createDirectory(at: galleryDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: thumbnailsDir, withIntermediateDirectories: true)

        // Move decoy files back to gallery
        let decoyFiles = storage.getDecoyFiles()
        for file in decoyFiles {
            let targetFile = galleryDir.appendingPathComponent(file.lastPathComponent)
            try? FileManager.default.moveItem(at: file, to: targetFile)
        }

        // Remove decoy directory
        try? FileManager.default.removeItem(at: getDecoyDirectory())
    }

    /// Destroys every video that hasn't been flagged as a decoy, and replaces
    /// each decoy video with its decoy copy.
    ///
    /// A decoy video is stored in the decoy directory re-encrypted with the
    /// poison-pill key (the original in the videos directory is encrypted with
    /// the real key, which the poison pill destroys). So for decoy videos we
    /// move the decoy copy into the videos directory, overwriting the original.
    ///
    /// Must run before `deleteNonDecoyImages()`, which removes the decoy
    /// directory this relies on.
    private func deleteNonDecoyVideos() {
        let videosDir = getVideosDirectory()
        let decoyVideoFiles = storage.getDecoyVideoFiles()
        let decoyVideoNames = Set(decoyVideoFiles.map { $0.lastPathComponent })

        // 1. Destroy every video that isn't a decoy.
        if let files = try? FileManager.default.contentsOfDirectory(at: videosDir, includingPropertiesForKeys: nil) {
            for file in files where !decoyVideoNames.contains(file.lastPathComponent) {
                try? FileManager.default.removeItem(at: file)
            }
        }

        // 2. Replace each decoy video's original (real-key) file with its
        //    poison-pill-key copy from the decoy directory.
        for decoyFile in decoyVideoFiles {
            let target = videosDir.appendingPathComponent(decoyFile.lastPathComponent)
            try? FileManager.default.removeItem(at: target)
            try? FileManager.default.moveItem(at: decoyFile, to: target)
        }
    }

    // MARK: - Decoy Operations

    /// Checks if a photo is marked as decoy
    func isDecoyPhoto(_ photoDef: PhotoDef) -> Bool {
        return FileManager.default.fileExists(atPath: storage.getDecoyFile(photoDef).path)
    }

    /// Gets the total number of decoys (photos + videos); the limit is shared.
    func numDecoys() -> Int {
        return storage.getDecoyFiles().count + storage.getDecoyVideoFiles().count
    }

    // MARK: - Decoy Video Operations

    /// Checks if a video is marked as a decoy.
    func isDecoyVideo(_ videoDef: VideoDef) -> Bool {
        return FileManager.default.fileExists(atPath: storage.getDecoyVideoFile(videoDef).path)
    }

    /// Adds a video as a decoy: decrypts it with the current key and re-encrypts
    /// the plaintext with the poison-pill key into the decoy directory, so it
    /// remains playable after the poison pill destroys the real key.
    func addDecoyVideoWithKey(_ videoDef: VideoDef, keyData: Data) async -> Bool {
        guard numDecoys() < Self.maxDecoyItems else {
            return false
        }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("mov")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        do {
            let currentKey = SymmetricKey(data: try await encryptionScheme.getDerivedKey())
            let poisonKey = SymmetricKey(data: keyData)

            let decoyDir = getDecoyDirectory()
            if !FileManager.default.fileExists(atPath: decoyDir.path) {
                try FileManager.default.createDirectory(at: decoyDir, withIntermediateDirectories: true)
            }

            // Decrypt the original (real key) to a temporary plaintext file.
            // The video encryption service opens the output via
            // FileHandle(forWritingTo:), so the output file must exist first.
            FileManager.default.createFile(atPath: tempURL.path, contents: nil)
            try await videoEncryptionService.decryptVideoForSharing(
                inputURL: videoDef.videoFile,
                outputURL: tempURL,
                encryptionKey: currentKey
            )

            // Re-encrypt with the poison-pill key into the decoy directory.
            let decoyFile = storage.getDecoyVideoFile(videoDef)
            if FileManager.default.fileExists(atPath: decoyFile.path) {
                try FileManager.default.removeItem(at: decoyFile)
            }
            FileManager.default.createFile(atPath: decoyFile.path, contents: nil)
            try await videoEncryptionService.encryptVideoForDecoy(
                inputURL: tempURL,
                outputURL: decoyFile,
                encryptionKey: poisonKey
            )

            // Preserve a poison-pill-key copy of the thumbnail so the decoy video
            // still shows a thumbnail after the poison pill destroys the real one.
            await storeDecoyVideoThumbnail(forVideoNamed: videoDef.videoName, poisonKeyData: keyData)

            return true
        } catch {
            Logger.security.error("Failed to add decoy video: \(error)")
            return false
        }
    }

    /// Removes a video's decoy copy.
    @discardableResult
    func removeDecoyVideo(_ videoDef: VideoDef) -> Bool {
        // Also drop the decoy thumbnail copy (if any).
        removeDecoyVideoThumbnail(forVideoNamed: videoDef.videoName)

        let decoyFile = storage.getDecoyVideoFile(videoDef)
        guard FileManager.default.fileExists(atPath: decoyFile.path) else {
            return false
        }

        do {
            try FileManager.default.removeItem(at: decoyFile)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Video Import

    /// Imports image bytes (e.g. from the photo library or the Files app) as a new
    /// photo. The image is stored upright, without location data.
    /// - Returns: `false` if the data is not a decodable image or could not be stored.
    func importImage(data: Data, timestamp: Date) async -> Bool {
        guard let image = UIImage(data: data) else { return false }
        let captured = CapturedImage(sensorBitmap: image, timestamp: timestamp, rotationDegrees: 0)
        do {
            _ = try await saveImage(captured, location: nil, applyRotation: true)
            return true
        } catch {
            Logger.storage.error("Error saving imported photo", metadata: [
                "error": .string(error.localizedDescription)
            ])
            return false
        }
    }

    /// Imports a plaintext video (e.g. from the photo library): encrypts it to
    /// SECV with the current key in the videos directory and stores a thumbnail.
    /// The caller owns `plaintextURL` and should delete it afterwards.
    func importVideo(from plaintextURL: URL) async -> Bool {
        do {
            let key = SymmetricKey(data: try await encryptionScheme.getDerivedKey())

            // Match the camera's "video_yyyyMMdd_HHmmss" naming so dateTaken()
            // parses; bump the second on collision to keep names unique/sortable.
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd_HHmmss"
            formatter.locale = Locale(identifier: "en_US_POSIX")

            var date = Date()
            var name = "video_\(formatter.string(from: date))"
            var dest = getVideosDirectory().appendingPathComponent(name).appendingPathExtension("secv")
            while FileManager.default.fileExists(atPath: dest.path) {
                date = date.addingTimeInterval(1)
                name = "video_\(formatter.string(from: date))"
                dest = getVideosDirectory().appendingPathComponent(name).appendingPathExtension("secv")
            }

            // The encryption service opens its output via FileHandle(forWritingTo:),
            // so the file must exist first.
            FileManager.default.createFile(atPath: dest.path, contents: nil)
            try await videoEncryptionService.encryptVideoForDecoy(
                inputURL: plaintextURL,
                outputURL: dest,
                encryptionKey: key
            )

            await generateAndStoreVideoThumbnail(forVideoNamed: name, fromPlaintextVideo: plaintextURL)
            return true
        } catch {
            Logger.storage.error("Failed to import video: \(error)")
            return false
        }
    }

    // MARK: - Video Thumbnails

    /// Generates a thumbnail from a plaintext video file (e.g. the temporary
    /// `.mov` that exists at record time) and stores it encrypted. Call this
    /// while the plaintext file still exists; the thumbnail cannot be recreated
    /// once the video is encrypted and the plaintext is deleted.
    func generateAndStoreVideoThumbnail(forVideoNamed name: String, fromPlaintextVideo url: URL) async {
        guard let jpeg = await ImageProcessing.generateVideoThumbnailJPEG(fromVideoAt: url) else {
            Logger.storage.error("Failed to generate video thumbnail", metadata: ["video": .string(name)])
            return
        }
        await storeVideoThumbnail(jpeg, forVideoNamed: name)
    }

    /// Stores an already-generated JPEG thumbnail, encrypted with the current key.
    func storeVideoThumbnail(_ jpeg: Data, forVideoNamed name: String) async {
        do {
            let dir = getVideoThumbnailsDirectory()
            if !FileManager.default.fileExists(atPath: dir.path) {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            let file = storage.getVideoThumbnailFile(forVideoNamed: name)
            try await encryptionScheme.encryptToFile(plain: jpeg, targetFile: file)
        } catch {
            Logger.storage.error("Failed to store video thumbnail: \(error)")
        }
    }

    /// Reads (and decrypts) a video's thumbnail, returning raw JPEG data if one exists.
    func readVideoThumbnail(_ videoDef: VideoDef) async -> Data? {
        let file = storage.getVideoThumbnailFile(forVideoNamed: videoDef.videoName)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        do {
            return try await encryptionScheme.decryptFile(file)
        } catch {
            Logger.storage.error("Failed to read video thumbnail: \(error)")
            return nil
        }
    }

    func deleteVideoThumbnail(forVideoNamed name: String) {
        thumbnailCache.evictVideoThumbnail(name)
        try? FileManager.default.removeItem(at: storage.getVideoThumbnailFile(forVideoNamed: name))
    }

    /// Removes all video thumbnails. Used on poison-pill activation and security
    /// reset — these thumbnails are derived from real video frames and must be
    /// destroyed along with the videos themselves.
    func deleteAllVideoThumbnails() {
        try? FileManager.default.removeItem(at: getVideoThumbnailsDirectory())
    }

    /// Re-encrypts a video's thumbnail with the poison-pill key and stores it in
    /// the decoy video thumbnails directory, so it survives the poison pill (the
    /// real-key thumbnail is destroyed then). No-op if the video has no thumbnail.
    private func storeDecoyVideoThumbnail(forVideoNamed name: String, poisonKeyData: Data) async {
        let thumbFile = storage.getVideoThumbnailFile(forVideoNamed: name)
        guard FileManager.default.fileExists(atPath: thumbFile.path) else { return }
        do {
            let jpeg = try await encryptionScheme.decryptFile(thumbFile)
            let dir = getDecoyVideoThumbnailsDirectory()
            if !FileManager.default.fileExists(atPath: dir.path) {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            try await encryptionScheme.encryptToFile(
                plain: jpeg,
                keyBytes: poisonKeyData,
                targetFile: storage.getDecoyVideoThumbnailFile(forVideoNamed: name)
            )
        } catch {
            Logger.security.error("Failed to store decoy video thumbnail: \(error)")
        }
    }

    private func removeDecoyVideoThumbnail(forVideoNamed name: String) {
        try? FileManager.default.removeItem(at: storage.getDecoyVideoThumbnailFile(forVideoNamed: name))
    }

    func deleteAllDecoyVideoThumbnails() {
        try? FileManager.default.removeItem(at: getDecoyVideoThumbnailsDirectory())
    }

    /// Moves the poison-pill-key decoy video thumbnails into the (just-wiped)
    /// video thumbnails directory. Run after `deleteAllVideoThumbnails()` during
    /// poison-pill activation.
    private func restoreDecoyVideoThumbnails() {
        let decoyDir = getDecoyVideoThumbnailsDirectory()
        guard let files = try? FileManager.default.contentsOfDirectory(at: decoyDir, includingPropertiesForKeys: nil),
              !files.isEmpty else {
            return
        }

        let videoThumbsDir = getVideoThumbnailsDirectory()
        try? FileManager.default.createDirectory(at: videoThumbsDir, withIntermediateDirectories: true)

        for file in files {
            let target = videoThumbsDir.appendingPathComponent(file.lastPathComponent)
            try? FileManager.default.removeItem(at: target)
            try? FileManager.default.moveItem(at: file, to: target)
        }

        try? FileManager.default.removeItem(at: decoyDir)
    }

    // MARK: - Decoy Photo Operations

    /// Adds a photo as decoy with specific key
    func addDecoyPhotoWithKey(_ photoDef: PhotoDef, keyData: Data) async -> Bool {
        guard numDecoys() < Self.maxDecoyItems else {
            return false
        }

        do {
            let jpegData = try await decryptJpg(photoDef)
            let decoyDir = getDecoyDirectory()

            // Create decoy directory if needed
            if !FileManager.default.fileExists(atPath: decoyDir.path) {
                try FileManager.default.createDirectory(at: decoyDir, withIntermediateDirectories: true)
            }

            let decoyFile = storage.getDecoyFile(photoDef)
            try await encryptionScheme.encryptToFile(
                plain: jpegData,
                keyBytes: keyData,
                targetFile: decoyFile
            )

            return true
        } catch {
            return false
        }
    }

    /// Removes a decoy photo
    @discardableResult
    func removeDecoyPhoto(_ photoDef: PhotoDef) -> Bool {
        let decoyFile = storage.getDecoyFile(photoDef)
        guard FileManager.default.fileExists(atPath: decoyFile.path) else {
            return false
        }

        do {
            try FileManager.default.removeItem(at: decoyFile)
            return true
        } catch {
            return false
        }
    }

    /// Removes all decoy photos
    func removeAllDecoyPhotos() {
        let decoyFiles = storage.getDecoyFiles()
        for file in decoyFiles {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Removes all decoy videos and their decoy thumbnails. Called when the
    /// poison pill is removed so the gallery stops showing the decoy badge.
    func removeAllDecoyVideos() {
        let decoyFiles = storage.getDecoyVideoFiles()
        for file in decoyFiles {
            try? FileManager.default.removeItem(at: file)
        }
        deleteAllDecoyVideoThumbnails()
    }

    // MARK: - Update Operations

    /// Updates an existing image with new image data while preserving EXIF metadata
    func updateImage(_ photoDef: PhotoDef, newImageData: Data) async throws {
        // Load existing image to extract EXIF metadata
        let existingImageData = try await decryptJpg(photoDef)
        let existingMetadata = ImageProcessing.extractEXIFMetadata(from: existingImageData)

        // Process the new image with preserved EXIF metadata
        let processedData = try ImageProcessing.processImageWithEXIFMetadata(
            imageData: newImageData,
            preservedEXIFMetadata: existingMetadata,
            filename: photoDef.photoName
        )

        // Save the updated image
        try await encryptionScheme.encryptToFile(plain: processedData, targetFile: photoDef.photoFile)

        // Remove the on-disk thumbnail first, then invalidate the in-memory copies.
        // Subscribers reload on the signal, and must regenerate from the new image.
        let thumbnailFile = storage.getThumbnailFile(photoDef)
        try? FileManager.default.removeItem(at: thumbnailFile)
        thumbnailCache.invalidatePhoto(photoDef.photoName)
    }

    // MARK: - Helper Methods

    struct PhotoMetaData {
        let resolution: Size
        let dateTaken: Date
        let location: GpsCoordinates?
        let orientation: TiffOrientation?
    }

    // MARK: - Main API

    func getPhotoMetaData(_ photoDef: PhotoDef) async throws -> PhotoMetaData {
        let dateTaken: Date = photoDef.dateTaken() ?? Date(timeIntervalSince1970: 0)

        var orientation: TiffOrientation? = nil
        var coords: GpsCoordinates? = nil
        var size = Size(width: 0, height: 0)

        let jpgBytes = try await decryptJpg(photoDef)

        if let md = ImageProcessing.readImageMetadata(fromJPEGData: jpgBytes) {
            orientation = md.orientation
            coords = md.gps
            size = Size(width: md.width ?? 0, height: md.height ?? 0)
        }

        return PhotoMetaData(
            resolution: size,
            dateTaken: dateTaken,
            location: coords,
            orientation: orientation
        )
    }

    func getVideoMetaData(_ videoDef: VideoDef) async throws -> VideoMetaData {
        // 1. File size from disk.
        let attributes = try FileManager.default.attributesOfItem(atPath: videoDef.videoFile.path)
        let fileSize = (attributes[.size] as? Int64) ?? 0

        // 2. Build an AVAsset that reads the (decrypted) bytes. For .secv we route
        //    through EncryptedVideoDataSource so no temp plaintext is written.
        let asset: AVURLAsset
        if videoDef.isEncrypted {
            let key = SymmetricKey(data: try await encryptionScheme.getDerivedKey())
            guard let encrypted = AVAsset.makeEncryptedVideoAsset(
                with: videoDef.videoFile, encryptionKey: key) else {
                throw SECVError.decryptionFailed
            }
            asset = encrypted
        } else {
            asset = AVURLAsset(url: videoDef.videoFile)
        }

        // 3. Load duration + common metadata.
        let (commonMetadata, duration) = try await asset.load(.commonMetadata, .duration)

        // 4. Location (ISO 6709), if embedded.
        var location: GpsCoordinates?
        if let item = AVMetadataItem.metadataItems(
            from: commonMetadata, filteredByIdentifier: .commonIdentifierLocation).first,
           let iso = try await item.load(.stringValue) {
            location = AVMetadataItemFactory.parseISO6709(iso)
        }

        // 5. Capture date: embedded creation date, else filename, else epoch.
        var dateTaken = Date(timeIntervalSince1970: 0)
        var dateSource: DateSource = .filename
        if let item = AVMetadataItem.metadataItems(
            from: commonMetadata, filteredByIdentifier: .commonIdentifierCreationDate).first {
            let dateValue = try await item.load(.dateValue)
            let stringValue = try await item.load(.stringValue)
            if let embedded = dateValue ?? stringValue.flatMap({ AVMetadataItemFactory.iso8601Date(from: $0) }) {
                dateTaken = embedded
                dateSource = .embedded
            } else if let fromName = videoDef.dateTaken() {
                dateTaken = fromName
                dateSource = .filename
            }
        } else if let fromName = videoDef.dateTaken() {
            dateTaken = fromName
            dateSource = .filename
        }

        // 6. Technical fields from the first video track (best-effort: any
        //    missing/zero field becomes nil and renders as "—").
        var resolution = Size(width: 0, height: 0)
        var orientation: TiffOrientation?
        var codec: String?
        var frameRate: Double?
        var bitrate: Int?

        if let track = try await asset.loadTracks(withMediaType: .video).first {
            let (naturalSize, transform, nominalFrameRate, dataRate, formats) = try await track.load(
                .naturalSize, .preferredTransform, .nominalFrameRate, .estimatedDataRate, .formatDescriptions)

            resolution = Size(width: Int(abs(naturalSize.width)), height: Int(abs(naturalSize.height)))
            orientation = AVMetadataItemFactory.videoOrientation(fromTransform: transform)
            if nominalFrameRate > 0 { frameRate = Double(nominalFrameRate) }
            if dataRate > 0 { bitrate = Int(dataRate) }
            if let format = formats.first {
                codec = AVMetadataItemFactory.codecString(
                    fromMediaSubType: CMFormatDescriptionGetMediaSubType(format))
            }
        }

        let seconds = duration.seconds
        return VideoMetaData(
            resolution: resolution,
            duration: seconds.isFinite ? seconds : 0,
            dateTaken: dateTaken,
            dateTakenSource: dateSource,
            location: location,
            orientation: orientation,
            codec: codec,
            frameRate: frameRate,
            bitrate: bitrate,
            fileSize: fileSize
        )
    }
}

// MARK: - Errors

enum ImageRepositoryError: Error {
    case compressionFailed
    case invalidImageData
}
