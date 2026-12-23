import Foundation

/// A language of a two-way pair: English, or the other one (Japanese, Chinese or Korean).
public enum PairSide: Equatable, Sendable {
    case english, other
    public var opposite: PairSide { self == .english ? .other : .english }
}

/// Which language of a two-way pair recognized words are in, from their script: kana, hanzi/kanji and hangul are the
/// other language, Latin letters English. Nemotron's language tag can't say (it almost never writes one while
/// streaming: 2 of 42 turns, 2026-12-23), the script could (37 of 42; every miss a turn that came out empty).
///
/// Words without letters (numbers, punctuation) go with the words before them. A few English words between or next to
/// the other language's are part of its sentence (「このpdfをスラックで」, 「Cpuの使用率」, "Right. 次の…" glued to a
/// Japanese turn): only `minEnglishWords` or more in a row make an English stretch of their own.
public enum TwoWayScript {
    public static let minEnglishWords = 3

    enum Script { case english, other, neither }

    static func script(of word: String) -> Script {
        var latin = false
        for s in word.unicodeScalars {
            switch s.value {
            case 0x1100...0x11FF, 0x3000...0x303F, 0x3040...0x30FF, 0x3130...0x318F, 0x3400...0x4DBF, 0x4E00...0x9FFF,
                 0xA960...0xA97F, 0xAC00...0xD7AF, 0xD7B0...0xD7FF, 0xF900...0xFAFF, 0xFF00...0xFFEF:
                return .other   // hangul, CJK punctuation, kana, CJK ideographs, full-width forms
            case 0x41...0x5A, 0x61...0x7A, 0xC0...0x24F:
                latin = true
            default:
                break
            }
        }
        return latin ? .english : .neither
    }

    /// The language of each word.
    public static func sides(of words: [String]) -> [PairSide] {
        let scripts = words.map(script(of:))
        // Words without letters take the side of the words before them (at the start, after them).
        var sides: [PairSide?] = scripts.map { $0 == .other ? .other : $0 == .english ? .english : nil }
        var carried: PairSide? = nil
        for i in sides.indices {
            if let side = sides[i] { carried = side } else { sides[i] = carried }
        }
        let first = sides.first { $0 != nil } ?? nil
        var resolved = sides.map { $0 ?? first ?? .english }
        // Short English runs that touch the other language belong to it.
        var start = 0
        while start < resolved.count {
            var end = start
            while end < resolved.count, resolved[end] == resolved[start] { end += 1 }
            let touchesOther = (start > 0 && resolved[start - 1] == .other) || (end < resolved.count && resolved[end] == .other)
            if resolved[start] == .english, end - start < minEnglishWords, touchesOther {
                for i in start..<end { resolved[i] = .other }
            }
            start = end
        }
        return resolved
    }

    /// The language of words that `sameSidePrefix` didn't split: the first word's.
    public static func side(of words: [String]) -> PairSide {
        sides(of: words).first ?? .english
    }

    /// How many leading words are in the first word's language: a turn that changes language is cut there.
    public static func sameSidePrefix(_ words: [String]) -> Int {
        let sides = sides(of: words)
        guard let first = sides.first else { return 0 }
        return sides.firstIndex { $0 != first } ?? sides.count
    }
}
