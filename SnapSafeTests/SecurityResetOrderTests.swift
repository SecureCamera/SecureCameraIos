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

    func testConcurrentResetsRunTheStagesOnce() async {
        let spy = WipeSpy(held: true)
        let useCase = spy.useCase
        let first = useCase.startReset()
        await spy.waitUntilStarted()
        let second = useCase.startReset()
        spy.release()
        await first.value
        await second.value
        XCTAssertEqual(spy.started, 1, "stages ran \(spy.started) times for two overlapping resets, expected 1")
        XCTAssertEqual(spy.peakConcurrency, 1, "peak concurrent wipes was \(spy.peakConcurrency), expected 1")
    }

    func testResetCanRunAgainAfterTheFirstFinished() async {
        let spy = WipeSpy()
        let useCase = spy.useCase
        await useCase.reset()
        await useCase.reset()
        XCTAssertEqual(spy.started, 2, "two sequential resets ran the stages \(spy.started) times, expected 2")
    }
}
