import Testing
@testable import TranslatorCore

// Two-way captions decide each turn's language from its script (`TwoWayScript`). Word lists are as `Tokenizer` makes
// them from Nemotron's text (leading spaces kept), taken from the 2026-12-23 mixed-speech runs where they exist.

@Suite struct TwoWayScriptTests {
    private func words(_ text: String, locale: String? = "ja-JP") -> [String] {
        Tokenizer.tokens(from: [TimedPiece(text: text, start: nil, end: nil)], isFinal: true, fallbackStart: 0,
                         fallbackEnd: 1, locale: locale).map(\.text)
    }

    @Test func eachScriptIsItsLanguage() {
        #expect(TwoWayScript.side(of: words("皆さん、おはようございます。")) == .other)
        #expect(TwoWayScript.side(of: words("Good morning, everyone.")) == .english)
        #expect(TwoWayScript.side(of: words("会议现在开始。", locale: "zh-CN")) == .other)
        #expect(TwoWayScript.side(of: words("회의를 시작하겠습니다.", locale: "ko-KR")) == .other)
        #expect(TwoWayScript.side(of: []) == .english)
    }

    @Test func englishWordsInsideTheOtherLanguageStayInIt() {
        for text in ["このpdfをスラックで送ってください。", "Cpuの使用率が高いですね。", "次のZoom meetingは三時です。",
                     "Right. 次のミーティングは三時です。", "안녕하세요 everyone"] {
            let w = words(text)
            #expect(TwoWayScript.sameSidePrefix(w) == w.count, "\(text)")
            #expect(TwoWayScript.side(of: w) == .other, "\(text)")
        }
    }

    @Test func aTurnIsCutWhereItChangesLanguage() {
        // The merged turn of the 2026-12-23 run: an English sentence and the Japanese after it.
        let merged = words("So that's the plan. 次のミーティングはいつですか。")
        let cut = TwoWayScript.sameSidePrefix(merged)
        #expect(merged[..<cut].joined() == "So that's the plan.")
        #expect(TwoWayScript.side(of: Array(merged[cut...])) == .other)
        let other = words("はい。 Let's get started.")
        #expect(other[..<TwoWayScript.sameSidePrefix(other)].joined() == "はい。")
    }

    @Test func wordsWithoutLettersGoWithTheirNeighbours() {
        #expect(TwoWayScript.sides(of: ["Okay,", " 3", " people", " came."]) == Array(repeating: .english, count: 4))
        #expect(TwoWayScript.sides(of: ["2024", "年に"]) == [.other, .other])
        #expect(TwoWayScript.sides(of: ["42", " ..."]) == [.english, .english])
        #expect(TwoWayScript.sides(of: ["We", " need", " 3", " servers.", " 三台"]) == [.english, .english, .english, .english, .other])
        #expect(TwoWayScript.sides(of: ["We", " have", " three.", " 三台", "です。", " 42", " is", " the", " answer."])
                == [.english, .english, .english, .other, .other, .other, .english, .english, .english])
    }

    @Test func aGrowingEnglishTurnStaysEnglish() {
        // Partial results grow; the side of the words already seen mustn't change as English words arrive.
        var text = ""
        for word in ["We", " first", " check", " the", " logs."] {
            text += word
            #expect(Set(TwoWayScript.sides(of: words(text, locale: nil))) == [.english], "\(text)")
        }
    }
}
