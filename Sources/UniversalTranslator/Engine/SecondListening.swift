import Foundation
import TranslatorCore

/// The second listening pass's decisions (Settings → General → Speech recognition → "Second listening pass"): a
/// larger speech model (Whisper large-v3-turbo) re-hears each finished sentence's audio while nobody is speaking, and
/// its text replaces the live recognizer's on the original line, in the transcript and for the second translation pass.
/// Measured on the sloppy two-way meeting (2026-12-23, per one-language turn): English 95 %, quiet English 86 %,
/// Japanese 87 % of words right, against the live model's 92, 70 and 77 %.
enum SecondListening {
    /// Audio kept on each side of a turn, as in the measurement (scripts/evaluate.py --whisper).
    static let margin = 0.3
    /// How long a finished sentence's second translation pass waits for the re-heard text (the pass runs only in
    /// pauses, and live captions interrupt it). The translation pass alone waits `LiveTranslationController.finalSourceWait`.
    static let finalSourceWait = 30.0
    /// Turns waiting beyond this many keep the live text (a meeting without pauses).
    static let maxQueued = 12
    /// Heard turns kept for sentences still to claim their words (a sentence settles after its translation finishes).
    static let maxTurnsKept = 24

    /// Settings' explanation, under the switch.
    static let note = "A larger speech model (Whisper) listens to each finished sentence again while nobody is speaking. "
        + "When it hears it better, it corrects the original line and the saved transcript, and the sentence is translated "
        + "again. It helps most with quiet or technical speech. Live captions don't wait for it. "
        + "Adds \(MemoryEstimate.gigabytes(LocalModel.whisper.bytes)) of memory while listening."

    /// The speech locale a finished sentence is re-heard in: two-way, the one its words' script says (`TwoWayScript`);
    /// one-way, the "I speak" locale.
    static func locale(of words: [String], twoWay: TwoWayPair?, speechLocale: String) -> String {
        guard let twoWay else { return speechLocale }
        return twoWay.locale(TwoWayScript.side(of: words))
    }

    /// Whisper's code for a speech locale ("ja-JP" → "ja"); nil when `known` (Whisper's language list) doesn't have it.
    static func whisperLanguage(_ locale: String, known: (String) -> Bool) -> String? {
        guard let code = Locale(identifier: locale).language.languageCode?.identifier.lowercased() else { return nil }
        let whisper = switch code {
        case "nb", "nn": "no"      // Whisper has one Norwegian
        case "fil": "tl"           // and calls Filipino Tagalog
        default: code
        }
        return known(whisper) ? whisper : nil
    }

    /// Where a finished turn's audio ends for the pass: its own audio's end when the recognizer knows it ends sooner (a
    /// turn split at a language change), else the result's end.
    static func turnEnd(of result: RecognizerResult) -> Double {
        result.audioEnd.map { min($0, result.end) } ?? result.end
    }

    /// The stretch of audio re-heard for a turn from `start` to `end` (seconds on the audio timeline).
    static func window(start: Double, end: Double) -> (start: Double, end: Double) {
        (max(0, start - margin), end + margin)
    }

    /// A sentence's part of its turn's re-heard text: `range` is which of the turn's live words (`turnWords`) the
    /// sentence holds. Whisper's text is lined up with the live words (longest common subsequence of their words, or
    /// characters for Japanese and Chinese) and cut where the sentence's first and last words fall. Whisper's words
    /// between two matched ones are shared in proportion to the live words on each side of the cut (the live model
    /// often heard fewer); punctuation stays with the word before it. The whole turn: all of it.
    static func part(of heard: String, turnWords: [String], range: Range<Int>) -> String {
        let spaceless = (turnWords.joined() + heard).unicodeScalars.contains(where: TextJoiner.isSpacelessScript)
        let unit: LanguageProfile.Unit = spaceless ? .character : .word
        var live: [String] = [], wordStart: [Int] = []
        for word in turnWords {
            wordStart.append(live.count)
            live += RevisionPolicy.contentUnits(word, unit: unit)
        }
        wordStart.append(live.count)
        let pieces = spaceless ? heard.map(String.init) : heard.split(whereSeparator: \.isWhitespace).map(String.init)
        var units: [String] = [], pieceOf: [Int] = []
        for (i, piece) in pieces.enumerated() {
            for u in RevisionPolicy.contentUnits(piece, unit: unit) {
                units.append(u)
                pieceOf.append(i)
            }
        }
        let matches = commonSubsequence(live, units)
        /// Where in `pieces` the live boundary before unit `b` falls.
        func boundary(_ b: Int) -> Int {
            if b <= 0 { return 0 }
            if b >= live.count { return pieces.count }
            let before = matches.last { $0.0 < b } ?? (-1, -1)
            let after = matches.first { $0.0 >= b } ?? (live.count, units.count)
            let liveBefore = b - before.0 - 1, liveAfter = after.0 - b, gap = after.1 - before.1 - 1
            let share = liveBefore + liveAfter == 0 ? 0 : Double(gap) * Double(liveBefore) / Double(liveBefore + liveAfter)
            let cut = before.1 + 1 + Int(share.rounded())
            return cut < units.count ? pieceOf[cut] : pieces.count
        }
        let lower = range.lowerBound == 0 ? 0 : boundary(wordStart[range.lowerBound])
        let upper = range.upperBound >= turnWords.count ? pieces.count : boundary(wordStart[range.upperBound])
        guard lower < upper else { return "" }
        return pieces[lower..<upper].joined(separator: spaceless ? "" : " ").trimmingCharacters(in: .whitespaces)
    }

