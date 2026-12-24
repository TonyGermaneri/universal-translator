import Foundation
import Testing
@testable import TranslatorCore

/// The audio kept for the second listening pass, on the recognizer's timeline.
@Suite struct AudioHistoryTests {
    /// Sample i holds the value i, so a cut shows exactly where it came from.
    private func ramp(_ range: Range<Int>) -> [Float] { range.map(Float.init) }

    @Test func aStretchIsCutAtItsTimes() {
        let history = AudioHistory(seconds: 10)
        history.append(ramp(0..<16_000))
        history.append(ramp(16_000..<48_000))
        #expect(history.end == 3)
        let cut = history.audio(from: 1, to: 1.5)
        #expect(cut?.count == 8_000)
        #expect(cut?.first == 16_000 && cut?.last == 23_999)
        // Clamped to what was received; nothing before 0.
        #expect(history.audio(from: 2.5, to: 9)?.count == 8_000)
        #expect(history.audio(from: -1, to: 0.5)?.first == 0)
        #expect(history.audio(from: 3, to: 4) == nil)
        #expect(history.audio(from: 2, to: 2) == nil)
    }

    @Test func oldAudioIsDroppedButTheTimelineKeepsCounting() {
        let history = AudioHistory(seconds: 1)
        for second in 0..<5 { history.append(ramp(second * 16_000..<(second + 1) * 16_000)) }
        #expect(history.end == 5)
        #expect(history.audio(from: 4.5, to: 5)?.first == 72_000)
        #expect(history.audio(from: 4, to: 4.25)?.first == 64_000)
        #expect(history.audio(from: 1, to: 2) == nil)   // dropped
    }

    @Test func resetStartsANewTimeline() {
        let history = AudioHistory(seconds: 1)
        for second in 0..<3 { history.append(ramp(second * 16_000..<(second + 1) * 16_000)) }   // some dropped
        history.reset()
        #expect(history.end == 0)
        history.append(ramp(0..<16_000))
        #expect(history.audio(from: 0, to: 1)?.last == 15_999)
    }
}
