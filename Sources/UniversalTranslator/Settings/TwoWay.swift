import Foundation
import TranslatorCore

/// Two-way captions (Mac only): one listening session hears both languages of a pair, English and one other, and
/// translates each turn into the language it wasn't spoken in. Nemotron's multilingual model runs with its "auto"
/// prompt, so it hears both; the language of a turn comes from its script (kana and kanji, hanzi or hangul against
/// Latin letters), because the model almost never writes its language tag while streaming (measured 2026-12-23,
/// scripts/evaluate.py `--mixed`).
///
/// The pair is the "I speak" and "Translate to" settings when one is English and the other a language two-way offers;
/// with any other languages the captions stay one-way. Captions keep a line per language: the "Translate to" line
/// always shows that language, the original-speech line the other one.
struct TwoWayPair: Equatable, Sendable {
    typealias Side = PairSide

    /// The speech locale each side is heard as ("en-US", "ja-JP", "zh-TW", ...): the "I speak" locale for its own side,
    /// the translation language's main region for the other.
    var englishLocale: String
    var otherLocale: String
    /// The translation language of each side ("en", "ja", "zh-Hant", ...): the "Translate to" setting for its side.
    var englishLanguage: String
    var otherLanguage: String
    /// Which side "I speak" is: the settings' own direction, the one the glossary applies to.
    var spokenSide: Side

    /// The languages paired with English: those whose mixed-speech measurement passed (2026-12-23, tier3 two_way).
    /// Chinese isn't yet: mainland CER 4.5 % (an English turn swallowed the start of the Chinese after it), and English
    /// translated into Traditional Chinese scored chrF 13. Test hook `UT_TWO_WAY_LANGUAGES` (e.g. "zh",
    /// scripts/evaluate.py `--offer`) adds languages to measure.
    static let offeredLanguages = Set(["ja", "ko"]).union(
        (ProcessInfo.processInfo.environment["UT_TWO_WAY_LANGUAGES"] ?? "").split(separator: ",").map(String.init))

    /// The pair for these settings' languages, or nil when two-way doesn't offer them.
    static func of(source: String, target: String, offered: Set<String> = offeredLanguages) -> TwoWayPair? {
        let sourceCode = code(source), targetCode = code(target)
        if sourceCode == "en", offered.contains(targetCode) {
            return TwoWayPair(englishLocale: source, otherLocale: speechLocale(forLanguage: target),
                              englishLanguage: "en", otherLanguage: target, spokenSide: .english)
        }
        if targetCode == "en", offered.contains(sourceCode) {
            return TwoWayPair(englishLocale: "en-US", otherLocale: source, englishLanguage: target,
                              otherLanguage: LanguageNames.translationLanguage(fromLocale: source).minimalIdentifier,
                              spokenSide: .other)
        }
        return nil
    }

    /// Settings → General → Languages, under the two-way switch.
    static func note(for s: AppSettings, offered: Set<String> = offeredLanguages) -> String {
        let languages = offered.map(LanguageNames.name).sorted().joined(separator: ", ")
        guard s.twoWay else { return "Captions both directions in one session, for English with \(languages)." }
        guard let pair = TwoWayPair.of(source: s.sourceLocale, target: s.targetLanguage, offered: offered) else {
            return "Two-way captions work with English and \(languages). With these languages captions go one way, into \(LanguageNames.name(s.targetLanguage))."
        }
        let english = LanguageNames.name(pair.englishLanguage), other = LanguageNames.name(pair.otherLanguage)
        return "\(other) speech is translated into \(english) and \(english) speech into \(other); each caption line keeps to one language. Uses NVIDIA Nemotron's multilingual speech model. Spoken translations are off."
    }

    func locale(_ side: Side) -> String { side == .english ? englishLocale : otherLocale }
    func language(_ side: Side) -> String { side == .english ? englishLanguage : otherLanguage }

    /// "English ⇄ Japanese", "I speak" first.
    var title: String {
        let names = [spokenSide, spokenSide.opposite].map { LanguageNames.name(language($0)) }
        return names.joined(separator: " ⇄ ")
    }

    /// Where a translation language is mostly spoken: "ja" → "ja-JP", "zh-Hant" → "zh-TW", "zh-Hans" → "zh-CN".
    static func speechLocale(forLanguage language: String) -> String {
        let full = Locale.Language(identifier: Locale.Language(identifier: language).maximalIdentifier)
        return [code(language), full.region?.identifier].compactMap { $0 }.joined(separator: "-")
    }

    private static func code(_ identifier: String) -> String {
        Locale.Language(identifier: identifier).languageCode?.identifier ?? identifier
    }
}

extension AppSettings {
    /// The pair two-way captions run with, or nil for one-way captions: two-way off, languages it doesn't offer, or
    /// the iPhone and iPad app (two-way is Mac only for now; settings imported from a Mac may still have it on).
    var twoWayPair: TwoWayPair? {
        #if os(macOS)
        twoWay ? TwoWayPair.of(source: sourceLocale, target: targetLanguage) : nil
        #else
        nil
        #endif
    }

    /// The recognizer listening runs: Nemotron for two-way captions whatever is chosen (Apple Speech hears one
    /// language), otherwise the chosen one.
    var listeningRecognizer: SpeechRecognizerKind { twoWayPair != nil ? .nemotron : recognizer }
}

extension LocalModel {
    /// The speech model listening loads: the multilingual Nemotron for two-way captions (one model hears both
    /// languages), otherwise the build for the speech locale.
    static func speech(for s: AppSettings) -> LocalModel {
        s.twoWayPair != nil ? .nemotronMultilingual : .nemotron(for: s.sourceLocale)
    }
}
