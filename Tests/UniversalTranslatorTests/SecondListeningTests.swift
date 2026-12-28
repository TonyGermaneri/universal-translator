import Foundation
import LocalASR
import Testing
import TranslatorCore
@testable import UniversalTranslator

/// A speech model stand-in: answers from `replies` in order; with `holds`, waits until `release()` or `cancel()`.
private final class FakeHearing: SentenceHearing, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [String]
    private var holds: Bool
    private var released = false
    private var epoch = 0
    private(set) var calls: [(samples: Int, language: String)] = []
    private(set) var cancels = 0

    init(_ replies: [String], holds: Bool = false) {
        self.replies = replies
        self.holds = holds
    }

    func hear(samples: [Float], language: String) async throws -> String {
        let ticket = lock.withLock { () -> Int in
            calls.append((samples.count, language))
            return epoch
        }
        while lock.withLock({ holds && !released && epoch == ticket }) { try await Task.sleep(for: .milliseconds(5)) }
        return try lock.withLock {
            if epoch != ticket { throw WhisperError.cancelled }
            return replies.isEmpty ? "" : replies.removeFirst()
        }
    }

    func release() { lock.withLock { released = true } }
    func cancel() { lock.withLock { epoch += 1; cancels += 1 } }
    func close() {}
    var callCount: Int { lock.withLock { calls.count } }
}

private func token(_ text: String, _ start: Double, _ end: Double) -> Token {
    Token(text: text, start: start, end: end, isFinal: true)
}

