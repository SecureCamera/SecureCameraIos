//
//  SnapSafeScreenshotTests.swift
//  SnapSafeUITests
//
//  Created by Claude on 10/13/25.
//

import XCTest

/// Drives the real onboarding/PIN flow, then captures App Store screenshots.
/// Requires a Debug build (uses `-SeedSampleData`, see ContentView).
final class SnapSafeScreenshotTests: XCTestCase {

    private static let pin = "482916"
    var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments += ["-UITesting", "-SeedSampleData"]
        // Sample photos live outside the repo (../galleryimages by default; override with
        // SNAPSAFE_SAMPLE_IMAGES). The simulator can read host paths directly.
        let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let imagesDir = ProcessInfo.processInfo.environment["SNAPSAFE_SAMPLE_IMAGES"]
            ?? repoRoot.deletingLastPathComponent().appending(path: "galleryimages").path
        if FileManager.default.fileExists(atPath: imagesDir) {
            app.launchArguments += ["-SampleImagesDir", imagesDir]
            // Photo shown as the camera preview (simulators have no camera feed).
            app.launchArguments += ["-CameraBackdropFile", "f1259498_9251.jpg"]
        }
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
    }

    override func tearDownWithError() throws { app = nil }

    @MainActor
    func testGenerateScreenshots() throws {
        // Screenshots are generated on simulators (fastlane). On a real device the app already
        // has the owner's PIN and vault, the flow would seed sample photos into it, and Xcode's
        // test screen recording would trip the app's recording blocker.
        #if !targetEnvironment(simulator)
        throw XCTSkip("Screenshot generation runs on the simulator only (real devices hold real vault data).")
        #endif
        setupSnapshot(app)
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "App should launch")

        // Onboarding welcome page (fresh install only).
        if app.buttons["Skip"].waitForExistence(timeout: 5) {
            snapshot("01-Welcome")
            app.buttons["Skip"].tap()
            createPin()
        } else {
            unlock()
        }

        // Camera (unlocked root).
        let gallery = app.buttons["Gallery"]
        XCTAssertTrue(gallery.waitForExistence(timeout: 15), "Camera screen should show")
        snapshot("03-Camera")

        // Settings. Visiting it also gives the seeded photos time to encrypt and save.
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10), "Settings should open")
        sleep(1)
        snapshot("06-Settings")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(gallery.waitForExistence(timeout: 10), "Should return to the camera")

        // Let seeding finish, then open the gallery.
        sleep(15)
        gallery.tap()
        let firstPhoto = app.images.firstMatch
        XCTAssertTrue(firstPhoto.waitForExistence(timeout: 10), "Gallery should show photos")
        // Seeding is async: wait until all sample photos have been saved and shown.
        let deadline = Date().addingTimeInterval(30)
        while app.images.count < 5 && Date() < deadline { sleep(1) }
        XCTAssertGreaterThanOrEqual(app.images.count, 5, "All sample photos should appear")
        sleep(1)
        snapshot("04-Gallery")

        // Photo detail.
        firstPhoto.tap()
        sleep(2)
        snapshot("05-Photo-Detail")
    }

    // MARK: - Helpers

    @MainActor
    private func createPin() {
        let fields = app.secureTextFields
        let pin = fields["Enter PIN"].waitForExistence(timeout: 5) ? fields["Enter PIN"] : fields.firstMatch
        XCTAssertTrue(pin.waitForExistence(timeout: 5), "PIN field should exist")
        // Captured before typing: secure-field dots don't render in simulator screenshots.
        snapshot("02-PIN-Setup")
        pin.tap()
        pin.typeText(Self.pin)
        let confirm = fields["Confirm PIN"].exists ? fields["Confirm PIN"] : fields.element(boundBy: 1)
        confirm.tap()
        confirm.typeText(Self.pin)
        app.buttons["Set PIN"].tap()
    }

    private func unlock() {
        let field = app.secureTextFields.firstMatch
        if field.waitForExistence(timeout: 5) {
            field.tap()
            field.typeText(Self.pin)
            if app.buttons["Unlock"].exists { app.buttons["Unlock"].tap() }
        }
    }
}
