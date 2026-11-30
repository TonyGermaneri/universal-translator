import Foundation
import TranslatorCore

/// Language codes and the text-only chat template from the pinned TranslateGemma tokenizer.
enum TranslateGemma {
    private static let languages = Set("""
        aa ab af ak am an ar as az ba be bg bm bn bo br bs ca ce co cs cv cy da de dv dz ee el en eo es et eu fa ff fi
        fo fr fy ga gd gl gn gu gv ha he hi hr ht hu hy ia id ie ig ii ik io is it iu ja jv ka ki kk kl km kn ko ks ku
        kw ky la lb lg ln lo lt lu lv mg mi mk ml mn mr ms mt my nb nd ne nl nn no nr nv ny oc om or os pa pl ps pt qu
        rm rn ro ru rw sa sc sd se sg si sk sl sn so sq sr ss st su sv sw ta te tg th ti tk tl tn to tr ts tt ug uk ur
        uz ve vi vo wa wo xh yi yo za zh zu
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    private static func baseCode(_ language: Locale.Language) -> String {
        let base = language.languageCode?.identifier ?? language.minimalIdentifier
        return base == "fil" ? "tl" : base
    }

    private static func code(_ language: Locale.Language) -> String {
        let base = baseCode(language)
        if base == "zh", let script = language.script?.identifier { return "zh-" + script }
        return base
    }

    static func unsupportedPair(in settings: AppSettings) -> TranslatorError? {
        let pair = [settings.sourceLocale, settings.targetLanguage].map { Locale.Language(identifier: $0) }
        guard !pair.allSatisfy({ languages.contains(baseCode($0)) }) else { return nil }
        let source = LanguageNames.translationLanguage(fromLocale: settings.sourceLocale).minimalIdentifier
        return .unsupportedLocalPair(LanguageNames.name(source), LanguageNames.name(settings.targetLanguage))
    }

    static func prompt(source: String, from: Locale.Language, to: Locale.Language, context: [TranslationContext],
                       glossary: [GlossaryEntry], style: String) -> String {
        let sourceName = LanguageNames.name(from.minimalIdentifier)
        let targetName = LanguageNames.name(to.minimalIdentifier)
        var instructions = "You are a professional \(sourceName) (\(code(from))) to \(targetName) (\(code(to))) translator. "
            + "Your goal is to accurately convey the meaning and nuances of the original \(sourceName) text while adhering to "
            + "\(targetName) grammar, vocabulary, and cultural sensitivities.\n"
        if !context.isEmpty {
            let previous = context.map { "\($0.source) → \($0.translation)" }.joined(separator: "\n")
            instructions += "Previous translations:\n" + previous + "\n"
        }
        let terms = Glossary.matches(glossary, in: source)
        if !terms.isEmpty {
            instructions += "Use these terms:\n" + terms.map { "\($0.source) → \($0.rendering)" }.joined(separator: "\n") + "\n"
        }
        if !style.isEmpty { instructions += style + "\n" }
        instructions += "Produce only the \(targetName) translation, without any additional explanations or commentary. "
            + "Please translate the following \(sourceName) text into \(targetName):\n\n\n"
        return "<bos><start_of_turn>user\n" + instructions + source + "<end_of_turn>\n<start_of_turn>model\n"
    }
}
