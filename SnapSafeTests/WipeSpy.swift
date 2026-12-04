//
//  WipeSpy.swift
//  SnapSafeTests
//

import Foundation
@testable import SnapSafe

/// Counts how often each wipe stage ran, and optionally holds the wipe open so a
/// test can ask for a second wipe while the first is still in flight.
final class WipeSpy: @unchecked Sendable {
    private let lock = NSLock()
    private var runs = 0
    private var concurrent = 0
    private var peak = 0
    private let gate: AsyncStream<Void>?
    private var gateContinuation: AsyncStream<Void>.Continuation?

    init(held: Bool = false) {
        if held {
            var continuation: AsyncStream<Void>.Continuation?
            gate = AsyncStream { continuation = $0 }
            gateContinuation = continuation
        } else {
            gate = nil
        }
    }

    /// Number of wipes that have started their first stage.
    var started: Int { lock.lock(); defer { lock.unlock() }; return runs }
    /// Highest number of wipes that were ever running at the same moment.
    var peakConcurrency: Int { lock.lock(); defer { lock.unlock() }; return peak }

    /// Lets a held wipe proceed.
    func release() { gateContinuation?.yield(); gateContinuation?.finish() }

    var useCase: SecurityResetUseCase {
        SecurityResetUseCase(steps: SecurityWipeSteps(
            destroyKeys: { [self] in
                begin()
                if let gate { for await _ in gate { break } }
            },
            deleteMedia: {},
            eraseSettings: { [self] in end() }
        ))
    }

    private func begin() {
        lock.lock()
        runs += 1
        concurrent += 1
        peak = max(peak, concurrent)
        lock.unlock()
    }

    private func end() {
        lock.lock()
        concurrent -= 1
        lock.unlock()
    }
}

extension WipeSpy {
    /// Waits until a wipe has begun its first stage.
    func waitUntilStarted() async {
        while started == 0 { try? await Task.sleep(for: .milliseconds(5)) }
    }
}
