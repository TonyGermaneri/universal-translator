import FluidAudio
import Foundation

struct NeuralSpeechRequest: Sendable {
    let id = UUID()
    let text: String
    let language: String
    let voice: Supertonic3Voice
    let rate: Float
    let volume: Float
}

@MainActor
protocol NeuralSpeechRendering {
    var isVoiceModelInstalled: Bool { get }
    func renderVoice(_ request: NeuralSpeechRequest) async throws -> Data
}

/// Retains the Core ML models across utterances. Rendering and encoding run off the UI and audio threads.
actor SupertonicSpeech {
    enum Failure: LocalizedError {
        case missingAssets, synthesis, playback

        var errorDescription: String? {
            switch self {
            case .missingAssets: return "Download Supertonic 3 in Speech settings to use this voice."
            case .synthesis: return "Supertonic 3 could not generate audio for this text."
            case .playback: return "The audio output could not play the voice."
            }
        }
    }

    static let voices = Supertonic3Voice.allCases
    static func isInstalled(at directory: URL) -> Bool {
        LocalModel.supertonic3.files.allSatisfy { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
    }

    static func language(for target: String) -> String? {
        guard let code = Locale.Language(identifier: target).languageCode?.identifier,
              code != "na", Supertonic3Constants.availableLanguages.contains(code) else { return nil }
        return code
    }

    static func voice(_ saved: String) -> Supertonic3Voice { Supertonic3Voice(rawValue: saved) ?? .default }

    static func label(_ voice: Supertonic3Voice) -> String {
        let id = voice.rawValue
        return (id.hasPrefix("F") ? "Female " : "Male ") + id.dropFirst()
    }

    private let directory: URL
    private let manager: Supertonic3Manager
    private var styles: [String: Supertonic3VoiceStyle] = [:]

    init(directory: URL) {
        self.directory = directory
        // The dynamic int8 estimator can return nonfinite samples on the GPU. CPU synthesis also leaves
        // the Neural Engine and GPU available for live recognition and translation.
        manager = Supertonic3Manager(directory: directory.deletingLastPathComponent(),
                                     computeUnits: .cpuOnly, vectorEstimator: .dynamic(.int8))
    }

    func render(_ request: NeuralSpeechRequest) async throws -> Data {
        try Task.checkCancellation()
        if !(await manager.isAvailable) {
            // The app downloads an entire pinned pack atomically. Only initialize the SDK from local assets.
            guard Self.isInstalled(at: directory) else { throw Failure.missingAssets }
            try await manager.initialize()
        }
        try Task.checkCancellation()
        let key = request.voice.rawValue
        let style = try styles[key] ?? Supertonic3VoiceStyle.load(from: directory.appendingPathComponent(request.voice.fileName))
        styles[key] = style
        let (samples, _) = try await manager.synthesize(text: request.text, language: request.language,
                                                       style: style, speed: Supertonic3Constants.defaultSpeed * request.rate)
        try Task.checkCancellation()
        guard !samples.isEmpty, samples.allSatisfy(\.isFinite) else { throw Failure.synthesis }
        return try AudioWAV.data(from: samples, sampleRate: Double(Supertonic3Constants.sampleRate), normalize: false)
    }
}

/// A question lets listeners compare phrasing and intonation across voices using the same words.
enum SpeechPreview {
    static let phrases = [
        "ar": "سعيد بلقائك. هل نبدأ؟", "bg": "Радвам се да те видя. Да започваме ли?",
        "cs": "Těší mě, že se vidíme. Můžeme začít?", "da": "Det er godt at se dig. Skal vi begynde?",
        "de": "Schön, dich zu sehen. Wollen wir anfangen?", "el": "Χαίρομαι που σε βλέπω. Να ξεκινήσουμε;",
        "en": "It's good to see you. Shall we get started?", "es": "Qué gusto verte. ¿Empezamos?",
        "et": "Hea sind näha. Kas alustame?", "fi": "Mukava nähdä sinua. Aloitetaanko?",
        "fr": "Ça fait plaisir de te voir. On commence ?", "hi": "आपसे मिलकर अच्छा लगा। क्या हम शुरू करें?",
        "hr": "Drago mi je što te vidim. Hoćemo li početi?", "hu": "Örülök, hogy látlak. Kezdhetjük?",
        "id": "Senang bertemu denganmu. Kita mulai?", "it": "Che bello vederti. Cominciamo?",
        "ja": "お会いできてうれしいです。そろそろ始めましょうか。", "ko": "만나서 반가워요. 시작해 볼까요?",
        "lt": "Smagu tave matyti. Gal pradėkime?", "lv": "Prieks tevi redzēt. Vai sāksim?",
        "nl": "Fijn om je te zien. Zullen we beginnen?", "pl": "Miło cię widzieć. Zaczynamy?",
        "pt": "Que bom te ver. Vamos começar?", "ro": "Mă bucur să te văd. Începem?",
        "ru": "Рад тебя видеть. Начнём?", "sk": "Teší ma, že sa vidíme. Môžeme začať?",
        "sl": "Lepo te je videti. Lahko začneva?", "sv": "Vad roligt att se dig. Ska vi börja?",
        "tr": "Seni görmek güzel. Başlayalım mı?", "uk": "Приємно тебе бачити. Почнемо?",
        "vi": "Rất vui được gặp bạn. Chúng ta bắt đầu nhé?",
    ]
}
