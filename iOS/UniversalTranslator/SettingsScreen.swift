import AVFoundation
import FoundationModels
import Speech
import SwiftUI
import TranslatorCore
import UniformTypeIdentifiers

/// Settings, as a sheet over the captions (drag it halfway down to watch appearance changes live).
struct SettingsScreen: View {
    let app: AppController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                LanguagePickers(store: app.settings)
                ListeningSettings(store: app.settings, captions: app.captions)
                NotepadSettings()
                Section {
                    NavigationLink {
                        TranslationSettingsView(store: app.settings).navigationTitle("Translation")
                    } label: {
                        Label("Translation", systemImage: "translate")
                    }
                    NavigationLink {
                        SpeechSettingsView(store: app.settings, speech: app.controller.speech).navigationTitle("Speech")
                    } label: {
                        Label("Speech", systemImage: "speaker.wave.2")
                    }
                    NavigationLink {
                        TimingSettingsView(store: app.settings).navigationTitle("Timing")
                    } label: {
                        Label("Timing", systemImage: "text.word.spacing")
                    }
                    NavigationLink {
                        AppearanceSettings(store: app.settings, app: app).navigationTitle("Appearance")
                    } label: {
                        Label("Appearance", systemImage: "textformat.size")
                    }
                    NavigationLink {
                        LayoutSettings(store: app.settings, app: app).navigationTitle("Captions")
                    } label: {
                        Label("Captions", systemImage: "captions.bubble")
                    }
                    NavigationLink {
                        AboutScreen(store: app.settings).navigationTitle("Permissions & About")
                    } label: {
                        Label("Permissions & About", systemImage: "lock.shield")
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Listening

struct ListeningSettings: View {
    @Bindable var store: SettingsStore
    let captions: CaptionStore
    @State private var devices: [AudioInputDevice] = []

    var body: some View {
        Section("Speech recognition") {
            Picker("Recognizer", selection: $store.settings.recognizer) {
                ForEach(SpeechRecognizerKind.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.navigationLink)
            switch store.settings.recognizer {
            case .appleSpeech:
                Note(AppleRecognizer.usesDictation
                     ? "Built in, no download: the dictation model this \(Platform.deviceName) uses for the keyboard."
                     : "Built in, no download. Its text arrives about once a second; when you pause, the last words are finalized right away.")
            case .nemotron:
                let model = LocalModel.nemotron(for: store.settings.sourceLocale)
                ModelRow(model: model, store: LocalModelStore.shared)
                NemotronPreparationView(showsResult: true)
                if LocalModelStore.shared.state(model) != .ready {
                    Label(LanguageCatalog.shared.fallbackNote(for: store.settings.sourceLocale), systemImage: "arrow.down.circle")
                        .foregroundStyle(.orange)
                }
                Note("NVIDIA's streaming speech model on the Neural Engine. Words arrive every 0.56 s and are never revised, so captions start sooner and change less.")
            }
        }

        Section("Microphone") {
            Picker("Microphone", selection: $store.settings.inputDeviceUID) {
                Text("Automatic").tag("")
                if !store.settings.inputDeviceUID.isEmpty, !devices.contains(where: { $0.uid == store.settings.inputDeviceUID }) {
                    Text("Not connected").tag(store.settings.inputDeviceUID)
                }
                ForEach(devices) { Text($0.name).tag($0.uid) }
            }
            SliderRow(title: "Voice detection sensitivity", value: $store.settings.micSensitivity, range: 0...1,
                      format: Fmt.percent,
                      help: "Higher picks up quieter speech; lower ignores more background noise.")
            if captions.status == .listening {
                HStack {
                    Text("Level")
                    LevelMeter(level: captions.inputLevel)
                    Image(systemName: captions.isSpeaking ? "waveform" : "waveform.slash")
                        .foregroundStyle(captions.isSpeaking ? .green : .secondary)
                        .frame(width: 20)
                }
            }
            Toggle("Start listening when the app opens", isOn: $store.settings.startListeningAtLaunch)
        }
        .task { devices = AudioDevices.inputDevices() }
    }
}

// MARK: - About

struct AboutScreen: View {
    @Bindable var store: SettingsStore
    @Environment(\.openURL) private var openURL
    @State private var micPermission = AVAudioApplication.shared.recordPermission
    @State private var importing = false
    @State private var importError: String?

    var body: some View {
        Form {
            Section("Permissions") {
                LabeledContent("Microphone") {
                    switch micPermission {
                    case .granted:
                        Text("Allowed")
                    case .undetermined:
                        Button("Allow…") {
                            Task {
                                _ = await AudioCapture.requestPermission(for: .microphone)
                                micPermission = AVAudioApplication.shared.recordPermission
                            }
                        }
                    default:
                        Button("Open Settings") { openURL(URL(string: UIApplication.openSettingsURLString)!) }
                    }
                }
                LabeledContent("On-device speech recognition",
                               value: SpeechTranscriber.isAvailable ? "Available" : (AppleRecognizer.usesDictation ? "Dictation model" : "Unavailable"))
                LabeledContent("Apple Intelligence model", value: appleIntelligence)
                LabeledContent("Memory for models", value: ByteCountFormatter.string(fromByteCount: Platform.modelMemoryBudget, countStyle: .memory))
                Note("Captions stop while the app is in the background and start again when you come back: iOS doesn't let apps in the background use the GPU the translation models run on.")
            }

            Section("Settings file") {
                ShareLink(item: SettingsFile(store: store), preview: SharePreview("Universal Translator Settings")) {
                    Label("Export settings…", systemImage: "square.and.arrow.up")
                }
                Button {
                    importing = true
                } label: {
                    Label("Import settings…", systemImage: "square.and.arrow.down")
                }
                if let importError { Note("⚠︎ \(importError)") }
            }

            Section("About") {
                LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev")
                Note("Speech recognition: NVIDIA Nemotron 3.5 Streaming (Core ML, via FluidAudio) or Apple SpeechAnalyzer · Voice and end of turn: Silero VAD v6, Smart Turn v3.2 · Translation: Tencent Hy-MT2 (llama.cpp or MLX), TranslateGemma 4B, Apple Translation, Apple Intelligence, or LM Studio · Policy: target-side local agreement with a forced prefix (IWSLT 2025/2026).")
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            do {
                let url = try result.get()
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                try store.importJSON(Data(contentsOf: url))
                importError = nil
            } catch {
                importError = error.localizedDescription
            }
        }
        .onAppear { micPermission = AVAudioApplication.shared.recordPermission }
    }

    private var appleIntelligence: String {
        switch SystemLanguageModel.default.availability {
        case .available: return "Available"
        case .unavailable(let reason): return "Unavailable (\(reason))"
        }
    }
}

/// The settings as a JSON file, for the share sheet.
struct SettingsFile: Transferable {
    let data: Data

    @MainActor init(store: SettingsStore) {
        data = (try? store.exportJSON()) ?? Data()
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .json) { file in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("Universal Translator Settings.json")
            try file.data.write(to: url)
            return SentTransferredFile(url)
        }
    }
}
