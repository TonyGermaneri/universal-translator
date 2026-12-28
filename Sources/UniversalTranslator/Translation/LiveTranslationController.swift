import Foundation
import FoundationModels
import os
import TranslatorCore

/// Runs simultaneous translation: feeds the sentence in progress to `SimulPolicy`, keeps one live
/// translation request in flight (the newest source wins), shows committed and provisional text, and
/// sends each finished sentence through an optional second pass that may revise it on screen.
@MainActor
final class LiveTranslationController {
    private let captions: CaptionStore
    private let settings: SettingsStore
    private let log = Logger(subsystem: "UniversalTranslator", category: "translation")

    private var live: SentenceTranslator = PassthroughTranslator()
    private var translatedLanguage: String?
    private var reviser: SentenceTranslator?
    private var policy = SimulPolicy(profile: .forTarget("en"), prefixForcing: false)
    private var revisionPolicy = RevisionPolicy()
    private var generation = 0

    private var latest: SourceFrontier.Sentence?
    private var inFlight: SimulRequest?
    /// Source tokens of each final request, handed back to the engine once the sentence is finished.
    private var finalTokens: [Int: [Token]] = [:]
    /// Where the speech of `latest` ended (once complete), and of each final request's sentence.
    private var latestSpeechEnd: Double?
    private var finalSpeechEnds: [Int: Double] = [:]
    /// A finished sentence waiting for its second pass, which uses the recognizer's final transcript when it
    /// arrives (more accurate than the in-progress text the live pass translated).
    private struct RevisionJob {
        var id: UUID
        var sentence: FinishedSentence
        var context: [TranslationContext]
        var queuedAt: Double
        var finalSource: String?
        /// Cut mid-speech at the length cap: a second model tends to "complete" fragments, so they're skipped.
        var isFragment = false
        var source: String { finalSource ?? sentence.source }
    }
    /// Request ids of final requests for fragments.
    private var fragmentRequests: Set<Int> = []
    /// The utterance in progress continues one that was cut mid-speech. Its first words belong to the previous
    /// sentence, and with that sentence as "background" the model tends to translate the background again, so
    /// it's translated without context.
    private var continuesFragment = false
    /// Earlier sentences are given as context only once the utterance has this many words: with a couple of
    /// words and a long background, a small model translates the background instead ("Think we" → the previous
    /// sentence), and prefix forcing would then keep it.
    static let minWordsForContext = 6
    private var revisionQueue: [RevisionJob] = []
    private var revising: RevisionJob?
    /// Final transcripts that arrived before their sentence was queued for revision.
    private var finalSources: [UUID: String] = [:]
    /// The second pass waits this long for the final transcript before using the live text.
    static let finalSourceWait = 4.0
    private var revisionToken = 0
    /// The second listening pass is on: final transcripts come from it, later than the recognizer's (it re-hears
    /// sentences in pauses), so the second pass waits longer for them.
    private var secondListening = false
    /// The reviser is the live model again (`SecondListening.retranslatesWithLiveModel`): only sentences the second
    /// listening pass heard differently are translated again.
    private var revisesOnlyHeardDifferently = false
    private var speakerPaused = true
    private var revisionsBlocked = false
    private var metrics = SentenceMetrics()

    /// Called with the source tokens of every finished sentence (and the sentence's id) so the engine can
    /// drop them and later report their final transcript (`finalTranscript(_:for:)`).
    var onSentenceFinished: (([Token], UUID) -> Void)?
    /// Successful first-pass finals from a translation backend, in the language it was configured to produce.
    var onFinalTranslation: ((_ text: String, _ language: String) -> Void)?
    private(set) var lastError: String?
    /// Explains a fallback (e.g. a model that isn't downloaded yet); shown in Settings.
    private(set) var notice: String?

    init(captions: CaptionStore, settings: SettingsStore) {
        self.captions = captions
        self.settings = settings
    }

    private var now: Double { ProcessInfo.processInfo.systemUptime }

