import Foundation
import os

/// Starts, stops and reconfigures the active speech engine and translation pipeline.
@MainActor
final class TranslatorController {
    let settings: SettingsStore
    let captions: CaptionStore
    let translation: LiveTranslationController
    /// Two-way captions' other direction ("Translate to" → "I speak"); unused for one-way captions.
    let reverseTranslation: LiveTranslationController
    let speech: SpeechOutput
    private let log = Logger(subsystem: "UniversalTranslator", category: "controller")

    private var engine: SpeechEngine?
    private(set) var isListening = false
    /// Listening, but audio is ignored until resumed (models stay loaded).
    private(set) var isPaused = false
    private var transition: Task<Void, Never>?
    private var beginsNewSession = false
    var onStateChange: (() -> Void)?
    /// The session's transcript file, when saving it is on.
    let transcript = TranscriptAutosave()
    /// The session's diagnostics file and caption badge, when listening diagnostics are on.
    private(set) lazy var diagnostics = DiagnosticsRecorder(captions: captions)
    /// Frees the translation models a while after listening stops (see ModelRelease.swift).
    private var idleRelease: IdleRelease!
    private var pressure: MemoryPressureMonitor?
    #if os(macOS)
    /// The second listening pass and its Whisper model, kept across engine restarts and freed with the others.
    let secondListening = SecondListeningPass()
    #endif

    init(settings: SettingsStore, captions: CaptionStore) {
        self.settings = settings
        self.captions = captions
        speech = SpeechOutput(settings: settings)
        translation = LiveTranslationController(captions: captions, settings: settings)
        reverseTranslation = LiveTranslationController(captions: captions, settings: settings)
        translation.onFinalTranslation = { [weak self] text, language in
            guard let self, self.transition == nil, self.captions.status == .listening else { return }
            self.speech.speakTranslation(text, language: language)
        }
        LocalModelStore.shared.selectSpeechModel(for: settings.settings)
        settings.observe { [weak self] old, new in self?.settingsChanged(old, new) }
        captions.onFinishedSentenceChange = { [weak self] s in
            self?.transcript.record(id: s.id, started: s.startedAt, source: s.source, translation: s.committed)
        }
        idleRelease = IdleRelease { [weak self] in self?.releaseModels(reason: "idle") }
        pressure = MemoryPressureMonitor { [weak self] level in self?.memoryPressure(level) }
    }

    /// Frees every translation model once listening has stopped and its last captions have drained.
    private func releaseModels(reason: String) {
        Task {
            await transition?.value
            guard !isListening else { return }
            translation.releaseTranslators()
            reverseTranslation.releaseTranslators()
            LocalModelStore.shared.unloadTranslationModels(reason: reason)
            #if os(macOS)
            secondListening.release(reason: reason)
            #endif
        }
    }

    private func memoryPressure(_ level: MemoryPressureLevel) {
        DebugLog.write("MEMORY pressure \(level.rawValue)")
        log.info("Memory pressure: \(level.rawValue, privacy: .public)")
        switch ModelRelease.onPressure(level, listening: isListening) {
        case .none: break
        case .secondPass:
            // Everything but the live model: also any model loaded but no longer used.
            let secondPass = translation.dropSecondPass()
            let reverseSecondPass = reverseTranslation.dropSecondPass()
            LocalModelStore.shared.unloadTranslationModels(except: translation.modelsInUse + reverseTranslation.modelsInUse,
                                                           reason: "pressure", pausedSecondPass: secondPass ?? reverseSecondPass)
            #if os(macOS)
            // Like the 7B: listening goes on with the live recognizer's text.
            secondListening.release(reason: "pressure")
            #endif
        case .all:
            idleRelease.listeningStarted() // nothing left for the timer to do
            releaseModels(reason: "pressure")
        }
    }

    /// A transcript file per listening session (start to stop; pauses and engine restarts don't split it).
    private func beginTranscript(_ s: AppSettings) {
        guard s.saveTranscript else { return }
        transcript.begin(languages: s.twoWayPair?.title ?? "\(LanguageNames.name(s.sourceLocale)) → \(LanguageNames.name(s.targetLanguage))")
    }

    func toggle() {
        isListening ? stop() : start()
    }

    /// Pauses or resumes; starts listening if it isn't.
    func togglePause() {
        guard isListening else { return start() }
        guard transition == nil, let engine else { return }
        isPaused.toggle()
        if isPaused { speech.stop() }
        engine.setPaused(isPaused)
        onStateChange?()
    }

    func start() {
        guard !isListening else { return }
        isListening = true
        beginsNewSession = true
        idleRelease.listeningStarted()
        LocalModelStore.shared.selectSpeechModel(for: settings.settings)
        captions.status = .preparing("Preparing translation…")
        updateEngine()
        onStateChange?()
    }

