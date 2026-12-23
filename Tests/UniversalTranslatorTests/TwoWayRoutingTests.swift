import Foundation
import Testing
import TranslatorCore
@testable import UniversalTranslator

// Two-way captions' routing (`TwoWayRouter`), the pipeline's cut where a turn changes language, and the caption lines
// that each keep to one language (`CaptionStore.displayedParagraph`). The translators are passthroughs (live
// translation off), so a caption's translation is its original and the router's choice shows in `isReverse`.

@MainActor
@Suite struct TwoWayRoutingTests {
    private let japanese = TwoWayPair.of(source: "ja-JP", target: "en")!

    private func tokens(_ text: String, locale: String = "ja-JP", final: Bool = true) -> [Token] {
        Tokenizer.tokens(from: [TimedPiece(text: text, start: nil, end: nil)], isFinal: final, fallbackStart: 0,
                         fallbackEnd: 1, locale: locale)
    }

    private func sentence(_ text: String, complete: Bool = true) -> SourceFrontier.Sentence {
        var frontier = SourceFrontier()
        let words = tokens(text)
        return frontier.currentSentence(pending: words, stableCount: words.count, flushAll: complete, now: 1)
    }

    private func setUp() async throws -> (TwoWayRouter, CaptionStore, [UUID: String]) {
        let store = SettingsStore(defaults: UserDefaults(suiteName: "TwoWayRoutingTests-\(UUID())")!)
        store.settings.sourceLocale = "ja-JP"
        store.settings.targetLanguage = "en"
        store.settings.twoWay = true
        store.settings.translation.backend = .none
        store.settings.translation.revision = .off
        let captions = CaptionStore()
        let forward = LiveTranslationController(captions: captions, settings: store)
        let reverse = LiveTranslationController(captions: captions, settings: store)
        let directions = LiveTranslationController.Direction.both(japanese, settings: store.settings)
        try await forward.configure(direction: directions.forward)
        try await reverse.configure(direction: directions.reverse)
        return (TwoWayRouter(pair: japanese, forward: forward, reverse: reverse), captions, [:])
    }