    /// Two-way captions (`TwoWayRouter`): the direction a controller translates. One-way captions have none: the
    /// settings' own languages.
    struct Direction: Equatable {
        var sourceLocale: String
        var targetLanguage: String
        /// The glossary is written for the settings' own direction, so the reverse goes without it.
        var usesGlossary: Bool
        /// Spoken in the "Translate to" language: its captions show swapped (`CaptionStore.Sentence.isReverse`).
        var isReverse: Bool

        /// "I speak" → "Translate to", and back.
        static func both(_ pair: TwoWayPair, settings s: AppSettings) -> (forward: Direction, reverse: Direction) {
            (Direction(sourceLocale: s.sourceLocale, targetLanguage: s.targetLanguage, usesGlossary: true, isReverse: false),
             Direction(sourceLocale: pair.locale(pair.spokenSide.opposite), targetLanguage: pair.language(pair.spokenSide),
                       usesGlossary: false, isReverse: true))
        }
    }
    private var direction: Direction?

    /// Builds translators and the policy from settings (and `direction`'s languages, for two-way captions). Throws if
    /// the live translator can't be used. `secondPassAllowed`: false while macOS reports memory pressure; an
    /// on-device second pass isn't loaded then.
    func configure(secondPassAllowed: Bool = true, direction: Direction? = nil, secondListening: Bool = false) async throws {
        generation += 1
        self.secondListening = secondListening
        revisesOnlyHeardDifferently = false
        self.direction = direction
        var s = settings.settings
        if let direction {
            s.sourceLocale = direction.sourceLocale
            s.targetLanguage = direction.targetLanguage
            if !direction.usesGlossary { s.translation.glossary = [] }
        }
        let source = LanguageNames.translationLanguage(fromLocale: s.sourceLocale)
        let target = Locale.Language(identifier: s.targetLanguage)
        let sourceName = LanguageNames.name(source.minimalIdentifier)
        let targetName = LanguageNames.name(s.targetLanguage)
        let profile = LanguageProfile.forTarget(s.targetLanguage).tuned(stability: s.timing.stability)
        lastError = nil
        notice = nil
        let models = LocalModelStore.shared
        let small = LocalModel.live(for: s)
        let large = LocalModel.reviser(for: s)
        let choice = try Self.translators(backend: s.translation.backend, revision: s.translation.revision, small: small,
                                          smallReady: models.isDownloaded(small), largeReady: models.isDownloaded(large),
                                          hasAppleModels: Platform.hasAppleModels)
        let backend = choice.backend
        var revision = choice.revision
        notice = choice.notice
        if s.includesCroatian {
            if let error = TranslateGemma.unsupportedPair(in: s) {
                if backend == .localLLM { throw error }
                if revision == .localLLMLarge || revision == .localLLMSmall { revision = .off }
            }
            if #available(macOS 26, *), (backend == .appleIntelligence || revision == .appleIntelligence),
               !SystemLanguageModel.default.supportsLocale(Locale(identifier: "hr-HR")) {
                if backend == .appleIntelligence { throw TranslatorError.croatianUnavailable("Apple Intelligence") }
                revision = .off
            }
        }

        let live: SentenceTranslator = switch backend {
        case .localLLM:
            LocalLLMTranslator(model: small, sourceLanguage: source, targetCode: s.targetLanguage,
                               glossary: s.translation.glossary, style: s.translation.customInstructions)
        case .apple: try Self.appleTranslator(source: source, target: target, lowLatency: true)
        case .appleIntelligence:
            try Self.foundationModelTranslator(sourceName: sourceName, targetName: targetName,
                                               customInstructions: s.translation.customInstructions,
                                               hint: profile.promptHint, glossary: s.translation.glossary)
        case .lmStudio:
            LMStudioTranslator(settings: s.translation, sourceName: sourceName, targetName: targetName,
                               targetCode: s.targetLanguage, hint: profile.promptHint)
        case .none: PassthroughTranslator()
        }
        try await live.prepare()
        try Task.checkCancellation()
        self.live = live
        translatedLanguage = backend == .none ? nil : s.targetLanguage

        reviser = nil
        if !secondPassAllowed, revision == .localLLMLarge || revision == .localLLMSmall {
            DebugLog.write("REVISE off: memory pressure at start")
            if backend != .none { models.secondPassPausedForMemory(revision == .localLLMLarge ? large : small) }
            revision = .off
        }
        if backend != .none {
            let candidate: SentenceTranslator? = switch revision {
            case .off: nil
            case .localLLMLarge:
                LocalLLMTranslator(model: large, sourceLanguage: source, targetCode: s.targetLanguage,
                                   glossary: s.translation.glossary, style: s.translation.customInstructions)
            case .localLLMSmall:
                LocalLLMTranslator(model: small, sourceLanguage: source, targetCode: s.targetLanguage,
                                   glossary: s.translation.glossary, style: s.translation.customInstructions)
            case .appleHighFidelity: try Self.appleTranslator(source: source, target: target, lowLatency: false)
            case .appleIntelligence:
                try Self.foundationModelTranslator(sourceName: sourceName, targetName: targetName,
                                                   customInstructions: s.translation.customInstructions, hint: "",
                                                   glossary: s.translation.glossary)
            case .lmStudio: LMStudioTranslator(settings: s.translation, sourceName: sourceName, targetName: targetName,
                                               targetCode: s.targetLanguage, hint: "")
            }
            if let candidate, candidate.qualityKey != live.qualityKey {
                do {
                    try await candidate.prepare()
                    reviser = candidate
                } catch {
                    log.info("Second pass unavailable: \(error.localizedDescription, privacy: .public)")
                }
            }
            // Option A (chosen 2026-12-23): no second translation pass, but the second listening pass's corrections
            // are translated again by the live model (already loaded; its cancel comes before the next live request).
            if reviser == nil, SecondListening.retranslatesWithLiveModel(secondListening: secondListening, revision: revision,
                                                                          backend: backend) {
                let again = LocalLLMTranslator(model: small, sourceLanguage: source, targetCode: s.targetLanguage,
                                               glossary: s.translation.glossary, style: s.translation.customInstructions)
                try await again.prepare()
                reviser = again
                revisesOnlyHeardDifferently = true
                DebugLog.write("REVISE with the live model, for sentences heard differently")
            }
        }

        // Free what these choices don't use (a model from earlier settings stayed loaded until 90 s after Stop).
        models.unloadTranslationModels(except: modelsInUse, reason: "unused")

        policy = SimulPolicy(profile: profile, prefixForcing: live.supportsPrefix)
        policy.historyLimit = max(0, s.translation.contextSentences)
        revisionPolicy = RevisionPolicy()
        reset()
    }

