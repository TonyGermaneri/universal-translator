import SwiftUI
import Translation

/// The languages speech recognition and translation support (loaded once).
@MainActor
@Observable
final class LanguageCatalog {
    static let shared = LanguageCatalog()

    private(set) var speechLocales: [Locale] = []
    private var appleSpeech: Set<String> = []
    private var installedSpeech: Set<String> = []
    private(set) var targets: [Locale.Language] = []
    @ObservationIgnored private var loaded = false

    func load() async {
        if #available(macOS 26, *) {
            installedSpeech = Set(await AppleRecognizer.installedLocales.map(Self.speechID))
        }
        guard !loaded else { return }
        loaded = true
        let speech: [Locale]
        if #available(macOS 26, *) { speech = await AppleRecognizer.supportedLocales } else { speech = [] }
        let languages = await LanguageAvailability().supportedLanguages
        setLanguages(appleSpeech: speech, installed: installedSpeech.map(Locale.init(identifier:)), appleTargets: languages)
    }

    func setLanguages(appleSpeech: [Locale], installed: [Locale], appleTargets: [Locale.Language]) {
        self.appleSpeech = Set(appleSpeech.map(Self.speechID))
        installedSpeech = Set(installed.map(Self.speechID))
        let additional = Platform.hasAppleModels ? ["hr-HR"] : NemotronRecognizer.supportedLocales
        speechLocales = self.appleSpeech.union(additional).map { Locale(identifier: $0) }
            .sorted { LanguageNames.name($0.identifier(.bcp47)) < LanguageNames.name($1.identifier(.bcp47)) }
        var targetIDs = Set<String>()
        targets = (appleTargets + [Locale.Language(identifier: "hr")])
            .filter { targetIDs.insert($0.minimalIdentifier).inserted }
            .sorted { LanguageNames.name($0.minimalIdentifier) < LanguageNames.name($1.minimalIdentifier) }
    }

    private static func speechID(_ locale: Locale) -> String {
        let id = locale.identifier(.bcp47)
        return id == "hr" ? "hr-HR" : id
    }

    func needsNemotron(for id: String) -> Bool {
        !speechLocales.isEmpty && Locale.Language(identifier: id).languageCode?.identifier == "hr" && !appleSpeech.contains("hr-HR")
    }

    func fallbackNote(for id: String) -> String {
        if !Platform.hasAppleModels { return "Download the model to start listening." }
        return needsNemotron(for: id) ? "Download the multilingual speech model to listen in Croatian." : "Apple Speech is used until the model is downloaded."
    }

    func speechLabel(_ id: String, recognizer: SpeechRecognizerKind) -> String {
        let name = LanguageNames.name(id)
        if !Platform.hasAppleModels { return name }
        if recognizer == .nemotron, LocalModelStore.shared.state(.nemotron(for: id)) == .ready { return name }
        if !appleSpeech.contains(id) { return name + " (NVIDIA Nemotron)" }
        return installedSpeech.contains(id) ? name : name + " (downloads on first use)"
    }

    /// The speech locale to listen for when a translation language becomes the spoken one ("ja" → "ja-JP"):
    /// this device's region if it's supported, otherwise the language's main region.
    func speechLocale(for language: String) -> String? {
        let wanted = Locale.Language(identifier: language)
        let candidates = speechLocales.filter { locale in
            guard locale.language.languageCode == wanted.languageCode else { return false }
            guard wanted.languageCode?.identifier == "zh" else { return true }
            // Traditional Chinese is spoken in Taiwan and Hong Kong, Simplified in mainland China.
            let traditional = ["TW", "HK", "MO"].contains(locale.region?.identifier ?? "")
            return traditional == (LanguageNames.translationLanguage(fromLocale: language).minimalIdentifier == "zh-Hant")
        }
        let mainRegion = Locale.Language(identifier: wanted.maximalIdentifier).region
        let best = candidates.first { $0.region == Locale.current.region }
            ?? candidates.first { $0.region == mainRegion }
            ?? candidates.first
        return best?.identifier(.bcp47)
    }

    /// Listens for the language it was translating into, and translates into the one it was listening for.
    func swap(_ store: SettingsStore) {
        guard let source = speechLocale(for: store.settings.targetLanguage) else { return }
        let target = LanguageNames.translationLanguage(fromLocale: store.settings.sourceLocale).minimalIdentifier
        var settings = store.settings
        settings.sourceLocale = source
        settings.targetLanguage = target
        store.settings = settings
    }
}

struct LanguagePickers: View {
    @Bindable var store: SettingsStore
    private let catalog = LanguageCatalog.shared

    var body: some View {
        Section("Languages") {
            Picker("I speak", selection: $store.settings.sourceLocale) {
                if !catalog.speechLocales.contains(where: { $0.identifier(.bcp47) == store.settings.sourceLocale }) {
                    Text(LanguageNames.name(store.settings.sourceLocale)).tag(store.settings.sourceLocale)
                }
                ForEach(catalog.speechLocales, id: \.self) { locale in
                    let id = locale.identifier(.bcp47)
                    Text(catalog.speechLabel(id, recognizer: store.settings.recognizer)).tag(id)
                }
            }
            Picker("Translate to", selection: $store.settings.targetLanguage) {
                if !catalog.targets.contains(where: { $0.minimalIdentifier == store.settings.targetLanguage }) {
                    Text(LanguageNames.name(store.settings.targetLanguage)).tag(store.settings.targetLanguage)
                }
                ForEach(catalog.targets, id: \.minimalIdentifier) { language in
                    Text(LanguageNames.name(language.minimalIdentifier)).tag(language.minimalIdentifier)
                }
            }
            #if os(macOS)
            Toggle("Two-way captions", isOn: $store.settings.twoWay)
            Note(TwoWayPair.note(for: store.settings))
            ReadingAidPickers(store: store)
            if !ReadingAidPickers.languages(store.settings).isEmpty { Note(ReadingAidPickers.note) }
            #endif
            if store.settings.includesCroatian {
                if store.settings.recognizer == .appleSpeech, catalog.needsNemotron(for: store.settings.sourceLocale) {
                    Button("Use NVIDIA Nemotron for Croatian speech") { store.settings.recognizer = .nemotron }
                }
                switch store.settings.translation.backend {
                case .localLLM:
                    if let error = TranslateGemma.unsupportedPair(in: store.settings) {
                        Note(error.localizedDescription)
                    } else if LocalModelStore.shared.state(.translateGemma) != .ready {
                        ModelRow(model: .translateGemma, store: LocalModelStore.shared)
                    }
                case .apple, .appleIntelligence:
                    if TranslateGemma.unsupportedPair(in: store.settings) == nil {
                        Button("Use TranslateGemma for Croatian translation") { store.settings.translation.backend = .localLLM }
                    }
                case .none, .lmStudio: EmptyView()
                }
            }
        }
        #if os(iOS)
        .pickerStyle(.navigationLink)
        #endif
        .task { await catalog.load() }
    }
}
