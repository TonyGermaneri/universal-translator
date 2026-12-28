import Foundation
import Testing
import TranslatorCore
@testable import UniversalTranslator

// Listening diagnostics (`DiagnosticsRecorder`, `ListeningDiagnostics`): the app's decisions with clock times, in a
// file and a badge on the captions, and never the words that were said.

@MainActor
@Suite struct DiagnosticsTests {
    private let utc = TimeZone(identifier: "UTC")!
    private let noon = Date(timeIntervalSince1970: 1_766_491_200.25)   // 2025-12-23 12:00:00.250 UTC

    @Test func eachDecisionIsALineWithItsClockTime() {
        #expect(ListeningDiagnostics.line(.turnEnded(pause: 0.84, by: "end-of-turn model"), at: noon, timeZone: utc)
                == "12:00:00.250 turn ended after a 0.84 s pause (end-of-turn model)")
        #expect(ListeningDiagnostics.describe(.restarted("after every turn")) == "speech recognition restarted (after every turn)")
        #expect(ListeningDiagnostics.describe(.level(dB: -47.4, voice: false)) == "input -47 dB, no voice")
        #expect(ListeningDiagnostics.describe(.sentence(words: 1, language: nil)) == "sentence finished, 1 word")
        #expect(ListeningDiagnostics.describe(.sentence(words: 12, language: "Japanese")) == "sentence finished, 12 words (Japanese)")
        #expect(ListeningDiagnostics.fileName(started: noon, timeZone: utc) == "Diagnostics 2025-12-23 12.00.00.txt")
    }

    @Test func theBadgeShowsTheLastDecisionAndTheInput() {
        #expect(ListeningDiagnostics.badge(last: (.restarted("long pause"), noon), level: (-52, false), timeZone: utc)
                == "12:00:00 recognition restarted · input -52 dB, no voice")
        #expect(ListeningDiagnostics.badge(last: nil, level: (-30, true), timeZone: utc) == "input -30 dB")
        #expect(ListeningDiagnostics.badge(last: nil, level: nil) == "")
    }

    @Test func aSessionWritesItsDecisionsButNoWords() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("DiagnosticsTests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let captions = CaptionStore()
        let recorder = DiagnosticsRecorder(captions: captions, folder: folder)
        recorder.record(.restarted("long pause"))   // not recording: nothing happens
        #expect(recorder.fileURL == nil && captions.diagnostic.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: folder.path))

        recorder.begin(mode: "two-way, English ⇄ Japanese", at: noon)
        let words = Tokenizer.tokens(from: [TimedPiece(text: "The secret launch date is March.", start: nil, end: nil)],
                                     isFinal: true, fallbackStart: 0, fallbackEnd: 1, locale: "en-US")
        recorder.record(.turnEnded(pause: 0.7, by: "pause limit"))
        recorder.record(.restarted("after every turn"))
        recorder.record(.level(dB: -44, voice: false))
        #expect(captions.diagnostic.contains("recognition restarted") && captions.diagnostic.hasSuffix("input -44 dB, no voice"))
        recorder.record(.sentence(words: ListeningDiagnostics.wordCount(words), language: "English"))
        recorder.end()
        #expect(captions.diagnostic.isEmpty && !recorder.isRecording)

        let url = try #require(recorder.fileURL)
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map { String($0.dropFirst(13)) }
        #expect(lines == ["listening started: two-way, English ⇄ Japanese", "turn ended after a 0.70 s pause (pause limit)",
                          "speech recognition restarted (after every turn)", "input -44 dB, no voice",
                          "sentence finished, 6 words (English)", "listening stopped"])
        #expect(!(try String(contentsOf: url, encoding: .utf8)).contains("secret"))
    }

    @Test func theModeNamesTheCaptionsAndLanguages() {
        var s = AppSettings.defaults
        s.sourceLocale = "ja-JP"
        s.targetLanguage = "en"
        #expect(DiagnosticsRecorder.mode(s) == "one-way, Japanese (Japan) → English")
        s.twoWay = true
        #expect(DiagnosticsRecorder.mode(s) == "two-way, Japanese ⇄ English")
        #expect(!AppSettings.defaults.diagnostics)
    }
}