    /// The on-device models the live translator and the second pass run on.
    var modelsInUse: [LocalModel] {
        ModelRelease.inUse(live: (live as? LocalLLMTranslator)?.localModel,
                           reviser: (reviser as? LocalLLMTranslator)?.localModel)
    }

    /// The engine reports the sentence in progress (stable source only) on every tick. `speechEndedAgo`: for a
    /// complete utterance, how long ago its speech ended (for latency metrics); `speechEnd`: where, on the audio
    /// timeline. `speechStartedAgo`: how long ago the first word of the unit in progress was spoken, stable or not
    /// (for latency metrics: in Japanese or Chinese no word is stable until the utterance ends).
    func update(_ sentence: SourceFrontier.Sentence, speechEndedAgo: Double? = nil, speechEnd: Double? = nil,
                speechStartedAgo: Double? = nil) {
        if let ago = speechStartedAgo { metrics.speechStarted(at: now - ago) }
        guard !sentence.tokens.isEmpty else { return }
        latest = sentence
        latestSpeechEnd = speechEnd
        captions.currentSentence(source: sentence.text, isReverse: direction?.isReverse ?? false)
        metrics.sourceSeen(at: now)
        if let ago = speechEndedAgo { metrics.speechEnded(at: now - ago) }
        pump()
        if inFlight == nil, let display = policy.tick(now: now) {
            show(display)
        }
        refreshLag()
    }

