// Mac only: the iOS project compiles this folder but doesn't link LocalASR (whisper.cpp).
#if os(macOS)
import Foundation
import LocalASR
import os
import TranslatorCore

/// What the pass needs of a speech model: Whisper (`WhisperRunner`), or a stand-in in tier1.
protocol SentenceHearing: AnyObject, Sendable {
    /// The text in 16 kHz mono `samples`, in `language` (Whisper's code). Throws once `cancel()` is called.
    func hear(samples: [Float], language: String) async throws -> String
    func cancel()
    func close()
}

extension WhisperRunner: SentenceHearing {
    func hear(samples: [Float], language: String) async throws -> String {
        try await transcribe(samples: samples, language: language).text
    }
}

/// The second listening pass (`SecondListening`): Whisper re-hears each finished turn (the live recognizer's final
/// result: one stretch of speech, its start and end exact), one at a time, starting when no live translation is
/// running (`SecondListening.mayRun`). Each finished sentence takes its part of its turn's re-heard text
/// (`SecondListening.part`; a sentence that spans turns, a part of each), so no word times are needed: for English the
/// live recognizer gives none, and cutting sentences by estimated times handed Whisper the wrong audio (2026-12-24: the
/// quiet speaker 70 % → 49 % recognized). Every sentence gets its final transcript: Whisper's when it's accepted, the
/// live recognizer's otherwise. Owned by `TranslatorController`, so the model stays loaded across engine restarts.
@MainActor
final class SecondListeningPass: SecondListener {
    /// A finished turn: its words as the live recognizer gave them, and once re-heard, Whisper's text.
    private final class Turn {
        let start: Double
        let end: Double
        let words: [Token]
        let locale: String
        let language: String?
        let queuedAt = ProcessInfo.processInfo.systemUptime
        /// Whisper's text; nil until heard. `outcome` says why there's none when it can't be heard.
        var heard: String?
        var outcome: String?
        var ms = 0.0
        var isDone: Bool { heard != nil || outcome != nil }

        init(start: Double, end: Double, words: [Token], locale: String, language: String?) {
            self.start = start
            self.end = end
            self.words = words
            self.locale = locale
            self.language = language
        }

        /// The index of `token` among the words, matched by its times (a settled word is the same record, perhaps
        /// with a space added in front).
        func index(of token: Token) -> Int? {
            words.firstIndex { $0.start == token.start && $0.end == token.end }
        }
    }

    /// A finished sentence waiting for its turns to be heard: which words of which turns it holds.
    private struct Sentence {
        let id: UUID
        let live: String
        let parts: [(turn: Turn, range: Range<Int>)]
    }

    let history = AudioHistory()
    private var runner: (any SentenceHearing)?
    private var loadedPath: String?
    private var turns: [Turn] = []
    private var sentences: [Sentence] = []
    private var running: Turn?
    /// Bumped whenever the running hearing is abandoned (stop, release), so its late result is ignored.
    private var generation = 0
    private let log = Logger(subsystem: "UniversalTranslator", category: "asr2")

    /// Where accepted or fallback text goes: the captions' `finalTranscript(_:for:)`.
    var deliver: ((String, UUID) -> Void)?

    var isLoaded: Bool { runner != nil }
    /// Whether a turn is being heard now.
    var isHearing: Bool { running != nil }
    /// Test hook: each delivered sentence's verdict (`accepted`, `same`, `empty`, ..., or why it wasn't heard).
    private(set) var verdicts: [UUID: String] = [:]

    /// Test hook: a stand-in for the model, as if it had been loaded.
    func adopt(_ hearing: any SentenceHearing) {
        runner = hearing
        loadedPath = "adopted"
    }

    /// Loads the Whisper model (under a second once macOS has compiled its GPU code; about 13 s the first time a new
    /// build loads it).
    func load(_ model: LocalModel) async throws {
        let path = LocalModelStore.shared.path(model).path
        if runner != nil, loadedPath == path { return }
        release(reason: "replaced")
        let started = Date()
        let loaded = try await Task.detached(priority: .userInitiated) { try WhisperRunner(modelPath: path, label: "asr2") }.value
        runner = loaded
        loadedPath = path
        DebugLog.write(String(format: "MEMORY loaded %@ (%.1f s)", model.id, Date().timeIntervalSince(started)))
    }

    /// Frees the model (idle, memory pressure, or the setting turned off). Queued sentences keep the live text.
    func release(reason: String) {
        flush()
        guard let runner else { return }
        self.runner = nil
        loadedPath = nil
        DebugLog.write("MEMORY released whisper (\(reason))")
        Task.detached(priority: .utility) { runner.close() }
    }

    /// Quitting: frees the model on this thread before the process exits (ggml's Metal teardown at exit aborts while a
    /// model is still loaded; `release` frees it later, off the main thread).
    func closeNow() {
        flush()
        runner?.close()
        runner = nil
        loadedPath = nil
    }

    /// Listening started: a new timeline.
    func begin() {
        flush()
        history.reset()
    }