    /// A sentence's parts from several turns, as one text.
    static func joined(_ parts: [String]) -> String {
        let spaceless = parts.joined().unicodeScalars.contains(where: TextJoiner.isSpacelessScript)
        return parts.filter { !$0.isEmpty }.joined(separator: spaceless ? "" : " ")
    }

    /// The index pairs of a longest common subsequence of `a` and `b`, in order.
    static func commonSubsequence(_ a: [String], _ b: [String]) -> [(Int, Int)] {
        guard !a.isEmpty, !b.isEmpty else { return [] }
        var length = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                length[i][j] = a[i] == b[j] ? length[i + 1][j + 1] + 1 : max(length[i + 1][j], length[i][j + 1])
            }
        }
        var pairs: [(Int, Int)] = [], i = 0, j = 0
        while i < a.count, j < b.count {
            if a[i] == b[j] { pairs.append((i, j)); i += 1; j += 1 }
            else if length[i + 1][j] >= length[i][j + 1] { i += 1 } else { j += 1 }
        }
        return pairs
    }

    /// Why the re-heard text is or isn't used in place of the live recognizer's.
    enum Verdict: String, Equatable {
        case accepted
        case same          // nothing to correct
        case empty         // only punctuation, or a sound tag such as [Music]
        case madeUp        // one of the phrases Whisper writes over silence or noise
        case repeating     // a decoding loop
        case tooLong       // far more text than the sentence had room for
    }

    /// Phrases Whisper is known to produce from silence, music or noise (its training subtitles' sign-offs). Used only
    /// when the live text doesn't say them too.
    static let madeUpPhrases = ["thank you for watching", "thanks for watching", "please subscribe", "subtitles by",
                                "amara.org", "ご視聴ありがとうございました", "チャンネル登録", "字幕", "시청해 주셔서 감사합니다",
                                "请不吝点赞", "字幕由"]

    static func verdict(heard: String, live: String) -> Verdict {
        let spoken = withoutSoundTags(heard)
        let heardUnits = units(spoken), liveUnits = units(live)
        if heardUnits.isEmpty { return .empty }
        let lowered = spoken.lowercased(), liveLowered = live.lowercased()
        if madeUpPhrases.contains(where: { lowered.contains($0) && !liveLowered.contains($0) }) { return .madeUp }
        if repeats(heardUnits) { return .repeating }
        if heardUnits.count > 3 * liveUnits.count + 20 { return .tooLong }
        if !RevisionPolicy.sourceDiffers(spoken, live) { return .same }
        return .accepted
    }

    /// The text a re-heard turn shows: sound tags removed, long loops written once (`withoutLoops`); Chinese in the
    /// script the speech locale reads (Whisper writes either).
    static func presented(_ heard: String, locale: String) -> String {
        var text = withoutLoops(withoutSoundTags(heard).trimmingCharacters(in: .whitespacesAndNewlines))
        if Locale(identifier: locale).language.languageCode?.identifier == "zh" {
            text = ChineseScript.convert(text, toTraditional: NemotronRecognizer.writesTraditional(locale))
        }
        return text
    }

    /// Option A (chosen 2026-12-23): with the second listening pass on and no second translation pass, a sentence the
    /// pass heard differently is translated again by the live model (no extra memory). Only on-device live
    /// translation: Apple's and LM Studio's go on as before.
    static func retranslatesWithLiveModel(secondListening: Bool, revision: RevisionBackend, backend: TranslatorKind) -> Bool {
        secondListening && revision == .off && backend == .localLLM
    }

    /// Whether a finished sentence gets a second translation: always with a second translation pass; with only the live
    /// model re-translating (`retranslatesWithLiveModel`), when the re-heard text differs from what it translated.
    static func revises(heard: String?, translated: String, onlyWhenHeardDifferently: Bool) -> Bool {
        guard onlyWhenHeardDifferently else { return true }
        guard let heard else { return false }
        return RevisionPolicy.sourceDiffers(heard, translated)
    }

    /// The shortest stretch `withoutLoops` takes for a loop: words, or characters in Japanese and Chinese.
    static let minLoopWords = 4, minLoopCharacters = 8
    /// How many times in a row a stretch must come for a loop (a speaker saying something twice isn't one).
    static let loopCopies = 3

    /// Whisper's long decoding loops written once: a stretch of at least `minLoopWords` words (`minLoopCharacters`
    /// characters without spaces) coming `loopCopies` or more times in a row, compared without case or punctuation, kept
    /// once (its last copy).
    /// Seen at voice detection sensitivity 0.9 (2026-12-24): a quiet speaker's two sentences, right, written four times
    /// (108 words for a sentence of 30; `tooLong` allows 110). Short loops ("go back, go back, ...") are `repeating`.
    static func withoutLoops(_ text: String) -> String {
        let spaceless = text.unicodeScalars.contains(where: TextJoiner.isSpacelessScript)
        let pieces = spaceless ? text.map(String.init) : text.split(whereSeparator: \.isWhitespace).map(String.init)
        let keys = pieces.map { String(String.UnicodeScalarView($0.lowercased().unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) })) }
        let minWidth = spaceless ? minLoopCharacters : minLoopWords
        var kept: [String] = [], i = 0
        func same(_ a: Int, _ b: Int, _ width: Int) -> Bool { (0..<width).allSatisfy { keys[a + $0] == keys[b + $0] } }
        while i < pieces.count {
            var loop: Int?
            var width = minWidth
            while i + loopCopies * width <= pieces.count {
                if keys[i + width] == keys[i], (1..<loopCopies).allSatisfy({ same(i, i + $0 * width, width) }) { loop = width; break }
                width += 1
            }
            guard let width = loop else { kept.append(pieces[i]); i += 1; continue }
            i += width
            while i + width <= pieces.count, same(i - width, i, width) { i += width }
            kept += pieces[i - width..<i]   // the last copy: its punctuation ends the stretch
        }
        return kept.joined(separator: spaceless ? "" : " ")
    }

    // MARK: Text helpers

    private static func withoutSoundTags(_ text: String) -> String {
        text.replacingOccurrences(of: #"\[[^\]]*\]|\([^)]*\)|（[^）]*）|♪+"#, with: "", options: .regularExpression)
    }

    /// Words, or characters in a script written without spaces: what's compared.
    private static func units(_ text: String) -> [String] {
        let unit: LanguageProfile.Unit = text.unicodeScalars.contains(where: TextJoiner.isSpacelessScript) ? .character : .word
        return RevisionPolicy.contentUnits(text, unit: unit)
    }

    /// The same unit or pair of units four times in a row ("the the the the", "はい、はい、はい、はい").
    private static func repeats(_ units: [String]) -> Bool {
        for width in 1...3 where units.count >= width * 4 {
            for start in 0...(units.count - width * 4) {
                let first = units[start..<start + width]
                if (1..<4).allSatisfy({ units[start + $0 * width..<start + ($0 + 1) * width].elementsEqual(first) }) { return true }
            }
        }
        return false
    }
}