    /// Called every engine tick: second-pass revisions run while the speaker pauses, so they never hold
    /// up live captions (Apple's translation service handles one request at a time).
    func idle(silence: Double) {
        idle(silence: silence, blocked: false)
    }

    /// `blocked`: two-way, the other direction's live translation is running (they can share a model).
    func idle(silence: Double, blocked: Bool) {
        speakerPaused = silence >= 0.5
        revisionsBlocked = blocked
        pumpRevisions()
    }

    /// Drops the second pass (macOS is short of memory): queued and running revisions are abandoned, live captions
    /// go on. Returns its on-device model for the caller to free, unless the live translator uses it too.
    func dropSecondPass() -> LocalModel? {
        guard let dropped = reviser else { return nil }
        dropped.cancelInFlight()
        reviser = nil
        revisionToken += 1
        revising = nil
        revisionQueue = []
        finalSources = [:]
        DebugLog.write("REVISE off: memory pressure")
        return ModelRelease.freeableSecondPass(reviser: (dropped as? LocalLLMTranslator)?.localModel,
                                               live: (live as? LocalLLMTranslator)?.localModel)
    }

    /// Lets go of the translators, and the models they hold, while not listening (`configure()` makes new ones).
    func releaseTranslators() {
        live = PassthroughTranslator()
        reviser = nil
        reset()
    }

    /// Two-way: the sentence in progress turned out to be in the other language, and the other direction's controller
    /// takes it over (caption included). Earlier sentences, their second pass and the context stay.
    func abandonCurrent() {
        preemptRevision()
        generation += 1
        latest = nil
        latestSpeechEnd = nil
        inFlight = nil
        finalTokens = [:]
        finalSpeechEnds = [:]
        fragmentRequests = []
        policy.reset()
        metrics = SentenceMetrics()
    }

    /// Two-way: the other direction has live captions to show; a running second pass waits for the next pause.
    func yieldSecondPass() {
        preemptRevision()
    }

    /// A sentence is in progress: being translated, or waiting for its final translation.
    var hasSentenceInProgress: Bool { latest != nil || inFlight != nil }

    /// True while a final request is outstanding or queued (used to drain on stop).
    var isBusy: Bool { inFlight != nil }

    func reset() {
        generation += 1
        latest = nil
        inFlight = nil
        finalTokens = [:]
        finalSpeechEnds = [:]
        fragmentRequests = []
        continuesFragment = false
        revisionQueue = []
        revising = nil
        finalSources = [:]
        policy.reset()
        policy.clearHistory()
        metrics = SentenceMetrics()
        captions.lag = 0
    }

    // MARK: Live pass

    private func pump() {
        guard inFlight == nil, let sentence = latest,
              let request = policy.update(source: sentence.text, isFinal: sentence.isComplete, now: now) else { return }
        if request.isFinal {
            finalTokens[request.id] = sentence.tokens
            // Kept with the request: while it's translated, later words can make `latest` a longer sentence.
            finalSpeechEnds[request.id] = latestSpeechEnd
            if sentence.isCut { fragmentRequests.insert(request.id) }
            metrics.completed(at: now)
        }
        preemptRevision()
        inFlight = request
        let gen = generation
        let translator = live
        let context = continuesFragment || TextJoiner.wordCount(request.source) < Self.minWordsForContext ? [] : policy.history
        let started = now
        Task {
            var hypothesis: String
            var language = translatedLanguage
            do {
                hypothesis = try await translator.translate(source: request.source, prefix: request.prefix,
                                                            context: context, isFinal: request.isFinal)
            } catch {
                guard gen == generation else { return }
                log.error("Live translation failed: \(error.localizedDescription, privacy: .public)")
                lastError = error.localizedDescription
                // A failed final still finishes the sentence (showing the original) so captions keep flowing.
                hypothesis = request.isFinal ? request.source : ""
                language = nil
            }
            guard gen == generation else { return }
            if policy.profile.unit == .character { hypothesis = TextJoiner.normalizeSpacelessSpacing(hypothesis) }
            let echoed = hypothesis
            hypothesis = ContextEcho.strip(hypothesis, source: request.source, context: context, prefix: request.prefix,
                                           isFinal: request.isFinal)
            if hypothesis != echoed { DebugLog.write("ECHO stripped | " + echoed) }
            DebugLog.write(String(format: "LIVE %4.0fms %@ | %@ → %@", (now - started) * 1000,
                                  request.isFinal ? "final" : "     ", request.source, hypothesis))
            inFlight = nil
            if !hypothesis.isEmpty || request.isFinal {
                let outcome = policy.receive(request, hypothesis: hypothesis, now: now)
                apply(outcome, request: request)
                if let finished = outcome.finished, let language { onFinalTranslation?(finished.translation, language) }
            }
            pump()
        }
    }

