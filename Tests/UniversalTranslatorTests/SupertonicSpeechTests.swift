import AVFoundation
import FluidAudio
import Testing
@testable import UniversalTranslator

@MainActor
private final class ControlledVoiceRenderer: NeuralSpeechRendering {
    var isVoiceModelInstalled = true
    var requests: [NeuralSpeechRequest] = []
    var reply: CheckedContinuation<Data, Error>?

    func renderVoice(_ request: NeuralSpeechRequest) async throws -> Data {
        requests.append(request)
        return try await withCheckedThrowingContinuation { reply = $0 }
    }
}

private final class SilentVoicePlayer: SpeechAudioPlayer {
    override func play() -> Bool { true }
    override func stop() {}
}

private final class MutedPlaybackCheck: SpeechAudioPlayer {
    override func play() -> Bool {
        volume = 0
        return super.play()
    }
}

@MainActor
@Suite struct SupertonicSpeechTests {
    private func store() -> SettingsStore {
        SettingsStore(defaults: UserDefaults(suiteName: "SupertonicSpeechTests-\(UUID())")!)
    }

    /// Up to 30 s: a loaded CI runner is slow, and the check returns as soon as it holds.
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }

    @Test func modelsRememberSeparateVoicesAndUnsupportedTargetsUseApple() throws {
        let store = store()
        try store.importJSON(Data(#"{"targetLanguage":"en","speech":{"voices":{"en":"saved-apple"},"enabled":true}}"#.utf8))
        #expect(store.settings.speech.model == .apple)
        let renderer = ControlledVoiceRenderer()
        let speech = SpeechOutput(settings: store, renderer: renderer)
        store.settings.speech.model = .supertonic
        #expect(speech.voiceChoices.count == 10)
        #expect(speech.selectedVoiceID == Supertonic3Voice.default.rawValue)
        #expect(Set(SpeechPreview.phrases.keys) == Set(Supertonic3Constants.availableLanguages.filter { $0 != "na" }))
        speech.selectedVoiceID = "F2"
        store.settings.targetLanguage = "es-MX"
        #expect(speech.neuralLanguage == "es")
        speech.selectedVoiceID = "M3"
        let restored = try SettingsStore.decodeMergingDefaults(store.exportJSON())
        #expect(restored.speech[voiceFor: "en", model: .supertonic] == "F2")
        #expect(restored.speech[voiceFor: "es", model: .supertonic] == "M3")
        #expect(restored.speech[voiceFor: "en"] == "saved-apple")
        renderer.isVoiceModelInstalled = false
        #expect(!speech.canPreview)
        speech.togglePreview()
        #expect(!speech.isPreviewing)
        store.settings.targetLanguage = "zh-Hant"
        #expect(speech.neuralLanguage == nil)
        #expect(!speech.voiceChoices.contains { $0.id == "F2" })
        #expect(speech.canPreview == !speech.voices.isEmpty)
    }

    @Test func translationsPlayInOrderAndCancelledGenerationCannotPlayOrMute() async throws {
        let store = store()
        store.settings.targetLanguage = "es"
        store.settings.speech.model = .supertonic
        store.settings.speech.enabled = true
        store.settings.speech.rate = .slower
        store.settings.speech.volume = 0.4
        let renderer = ControlledVoiceRenderer()
        var players: [SilentVoicePlayer] = []
        let speech = SpeechOutput(settings: store, renderer: renderer) { audio in
            let player = try SilentVoicePlayer(data: audio)
            players.append(player)
            return player
        }
        speech.selectedVoiceID = "F3"
        speech.speakTranslation("Uno.", language: "es")
        speech.speakTranslation("Dos.", language: "es")
        try await waitUntil { renderer.requests.count == 1 }
        #expect(renderer.requests.first?.voice == .f3)
        #expect(renderer.requests.first?.rate == SpeechRate.slower.multiplier)
        #expect(!speech.microphoneMuted.withLock { $0 })
        let wav = try AudioWAV.data(from: Array(repeating: 0, count: 441), sampleRate: 44_100)
        renderer.reply?.resume(returning: wav)
        try await waitUntil { players.count == 1 }
        #expect(players[0].volume == 0.4)
        #expect(speech.microphoneMuted.withLock { $0 })
        speech.audioPlayerDidFinishPlaying(players[0], successfully: true)
        try await waitUntil { renderer.requests.count == 2 }
        #expect(renderer.requests.map(\.text) == ["Uno.", "Dos."])
        #expect(!speech.microphoneMuted.withLock { $0 })

        // Switching target mid-render discards the old audio. A preview requested during cancellation still runs.
        store.settings.targetLanguage = "en"
        speech.togglePreview()
        #expect(speech.isPreviewing)
        renderer.reply?.resume(returning: wav)
        try await waitUntil { renderer.requests.count == 3 }
        #expect(players.count == 1)
        #expect(renderer.requests.last?.text == speech.previewText)
        renderer.reply?.resume(throwing: SupertonicSpeech.Failure.playback)
        try await waitUntil { speech.playbackError != nil }
        #expect(!speech.isPreviewing)
        #expect(speech.canPreview)
        #expect(!speech.microphoneMuted.withLock { $0 })
    }

    /// Exercises download, offline inference, audio decoding and a muted preview through the real player.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["UT_TEST_SUPERTONIC"] == "1"))
    func installedModelGeneratesAuditionClips() async throws {
        let models = LocalModelStore.shared
        try await models.ensureDownloaded(.supertonic3)
        let output = ProcessInfo.processInfo.environment["UT_VOICE_SAMPLE_DIR"].map { URL(fileURLWithPath: $0) }
        if let output { try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true) }
        for (language, voice) in [("en", Supertonic3Voice.f1), ("en", .m1), ("ja", .f2)] {
            let text = try #require(SpeechPreview.phrases[language])
            let request = NeuralSpeechRequest(text: text, language: language, voice: voice, rate: 1, volume: 1)
            let audio = try await models.renderVoice(request)
            let player = try AVAudioPlayer(data: audio)
            #expect(player.duration > 1 && player.duration < 15)
            #expect(player.format.sampleRate == 44_100)
            #expect(audio.dropFirst(44).contains { $0 != 0 })
            if let output {
                try audio.write(to: output.appendingPathComponent("\(language)-\(voice.rawValue).wav"), options: .atomic)
            }
            print(String(format: "Supertonic %@ %@ generated %.2f s of speech", language, voice.rawValue, player.duration))
        }

        let settings = store()
        settings.settings.speech.model = .supertonic
        settings.settings.targetLanguage = "en"
        let speech = SpeechOutput(settings: settings, makePlayer: { try MutedPlaybackCheck(data: $0) })
        speech.togglePreview()
        let deadline = ContinuousClock.now + .seconds(30)
        var played = false
        while speech.isPreviewing && ContinuousClock.now < deadline {
            if speech.microphoneMuted.withLock({ $0 }) { played = true }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(played && !speech.isPreviewing)
        #expect(speech.playbackError == nil)
        #expect(!speech.microphoneMuted.withLock { $0 })

        // Verify intelligibility against the installed recognizer when saving samples on a developer Mac.
        if let output, models.isDownloaded(.nemotronLatin) {
            let weights = try await NemotronRecognizer.loadWeights(from: models.path(.nemotronLatin))
            for voice in ["F1", "M1"] {
                let recognizer = StreamingNemotronMultilingualAsrManager()
                try await recognizer.loadFromShared(weights)
                await recognizer.setLanguage("en-US")
                let samples = try AudioConverter(sampleRate: 16_000).resampleAudioFile(output.appendingPathComponent("en-\(voice).wav"))
                _ = try await recognizer.process(samples: samples)
                let transcript = try await recognizer.finish().lowercased()
                print("Recognized Supertonic \(voice): \(transcript)")
                #expect(transcript.contains("good to see you") && transcript.contains("get started"))
                await recognizer.cleanup()
            }
        }
    }
}
