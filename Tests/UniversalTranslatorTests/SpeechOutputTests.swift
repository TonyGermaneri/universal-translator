import AVFoundation
import Testing
import TranslatorCore
@testable import UniversalTranslator

/// Records what would play without sending audio to the speakers.
private final class RecordingSynthesizer: AVSpeechSynthesizer {
    var utterances: [AVSpeechUtterance] = []
    var stops = 0
    override func speak(_ utterance: AVSpeechUtterance) { utterances.append(utterance) }
    override func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        stops += 1
        return true
    }
}

@MainActor
@Suite struct SpeechOutputTests {
    private func makeStore() -> SettingsStore {
        SettingsStore(defaults: UserDefaults(suiteName: "SpeechOutputTests-\(UUID())")!)
    }

    @Test func olderSettingsAndPerLanguageVoicesRoundTrip() throws {
        let store = makeStore()
        try store.importJSON(Data(#"{"targetLanguage":"es","overlay":{"fontSize":42}}"#.utf8))
        #expect(store.settings.speech == SpeechOutputSettings())
        #expect(!store.settings.speech.enabled)
        #expect(store.settings.overlay.fontSize == 42)
        store.settings.speech[voiceFor: "es"] = "spanish"
        store.settings.speech[voiceFor: "ja"] = "japanese"
        let restored = try SettingsStore.decodeMergingDefaults(store.exportJSON())
        #expect(restored.speech[voiceFor: "es"] == "spanish")
        #expect(restored.speech[voiceFor: "ja-JP"] == "japanese")
        store.settings.speech[voiceFor: "ja"] = ""
        #expect(store.settings.speech.voices == ["es": "spanish"])
    }

    @Test func playbackHonorsVoiceSettingsAndCancelsImmediately() async throws {
        let store = makeStore()
        let recorder = RecordingSynthesizer()
        let speech = SpeechOutput(settings: store, synthesizer: recorder)
        store.settings.targetLanguage = "en"
        let voice = try #require(speech.voices.first)
        speech.selectedVoiceID = voice.identifier
        speech.speakTranslation("Disabled", language: "en")
        store.settings.speech.enabled = true
        speech.speakTranslation("Ancienne langue", language: "fr")
        speech.speakTranslation("  ", language: "en")
        #expect(recorder.utterances.isEmpty)

        store.settings.speech.rate = .faster
        store.settings.speech.volume = 0.4
        speech.speakTranslation("First.", language: "en")
        speech.speakTranslation("Second.", language: "en")
        #expect(recorder.utterances.map(\.speechString) == ["First.", "Second."])
        let first = try #require(recorder.utterances.first)
        #expect(first.voice?.identifier == voice.identifier)
        #expect(first.volume == 0.4)
        #expect(first.rate > AVSpeechUtteranceDefaultSpeechRate)

        speech.speechSynthesizer(recorder, didStart: first)
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        #expect(speech.microphoneMuted.withLock { $0 })
        store.settings.speech.muteMicrophone = false
        #expect(!speech.microphoneMuted.withLock { $0 })
        store.settings.speech.enabled = false
        #expect(recorder.stops == 1)
        #expect(speech.canPreview)

        store.settings.speech[voiceFor: "en"] = "uninstalled"
        #expect(speech.selectedVoiceID.isEmpty)
        speech.togglePreview()
        #expect(speech.isPreviewing)
        #expect(recorder.utterances.last?.speechString == speech.previewText)
        store.settings.targetLanguage = "zxx"
        #expect(recorder.stops == 2)
        #expect(!speech.canPreview)
    }

    @Test func voiceChoicesDistinguishScriptsAndHaveUniqueLabels() {
        let store = makeStore()
        let recorder = RecordingSynthesizer()
        let speech = SpeechOutput(settings: store, synthesizer: recorder)
        for target in ["en", "zh-Hans", "zh-Hant"] {
            store.settings.targetLanguage = target
            let labels = speech.voices.map(SpeechOutput.label(for:))
            #expect(Set(labels).count == labels.count)
            if !speech.voices.isEmpty {
                speech.togglePreview()
                let selected = recorder.utterances.last?.voice.map { Locale.Language(identifier: $0.language) }
                #expect(selected?.script == Locale.Language(identifier: target).script)
            }
        }
    }

    @Test func voiceCatalogRefreshReleasesThePostingThread() {
        let notifications = NotificationCenter()
        let catalog = InstalledSpeechVoices(notifications: notifications)
        let returned = DispatchSemaphore(value: 0)
        // The speech service can post while holding the lock needed to enumerate voices.
        withExtendedLifetime(catalog) {
            DispatchQueue.global().async {
                notifications.post(name: AVSpeechSynthesizer.availableVoicesDidChangeNotification, object: nil)
                returned.signal()
            }
            #expect(returned.wait(timeout: .now() + 2) == .success)
        }
    }

    @Test func onlySuccessfulFinishedTranslationsProduceSpeech() async throws {
        URLProtocol.registerClass(TranslationReply.self)
        defer { URLProtocol.unregisterClass(TranslationReply.self) }
        let store = makeStore()
        store.settings.targetLanguage = "es"
        store.settings.translation.backend = .lmStudio
        store.settings.translation.revision = .off
        store.settings.translation.lmStudioURL = "https://speech-output.test"
        store.settings.translation.lmStudioModel = "test"
        store.settings.translation.lmStudioTemplate = .chatAPI
        let captions = CaptionStore()
        let translation = LiveTranslationController(captions: captions, settings: store)
        var spoken: [String] = []
        translation.onFinalTranslation = { text, language in spoken.append("\(language) \(text)") }
        try await translation.configure()

        var frontier = SourceFrontier()
        let tokens = [Token(text: "Hello", start: 0, end: 0.5, isFinal: true)]
        let partial = frontier.currentSentence(pending: tokens, stableCount: 1, now: 1)
        let final = frontier.currentSentence(pending: tokens, stableCount: 1, flushAll: true, now: 2)
        func receive(_ sentence: SourceFrontier.Sentence) async throws {
            translation.update(sentence)
            // Up to 30 s, as in CroatianLanguageTests: on CI (2026-12-23, macOS 15 build) this request, answered at
            // once by TranslationReply, was still in flight after 5 s while the run's main-actor tests all started
            // together. The loop returns as soon as the translation is done.
            let deadline = ContinuousClock.now + .seconds(30)
            while translation.isBusy && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try #require(!translation.isBusy)
        }
        try await receive(partial)
        #expect(spoken.isEmpty)
        try await receive(final)
        let id = try #require(captions.sentences.last?.id)
        translation.finalTranscript("Hello!", for: id)
        #expect(spoken == ["es Hola."])

        store.settings.translation.lmStudioURL += "/unavailable"
        try await translation.configure()
        try await receive(final)
        #expect(captions.sentences.last?.committed == "Hello")
        store.settings.translation.backend = .none
        try await translation.configure()
        try await receive(final)
        #expect(spoken == ["es Hola."])
    }
}

/// Supplies a live translation or a failed request without contacting a server.
private final class TranslationReply: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "speech-output.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let status = url.path.hasPrefix("/unavailable") ? 503 : 200
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"choices":[{"message":{"content":"Hola."}}]}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