    private func apply(_ outcome: SimulOutcome, request: SimulRequest) {
        if let finished = outcome.finished {
            let id = captions.sentence(forFinishing: finished.source, isReverse: direction?.isReverse ?? false)
            metrics.display(outcome.display, at: now)
            captions.finishCurrent(source: finished.source, translation: finished.translation,
                                   replaced: outcome.replacedCommitted, speechEnd: finalSpeechEnds.removeValue(forKey: request.id))
            metrics.finished(at: now, translation: finished.translation, replaced: outcome.replacedCommitted)
            DebugLog.write("SENTENCE " + metrics.summaryJSON(source: finished.source))
            metrics = SentenceMetrics()
            let sentenceID = id ?? UUID()
            latest = nil
            let isFragment = fragmentRequests.remove(request.id) != nil
            continuesFragment = isFragment
            if let id, reviser != nil, !isFragment {
                revisionQueue.append(RevisionJob(id: id, sentence: finished, context: Array(policy.history.dropLast()),
                                                 queuedAt: now, finalSource: finalSources.removeValue(forKey: id)))
            }
            if let tokens = finalTokens.removeValue(forKey: request.id) { onSentenceFinished?(tokens, sentenceID) }
            pumpRevisions()
        } else {
            show(outcome.display)
        }
        refreshLag()
    }

    private func show(_ display: SimulDisplay) {
        let ghost = settings.settings.overlay.showProvisional ? display.ghost : ""
        metrics.display(SimulDisplay(committed: display.committed, ghost: ghost), at: now)
        captions.updateCurrent(committed: display.committed, ghost: ghost)
    }

    private func refreshLag() {
        captions.lag = metrics.lag(now: now)
    }

    // MARK: Second pass