extension SecondListening {
    /// Whether a finished sentence's second translation may start now. Never while a live translation runs, or while
    /// the other direction's does (`blocked`, two-way: they can share a model). The second translation pass also waits
    /// for the speaker to pause, so it never holds up live captions; the live model translating the second listening
    /// pass's corrections again (`onlyHeardDifferently`) doesn't: in a meeting with a side conversation a pause rarely
    /// came, and 3 of 17 corrected sentences were translated again (2026-12-24).
    static func revisionMayStart(speakerPaused: Bool, sentenceInProgress: Bool, liveBusy: Bool, blocked: Bool,
                                 onlyHeardDifferently: Bool) -> Bool {
        guard !liveBusy, !blocked else { return false }
        return onlyHeardDifferently || (speakerPaused && !sentenceInProgress)
    }

    /// Whether a live request cancels the running second translation. The second translation pass yields (it's retried
    /// at the next pause); the live model's re-translation of a correction runs to the end (about 0.3-0.5 s), and the
    /// live request waits behind it: cancelled whenever live captions moved on, 507 re-translations were started and
    /// 2 finished in one passage (2026-12-24).
    static func liveCancelsRevision(onlyHeardDifferently: Bool) -> Bool {
        !onlyHeardDifferently
    }

    /// Whether listening runs the pass: the setting is on, its model is downloaded, and macOS isn't short of memory.
    static func isOn(_ s: AppSettings, downloaded: Bool, memoryAllowed: Bool) -> Bool {
        s.secondListening && downloaded && memoryAllowed
    }

    /// Whether the pass may start re-hearing a sentence now: when no live translation is running. Once started it runs
    /// to the end (about 1-1.5 s), and a live translation asked for meanwhile runs slower (2.3 s instead of 0.5 s in
    /// tier2's self-test). Waiting for pauses instead starved it in a meeting with a side conversation: sentences
    /// waited over 100 s and most were never re-heard (2026-12-24, tier3 second_listening).
    static func mayRun(liveBusy: Bool) -> Bool {
        !liveBusy
    }
}

/// What the pipeline needs of the second listening pass (`SecondListeningPass`, Mac only: the iOS project compiles the
/// pipeline but doesn't link whisper.cpp).
@MainActor
protocol SecondListener: AnyObject {
    var history: AudioHistory { get }
    var deliver: ((String, UUID) -> Void)? { get set }
    func begin()
    func turnFinished(words: [Token], start: Double, end: Double, locale: String)
    func enqueue(id: UUID, tokens: [Token], live: String)
    func pump(mayRun: Bool)
    func flush()
}