    private func settle(_ router: TwoWayRouter) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while router.isBusy && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(!router.isBusy)
    }

    @Test func directionsGoBothWaysAndOnlyTheSettingsOwnUsesTheGlossary() throws {
        var s = AppSettings.defaults
        s.sourceLocale = "ja-JP"
        s.targetLanguage = "en"
        let fromJapanese = LiveTranslationController.Direction.both(japanese, settings: s)
        #expect(fromJapanese.forward == .init(sourceLocale: "ja-JP", targetLanguage: "en", usesGlossary: true, isReverse: false))
        #expect(fromJapanese.reverse == .init(sourceLocale: "en-US", targetLanguage: "ja", usesGlossary: false, isReverse: true))
        s.sourceLocale = "en-GB"
        s.targetLanguage = "ja"
        let english = try #require(TwoWayPair.of(source: "en-GB", target: "ja"))
        let fromEnglish = LiveTranslationController.Direction.both(english, settings: s)
        #expect(fromEnglish.forward == .init(sourceLocale: "en-GB", targetLanguage: "ja", usesGlossary: true, isReverse: false))
        #expect(fromEnglish.reverse == .init(sourceLocale: "ja-JP", targetLanguage: "en", usesGlossary: false, isReverse: true))
    }

    @Test func eachSentenceGoesToTheControllerForItsLanguage() async throws {
        let (router, captions, _) = try await setUp()
        var finished: [UUID] = []
        router.onSentenceFinished = { _, id in finished.append(id) }
        router.update(sentence("Good morning, everyone."), speechEndedAgo: nil, speechEnd: nil, speechStartedAgo: nil)
        try await settle(router)
        router.update(sentence("皆さん、おはようございます。"), speechEndedAgo: nil, speechEnd: nil, speechStartedAgo: nil)
        try await settle(router)
        try #require(captions.sentences.count == 2 && finished.count == 2)
        // English is the "Translate to" language here: its sentence is the reverse direction's.
        #expect(captions.sentences[0].isReverse && captions.sentences[0].isFinished)
        #expect(!captions.sentences[1].isReverse && captions.sentences[1].isFinished)
        #expect(router.side(finished: finished[0]) == .english && router.side(finished: finished[1]) == .other)
    }

    @Test func aSentenceThatTurnsOutToBeTheOtherLanguageMovesWithItsCaption() async throws {
        let (router, captions, _) = try await setUp()
        var finished: [UUID] = []
        router.onSentenceFinished = { _, id in finished.append(id) }
        router.update(sentence("Right.", complete: false), speechEndedAgo: nil, speechEnd: nil, speechStartedAgo: nil)
        try #require(captions.sentences.count == 1 && captions.sentences[0].isReverse)
        router.update(sentence("Right. 次のミーティングは三時です。"), speechEndedAgo: nil, speechEnd: nil, speechStartedAgo: nil)
        #expect(router.controller(.english)?.hasSentenceInProgress == false)
        try await settle(router)
        try #require(captions.sentences.count == 1 && finished.count == 1)
        #expect(!captions.sentences[0].isReverse && captions.sentences[0].isFinished)
        #expect(captions.sentences[0].committed == "Right. 次のミーティングは三時です。")
        #expect(router.side(finished: finished[0]) == .other)
        // The English controller let go of its half sentence: the next English one is its own.
        router.update(sentence("Okay, let's start."), speechEndedAgo: nil, speechEnd: nil, speechStartedAgo: nil)
        try await settle(router)
        try #require(captions.sentences.count == 2 && finished.count == 2)
        #expect(captions.sentences[1].isReverse && captions.sentences[1].committed == "Okay, let's start.")
    }

    @Test func eachCaptionLineKeepsToOneLanguage() async throws {
        let captions = CaptionStore()
        captions.currentSentence(source: "皆さん、おはようございます。")
        captions.finishCurrent(source: "皆さん、おはようございます。", translation: "Good morning, everyone.")
        #expect(Array(captions.displayedParagraph) == Array(captions.paragraph))   // nothing reversed: as one-way
        captions.currentSentence(source: "Any questions?", isReverse: true)
        captions.updateCurrent(committed: "何か", ghost: "質問は？")
        let shown = Array(captions.displayedParagraph)
        #expect(shown[0] == captions.sentences[0])
        #expect(shown[1].committed == "Any questions?" && shown[1].ghost.isEmpty && shown[1].source == "何か質問は？")
        #expect(shown[1].id == captions.sentences[1].id && !shown[1].isFinished)
        #expect(captions.displayedParagraph.startIndex == captions.paragraph.startIndex)
        #expect(Array(CaptionBox.shown(captions)) == shown)   // what the overlay draws
    }

    @Test func sampleCaptionsShowBothLinesInTheirLanguage() {
        for (source, target) in [("ja-JP", "en"), ("en-US", "ja")] {
            let captions = CaptionStore()
            captions.showDemo(targetLanguage: target, sourceLanguage: source, twoWay: true)
            let shown = Array(captions.displayedParagraph)
            let pair = TwoWayPair.of(source: source, target: target)!
            func side(_ text: String) -> PairSide { TwoWayScript.side(of: tokens(text, locale: pair.otherLocale).map(\.text)) }
            #expect(shown.count == 2 && shown.contains { $0.isReverse })
            for s in shown {
                #expect(side(s.committed + s.ghost) == pair.spokenSide.opposite, "\(source): \(s.committed + s.ghost)")
                #expect(side(s.source) == pair.spokenSide, "\(source): \(s.source)")
            }
        }
        let oneWay = CaptionStore()
        oneWay.showDemo(targetLanguage: "en", sourceLanguage: "ja-JP")
        #expect(!oneWay.sentences.contains { $0.isReverse })
    }

    @Test func aTurnThatChangesLanguageIsCutThere() {
        let merged = tokens("So that's the plan. 次のミーティングはいつですか。")
        let settled = SpeechPipeline.keepingToOneLanguage(merged, stableCount: merged.count, twoWay: japanese)
        #expect(settled.tokens.map(\.text).joined() == "So that's the plan.")
        #expect(settled.end == .all && settled.stableCount == settled.tokens.count && settled.waitsForClauses == false)
        let unsettled = SpeechPipeline.keepingToOneLanguage(merged, stableCount: 2, twoWay: japanese)
        #expect(unsettled.tokens.count == settled.tokens.count && unsettled.stableCount == 2 && unsettled.end == nil)
        let rest = Array(merged[settled.tokens.count...])
        let japaneseRest = SpeechPipeline.keepingToOneLanguage(rest, stableCount: 1, twoWay: japanese)
        #expect(japaneseRest.tokens == rest && japaneseRest.end == nil && japaneseRest.waitsForClauses == true)
        let oneWay = SpeechPipeline.keepingToOneLanguage(merged, stableCount: 3, twoWay: nil)
        #expect(oneWay.tokens == merged && oneWay.stableCount == 3 && oneWay.end == nil && oneWay.waitsForClauses == nil)
    }

    @Test func theOriginalSpeechLineShowsOnlyItsLanguage() {
        let english = tokens("Any questions", final: false)[...], japaneseWords = tokens("何か質問は", final: false)[...]
        #expect(SpeechPipeline.liveSource(english, twoWay: japanese) == "")
        #expect(SpeechPipeline.liveSource(japaneseWords, twoWay: japanese) == "何か質問は")
        #expect(SpeechPipeline.liveSource(english, twoWay: nil) == "Any questions")
        let fromEnglish = TwoWayPair.of(source: "en-US", target: "ja")!
        #expect(SpeechPipeline.liveSource(english, twoWay: fromEnglish) == "Any questions")
        #expect(SpeechPipeline.liveSource(japaneseWords, twoWay: fromEnglish) == "")
    }
}
