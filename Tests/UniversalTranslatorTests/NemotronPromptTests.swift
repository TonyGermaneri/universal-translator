import Foundation
import Testing
@testable import UniversalTranslator

// The two-way measurement (scripts/evaluate.py --prompt, --mixed): Nemotron's "auto" prompt or another locale's, on
// the multilingual model, and a log line per turn with its language tag that evaluate.py matches to the audio by time.

@Suite struct NemotronPromptTests {
    @Test func aPromptOverrideRunsTheMultilingualModel() {
        for locale in ["en-US", "fr-FR", "ja-JP"] {
            #expect(LocalModel.nemotron(for: locale, promptOverride: "auto") == .nemotronMultilingual, "\(locale)")
        }
        #expect(LocalModel.nemotron(for: "en-US", promptOverride: nil) == .nemotronLatin)
        #expect(LocalModel.nemotron(for: "ja-JP", promptOverride: nil) == .nemotronMultilingual)
    }

    @Test func turnLanguageLineCarriesTimesTagAndText() throws {
        let line = NemotronRecognizer.turnLanguageJSON(start: 1.234, end: 5.678, tag: "ja-JP", text: "はい、\"そう\"です")
        let fields = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        #expect(fields["start"] as? Double == 1.23 && fields["end"] as? Double == 5.68)
        #expect(fields["tag"] as? String == "ja-JP" && fields["text"] as? String == "はい、\"そう\"です")
        let untagged = try #require(try JSONSerialization.jsonObject(
            with: Data(NemotronRecognizer.turnLanguageJSON(start: 0, end: 1, tag: nil, text: "Yes.").utf8)) as? [String: Any])
        #expect(untagged["tag"] as? String == "")
        #expect(!line.contains("\n"))   // one log line
    }
}
