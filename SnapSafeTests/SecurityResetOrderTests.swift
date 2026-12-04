//
//  SecurityResetOrderTests.swift
//  SnapSafe
//

import XCTest
@testable import SnapSafe

/// A wipe can be interrupted at any point (process kill, crash). The order of
/// its stages decides what such an interruption leaves behind, so it is
/// pinned here. See docs/tla/FINDINGS.md, design decision 3.
final class SecurityResetOrderTests: XCTestCase {

    /// Collects stage names in the order they ran.
    private actor Recorder {
        private(set) var events: [String] = []
        func record(_ name: String) { events.append(name) }
    }

    private func makeUseCase(recorder: Recorder) -> SecurityResetUseCase {
        SecurityResetUseCase(steps: SecurityWipeSteps(
            destroyKeys: { await recorder.record("keys") },
            deleteMedia: { await recorder.record("media") },
            eraseSettings: { await recorder.record("settings") }
        ))
    }

    func testWipeRunsEveryStageOnce() async {
        let recorder = Recorder()
        await makeUseCase(recorder: recorder).reset()
        let events = await recorder.events
        XCTAssertEqual(Set(events), ["keys", "media", "settings"])
        XCTAssertEqual(events.count, 3)
    }

    func testKeysAreDestroyedBeforeAnythingElse() async {
        let recorder = Recorder()
        await makeUseCase(recorder: recorder).reset()
        let events = await recorder.events
        XCTAssertEqual(events.first, "keys",
                       "once keys are gone, leftover data is unrecoverable even if the wipe is interrupted")
    }

    func testSettingsAreErasedLast() async {
        // The PIN record and failed-attempt counter are what let a later launch
        // notice an unfinished wipe, so they must survive until everything else is gone.
        let recorder = Recorder()
        await makeUseCase(recorder: recorder).reset()
        let events = await recorder.events
        XCTAssertEqual(events.last, "settings")
    }

    func testFullOrder() async {
        let recorder = Recorder()
        await makeUseCase(recorder: recorder).reset()
        let events = await recorder.events
        XCTAssertEqual(events, ["keys", "media", "settings"])
    }
}
