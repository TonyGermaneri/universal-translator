import Foundation

/// The last stretch of audio the recognizer heard, 16 kHz mono, on the recognizer's own timeline (seconds of audio
/// received since listening started: what token times count), so a finished sentence's audio can be cut out again for
/// the second listening pass. Appended from the audio thread, read from the main actor.
public final class AudioHistory: @unchecked Sendable {
    public static let sampleRate = 16_000.0
    private let capacity: Int
    private let lock = NSLock()
    private var samples: [Float] = []
    /// Samples received before `samples[0]`: dropped from the front.
    private var dropped = 0

    /// Keeps the last `seconds` of audio.
    public init(seconds: Double = 90) {
        capacity = Int(seconds * Self.sampleRate)
        samples.reserveCapacity(capacity + capacity / 4)
    }

    /// Seconds received so far: the timeline's present.
    public var end: Double {
        lock.lock(); defer { lock.unlock() }
        return Double(dropped + samples.count) / Self.sampleRate
    }

    public func append(_ new: [Float]) {
        lock.lock(); defer { lock.unlock() }
        samples += new
        // Trim in steps of a quarter of the capacity, not on every buffer.
        if samples.count > capacity + capacity / 4 {
            let drop = samples.count - capacity
            samples.removeFirst(drop)
            dropped += drop
        }
    }

    /// The audio from `start` to `end` seconds, clamped to what was received; nil if any of it was already dropped or
    /// the range is empty.
    public func audio(from start: Double, to end: Double) -> [Float]? {
        lock.lock(); defer { lock.unlock() }
        let first = Int((max(0, start) * Self.sampleRate).rounded()) - dropped
        let last = min(Int((end * Self.sampleRate).rounded()) - dropped, samples.count)
        guard first >= 0, last > first else { return nil }
        return Array(samples[first..<last])
    }

    public func reset() {
        lock.lock(); defer { lock.unlock() }
        samples.removeAll(keepingCapacity: true)
        dropped = 0
    }
}