/// The second listening pass: Whisper re-hears each finished sentence in the pauses (2026-12-23).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct SecondListeningTests {
    private let english = TwoWayPair.of(source: "en-US", target: "ja", offered: ["ja"])!

    // MARK: Decisions

    @Test func itsOffByDefaultAndNeedsItsModelAndMemory() {
        #expect(AppSettings.defaults.secondListening == false)
        var s = AppSettings.defaults
        #expect(!SecondListening.isOn(s, downloaded: true, memoryAllowed: true))
        s.secondListening = true
        #expect(SecondListening.isOn(s, downloaded: true, memoryAllowed: true))
        #expect(!SecondListening.isOn(s, downloaded: false, memoryAllowed: true))
        #expect(!SecondListening.isOn(s, downloaded: true, memoryAllowed: false))
    }

    @Test func oneWaySentencesAreReheardInTheSpeechLanguageAndTwoWayInTheirWordsLanguage() {
        #expect(SecondListening.locale(of: ["会議", "を"], twoWay: nil, speechLocale: "en-US") == "en-US")
        #expect(SecondListening.locale(of: [" Please", " restart", " it."], twoWay: english, speechLocale: "en-US") == english.englishLocale)
        #expect(SecondListening.locale(of: ["会議", "を", "始め", "ます"], twoWay: english, speechLocale: "en-US") == english.otherLocale)
        #expect(english.otherLocale.hasPrefix("ja"))
    }

    @Test func whisperLanguageCodes() {
        let known = WhisperRunner.knows(language:)
        #expect(SecondListening.whisperLanguage("ja-JP", known: known) == "ja")
        #expect(SecondListening.whisperLanguage("en-US", known: known) == "en")
        #expect(SecondListening.whisperLanguage("zh-TW", known: known) == "zh")
        #expect(SecondListening.whisperLanguage("ko-KR", known: known) == "ko")
        #expect(SecondListening.whisperLanguage("nb-NO", known: known) == "no")
        #expect(SecondListening.whisperLanguage("fil-PH", known: known) == "tl")
        #expect(SecondListening.whisperLanguage("ja-JP", known: { _ in false }) == nil)
        #expect(WhisperRunner.knows(language: "ja") && !WhisperRunner.knows(language: "xx"))
    }

    @Test func aTurnIsReheardWithAMarginEachSide() {
        let w = SecondListening.window(start: 10, end: 12)
        #expect(w.start == 10 - SecondListening.margin && w.end == 12 + SecondListening.margin)
        #expect(SecondListening.window(start: 0.1, end: 1).start == 0)
    }

    /// 2026-12-24: cutting sentences by estimated word times handed Whisper the wrong audio; turns have exact ends, and
    /// each sentence takes its part of the turn's text by lining the words up.
    @Test func eachSentenceTakesItsPartOfTheTurn() {
        let words = ["Windows", " Eleven", " needs", " UEFI", " with", " secure", " boot.", " Each", " guest", " books",
                     " from", " LVMF."]
        let heard = "Windows 11 needs UEFI with Secure Boot, so each guest boots from OVMF."
        #expect(SecondListening.part(of: heard, turnWords: words, range: 0..<7) == "Windows 11 needs UEFI with Secure Boot,")
        #expect(SecondListening.part(of: heard, turnWords: words, range: 7..<12) == "so each guest boots from OVMF.")
        // Whisper's extra words between two matches go to the side whose live words they replace.
        let short = ["Restart", " farm", " wear.", " Then", " check", " logs."]
        let full = "Restart it after the firmware update. Then check the logs."
        #expect(SecondListening.part(of: full, turnWords: short, range: 0..<3) == "Restart it after the firmware update.")
        #expect(SecondListening.part(of: full, turnWords: short, range: 3..<6) == "Then check the logs.")
        #expect(SecondListening.part(of: heard, turnWords: words, range: 0..<12) == heard)
        // Words the live model missed go with the sentence they're inside.
        let quiet = ["We", " need", " cluster."]
        #expect(SecondListening.part(of: "We need to migrate the machines to the new cluster.", turnWords: quiet, range: 0..<3)
                == "We need to migrate the machines to the new cluster.")
        #expect(SecondListening.part(of: "We need to migrate the machines to the new cluster.", turnWords: quiet, range: 1..<3)
                == "need to migrate the machines to the new cluster.")
        #expect(SecondListening.part(of: "", turnWords: quiet, range: 0..<3) == "")
    }

    @Test func japaneseIsLinedUpByCharacter() {
        let words = ["まず", "ファーム", "メラ", "です。", "win", "は", "セキュア", "ブート", "好き", "の", "u", "が", "必要"]
        let heard = "まずファームウェアです。Windows 11にはセキュアブート付きのUEFIが必要です。"
        #expect(SecondListening.part(of: heard, turnWords: words, range: 0..<4) == "まずファームウェアです。")
        #expect(SecondListening.part(of: heard, turnWords: words, range: 4..<13) == "Windows 11にはセキュアブート付きのUEFIが必要です。")
        #expect(SecondListening.joined(["まず。", "次に。"]) == "まず。次に。")
        #expect(SecondListening.joined(["First part", "", "second part."]) == "First part second part.")
    }

    @Test func theCommonSubsequenceIsInOrder() {
        let pairs = SecondListening.commonSubsequence(["a", "b", "c", "d"], ["a", "x", "c", "d", "e"])
        #expect(pairs.map(\.0) == [0, 2, 3] && pairs.map(\.1) == [0, 2, 3])
        #expect(SecondListening.commonSubsequence([], ["a"]).isEmpty)
    }

    @Test func whatWhisperHeardIsUsedUnlessItsEmptyMadeUpALoopOrFarTooLong() {
        #expect(SecondListening.verdict(heard: "Restart it after the firmware update.", live: "Restart it after the farm wear up date.") == .accepted)
        #expect(SecondListening.verdict(heard: "Restart it after the firmware update.", live: "restart it after the firmware update") == .same)
        #expect(SecondListening.verdict(heard: "[Music]", live: "okay") == .empty)
        #expect(SecondListening.verdict(heard: " (拍手) ", live: "はい") == .empty)
        #expect(SecondListening.verdict(heard: "Thank you for watching.", live: "okay so") == .madeUp)
        #expect(SecondListening.verdict(heard: "ご視聴ありがとうございました", live: "はい") == .madeUp)
        // Said for real: kept.
        #expect(SecondListening.verdict(heard: "Thanks for watching, everyone.", live: "thanks for watching every one") == .accepted)
        #expect(SecondListening.verdict(heard: "the the the the server", live: "the server") == .repeating)
        #expect(SecondListening.verdict(heard: "go back, go back, go back, go back", live: "go back") == .repeating)
        let long = Array(repeating: "word", count: 1).joined() + (1...40).map { " w\($0)" }.joined()
        #expect(SecondListening.verdict(heard: long, live: "one two three") == .tooLong)
        // Whisper's long loop (seen at sensitivity 0.9): written once, the rest of the text kept.
        let block = "First, the firmware. Windows 11 needs UEFI with secure boot."
        #expect(SecondListening.presented(Array(repeating: block, count: 4).joined(separator: " ") + " So each guest boots.",
                                          locale: "en-US") == block + " So each guest boots.")
        #expect(SecondListening.presented("Okay. " + Array(repeating: "we give it a virtual TPM", count: 3).joined(separator: ", "),
                                          locale: "en-US") == "Okay. we give it a virtual TPM")
        #expect(SecondListening.withoutLoops(String(repeating: "ゲストをシャットダウンします。", count: 3) + "以上です")
                == "ゲストをシャットダウンします。以上です")
        // Said twice, or a short phrase three times: not a long loop.
        let twice = "Can you hear me now? Can you hear me now?"
        #expect(SecondListening.withoutLoops(twice) == twice)
        #expect(SecondListening.withoutLoops("go back, go back, go back") == "go back, go back, go back")
        #expect(SecondListening.withoutLoops("はい、はい、はい") == "はい、はい、はい")
        #expect(SecondListening.withoutLoops("そうですね、そうですね、そうですね。") == "そうですね、そうですね、そうですね。")
        // A quiet speaker the live model mostly missed: many more words, still used.
        #expect(SecondListening.verdict(heard: "we need to migrate the remaining virtual machines to the new cluster tonight",
                                        live: "the new cluster") == .accepted)
    }

    @Test func chineseIsShownInTheScriptTheSpeechLocaleReads() {
        #expect(SecondListening.presented("我们会议开始", locale: "zh-TW") == "我們會議開始")
        #expect(SecondListening.presented("我們會議開始", locale: "zh-CN") == "我们会议开始")
        #expect(SecondListening.presented(" [Music] okay ", locale: "en-US") == "okay")
    }

    /// Option A (chosen 2026-12-23).
    @Test func withoutASecondTranslationPassTheLiveModelTranslatesCorrectedSentencesAgain() {
        #expect(SecondListening.retranslatesWithLiveModel(secondListening: true, revision: .off, backend: .localLLM))
        #expect(!SecondListening.retranslatesWithLiveModel(secondListening: false, revision: .off, backend: .localLLM))
        #expect(!SecondListening.retranslatesWithLiveModel(secondListening: true, revision: .localLLMLarge, backend: .localLLM))
        #expect(!SecondListening.retranslatesWithLiveModel(secondListening: true, revision: .off, backend: .lmStudio))
        #expect(!SecondListening.retranslatesWithLiveModel(secondListening: true, revision: .off, backend: .none))
    }

    @Test func onlySentencesHeardDifferentlyAreTranslatedAgainByTheLiveModel() {
        #expect(SecondListening.revises(heard: nil, translated: "a b", onlyWhenHeardDifferently: false))
        #expect(SecondListening.revises(heard: "a b", translated: "a b", onlyWhenHeardDifferently: false))
        #expect(!SecondListening.revises(heard: nil, translated: "a b", onlyWhenHeardDifferently: true))
        #expect(!SecondListening.revises(heard: "A b.", translated: "a b", onlyWhenHeardDifferently: true))
        #expect(SecondListening.revises(heard: "a firmware b", translated: "a b", onlyWhenHeardDifferently: true))
    }

    @Test func aSecondTranslationWaitsForAPauseButARetranslationOnlyForLiveTranslation() {
        func may(paused: Bool = true, inProgress: Bool = false, busy: Bool = false, blocked: Bool = false, a: Bool = false) -> Bool {
            SecondListening.revisionMayStart(speakerPaused: paused, sentenceInProgress: inProgress, liveBusy: busy,
                                             blocked: blocked, onlyHeardDifferently: a)
        }
        // The second translation pass (as before): a pause, nothing in progress, nothing running, not blocked.
        #expect(may())
        #expect(!may(paused: false))
        #expect(!may(inProgress: true))
        #expect(!may(busy: true))
        #expect(!may(blocked: true))
        // The live model re-translating corrections: whenever no live translation runs.
        #expect(may(paused: false, inProgress: true, a: true))
        #expect(!may(paused: false, busy: true, a: true))
        #expect(!may(blocked: true, a: true))
    }

    @Test func liveCaptionsCancelTheSecondPassButNotARetranslation() {
        #expect(SecondListening.liveCancelsRevision(onlyHeardDifferently: false))
        #expect(!SecondListening.liveCancelsRevision(onlyHeardDifferently: true))
    }

    @Test func itStartsOnlyWhileNoLiveTranslationRuns() {
        #expect(SecondListening.mayRun(liveBusy: false))
        #expect(!SecondListening.mayRun(liveBusy: true))
    }

    @Test func theMemoryEstimateCountsWhisperOnlyWhenItsOn() {
        var s = AppSettings.defaults
        let off = MemoryEstimate.of(s, physicalMemory: 16 << 30)
        s.secondListening = true
        let on = MemoryEstimate.of(s, physicalMemory: 16 << 30)
        #expect(!off.parts.contains { $0.kind == .secondListening })
        #expect(on.parts.contains { $0.kind == .secondListening && $0.bytes == LocalModel.whisper.bytes })
        #expect(on.bytes - off.bytes == LocalModel.whisper.bytes)
    }

    // MARK: The pass

    private func pass(_ hearing: FakeHearing?, seconds: Double = 5) -> (SecondListeningPass, Delivered) {
        let pass = SecondListeningPass()
        if let hearing { pass.adopt(hearing) }
        pass.begin()
        pass.history.append([Float](repeating: 0.1, count: Int(seconds * AudioHistory.sampleRate)))
        let delivered = Delivered()
        pass.deliver = { text, id in delivered.items.append((text, id)) }
        return (pass, delivered)
    }

    private final class Delivered {
        var items: [(text: String, id: UUID)] = []
    }

    /// Waits up to `seconds` of real time (CI machines can be slow: a fixed 30 ms wait failed on one, 2026-12-24).
    private static let patience = 10.0

    private func waitFor(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(Self.patience)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
    }

    /// Ticks as the pipeline does (every 50 ms here 5 ms), with no live translation running, until `condition`.
    private func ticking(_ pass: SecondListeningPass, until condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(Self.patience)
        while !condition(), Date() < deadline {
            pass.pump(mayRun: true)
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func words(_ spec: [(String, Double, Double)]) -> [Token] { spec.map { token($0.0, $0.1, $0.2) } }

    @Test func aReheardTurnReplacesTheLiveTextOfItsSentences() async {
        let hearing = FakeHearing(["Restart it after the firmware update. Then check the logs."])
        let (pass, delivered) = pass(hearing)
        let turn = words([(" Restart", 1, 1.4), (" farm", 1.4, 1.8), (" wear.", 1.8, 2.2), (" Then", 2.4, 2.6),
                          (" check", 2.6, 2.9), (" logs.", 3, 3.4)])
        pass.turnFinished(words: turn, start: 0.8, end: 3.6, locale: "en-US")
        let ids = [UUID(), UUID()]
        pass.enqueue(id: ids[0], tokens: Array(turn[0..<3]), live: "Restart farm wear.")
        pass.pump(mayRun: false)
        try? await Task.sleep(for: .milliseconds(50))   // a hearing would have started by now
        #expect(hearing.callCount == 0)
        #expect(delivered.items.isEmpty)
        pass.pump(mayRun: true)
        await waitFor { hearing.callCount == 1 }
        await waitFor { !delivered.items.isEmpty }
        #expect(delivered.items.map(\.text) == ["Restart it after the firmware update."])
        // The turn's second sentence settles later and takes the rest, without hearing the turn again.
        var settled = Array(turn[3...])
        settled[0].text = "  Then"   // settled words can carry an added space; their times identify them
        pass.enqueue(id: ids[1], tokens: settled, live: "Then check logs.")
        #expect(delivered.items.map(\.text) == ["Restart it after the firmware update.", "Then check the logs."])
        #expect(delivered.items.map(\.id) == ids)
        #expect(ids.map { pass.verdicts[$0] } == ["accepted", "accepted"])
        #expect(hearing.callCount == 1)
        // The turn from 0.8 − 0.3 s to 3.6 + 0.3 s, in English.
        #expect(hearing.calls.first?.samples == Int((3.9 - 0.5) * AudioHistory.sampleRate))
        #expect(hearing.calls.first?.language == "en")
    }

    @Test func aSentenceAcrossTwoTurnsTakesAPartOfEach() async {
        let hearing = FakeHearing(["So the first", "part ends here."])
        let (pass, delivered) = pass(hearing)
        let a = words([(" So", 1, 1.2), (" the", 1.2, 1.4), (" first", 1.4, 1.8)])
        let b = words([(" part", 2.5, 2.8), (" end", 2.8, 3), (" hear.", 3, 3.3)])
        pass.turnFinished(words: a, start: 0.9, end: 2, locale: "en-US")
        pass.turnFinished(words: b, start: 2, end: 3.5, locale: "en-US")
        pass.enqueue(id: UUID(), tokens: a + b, live: "So the first part end hear.")
        await ticking(pass) { !delivered.items.isEmpty }
        #expect(delivered.items.map(\.text) == ["So the first part ends here."])
        #expect(hearing.callCount == 2)
    }

    @Test func aRejectedHearingKeepsTheLiveText() async {
        let (pass, delivered) = pass(FakeHearing(["[Music]"]))
        let turn = words([(" okay", 1, 1.3)])
        pass.turnFinished(words: turn, start: 0.9, end: 1.5, locale: "en-US")
        let id = UUID()
        pass.enqueue(id: id, tokens: turn, live: "okay")
        pass.pump(mayRun: true)
        await waitFor { !delivered.items.isEmpty }
        #expect(delivered.items.map(\.text) == ["okay"])
        #expect(pass.verdicts[id] == "empty")
    }

    @Test func withoutTheModelOrTheAudioOrALanguageOrItsTurnTheLiveTextGoesOnAtOnce() async {
        let (unloaded, toldUnloaded) = pass(nil)
        let a = words([(" a", 1, 2)])
        unloaded.turnFinished(words: a, start: 1, end: 2, locale: "en-US")
        let unloadedID = UUID()
        unloaded.enqueue(id: unloadedID, tokens: a, live: "a")
        #expect(toldUnloaded.items.map(\.text) == ["a"])
        #expect(unloaded.verdicts[unloadedID] == "not loaded")

        let hearing = FakeHearing(["never"])
        let (pass, delivered) = pass(hearing)
        let b = words([(" b", 1, 2)])
        pass.turnFinished(words: b, start: 1, end: 2, locale: "xx-XX")
        let ids = [UUID(), UUID(), UUID()]
        pass.enqueue(id: ids[0], tokens: b, live: "b")
        #expect(delivered.items.map(\.text) == ["b"])
        pass.enqueue(id: ids[1], tokens: words([(" stray", 7, 8)]), live: "stray")   // no turn has it
        #expect(delivered.items.map(\.text) == ["b", "stray"])
        let c = words([(" c", 100, 101)])
        pass.turnFinished(words: c, start: 100, end: 101, locale: "en-US")
        pass.enqueue(id: ids[2], tokens: c, live: "c")
        pass.pump(mayRun: true)   // audio from 100 s: not received
        #expect(delivered.items.map(\.text) == ["b", "stray", "c"])
        #expect(ids.map { pass.verdicts[$0] } == ["language unknown", "no turn", "audio gone"])
        #expect(hearing.callCount == 0)
    }

    @Test func stoppingMidHearingKeepsTheLiveTextAndIgnoresTheLateResult() async {
        let hearing = FakeHearing(["Heard late."], holds: true)
        let (pass, delivered) = pass(hearing)
        let id = UUID()
        let turn = words([(" heard", 1, 2)])
        pass.turnFinished(words: turn, start: 1, end: 2, locale: "en-US")
        pass.enqueue(id: id, tokens: turn, live: "herd")
        pass.pump(mayRun: true)
        await waitFor { hearing.callCount == 1 }
        pass.flush()
        #expect(hearing.cancels == 1)
        #expect(delivered.items.map(\.text) == ["herd"])
        #expect(delivered.items.map(\.id) == [id])
        #expect(pass.verdicts[id] == "not heard: stopped")
        // The next turn starts before the cancelled hearing reports back; that late report mustn't touch it.
        let next = words([(" next", 3, 3.5)])
        pass.turnFinished(words: next, start: 2.9, end: 3.6, locale: "en-US")
        pass.pump(mayRun: true)
        #expect(pass.isHearing)
        try? await Task.sleep(for: .milliseconds(50))   // the cancelled hearing has thrown by now
        #expect(pass.isHearing)
        pass.pump(mayRun: true)
        #expect(hearing.callCount == 2)   // still one at a time
        hearing.release()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(delivered.items.count == 1)   // the cancelled hearing's result isn't delivered again
    }

    @Test func turnsAreHeardOneAtATimeInOrder() async {
        let hearing = FakeHearing(["One heard.", "Two heard."], holds: true)
        let (pass, delivered) = pass(hearing)
        let ids = [UUID(), UUID()]
        let one = words([(" one", 1, 1.5)]), two = words([(" two", 2, 2.5)])
        pass.turnFinished(words: one, start: 0.9, end: 1.6, locale: "en-US")
        pass.turnFinished(words: two, start: 1.6, end: 2.6, locale: "en-US")
        pass.enqueue(id: ids[0], tokens: one, live: "won")
        pass.enqueue(id: ids[1], tokens: two, live: "too")
        pass.pump(mayRun: true)
        pass.pump(mayRun: true)
        await waitFor { hearing.callCount == 1 }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(hearing.callCount == 1)   // the second waits for the first
        hearing.release()
        await waitFor { delivered.items.count == 1 }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(hearing.callCount == 1)   // finishing a turn doesn't start the next: the next tick does
        await ticking(pass) { delivered.items.count == 2 }
        #expect(delivered.items.map(\.id) == ids)
        #expect(delivered.items.map(\.text) == ["One heard.", "Two heard."])
    }

    @Test func aFullQueueAndStoppingKeepTheLiveText() async {
        let (pass, delivered) = pass(FakeHearing([]))
        var ids: [UUID] = []
        for i in 0...SecondListening.maxQueued {
            let turn = words([(" s\(i)", Double(i) * 0.1, Double(i) * 0.1 + 0.05)])
            pass.turnFinished(words: turn, start: Double(i) * 0.1, end: Double(i) * 0.1 + 0.1, locale: "en-US")
            ids.append(UUID())
            pass.enqueue(id: ids[i], tokens: turn, live: "s\(i)")
        }
        #expect(delivered.items.map(\.id) == [ids[0]])   // the oldest turn waiting gave way
        #expect(pass.verdicts[ids[0]] == "queue full")
        pass.flush()
        #expect(delivered.items.map(\.id) == ids)
        #expect(delivered.items.map(\.text) == ids.indices.map { "s\($0)" })
    }
}
