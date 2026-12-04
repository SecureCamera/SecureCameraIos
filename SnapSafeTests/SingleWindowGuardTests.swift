//
//  SingleWindowGuardTests.swift
//  SnapSafe
//

import XCTest
@testable import SnapSafe

/// The security model assumes exactly one PIN-verification flow exists at a time:
/// lockout counting, the wipe and the poison pill are not safe against two
/// concurrent `verifyPin` flows (see docs/tla/FINDINGS.md, "Known limits").
/// On iPad the only way to get a second flow is a second window, so the app must
/// stay full-screen only and must not opt in to multiple scenes.
///
/// If one of these tests fails, do not just update it. Re-run
/// `docs/tla/check.sh` with `FLOWS='{f1, f2}'`, fix the properties it reports,
/// and only then allow multiple windows.
final class SingleWindowGuardTests: XCTestCase {

    private let guidance = "Multiple windows would allow concurrent PIN verification flows. "
        + "See docs/tla/FINDINGS.md (design decision 6, known limits) before changing this."

    func testAppRequiresFullScreen() {
        let value = Bundle.main.object(forInfoDictionaryKey: "UIRequiresFullScreen")
        XCTAssertEqual(
            value as? Bool, true,
            "UIRequiresFullScreen is \(String(describing: value)), expected true. \(guidance)"
        )
    }

    func testAppDoesNotOptInToMultipleScenes() {
        let manifest = Bundle.main.object(forInfoDictionaryKey: "UIApplicationSceneManifest") as? [String: Any]
        let supportsMultiple = manifest?["UIApplicationSupportsMultipleScenes"] as? Bool ?? false
        XCTAssertFalse(
            supportsMultiple,
            "UIApplicationSupportsMultipleScenes is \(supportsMultiple), expected false. \(guidance)"
        )
    }
}