    /// The recognizer finalized a finished sentence's words: show the accurate transcript and use it for the
    /// second pass.
    func finalTranscript(_ text: String, for id: UUID) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        captions.correctSource(id, source: text)
        if let i = revisionQueue.firstIndex(where: { $0.id == id }) {
            revisionQueue[i].finalSource = text
        } else if revising?.id != id {
            finalSources[id] = text
            if finalSources.count > 20 { finalSources.removeAll() }
        }
        pumpRevisions()
    }

    /// Live captions come first: a running revision is cancelled and retried at the next pause.
    private func preemptRevision() {
        guard let job = revising, SecondListening.liveCancelsRevision(onlyHeardDifferently: revisesOnlyHeardDifferently) else { return }
        reviser?.cancelInFlight()
        revisionToken += 1
        revising = nil
        revisionQueue.insert(job, at: 0)
        DebugLog.write("REVISE preempted by live translation")
    }

    private func pumpRevisions() {
        // Only when nothing live is pending: the speaker paused and the last utterance is finished.
        guard revising == nil, let reviser, let next = revisionQueue.first,
              SecondListening.revisionMayStart(speakerPaused: speakerPaused, sentenceInProgress: latest != nil,
                                               liveBusy: inFlight != nil, blocked: revisionsBlocked,
                                               onlyHeardDifferently: revisesOnlyHeardDifferently) else { return }
        guard captions.canRevise(next.id) else {
            revisionQueue.removeFirst()
            return pumpRevisions()
        }
        // Wait (briefly) for the recognizer's final transcript.
        let wait = secondListening ? SecondListening.finalSourceWait : Self.finalSourceWait
        guard next.finalSource != nil || now - next.queuedAt >= wait else { return }
        guard SecondListening.revises(heard: next.finalSource, translated: next.sentence.source,
                                      onlyWhenHeardDifferently: revisesOnlyHeardDifferently) else {
            revisionQueue.removeFirst()
            return pumpRevisions()
        }
        let job = revisionQueue.removeFirst()
        revising = job
        revisionToken += 1
        let token = revisionToken
        let gen = generation
        let unit = policy.profile.unit
        Task {
            let started = now
            let candidate = try? await reviser.translate(source: job.source, prefix: "", context: job.context, isFinal: true)
            guard gen == generation, token == revisionToken else { return } // cancelled or superseded
            revising = nil
            defer { pumpRevisions() }
            guard var candidate, let current = captions.sentence(job.id), captions.canRevise(job.id) else { return }
            if unit == .character { candidate = TextJoiner.normalizeSpacelessSpacing(candidate) }
            let sourceChanged = job.finalSource.map { RevisionPolicy.sourceDiffers($0, job.sentence.source) } ?? false
            let decision = revisionPolicy.evaluate(current: current.committed, candidate: candidate, unit: unit,
                                                   revisionsSoFar: current.revisions, sourceChanged: sourceChanged)
            DebugLog.write(String(format: "REVISE %4.0fms %@ | %@%@ | %@ → %@", (now - started) * 1000,
                                  String(describing: decision), job.finalSource == nil ? "" : "[final] ", job.source,
                                  current.committed, candidate))
            if case .accept(let changed) = decision {
                captions.revise(job.id, translation: candidate, changed: changed)
                // For scripts/evaluate.py: the caption as revised, matched to its SENTENCE line by source.
                let fields = ["source": job.sentence.source, "translation": candidate]
                if let json = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) {
                    DebugLog.write("REVISED " + String(decoding: json, as: UTF8.self))
                }
                policy.replaceHistory(source: job.sentence.source, translation: candidate, correctedSource: job.finalSource)
            }
        }
    }
}

/// Per-sentence timing and stability measurements, written to the debug log.
struct SentenceMetrics {
    private var firstSourceAt: Double?
    private var firstOutputAt: Double?
    private var lastCommitAt: Double?
    private var completedAt: Double?
    private var finishedAt: Double?
    private var speechEndedAt: Double?
    private var speechStartedAt: Double?
    private var displayed = ""
    private var displayedCommitted = ""
    private var committedLength = 0
    private var erased = 0
    private var committedErased = 0
    private var finalLength = 0
    private var translation = ""
    private var replaced = false

    mutating func sourceSeen(at t: Double) {
        if firstSourceAt == nil { firstSourceAt = t }
    }

    mutating func display(_ d: SimulDisplay, at t: Double) {
        let text = d.committed + d.ghost
        if firstOutputAt == nil, !text.isEmpty { firstOutputAt = t }
        if d.committed.count > committedLength {
            committedLength = d.committed.count
            lastCommitAt = t
        }
        // Erasure: visible characters taken back (they were shown, then replaced), overall and for
        // committed text only (which should only change through replacements).
        let common = zip(displayed, text).prefix { $0 == $1 }.count
        erased += displayed.count - common
        displayed = text
        let commonCommitted = zip(displayedCommitted, d.committed).prefix { $0 == $1 }.count
        committedErased += displayedCommitted.count - commonCommitted
        displayedCommitted = d.committed
    }

    mutating func completed(at t: Double) { if completedAt == nil { completedAt = t } }
    mutating func speechEnded(at t: Double) { if speechEndedAt == nil { speechEndedAt = t } }
    mutating func speechStarted(at t: Double) { if speechStartedAt == nil { speechStartedAt = t } }

