import Dispatch
import os

/// Cancellation for a runner's serial queue: `cancel()` stops the completion running now and every completion
/// already waiting for the queue; completions asked for after it run normally.
///
/// Each completion takes a ticket when it's asked for, not when the queue gets to it. A flag that each completion
/// cleared when it started lost a cancel that landed while the next completion was still queued: the second pass
/// preempted for live captions retried at the next pause, its retry queued behind the cancelled attempt, cleared
/// the flag and ran to the end on the GPU (its result then discarded) while the live caption waited.
public final class CancelGate: @unchecked Sendable {
    private let epoch = OSAllocatedUnfairLock(initialState: 0)

    public init() {}

    /// Cancels every completion asked for before this call, running or queued.
    public func cancel() {
        epoch.withLock { $0 += 1 }
    }

    /// Runs `body` on `queue` after the work already there. `body` gets a check that turns true once `cancel()`
    /// is called after this call, including while `body` is still waiting for the queue.
    public func run<T>(on queue: DispatchQueue, _ body: @escaping (_ isCancelled: () -> Bool) throws -> T) async throws -> T {
        let ticket = epoch.withLock { $0 }
        let isCancelled = { [epoch] in epoch.withLock { $0 } != ticket }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try body(isCancelled) })
            }
        }
    }
}
