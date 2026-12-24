import AVFoundation
import Observation
import os

/// Load the system voice catalog on first use and refresh open pickers when voices are installed or removed.
@MainActor
@Observable
final class InstalledSpeechVoices {
    static let shared = InstalledSpeechVoices()
    private(set) var voices = load()

    init(notifications: NotificationCenter = .default) {
        notifications.addObserver(forName: AVSpeechSynthesizer.availableVoicesDidChangeNotification,
                                  object: nil, queue: nil) { [weak self] _ in
            // Let the speech service finish posting before asking it for the new catalog.
            Task { @MainActor in self?.voices = Self.load() }
        }
    }

    private static func load() -> [AVSpeechSynthesisVoice] {
        // Use Apple's installed voices to keep speech on device, including when third-party providers are installed.
        let installed = AVSpeechSynthesisVoice.speechVoices().filter { $0.identifier.hasPrefix("com.apple.") }
        // Some devices list both compact and super-compact copies of the same voice at the same quality.
        let groups = Dictionary(grouping: installed, by: SpeechOutput.label(for:))
        return groups.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.compactMap { label in
            groups[label]?.min { $0.identifier < $1.identifier }
        }
    }
}

/// Delegate callbacks can arrive after cancellation. A value ID survives the hop to the main actor.
private final class PlaybackUtterance: AVSpeechUtterance {
    let playbackID = UUID()
}

class SpeechAudioPlayer: AVAudioPlayer {
    let playbackID = UUID()
}

#if os(iOS)
// AVAudioPlayer is Sendable on iOS. The subclass adds only an immutable callback identifier.
extension SpeechAudioPlayer: @unchecked Sendable {}
#endif

