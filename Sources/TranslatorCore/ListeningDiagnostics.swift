import Foundation

/// What the app decided while listening, for an operator to line up with what they noticed (Settings → General →
/// Diagnostics): where it judged a speaker had finished, where it restarted speech recognition, how loud the input was
/// and whether it heard a voice, and each finished sentence's length. Never the words: the diagnostics file is meant
/// to be shareable from a meeting whose content isn't.
public enum ListeningEvent: Equatable, Sendable {
    /// Listening started: which captions ("one-way", "two-way") and languages.
    case started(String)
    /// The speaker's turn ended: the pause before the decision, and who decided ("end-of-turn model" or "pause limit").
    case turnEnded(pause: Double, by: String)
    /// Speech recognition restarted, losing what it had heard so far: "after every turn" (two-way) or "long pause".
    case restarted(String)
    /// The input level once a second, and whether voice detection hears a voice.
    case level(dB: Double, voice: Bool)
    /// A sentence finished: how many words, and the language it was spoken in (two-way).
    case sentence(words: Int, language: String?)
    case stopped
}

public enum ListeningDiagnostics {
    /// One line of the diagnostics file: clock time to the millisecond, then the event.
    public static func line(_ event: ListeningEvent, at date: Date, timeZone: TimeZone = .current) -> String {
        "\(clock(date, timeZone: timeZone, milliseconds: true)) \(describe(event))"
    }

    public static func describe(_ event: ListeningEvent) -> String {
        switch event {
        case .started(let mode): return "listening started: \(mode)"
        case .turnEnded(let pause, let by): return String(format: "turn ended after a %.2f s pause (%@)", pause, by)
        case .restarted(let reason): return "speech recognition restarted (\(reason))"
        case .level(let dB, let voice): return String(format: "input %.0f dB, %@", dB, voice ? "voice" : "no voice")
        case .sentence(let words, let language):
            return "sentence finished, \(words) word\(words == 1 ? "" : "s")" + (language.map { " (\($0))" } ?? "")
        case .stopped: return "listening stopped"
        }
    }

    /// The overlay's diagnostics badge: the last decision and when, and the input now.
    public static func badge(last: (ListeningEvent, Date)?, level: (dB: Double, voice: Bool)?,
                             timeZone: TimeZone = .current) -> String {
        var parts: [String] = []
        if let (event, date) = last {
            let what: String? = switch event {
            case .turnEnded: "turn ended"
            case .restarted: "recognition restarted"
            case .sentence: "sentence finished"
            default: nil
            }
            if let what { parts.append("\(clock(date, timeZone: timeZone, milliseconds: false)) \(what)") }
        }
        if let level {
            parts.append(String(format: "input %.0f dB%@", level.dB, level.voice ? "" : ", no voice"))
        }
        return parts.joined(separator: " · ")
    }

    /// Words in a finished sentence: spaces for languages that use them, one per token otherwise.
    public static func wordCount(_ tokens: [Token]) -> Int {
        tokens.filter { !$0.trimmed.isEmpty }.count
    }

    public static func fileName(started: Date, timeZone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return "Diagnostics \(f.string(from: started)).txt"
    }

    static func clock(_ date: Date, timeZone: TimeZone, milliseconds: Bool) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = milliseconds ? "HH:mm:ss.SSS" : "HH:mm:ss"
        return f.string(from: date)
    }
}
