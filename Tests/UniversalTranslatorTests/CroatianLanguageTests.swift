import AVFoundation
import FluidAudio
import Testing
import TranslatorCore
@testable import UniversalTranslator

@MainActor
struct CroatianLanguageTests {
    @Test func bothPickersAndSwapIncludeCroatianWithOrWithoutAppleSupport() {
        let catalog = LanguageCatalog()
        let english = Locale(identifier: "en-US")
        let croatian = Locale(identifier: "hr-HR")
        for appleSpeech in [[english], [english, croatian], [english, croatian, Locale(identifier: "hr")]] {
            catalog.setLanguages(appleSpeech: appleSpeech, installed: [], appleTargets: appleSpeech.map(\.language))
            #expect(catalog.speechLocales.filter { $0.identifier(.bcp47) == "hr-HR" }.count == 1)
            #expect(catalog.targets.filter { $0.minimalIdentifier == "hr" }.count == 1)
            #expect(catalog.needsNemotron(for: "hr-HR") == (appleSpeech.count == 1))
        }
        let store = SettingsStore(defaults: UserDefaults(suiteName: "CroatianSwap-\(UUID())")!)
        store.settings.sourceLocale = "en-US"
        store.settings.targetLanguage = "hr"
        catalog.swap(store)
        #expect(store.settings.sourceLocale == "hr-HR")
        #expect(store.settings.targetLanguage == "en")
        catalog.swap(store)
        #expect(store.settings.sourceLocale == "en-US")
        #expect(store.settings.targetLanguage == "hr")
    }

    @Test func routesBothDirectionsAndRestoresThePreferredEngineForOtherPairs() {
        var settings = AppSettings()
        settings.translation.localEngine = .mlx
        for (source, target) in [("en-US", "hr"), ("hr_HR", "en")] {
            settings.sourceLocale = source
            settings.targetLanguage = target
            #expect(LocalModel.live(for: settings) == .translateGemma)
            #expect(LocalModel.reviser(for: settings) == .translateGemma)
            #expect(TranslateGemma.unsupportedPair(in: settings) == nil)
        }
        #expect(LocalModel.nemotron(for: "hr-HR") == .nemotronMultilingual)
        settings.targetLanguage = "zxx"
        #expect(TranslateGemma.unsupportedPair(in: settings) != nil)
        settings.sourceLocale = "en-US"
        #expect(LocalModel.live(for: settings) == .hyMT2SmallMLX)
        #expect(LocalModel.reviser(for: settings) == .hyMT2LargeMLX)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["UT_TEST_CROATIAN"] == "1"))
    func installedModelsTranslateAndRecognizeCroatianAudio() async throws {
        let models = LocalModelStore.shared
        defer { models.unloadAll() }
        for model in [LocalModel.translateGemma, .supertonic3, .nemotronMultilingual] {
            try #require(models.isDownloaded(model))
        }
        let store = SettingsStore(defaults: UserDefaults(suiteName: "CroatianAudio-\(UUID())")!)
        let captions = CaptionStore()
        let translation = LiveTranslationController(captions: captions, settings: store)
        func translate(_ source: String, from: String, to: String) async throws -> String {
            store.settings.sourceLocale = from
            store.settings.targetLanguage = to
            try await translation.configure()
            var frontier = SourceFrontier()
            let token = Token(text: source, start: 0, end: 1, isFinal: true)
            let sentence = frontier.currentSentence(pending: [token], stableCount: 1, flushAll: true, now: 1)
            var spoken: String?
            translation.onFinalTranslation = { text, language in
                #expect(language == to)
                spoken = text
            }
            translation.update(sentence)
            let deadline = ContinuousClock.now + .seconds(30)
            while translation.isBusy, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            return try #require(spoken)
        }

        let croatian = try await translate("Where is the train station?", from: "en-US", to: "hr")
        print("Croatian caption: \(croatian)")
        #expect(croatian.lowercased().contains("gdje"))
        let question = try await translate(croatian, from: "hr-HR", to: "en").lowercased()
        #expect(question.contains("where") && question.contains("station"))

        let tickets = try await translate("Good morning, I need two tickets to Zagreb.", from: "en-US", to: "hr")
        let request = NeuralSpeechRequest(text: tickets, language: "hr", voice: .f1, rate: 1, volume: 1)
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: wav) }
        try await models.renderVoice(request).write(to: wav)
        store.settings.sourceLocale = "hr-HR"
        models.selectSpeechModel(for: store.settings)
        let transcript = try await recognizeCroatian(wav)
        let english = try await translate(transcript, from: "hr-HR", to: "en").lowercased()
        print("Spoken round trip: \(tickets) → \(transcript) → \(english)")
        #expect(english.contains("ticket") && english.contains("zagreb"))
        #expect(english.contains("two") || english.contains("2"))

        if let path = ProcessInfo.processInfo.environment["UT_CROATIAN_RECORDING"] {
            let transcript = try await recognizeCroatian(URL(fileURLWithPath: path))
            let caption = try await translate(transcript, from: "hr-HR", to: "en")
            print("Croatian recording: \(transcript) → \(caption)")
        }
    }

    private func recognizeCroatian(_ wav: URL) async throws -> String {
        let samples = try AudioConverter(sampleRate: 16_000).resampleAudioFile(wav)
        let recognizer = NemotronRecognizer()
        var transcript = ""
        recognizer.onResult = { if $0.isFinal { transcript += $0.text } }
        try await recognizer.prepare(locale: "hr-HR", contextualStrings: [], status: { _ in })
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let silence = Array(repeating: Float(0), count: 16_000)
        let input = silence + samples + silence
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(input.count)))
        buffer.frameLength = buffer.frameCapacity
        input.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: $0.count) }
        recognizer.makeAudioSink()(buffer)
        await recognizer.finish()
        try #require(!transcript.isEmpty)
        return transcript
    }
}