/// Speaks completed translations in order. The synthesizer and voice catalog are created only when needed.
@MainActor
@Observable
final class SpeechOutput: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    private let settings: SettingsStore
    @ObservationIgnored private var synthesizer: AVSpeechSynthesizer?
    private let renderer: any NeuralSpeechRendering
    private let makePlayer: (Data) throws -> SpeechAudioPlayer
    @ObservationIgnored private var pending: [NeuralSpeechRequest] = []
    @ObservationIgnored private var renderTask: Task<Void, Never>?
    @ObservationIgnored private var player: SpeechAudioPlayer?
    private var queued: Set<UUID> = []
    @ObservationIgnored private var audible: UUID?
    private(set) var isPreviewing = false
    private(set) var isPreparingVoice = false
    private(set) var playbackError: String?
    /// Read on the microphone tap's audio thread.
    let microphoneMuted = OSAllocatedUnfairLock(initialState: false)

    init(settings: SettingsStore, synthesizer: AVSpeechSynthesizer? = nil, renderer: (any NeuralSpeechRendering)? = nil,
         makePlayer: @escaping (Data) throws -> SpeechAudioPlayer = { try SpeechAudioPlayer(data: $0) }) {
        self.settings = settings
        self.synthesizer = synthesizer
        self.renderer = renderer ?? LocalModelStore.shared
        self.makePlayer = makePlayer
        super.init()
        #if os(iOS)
        NotificationCenter.default.addObserver(self, selector: #selector(audioInterrupted(_:)),
                                               name: AVAudioSession.interruptionNotification, object: nil)
        #endif
        settings.observe { [weak self] old, new in
            let changedVoice = old.speech.voices != new.speech.voices || old.speech.supertonicVoices != new.speech.supertonicVoices
            if old.targetLanguage != new.targetLanguage || old.translation.backend != new.translation.backend
                || old.twoWayPair != new.twoWayPair
                || old.speech.model != new.speech.model || (old.speech.enabled && !new.speech.enabled)
                || (self?.isPreviewing == true && changedVoice) {
                self?.stop()
                self?.playbackError = nil
            } else if old.speech.muteMicrophone != new.speech.muteMicrophone {
                self?.updateMicrophone()
            }
        }
    }

    var voices: [AVSpeechSynthesisVoice] {
        let target = Locale.Language(identifier: settings.settings.targetLanguage)
        return InstalledSpeechVoices.shared.voices.filter {
            let language = Locale.Language(identifier: $0.language)
            return language.languageCode == target.languageCode && language.script == target.script
        }
    }

    static func label(for voice: AVSpeechSynthesisVoice) -> String {
        let locale = Locale.current.localizedString(forIdentifier: voice.language) ?? voice.language
        let quality: String = switch voice.quality {
        case .premium: " · Premium"
        case .enhanced: " · Enhanced"
        default: ""
        }
        return "\(voice.name) · \(locale)\(quality)"
    }

    var neuralLanguage: String? {
        guard settings.settings.speech.model == .supertonic else { return nil }
        return SupertonicSpeech.language(for: settings.settings.targetLanguage)
    }

    struct VoiceChoice: Identifiable {
        let id: String
        let title: String
    }

    var voiceChoices: [VoiceChoice] {
        if neuralLanguage != nil {
            return SupertonicSpeech.voices.map { VoiceChoice(id: $0.rawValue, title: SupertonicSpeech.label($0)) }
        }
        let installed = voices
        guard !installed.isEmpty else { return [] }
        return [VoiceChoice(id: "", title: "Automatic")] + installed.map { VoiceChoice(id: $0.identifier, title: Self.label(for: $0)) }
    }

    var selectedVoiceID: String {
        get {
            if neuralLanguage != nil {
                return SupertonicSpeech.voice(settings.settings.speech[voiceFor: settings.settings.targetLanguage, model: .supertonic]).rawValue
            }
            let id = settings.settings.speech[voiceFor: settings.settings.targetLanguage]
            return voices.contains { $0.identifier == id } ? id : ""
        }
        set {
            let model: SpeechVoiceModel = neuralLanguage == nil ? .apple : .supertonic
            settings.settings.speech[voiceFor: settings.settings.targetLanguage, model: model] = newValue
        }
    }

    private var resolvedVoice: AVSpeechSynthesisVoice? {
        let language = settings.settings.targetLanguage
        let available = voices
        guard !available.isEmpty else { return nil }
        let savedID = settings.settings.speech[voiceFor: language]
        if let chosen = available.first(where: { $0.identifier == savedID }) { return chosen }
        // Some system defaults ignore a script tag (e.g. zh-Hant). Its regional form selects the right voice.
        for tag in [language, Locale.Language(identifier: language).minimalIdentifier] {
            if let automatic = AVSpeechSynthesisVoice(language: tag), let match = available.first(where: {
                $0.name == automatic.name && $0.language == automatic.language && $0.quality == automatic.quality
            }) { return match }
        }
        return available.first { !$0.voiceTraits.contains(.isNoveltyVoice) } ?? available.first
    }

    var previewText: String {
        if let language = Locale.Language(identifier: settings.settings.targetLanguage).languageCode?.identifier,
           let phrase = SpeechPreview.phrases[language] { return phrase }
        return Date.now.formatted(.dateTime.weekday(.wide).month(.wide).day().year()
            .locale(Locale(identifier: settings.settings.targetLanguage)))
    }

    var canPreview: Bool {
        isPreviewing || (queued.isEmpty && settings.settings.speech.volume > 0
                         && (neuralLanguage != nil ? renderer.isVoiceModelInstalled : !voices.isEmpty))
    }

    func togglePreview() {
        if isPreviewing { return stop() }
        guard canPreview else { return }
        enqueue(previewText, preview: true)
    }

    /// Whether a finished translation is read aloud. Never for two-way captions in this version: translations go both
    /// ways, and the voice would be heard again as speech.
    nonisolated static func speaks(_ text: String, language: String, in s: AppSettings) -> Bool {
        s.speech.enabled && s.twoWayPair == nil && s.targetLanguage == language && s.translation.backend != .none
            && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func speakTranslation(_ text: String, language: String) {
        guard Self.speaks(text, language: language, in: settings.settings) else { return }
        if isPreviewing { stop() }
        enqueue(text, preview: false)
    }

    private func enqueue(_ text: String, preview: Bool) {
        let s = settings.settings.speech
        guard s.volume > 0 else { return }
        playbackError = nil
        if let language = neuralLanguage {
            guard renderer.isVoiceModelInstalled else { return }
            let request = NeuralSpeechRequest(text: text, language: language, voice: SupertonicSpeech.voice(selectedVoiceID),
                                              rate: s.rate.multiplier, volume: Float(min(1, s.volume)))
            queued.insert(request.id)
            pending.append(request)
            isPreviewing = preview
            playNext()
            return
        }
        guard let voice = resolvedVoice else { return }
        let utterance = PlaybackUtterance(string: text)
        utterance.voice = voice
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * s.rate.multiplier
        utterance.volume = Float(min(1, s.volume))
        queued.insert(utterance.playbackID)
        isPreviewing = preview
        if synthesizer == nil { synthesizer = AVSpeechSynthesizer() }
        synthesizer?.delegate = self
        synthesizer?.speak(utterance)
    }

    private func playNext() {
        guard renderTask == nil, player == nil, !pending.isEmpty else { return }
        let request = pending.removeFirst()
        isPreparingVoice = true
        renderTask = Task {
            do {
                try Task.checkCancellation()
                let audio = try await renderer.renderVoice(request)
                try Task.checkCancellation()
                guard renderer.isVoiceModelInstalled else { throw SupertonicSpeech.Failure.missingAssets }
                let next = try makePlayer(audio)
                next.delegate = self
                next.volume = request.volume
                audible = request.id
                updateMicrophone()
                guard next.play() else { throw SupertonicSpeech.Failure.playback }
                player = next
            } catch {
                if !Task.isCancelled { playbackError = error.localizedDescription }
                complete(request.id)
            }
            renderTask = nil
            isPreparingVoice = false
            playNext()
        }
    }

    func stop() {
        guard !queued.isEmpty else { return }
        pending.removeAll()
        renderTask?.cancel()
        isPreparingVoice = false
        player?.delegate = nil
        player?.stop()
        player = nil
        queued.removeAll()
        audible = nil
        isPreviewing = false
        updateMicrophone()
        synthesizer?.stopSpeaking(at: .immediate)
    }

    private func updateMicrophone() {
        let mute = audible != nil && settings.settings.speech.muteMicrophone
        microphoneMuted.withLock { $0 = mute }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        guard let id = (utterance as? PlaybackUtterance)?.playbackID else { return }
        DispatchQueue.main.async {
            guard self.queued.contains(id) else { return }
            self.audible = id
            self.updateMicrophone()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        finished(utterance)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        finished(utterance)
    }

    private nonisolated func finished(_ utterance: AVSpeechUtterance) {
        guard let id = (utterance as? PlaybackUtterance)?.playbackID else { return }
        DispatchQueue.main.async { self.complete(id) }
    }

    private func complete(_ id: UUID) {
        guard queued.remove(id) != nil else { return }
        if audible == id { audible = nil; updateMicrophone() }
        if queued.isEmpty { isPreviewing = false }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        finishedPlayer(player, error: flag ? nil : SupertonicSpeech.Failure.playback.localizedDescription)
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        finishedPlayer(player, error: (error ?? SupertonicSpeech.Failure.playback).localizedDescription)
    }

    private nonisolated func finishedPlayer(_ player: AVAudioPlayer, error: String?) {
        guard let playbackID = (player as? SpeechAudioPlayer)?.playbackID else { return }
        DispatchQueue.main.async {
            guard self.player?.playbackID == playbackID, let id = self.audible else { return }
            self.player = nil
            self.playbackError = error
            self.complete(id)
            self.playNext()
        }
    }

    #if os(iOS)
    @objc private nonisolated func audioInterrupted(_ note: Notification) {
        guard let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              type == AVAudioSession.InterruptionType.began.rawValue else { return }
        Task { @MainActor in self.stop() }
    }
    #endif
}
