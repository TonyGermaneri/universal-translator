import AVFoundation
import SwiftUI

struct SpeechSettingsView: View {
    @Bindable var store: SettingsStore
    @Bindable var speech: SpeechOutput

    var body: some View {
        let language = LanguageNames.name(store.settings.targetLanguage)
        Form {
            Section {
                Toggle("Enable Speech", isOn: $store.settings.speech.enabled)
            } footer: {
                Text(store.settings.translation.backend == .none
                     ? "Choose a translator in Translation settings to hear translations."
                     : store.settings.twoWayPair != nil
                     ? "Off while two-way captions are on (Settings → General → Languages)."
                     : "Read each finished translation aloud using an on-device voice.")
            }

            Section("Voice model") {
                Picker("Model", selection: $store.settings.speech.model) {
                    ForEach(SpeechVoiceModel.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                if store.settings.speech.model == .supertonic {
                    ModelRow(model: .supertonic3, store: LocalModelStore.shared)
                    if speech.neuralLanguage == nil {
                        Note("An Apple voice reads \(language) when Supertonic 3 is selected.")
                    } else if !LocalModelStore.shared.isVoiceModelInstalled {
                        Note("Download the model to preview its voices and hear spoken translations.")
                    }
                }
            }

            Section("Voice for \(language)") {
                let voices = speech.voiceChoices
                if voices.isEmpty {
                    Note("Add a \(language) voice in accessibility settings on this \(Platform.deviceName) to hear translations.")
                } else {
                    Picker("Voice", selection: $speech.selectedVoiceID) {
                        ForEach(voices) { voice in Text(voice.title).tag(voice.id) }
                    }
                }
                Picker("Speaking rate", selection: $store.settings.speech.rate) {
                    ForEach(SpeechRate.allCases, id: \.self) { rate in
                        Text(rate.rawValue.capitalized).tag(rate)
                    }
                }
                SliderRow(title: "Volume", value: $store.settings.speech.volume, range: 0...1, format: Fmt.percent)
                Button(speech.isPreviewing ? "Stop Preview" : "Preview Voice", systemImage: "speaker.wave.2") {
                    speech.togglePreview()
                }
                .disabled(!speech.canPreview)
                .help("Hear a sample in \(language)")
                if speech.isPreparingVoice { ProgressView("Preparing voice…").controlSize(.small) }
                if let error = speech.playbackError { Text(error).font(.caption).foregroundStyle(.red) }
            }

            Section {
                Toggle("Mute microphone during playback", isOn: $store.settings.speech.muteMicrophone)
            } footer: {
                Text("This keeps the translator from hearing its own voice. With headphones, turn this off to keep listening while translations play.")
            }
        }
    }
}