    func stop() {
        guard isListening else { return }
        isListening = false
        isPaused = false
        captions.status = .idle
        speech.stop()
        updateEngine()
        idleRelease.listeningStopped()
    }

    private func startEngine() async throws {
        captions.status = .preparing("Preparing translation…")
        try checkRequiredModels()
        let secondPassAllowed = ModelRelease.allowsSecondPass(pressure?.level ?? .normal)
        let listener = await loadSecondListening(allowed: secondPassAllowed)
        let listens = listener != nil
        let captioning: LiveCaptioning
        if let pair = settings.settings.twoWayPair {
            // Two-way: a controller per direction, sharing the loaded models.
            let directions = LiveTranslationController.Direction.both(pair, settings: settings.settings)
            try await translation.configure(secondPassAllowed: secondPassAllowed, direction: directions.forward, secondListening: listens)
            try await reverseTranslation.configure(secondPassAllowed: secondPassAllowed, direction: directions.reverse,
                                                   secondListening: listens)
            captioning = TwoWayRouter(pair: pair, forward: translation, reverse: reverseTranslation)
            DebugLog.write("TWOWAY \(pair.title)")
        } else {
            try await translation.configure(secondPassAllowed: secondPassAllowed, secondListening: listens)
            reverseTranslation.releaseTranslators()
            captioning = translation
        }
        try Task.checkCancellation()
        let recognizer = makeRecognizer()
        DebugLog.write("RECOGNIZER \(recognizer.name)")
        let engine = SpeechPipeline(settings: settings, captions: captions, translation: captioning,
                                    recognizer: recognizer, microphoneMuted: speech.microphoneMuted,
                                    diagnostics: diagnostics, secondListening: listener)
        self.engine = engine
        try await engine.start()
        log.info("Listening")
    }

    /// The second listening pass, loaded, when it's on and its model is downloaded; nil otherwise (and its model is
    /// freed). Not loaded while macOS is short of memory, like the 7B. A failed load doesn't stop listening.
    private func loadSecondListening(allowed: Bool) async -> SecondListener? {
        #if os(macOS)
        let s = settings.settings
        let model = LocalModel.whisper
        guard SecondListening.isOn(s, downloaded: LocalModelStore.shared.isDownloaded(model), memoryAllowed: allowed) else {
            secondListening.release(reason: "unused")
            return nil
        }
        captions.status = .preparing("Loading the second listening pass…")
        do {
            try await secondListening.load(model)
            return secondListening
        } catch {
            log.error("Second listening pass unavailable: \(error.localizedDescription, privacy: .public)")
            DebugLog.write("ASR2 unavailable: \(error.localizedDescription)")
            return nil
        }
        #else
        return nil
        #endif
    }

    private func makeRecognizer() -> SpeechRecognizer {
        let s = settings.settings
        let kind = Self.recognizer(for: s, nemotronReady: LocalModelStore.shared.isDownloaded(.speech(for: s)),
                                   hasAppleModels: Platform.hasAppleModels)
        if #available(macOS 26, *), kind == .appleSpeech { return AppleRecognizer() }
        // Before macOS 26 Nemotron is the only recognizer; `checkRequiredModels()` made sure it's downloaded.
        return NemotronRecognizer(twoWay: s.twoWayPair)
    }

    /// Nemotron for two-way captions (`checkRequiredModels()` made sure it's downloaded); otherwise
    /// `recognizer(chosen:nemotronReady:hasAppleModels:)`.
    nonisolated static func recognizer(for s: AppSettings, nemotronReady: Bool, hasAppleModels: Bool) -> SpeechRecognizerKind {
        s.twoWayPair != nil ? .nemotron
            : recognizer(chosen: s.recognizer, nemotronReady: nemotronReady, hasAppleModels: hasAppleModels)
    }

    /// Apple Speech when it's chosen or while Nemotron isn't downloaded, if the system has it; otherwise Nemotron.
    nonisolated static func recognizer(chosen: SpeechRecognizerKind, nemotronReady: Bool, hasAppleModels: Bool) -> SpeechRecognizerKind {
        hasAppleModels && (chosen == .appleSpeech || !nemotronReady) ? .appleSpeech : .nemotron
    }

    /// Before macOS 26 there's no Apple Speech or Translation to use while Nemotron or Hy-MT2 isn't downloaded, so
    /// listening needs them first.
    private func checkRequiredModels() throws {
        let missing = Self.modelsNeededToStart(for: settings.settings, hasAppleModels: Platform.hasAppleModels).filter { !LocalModelStore.shared.isDownloaded($0) }
        guard let first = missing.first else { return }
        if Platform.hasAppleModels { throw EngineError.twoWayModelRequired(first.name) }
        throw EngineError.modelsRequired(missing.map(\.name))
    }

