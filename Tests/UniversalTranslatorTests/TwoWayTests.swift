import Foundation
import TranslatorCore
import Testing
@testable import UniversalTranslator

// Two-way captions (`TwoWayPair`): the mode is its own setting, valid only for English with a language two-way
// offers; it always listens with the multilingual Nemotron and turns spoken translations off. One-way answers are
// checked beside each two-way one, so a two-way branch can't leak into one-way.

@Suite struct TwoWayTests {
    private func settings(_ source: String, _ target: String, twoWay: Bool = true) -> AppSettings {
        var s = AppSettings.defaults
        s.sourceLocale = source
        s.targetLanguage = target
        s.twoWay = twoWay
        return s
    }

    @Test func aPairIsEnglishWithAnOfferedLanguageEitherWay() throws {
        let fromJapanese = try #require(TwoWayPair.of(source: "ja-JP", target: "en"))
        #expect(fromJapanese == TwoWayPair(englishLocale: "en-US", otherLocale: "ja-JP", englishLanguage: "en",
                                           otherLanguage: "ja", spokenSide: .other))
        let fromEnglish = try #require(TwoWayPair.of(source: "en-GB", target: "ja"))
        #expect(fromEnglish == TwoWayPair(englishLocale: "en-GB", otherLocale: "ja-JP", englishLanguage: "en",
                                          otherLanguage: "ja", spokenSide: .english))
        #expect(fromEnglish.title == "English ⇄ Japanese" && fromJapanese.title == "Japanese ⇄ English")
        #expect(TwoWayPair.of(source: "ko-KR", target: "en")?.otherLanguage == "ko")
        #expect(TwoWayPair.of(source: "en-US", target: "ko")?.otherLocale == "ko-KR")
        for (source, target) in [("fr-FR", "en"), ("en-US", "fr"), ("ja-JP", "ko"), ("ja-JP", "ja"), ("en-US", "en"),
                                 ("zh-CN", "en"), ("en-US", "zh-Hant"), ("zh-TW", "en")] {
            #expect(TwoWayPair.of(source: source, target: target) == nil, "\(source) → \(target)")
        }
    }

    @Test func chineseAndKoreanPairsKeepTheirScriptAndRegion() throws {
        let all: Set<String> = ["ja", "zh", "ko"]
        let taiwan = try #require(TwoWayPair.of(source: "zh-TW", target: "en", offered: all))
        #expect(taiwan.otherLocale == "zh-TW" && Locale.Language(identifier: taiwan.otherLanguage).maximalIdentifier == "zh-Hant-TW")
        #expect(try #require(TwoWayPair.of(source: "en-US", target: "zh-Hant", offered: all)).otherLocale == "zh-TW")
        #expect(try #require(TwoWayPair.of(source: "en-US", target: "zh-Hans", offered: all)).otherLocale == "zh-CN")
        #expect(try #require(TwoWayPair.of(source: "en-US", target: "ko", offered: all)).otherLocale == "ko-KR")
        #expect(try #require(TwoWayPair.of(source: "zh-CN", target: "en", offered: all)).otherLanguage == "zh")
    }

    @Test func theSettingTurnsTwoWayOnOnlyForAPair() {
        #expect(settings("ja-JP", "en").twoWayPair != nil)
        #expect(settings("ja-JP", "en", twoWay: false).twoWayPair == nil)
        #expect(settings("fr-FR", "ja").twoWayPair == nil)
        #expect(AppSettings.defaults.twoWay == false)
    }

    @Test @MainActor func storedSettingsWithoutTheModeLoadOneWay() throws {
        let old = try SettingsStore.decodeMergingDefaults(Data(#"{"sourceLocale":"ja-JP","targetLanguage":"en"}"#.utf8))
        #expect(!old.twoWay && old.twoWayPair == nil)
        let on = try SettingsStore.decodeMergingDefaults(Data(#"{"sourceLocale":"ja-JP","targetLanguage":"en","twoWay":true}"#.utf8))
        #expect(on.twoWayPair != nil)
    }

    @Test func twoWayListensWithTheMultilingualNemotronWhateverIsChosen() {
        var s = settings("en-US", "ja")
        s.recognizer = .appleSpeech
        #expect(LocalModel.speech(for: s) == .nemotronMultilingual)
        #expect(s.listeningRecognizer == .nemotron)
        for apple in [true, false] {
            #expect(TranslatorController.recognizer(for: s, nemotronReady: true, hasAppleModels: apple) == .nemotron)
        }
        s.twoWay = false
        #expect(LocalModel.speech(for: s) == .nemotronLatin)
        #expect(s.listeningRecognizer == .appleSpeech)
        #expect(TranslatorController.recognizer(for: s, nemotronReady: true, hasAppleModels: true) == .appleSpeech)
        s.recognizer = .nemotron
        #expect(TranslatorController.recognizer(for: s, nemotronReady: false, hasAppleModels: true) == .appleSpeech)
    }

    @Test func twoWayRunsTheAutoPromptAndResetsEveryTurn() throws {
        typealias Setup = NemotronRecognizer.Setup
        func setup(_ locale: String, _ pair: TwoWayPair?, prompt: String? = nil, reset: Bool = false) -> Setup {
            NemotronRecognizer.setup(locale: locale, twoWay: pair, promptOverride: prompt, resetsEveryTurn: reset)
        }
        let english = try #require(TwoWayPair.of(source: "en-US", target: "ja"))
        #expect(setup("en-US", english) == Setup(model: .nemotronMultilingual, prompt: "auto", defersTurnEnds: false,
                                                 resetsEveryTurn: true, writesTraditional: false,
                                                 splitsAtLanguageChange: true, wordLocale: "ja-JP"))
        let japanese = try #require(TwoWayPair.of(source: "ja-JP", target: "en"))
        #expect(setup("ja-JP", japanese) == Setup(model: .nemotronMultilingual, prompt: "auto", defersTurnEnds: false,
                                                  resetsEveryTurn: true, writesTraditional: false,
                                                  splitsAtLanguageChange: true, wordLocale: "ja-JP"))
        let toTaiwan = try #require(TwoWayPair.of(source: "en-US", target: "zh-Hant", offered: ["zh"]))
        #expect(setup("en-US", toTaiwan).writesTraditional)
        let taiwan = try #require(TwoWayPair.of(source: "zh-TW", target: "en", offered: ["zh"]))
        #expect(setup("zh-TW", taiwan) == Setup(model: .nemotronMultilingual, prompt: "auto", defersTurnEnds: false,
                                                resetsEveryTurn: true, writesTraditional: true,
                                                splitsAtLanguageChange: true, wordLocale: "zh-TW"))
        // One language, as before two-way existed (and the measurement's test hooks).
        #expect(setup("ja-JP", nil) == Setup(model: .nemotronMultilingual, prompt: "ja-JP", defersTurnEnds: true,
                                             resetsEveryTurn: false, writesTraditional: false))
        #expect(setup("en-US", nil) == Setup(model: .nemotronLatin, prompt: "en-US", defersTurnEnds: false,
                                             resetsEveryTurn: false, writesTraditional: false))
        #expect(setup("zh-TW", nil) == Setup(model: .nemotronMultilingual, prompt: "zh-CN", defersTurnEnds: false,
                                             resetsEveryTurn: false, writesTraditional: true))
        #expect(setup("ja-JP", nil, prompt: "auto", reset: true)
                == Setup(model: .nemotronMultilingual, prompt: "auto", defersTurnEnds: false, resetsEveryTurn: true,
                         writesTraditional: false))
    }

    @Test func aTurnIsSplitOnceItsWordsChangeLanguage() throws {
        func pieces(_ words: [(String, Double)]) -> [TimedPiece] { words.map { TimedPiece(text: $0.0, start: $0.1, end: $0.1 + 0.3) } }
        let english: [(String, Double)] = [("So", 1.0), (" that's", 1.3), (" the", 1.6), (" plan.", 1.9)]
        // Two Japanese words after English: maybe noise, not yet a change.
        #expect(NemotronRecognizer.languageCut(pieces(english + [(" 次の", 3.1), ("会議", 3.4)])) == nil)
        let cut = try #require(NemotronRecognizer.languageCut(pieces(english + [(" 次の", 3.1), ("会議", 3.4), ("は", 3.6)])))
        #expect(cut.count == 4 && cut.at == 3.1)
        // Decoding starts again after the last English word (its start + 0.3 s), not at the first Japanese word heard:
        // the words between were the ones the old stream lost.
        let words = pieces(english + [(" 次の", 3.1), ("会議", 3.4), ("は", 3.6)])
        #expect(abs(NemotronRecognizer.replayStart(words, cut: cut) - 2.2) < 1e-9)
        #expect(abs(NemotronRecognizer.replayStart(pieces([("So", 1.0), (" 次の", 1.1), ("会議", 1.2), ("は", 1.3)]), cut: (1, 1.1)) - 0.7) < 1e-9)
        // The English turn split off keeps its words and times; its own audio ends where the replay starts, so the
        // second listening pass doesn't hear the Japanese after it.
        let split = NemotronRecognizer.splitOffTurn(words, cut: cut, start: 0.5, replayFrom: 2.2, traditional: false)
        #expect(split.text == "So that's the plan." && split.isFinal && split.pieces.map(\.start) == [1.0, 1.3, 1.6, 1.9])
        #expect(split.start == 0.5 && split.end == 3.1 && split.audioEnd == 2.2)
        #expect(SecondListening.turnEnd(of: split) == 2.2)
        #expect(SecondListening.turnEnd(of: RecognizerResult(pieces: [], isFinal: true, start: 0, end: 4)) == 4)
        #expect(SecondListening.turnEnd(of: RecognizerResult(pieces: [], isFinal: true, start: 0, end: 4, audioEnd: 5)) == 4)
        // One language, or a short English start that belongs to the Japanese ("Right. 次の…"): no split.
        #expect(NemotronRecognizer.languageCut(pieces(english)) == nil)
        #expect(NemotronRecognizer.languageCut(pieces([("Right.", 1.0), (" 次の", 1.4), ("会議", 1.7), ("は", 1.9)])) == nil)
        // Japanese, then English: split too.
        let back = try #require(NemotronRecognizer.languageCut(pieces([("はい", 1.0), ("、", 1.2), (" Let's", 2.0),
                                                                       (" get", 2.2), (" started.", 2.4)])))
        #expect(back.count == 2 && back.at == 2.0)
        #expect(NemotronRecognizer.languageCut([TimedPiece(text: "So", start: 1, end: 1.2), TimedPiece(text: " that's", start: 1.3, end: 1.5),
                                                TimedPiece(text: " it.", start: 1.6, end: 1.8), TimedPiece(text: " 次の", start: nil, end: nil),
                                                TimedPiece(text: "会議", start: 3.4, end: 3.6), TimedPiece(text: "は", start: 3.6, end: 3.8)]) == nil)
    }

    @Test func twoWayCantStartWithoutItsSpeechModel() {
        var s = settings("en-US", "ja")
        s.translation.backend = .localLLM
        #expect(TranslatorController.modelsNeededToStart(for: s, hasAppleModels: true) == [.nemotronMultilingual])
        #expect(TranslatorController.modelsNeededToStart(for: s, hasAppleModels: false)
                == [.nemotronMultilingual, LocalModel.live(for: s)])
        s.twoWay = false
        #expect(TranslatorController.modelsNeededToStart(for: s, hasAppleModels: true).isEmpty)
        #expect(TranslatorController.modelsNeededToStart(for: s, hasAppleModels: false)
                == TranslatorController.requiredModels(for: s))
        #expect(EngineError.twoWayModelRequired("Nemotron").errorDescription?.contains("Two-way") == true)
    }

    @Test func memoryCountsTheModelTwoWayLoads() {
        var s = settings("en-US", "ja")
        s.recognizer = .appleSpeech
        let speech = MemoryEstimate.of(s, physicalMemory: 16 << 30).parts.first { $0.kind == .speech }
        #expect(speech?.title.contains(LocalModel.nemotronMultilingual.name) == true)
        s.twoWay = false
        #expect(!MemoryEstimate.of(s, physicalMemory: 16 << 30).parts.contains { $0.kind == .speech })
    }

    @Test func spokenTranslationsAreOffInTwoWay() {
        var s = settings("ja-JP", "en")
        s.speech.enabled = true
        s.translation.backend = .localLLM
        #expect(!SpeechOutput.speaks("Hello.", language: "en", in: s))
        s.twoWay = false
        #expect(SpeechOutput.speaks("Hello.", language: "en", in: s))
        #expect(!SpeechOutput.speaks("こんにちは。", language: "ja", in: s))
    }

    @Test func theNoteSaysWhatTwoWayDoesAndWhenItCant() {
        #expect(TwoWayPair.note(for: settings("ja-JP", "en", twoWay: false)).contains("English with Japanese, Korean"))
        let on = TwoWayPair.note(for: settings("ja-JP", "en"))
        #expect(on.contains("Japanese speech is translated into English and English speech into Japanese"))
        let off = TwoWayPair.note(for: settings("fr-FR", "en"))
        #expect(off.contains("go one way, into English"))
    }
}
