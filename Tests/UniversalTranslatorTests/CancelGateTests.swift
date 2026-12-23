import Dispatch
import Foundation
import LocalLLM
import os
import Testing

/// The second pass (Hy-MT2 7B) is cancelled when live captions need the GPU, and retried at the next pause. The
/// runners' cancel was a flag each completion cleared when it started, so a cancel that landed while the retry
/// still waited behind the cancelled attempt was lost: the retry ran to the end (its result then discarded) while
/// live captions waited (seen in a meeting: captions far behind with the second pass on, almost never with it off;
/// a process sample then showed the 7B's queue busy and the live model's idle).
@Suite(.timeLimit(.minutes(1))) struct CancelGateTests {
    /// Holds a serial queue until `release()`, as a running completion does.
    private final class Occupied: @unchecked Sendable {
        private let started = DispatchSemaphore(value: 0)
        private let gate = DispatchSemaphore(value: 0)
        init(_ queue: DispatchQueue) {
            queue.async { [self] in started.signal(); gate.wait() }
            started.wait()
        }
        func release() { gate.signal() }
    }

    @Test func aCancelReachesACompletionStillWaitingForTheQueue() async throws {
        let queue = DispatchQueue(label: "CancelGateTests.waiting")
        let gate = CancelGate()
        let running = Occupied(queue)
        // The retry is asked for while the queue is busy, then cancelled before the queue gets to it.
        let retry = Task { try await gate.run(on: queue) { isCancelled in isCancelled() } }
        try await Task.sleep(for: .milliseconds(100))
        gate.cancel()
        running.release()
        #expect(try await retry.value, "a cancel issued while the completion waited for the queue was lost")
    }

    @Test func aCancelStopsTheRunningCompletion() async throws {
        let queue = DispatchQueue(label: "CancelGateTests.running")
        let gate = CancelGate()
        let started = OSAllocatedUnfairLock(initialState: false)
        let completion = Task {
            try await gate.run(on: queue) { isCancelled -> Bool in
                started.withLock { $0 = true }
                let deadline = Date().addingTimeInterval(30) // only reached if the cancel never arrives
                while !isCancelled() { if Date() > deadline { return false }; usleep(1000) }
                return true
            }
        }
        while !started.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(1)) }
        gate.cancel()
        #expect(try await completion.value, "the running completion never saw the cancel")
    }

    @Test func completionsAskedForAfterACancelRunNormally() async throws {
        let queue = DispatchQueue(label: "CancelGateTests.after")
        let gate = CancelGate()
        let running = Occupied(queue)
        let cancelled = Task { try await gate.run(on: queue) { isCancelled in isCancelled() } }
        try await Task.sleep(for: .milliseconds(100))
        gate.cancel()
        // The live caption that caused the cancel is queued after it: it must run.
        let live = Task { try await gate.run(on: queue) { isCancelled in isCancelled() } }
        try await Task.sleep(for: .milliseconds(100))
        running.release()
        #expect(try await cancelled.value)
        #expect(try await live.value == false, "a completion asked for after the cancel was cancelled too")
        // And with nothing cancelled at all, nothing reports cancelled.
        #expect(try await gate.run(on: queue) { isCancelled in isCancelled() } == false)
    }
}