    /// The live recognizer finished a turn: `words` from `start` to `end` seconds on `history`'s timeline.
    func turnFinished(words: [Token], start: Double, end: Double, locale: String) {
        guard !words.isEmpty else { return }
        let language = runner == nil ? nil : SecondListening.whisperLanguage(locale, known: WhisperRunner.knows(language:))
        let turn = Turn(start: start, end: end, words: words, locale: locale, language: language)
        if runner == nil { turn.outcome = "not loaded" } else if language == nil { turn.outcome = "language unknown" }
        turns.append(turn)
        // A meeting without a break: the oldest turns waiting keep the live text.
        while turns.filter({ !$0.isDone && $0 !== running }).count > SecondListening.maxQueued,
              let oldest = turns.first(where: { !$0.isDone && $0 !== running }) {
            oldest.outcome = "queue full"
        }
        settle()
    }

    /// A finished sentence, as the live recognizer finally heard it.
    func enqueue(id: UUID, tokens: [Token], live: String) {
        var parts: [(turn: Turn, range: Range<Int>)] = []
        for token in tokens {
            guard let turn = turns.last(where: { $0.index(of: token) != nil }), let i = turn.index(of: token) else {
                record(id: id, live: live, heard: nil, verdict: "no turn", parts: [])
                deliver?(live, id)
                return
            }
            if let last = parts.last, last.turn === turn, last.range.upperBound == i {
                parts[parts.count - 1].range = last.range.lowerBound..<(i + 1)
            } else {
                parts.append((turn, i..<(i + 1)))
            }
        }
        guard !parts.isEmpty else {
            deliver?(live, id)
            return
        }
        sentences.append(Sentence(id: id, live: live, parts: parts))
        settle()
    }

    /// Called every pipeline tick: starts hearing the next turn when `mayRun` (no live translation running).
    func pump(mayRun: Bool) {
        guard mayRun, running == nil, let runner, let turn = turns.first(where: { !$0.isDone }), let language = turn.language else { return }
        let window = SecondListening.window(start: turn.start, end: turn.end)
        guard let samples = history.audio(from: window.start, to: window.end) else {
            turn.outcome = "audio gone"
            settle()
            return pump(mayRun: mayRun)
        }
        running = turn
        let gen = generation
        let started = ProcessInfo.processInfo.systemUptime
        Task {
            let result = await Result { try await runner.hear(samples: samples, language: language) }
            guard gen == generation else { return }   // flushed meanwhile
            running = nil
            turn.ms = (ProcessInfo.processInfo.systemUptime - started) * 1000
            switch result {
            case .success(let text):
                turn.heard = SecondListening.presented(text, locale: turn.locale)
            case .failure(let error):
                log.error("Second listening pass failed: \(error.localizedDescription, privacy: .public)")
                turn.outcome = "failed: \(error.localizedDescription)"
            }
            settle()   // the next turn starts at the next tick, if no live translation runs then
        }
    }

    /// Delivers every sentence whose turns are all done, in order, and forgets turns no sentence waits for.
    private func settle() {
        while let sentence = sentences.first, sentence.parts.allSatisfy({ $0.turn.isDone }) {
            sentences.removeFirst()
            if let problem = sentence.parts.lazy.compactMap({ $0.turn.outcome }).first {
                record(id: sentence.id, live: sentence.live, heard: nil, verdict: problem, parts: sentence.parts)
                deliver?(sentence.live, sentence.id)
                continue
            }
            let pieces = sentence.parts.map { part in
                SecondListening.part(of: part.turn.heard ?? "", turnWords: part.turn.words.map(\.text), range: part.range)
            }
            let heard = SecondListening.joined(pieces)
            let verdict = SecondListening.verdict(heard: heard, live: sentence.live)
            record(id: sentence.id, live: sentence.live, heard: heard, verdict: verdict.rawValue, parts: sentence.parts)
            deliver?(verdict == .accepted ? heard : sentence.live, sentence.id)
        }
        // Turns stay while a waiting sentence may still claim their words (`maxTurnsKept` back).
        let waiting = Set(sentences.flatMap { $0.parts.map { ObjectIdentifier($0.turn) } })
        while turns.count > SecondListening.maxTurnsKept, let first = turns.first, first.isDone,
              !waiting.contains(ObjectIdentifier(first)) {
            turns.removeFirst()
        }
    }

    /// Gives every waiting sentence the live text (stopping, releasing).
    func flush() {
        if running != nil {
            runner?.cancel()
            generation += 1
            running = nil
        }
        for turn in turns where !turn.isDone { turn.outcome = "not heard: stopped" }
        settle()
        turns = []
    }

    /// For scripts/evaluate.py: one `ASR2` line per sentence, the live and re-heard text and the verdict.
    private func record(id: UUID, live: String, heard: String?, verdict: String, parts: [(turn: Turn, range: Range<Int>)]) {
        let now = ProcessInfo.processInfo.systemUptime
        let ms = parts.map(\.turn.ms).max() ?? 0
        let fields: [String: Any] = ["start": ((parts.first?.turn.start ?? 0) * 100).rounded() / 100,
                                     "end": ((parts.last?.turn.end ?? 0) * 100).rounded() / 100,
                                     "language": parts.first?.turn.language ?? NSNull(), "live": live,
                                     "heard": heard ?? NSNull(), "verdict": verdict, "ms": Int(ms),
                                     "waitedMs": Int(((now - (parts.first?.turn.queuedAt ?? now)) * 1000 - ms).rounded())]
        verdicts[id] = verdict
        if verdicts.count > 200 { verdicts.removeAll() }
        guard let json = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return }
        DebugLog.write("ASR2 " + String(decoding: json, as: UTF8.self))
    }
}

private extension Result where Failure == Error {
    init(catching body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}
#endif