    /// The downloads listening needs where nothing can stand in for them (before macOS 26): Nemotron for the speech
    /// language, and the live Hy-MT2 model when it's the live translator.
    nonisolated static func requiredModels(for s: AppSettings) -> [LocalModel] {
        var required: [LocalModel] = [.speech(for: s)]
        if s.translation.backend == .localLLM || s.translation.backend.needsAppleModels {
            required.append(.live(for: s))
        }
        return required
    }

    /// The downloads listening can't start without: `requiredModels(for:)` before macOS 26; on macOS 26 only
    /// Nemotron for two-way captions (Apple Speech can't stand in: it hears one language).
    nonisolated static func modelsNeededToStart(for s: AppSettings, hasAppleModels: Bool) -> [LocalModel] {
        if !hasAppleModels { return requiredModels(for: s) }
        return s.twoWayPair != nil ? [.speech(for: s)] : []
    }

    private func closeEngine() async {
        guard let engine else { return }
        self.engine = nil
        // Let a session finish draining even if a new start or language change arrives during teardown.
        await Task { await engine.stop() }.value
    }

    /// Only the latest request may start capture. A replacement waits for the old session to leave the pipeline.
    private func updateEngine(debounce: Bool = false) {
        let previous = transition
        previous?.cancel()
        transition = Task {
            await previous?.value
            if debounce { try? await Task.sleep(for: .milliseconds(800)) }
            guard !Task.isCancelled else { return }
            await closeEngine()
            guard !Task.isCancelled else { return }
            // Finish any old session after its final captions have drained, including a quick stop and restart.
            if beginsNewSession || !isListening {
                transcript.end()
                diagnostics.end()
                if isListening { beginTranscript(settings.settings) }
                if isListening, settings.settings.diagnostics { diagnostics.begin(mode: DiagnosticsRecorder.mode(settings.settings)) }
                beginsNewSession = false
            }
            if isListening {
                do {
                    try await startEngine()
                    try Task.checkCancellation()
                    if isPaused { engine?.setPaused(true) }
                } catch {
                    guard !Task.isCancelled else { return }
                    log.error("Start failed: \(error.localizedDescription, privacy: .public)")
                    DebugLog.write("START failed: \(error.localizedDescription)")
                    await closeEngine()
                    guard !Task.isCancelled else { return }
                    transcript.end()
                    diagnostics.end()
                    isListening = false
                    isPaused = false
                    idleRelease.listeningStopped()
                    captions.status = .error(error.localizedDescription)
                    captions.touch()
                }
            } else {
                captions.status = .idle
                captions.isSpeaking = false
            }
            transition = nil
            onStateChange?()
        }
    }

    /// Restarts listening when a setting that the running engine depends on changes.
    private func settingsChanged(_ old: AppSettings, _ new: AppSettings) {
        if old.sourceLocale != new.sourceLocale || old.recognizer != new.recognizer || old.twoWayPair != new.twoWayPair {
            LocalModelStore.shared.selectSpeechModel(for: new)
        }
        if case .error = captions.status, !isListening { captions.status = .idle }
        guard isListening else { return }
        if !beginsNewSession, old.saveTranscript != new.saveTranscript {
            if new.saveTranscript { beginTranscript(new) } else { transcript.end() }
        }
        if !beginsNewSession, old.diagnostics != new.diagnostics {
            if new.diagnostics { diagnostics.begin(mode: DiagnosticsRecorder.mode(new)) } else { diagnostics.end() }
        }
        let needsRestart = old.sourceLocale != new.sourceLocale
            || old.recognizer != new.recognizer
            || old.targetLanguage != new.targetLanguage
            || old.twoWayPair != new.twoWayPair
            || old.inputDeviceUID != new.inputDeviceUID
            || old.audioSource != new.audioSource
            || old.sourceAppBundleID != new.sourceAppBundleID
            || old.translation.backend != new.translation.backend
            || old.translation.revision != new.translation.revision
            || old.translation.localEngine != new.translation.localEngine
            || old.translation.liveModel != new.translation.liveModel
            || old.timing.stability != new.timing.stability
            || old.timing.neuralVAD != new.timing.neuralVAD
            || old.timing.smartTurn != new.timing.smartTurn
            || old.translation.lmStudioURL != new.translation.lmStudioURL
            || old.translation.lmStudioModel != new.translation.lmStudioModel
            || old.translation.lmStudioTemplate != new.translation.lmStudioTemplate
            || old.translation.customInstructions != new.translation.customInstructions
            || old.translation.glossary != new.translation.glossary
            || old.translation.contextSentences != new.translation.contextSentences
            || old.secondListening != new.secondListening
        guard needsRestart else { return }
        speech.stop()
        updateEngine(debounce: true)
    }
}