    mutating func finished(at t: Double, translation: String, replaced: Bool) {
        finishedAt = t
        finalLength = translation.count
        self.translation = translation
        self.replaced = replaced
    }

    /// Seconds since the translation last moved forward while source is waiting.
    func lag(now: Double) -> Double {
        guard let start = firstSourceAt, finishedAt == nil else { return 0 }
        return now - max(lastCommitAt ?? start, start)
    }

    func summaryJSON(source: String) -> String {
        func ms(_ a: Double?, _ b: Double?) -> Int { guard let a, let b else { return -1 }; return Int((b - a) * 1000) }
        let fields: [String: Any] = [
            "source": source,
            "translation": translation,
            "words": TextJoiner.wordCount(source),
            "firstOutputMs": ms(firstSourceAt, firstOutputAt),
            "firstOutputAfterSpeechStartMs": ms(speechStartedAt, firstOutputAt),
            "finishAfterCompleteMs": ms(completedAt, finishedAt),
            "finishAfterSpeechMs": ms(speechEndedAt, finishedAt),
            "durationMs": ms(firstSourceAt, finishedAt),
            "erasedChars": erased,
            "finalChars": finalLength,
            "normalizedErasure": finalLength > 0 ? Double(erased) / Double(finalLength) : 0,
            "committedErasure": finalLength > 0 ? Double(committedErased) / Double(finalLength) : 0,
            "replacedCommitted": replaced,
        ]
        let data = (try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

// Apple Translation and the Apple Intelligence model need macOS 26; `configure()` doesn't choose them before that.
extension LiveTranslationController {
    /// The live and second-pass translators `configure()` builds, from the chosen ones and what's downloaded. With
    /// Apple's models (macOS 26) a missing Hy-MT2 falls back to Apple Translation; without them there's no fallback.
    nonisolated static func translators(backend: TranslatorKind, revision: RevisionBackend, small: LocalModel,
                                        smallReady: Bool, largeReady: Bool, hasAppleModels: Bool) throws
        -> (backend: TranslatorKind, revision: RevisionBackend, notice: String?) {
        var backend = backend, revision = revision, notice: String?
        if !hasAppleModels {
            // Before macOS 26: no Apple Translation or Apple Intelligence (e.g. in settings imported from a newer
            // Mac), and nothing to fall back on while a model downloads.
            if backend.needsAppleModels { backend = .localLLM }
            if revision.needsAppleModels { revision = .off }
            if backend == .localLLM, !smallReady { throw LocalModelError.notDownloaded(small.name) }
        }
        if backend == .localLLM, !smallReady {
            if small == .translateGemma { throw LocalModelError.notDownloaded(small.name) }
            backend = .apple
            notice = "Using Apple Translation until \(small.name) is downloaded (Settings → Translation)."
        }
        if revision == .localLLMLarge, !largeReady {
            // Apple's reviser disagrees with an LLM's wording too often to be worth the churn.
            revision = backend == .localLLM || !hasAppleModels || small == .translateGemma ? .off : .appleHighFidelity
        }
        if revision == .localLLMSmall, !smallReady { revision = hasAppleModels && small != .translateGemma ? .appleHighFidelity : .off }
        return (backend, revision, notice)
    }

    static func appleTranslator(source: Locale.Language, target: Locale.Language, lowLatency: Bool) throws -> SentenceTranslator {
        guard #available(macOS 26, *) else { throw TranslatorError.needsMacOS26("Apple Translation") }
        return AppleTranslator(source: source, target: target, lowLatency: lowLatency)
    }

    static func foundationModelTranslator(sourceName: String, targetName: String, customInstructions: String, hint: String,
                                          glossary: [GlossaryEntry]) throws -> SentenceTranslator {
        guard #available(macOS 26, *) else { throw TranslatorError.needsMacOS26("The Apple Intelligence model") }
        return FoundationModelTranslator(sourceName: sourceName, targetName: targetName,
                                         customInstructions: customInstructions, hint: hint, glossary: glossary)
    }
}
