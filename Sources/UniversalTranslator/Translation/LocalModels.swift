import CryptoKit
import Foundation
import LocalLLM
import LocalMLX
import Observation
import os
import TranslatorCore

/// An on-device model the app downloads from Hugging Face: a translation LLM (a GGUF file run with llama.cpp,
/// or an MLX model folder) or a Core ML speech model (a compiled `.mlmodelc` directory).
struct LocalModel: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let summary: String
    let repository: String
    /// Pinned commit (or "main").
    var revision = "main"
    /// Folder in the repository holding the files ("" = the repository root).
    var remoteFolder = ""
    /// Files to fetch, relative to `remoteFolder`.
    let files: [String]
    /// The file (single-file models) or folder the model is stored as in the models folder.
    let localName: String
    let bytes: Int64
    var contextLength = 4096
    /// Chat markers for the two Hy-MT2 tokenizers.
    var promptFormat: HyMT2Prompt.Format = .hy
    /// The runtime that loads a translation model.
    var engine: LocalEngine = .llamaCpp
    /// Local Core ML bundle names mapped to their published names, including any parent folders.
    var remoteFolders: [String: String] = [:]

    var isSingleFile: Bool { files == [localName] }

    func url(for file: String) -> URL {
        let alias = remoteFolders.first { file.hasPrefix($0.key + "/") }
        let published = alias.map { $0.value + file.dropFirst($0.key.count) } ?? file
        let path = remoteFolder.isEmpty ? published : remoteFolder + "/" + published
        return URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(path)")!
    }

    /// The pinned SHA-256 of each file (ModelHashes.swift, from scripts/pin-model-hashes.py).
    var sha256: [String: String] { Self.pinnedSHA256[id] ?? [:] }

    /// The Terminal command that downloads the model by hand into `folder`, for when the app's own download can't
    /// get through: one curl for a single file; for a folder, one short line running `downloadScript` (saved as
    /// `downloadScriptName` in `folder`), since pasting dozens of long lines into Terminal can garble them. Choose
    /// the result in Settings.
    func downloadCommands(into folder: String = "~/Downloads") -> String {
        if isSingleFile {
            return "curl -L --fail -o \(folder)/\(localName) \"\(url(for: files[0]).absoluteString)\""
        }
        return "bash \(folder)/\(downloadScriptName)"
    }

    var downloadScriptName: String { "get-\(localName).sh" }

    /// A folder model's download script: the folder the app expects, file by file. Arguments to the script are
    /// passed to every curl (for example a proxy's certificate: `--cacert FILE`).
    func downloadScript(into folder: String) -> String {
        let directory = "\(folder)/\(localName)"
        var lines = ["#!/bin/bash",
                     "# Downloads \(name) for Universal Translator into \(directory).",
                     "# Then choose that folder in Settings, which checks every file's checksum.",
                     "# Arguments are passed to every curl, e.g.: bash \(downloadScriptName) --cacert proxy-root.pem",
                     "set -euo pipefail",
                     "mkdir -p \"\(directory)\"",
                     "cd \"\(directory)\""]
        lines += files.map { "curl -L --fail --create-dirs \"$@\" -o \($0) \"\(url(for: $0).absoluteString)\"" }
        lines.append("echo \"Done. Now choose \(directory) in Universal Translator's Settings.\"")
        return lines.joined(separator: "\n") + "\n"
    }

    /// Saves `downloadScript` into `directory` (the user's Downloads folder) and returns where.
    func saveDownloadScript(in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(downloadScriptName)
        try downloadScript(into: directory.path).write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// Fast live translator: Tencent Hy-MT2 1.8B (Apache-2.0), 4-bit.
    static let hyMT2Small = LocalModel(
        id: "hy-mt2-1.8b-q4", name: "Hy-MT2 1.8B",
        summary: "Fast on-device translation model for live captions (~150 tokens/s on Apple silicon).",
        repository: "tencent/Hy-MT2-1.8B-GGUF", revision: "a0c709d9fac510f2c807aa3af52872340dc37a4a",
        files: ["Hy-MT2-1.8B-Q4_K_M.gguf"],
        localName: "Hy-MT2-1.8B-Q4_K_M.gguf", bytes: 1_133_080_448
    )

    /// Newer live translator: Tencent Hy-MT3 1.8B (Apache-2.0), 4-bit. Same architecture, tokens and chat template as
    /// Hy-MT2 1.8B, so the same prompt and decoding (see `LiveModel`).
    static let hyMT3Small = LocalModel(
        id: "hy-mt3-1.8b-q4", name: "Hy-MT3 1.8B",
        summary: "Tencent's newer live translation model: more accurate than Hy-MT2 1.8B, about the same speed and size.",
        repository: "tencent/Hy-MT3-1.8B-GGUF", revision: "02969629feae5b30a9c084179517a5de188f8862",
        files: ["Hy-MT3-1.8B-Q4_K_M.gguf"],
        localName: "Hy-MT3-1.8B-Q4_K_M.gguf", bytes: 1_348_432_160
    )

    /// Second-pass reviser: Tencent Hy-MT2 7B (Apache-2.0), 4-bit.
    static let hyMT2Large = LocalModel(
        id: "hy-mt2-7b-q4", name: "Hy-MT2 7B",
        summary: "Higher-quality on-device model for the second pass (about 4× slower than 1.8B).",
        repository: "tencent/Hy-MT2-7B-GGUF", revision: "ab8472660ac61fac25f1af43fac2599d52a8a775",
        files: ["Hy-MT2-7B-Q4_K_M.gguf"],
        localName: "Hy-MT2-7B-Q4_K_M.gguf", bytes: 4_620_000_000, promptFormat: .hunyuan
    )

    static let translateGemma = LocalModel(
        id: "translategemma-4b-q4", name: "TranslateGemma 4B",
        summary: "On-device translation to and from Croatian.",
        repository: "Menterium/translategemma-4b-it-GGUF", revision: "d1709f49e90452b9189e0144cc6826d199616921",
        files: ["translategemma-4b-it-Q4_K_M.gguf"], localName: "translategemma-4b-it-Q4_K_M.gguf", bytes: 2_489_909_312
    )

    private static let mlxFiles = ["config.json", "generation_config.json", "model.safetensors", "tokenizer.json", "tokenizer_config.json"]

    /// Hy-MT2 1.8B for MLX, 8-bit. Tencent publishes GGUF only; this is a community conversion of Tencent's
    /// weights (pinned). The 4-bit MLX conversions lose more than llama.cpp's mixed 4/6-bit Q4_K_M: their live
    /// translations change more from word to word, so drafts are rejected more often and updates end up slower.
    static let hyMT2SmallMLX = LocalModel(
        id: "hy-mt2-1.8b-mlx-8bit", name: "Hy-MT2 1.8B (MLX, 8-bit)",
        summary: "The live translation model for the MLX engine. Closer to Tencent's full-precision model than the 4-bit llama.cpp build.",
        repository: "sahilchachra/hy-mt2-1.8b-8bit-mlx", revision: "03229cf1c62ff13a11b343e0da545ecf799a0810",
        files: mlxFiles, localName: "hy-mt2-1.8b-8bit-mlx", bytes: 1_912_776_186, engine: .mlx
    )

    /// Hy-MT2 7B for MLX, 4-bit (community conversion of Tencent's weights, pinned).
    static let hyMT2LargeMLX = LocalModel(
        id: "hy-mt2-7b-mlx-4bit", name: "Hy-MT2 7B (MLX, 4-bit)",
        summary: "The second-pass model for the MLX engine.",
        repository: "sahilchachra/hy-mt2-7b-4bit-mlx", revision: "dec81cca5b22983bf74d3c898ff57ddd8b0f20db",
        files: mlxFiles, localName: "hy-mt2-7b-4bit-mlx", bytes: 4_238_196_675, promptFormat: .hunyuan, engine: .mlx
    )

    private static let coreMLFiles = ["analytics/coremldata.bin", "coremldata.bin", "model.mil", "weights/weight.bin"]

    // FluidAudio opens the v2 Core ML graphs under their original bundle names.
    static let supertonic3 = LocalModel(
        id: "supertonic-3-v2-int8", name: "Supertonic 3",
        summary: "Ten on-device voices for 31 languages.",
        repository: "FluidInference/supertonic-3-coreml", revision: "2b5b939dfa1bca362c5212dcafeb8aadde90b1bc",
        files: [
            "tts.json", "unicode_indexer.json", "LICENSE",
            "voice_styles/F1.json", "voice_styles/F2.json", "voice_styles/F3.json", "voice_styles/F4.json", "voice_styles/F5.json",
            "voice_styles/M1.json", "voice_styles/M2.json", "voice_styles/M3.json", "voice_styles/M4.json", "voice_styles/M5.json",
            "TextEncoder.mlmodelc/analytics/coremldata.bin", "TextEncoder.mlmodelc/coremldata.bin",
            "TextEncoder.mlmodelc/model.mil", "TextEncoder.mlmodelc/weights/weight.bin",
            "DurationPredictor.mlmodelc/analytics/coremldata.bin", "DurationPredictor.mlmodelc/coremldata.bin",
            "DurationPredictor.mlmodelc/model.mil", "DurationPredictor.mlmodelc/weights/weight.bin",
            "VectorEstimatorVariants/VectorEstimator_int8.mlmodelc/analytics/coremldata.bin", "VectorEstimatorVariants/VectorEstimator_int8.mlmodelc/coremldata.bin",
            "VectorEstimatorVariants/VectorEstimator_int8.mlmodelc/model.mil", "VectorEstimatorVariants/VectorEstimator_int8.mlmodelc/weights/weight.bin",
            "Vocoder.mlmodelc/analytics/coremldata.bin", "Vocoder.mlmodelc/coremldata.bin",
            "Vocoder.mlmodelc/model.mil", "Vocoder.mlmodelc/weights/weight.bin",
        ], localName: "supertonic-3", bytes: 138_631_803,
        remoteFolders: [
            "TextEncoder.mlmodelc": "TextEncoder_v2.mlmodelc",
            "DurationPredictor.mlmodelc": "DurationPredictor_v2.mlmodelc",
            "VectorEstimatorVariants/VectorEstimator_int8.mlmodelc": "VectorEstimatorVariants/VectorEstimator_v2_int8.mlmodelc",
        ]
    )

    /// Silero VAD v6 (MIT), Core ML conversion by FluidInference: speech probability per 32 ms.
    static let sileroVAD = LocalModel(
        id: "silero-vad-v6", name: "Silero VAD v6",
        summary: "Neural voice detection: ignores keyboard, fans and music far better than a level meter.",
        repository: "FluidInference/silero-vad-coreml", revision: "b419383c55c110e2c9271fa6ee0ea83d03c70d96",
        remoteFolder: "silero-vad-unified-v6.0.0.mlmodelc", files: coreMLFiles + ["metadata.json"],
        localName: "silero-vad-unified-v6.0.0.mlmodelc", bytes: 911_498
    )

    /// Smart Turn v3.2 (BSD-2, Pipecat), Core ML conversion by soniqo: has the speaker finished the thought?
    static let smartTurn = LocalModel(
        id: "smart-turn-v3.2", name: "Smart Turn v3.2",
        summary: "End-of-turn model: hears whether a pause ends the thought (23 languages), from intonation and pace.",
        repository: "aufklarer/Smart-Turn-v3.2-CoreML", revision: "75f069717f500947195fa1945c46ddb472559cff",
        remoteFolder: "smart_turn.mlmodelc", files: coreMLFiles,
        localName: "smart_turn.mlmodelc", bytes: 16_785_094
    )

    private static let nemotronFiles = ["decoder", "decoder_joint", "encoder", "joint", "preprocessor"]
        .flatMap { name in coreMLFiles.map { "\(name).mlmodelc/\($0)" } } + ["metadata.json", "tokenizer.json"]

    /// NVIDIA Nemotron 3.5 ASR Streaming 0.6B (NVIDIA Open Model License), Core ML conversion by FluidInference,
    /// 560 ms chunks. The Latin-script build (en, es, fr, de, it, pt) has a smaller, faster vocabulary.
    static let nemotronLatin = LocalModel(
        id: "nemotron-asr-latin-560", name: "NVIDIA Nemotron Speech (Latin-script languages)",
        summary: "Streaming speech recognition for English, Spanish, French, German, Italian and Portuguese: words arrive every 0.56 s and never change.",
        repository: "FluidInference/Nemotron-3.5-ASR-Streaming-Multilingual-0.6b-CoreML",
        revision: "1a41b75758b0337ff67db7d5408280aaaf23074e", remoteFolder: "latin/560ms", files: nemotronFiles,
        localName: "nemotron-asr-latin-560ms", bytes: 610_993_681
    )

    static let nemotronMultilingual = LocalModel(
        id: "nemotron-asr-multilingual-560", name: "NVIDIA Nemotron Speech (all languages)",
        summary: "Streaming speech recognition for 40 locales, including Chinese, Japanese, Korean, Hindi and Arabic.",
        repository: "FluidInference/Nemotron-3.5-ASR-Streaming-Multilingual-0.6b-CoreML",
        revision: "1a41b75758b0337ff67db7d5408280aaaf23074e", remoteFolder: "multilingual/560ms", files: nemotronFiles,
        localName: "nemotron-asr-multilingual-560ms", bytes: 663_797_881
    )

    /// Test hook (`UT_NEMOTRON_PROMPT`, scripts/evaluate.py `--prompt`): the language prompt Nemotron is given
    /// instead of the speech locale's, "auto" or a locale; it always runs the multilingual model, as two-way captions
    /// would (one model for both languages).
    static let nemotronPromptOverride = ProcessInfo.processInfo.environment["UT_NEMOTRON_PROMPT"].flatMap { $0.isEmpty ? nil : $0 }

    /// The Nemotron build for a speech locale.
    static func nemotron(for locale: String, promptOverride: String? = nemotronPromptOverride) -> LocalModel {
        if promptOverride != nil { return nemotronMultilingual }
        let code = Locale(identifier: locale).language.languageCode?.identifier ?? locale
        return ["en", "es", "fr", "de", "it", "pt"].contains(code) ? nemotronLatin : nemotronMultilingual
    }

    static func live(for settings: AppSettings) -> LocalModel {
        if settings.includesCroatian { return translateGemma }
        if settings.translation.localEngine == .mlx { return hyMT2SmallMLX } // no MLX build of Hy-MT3
        return settings.translation.liveModel == .hyMT3 ? hyMT3Small : hyMT2Small
    }

    static func reviser(for settings: AppSettings) -> LocalModel {
        if settings.includesCroatian { return translateGemma }
        return settings.translation.localEngine == .mlx ? hyMT2LargeMLX : hyMT2Large
    }

    /// OpenAI Whisper large-v3-turbo (MIT), whisper.cpp's ggml build, 5-bit: the second listening pass
    /// (`SecondListening`). In the app on the sloppy two-way meeting (2026-12-24) it recognized as much as the 16-bit
    /// file (English 95 %, the quiet speaker 88 %, Japanese 86 % against 95, 88, 87) in a third of the memory.
    static let whisper = LocalModel(
        id: "whisper-large-v3-turbo-q5_0", name: "Whisper large-v3-turbo",
        summary: "Larger speech model that listens to each finished turn again, to correct what live captions misheard.",
        repository: "ggerganov/whisper.cpp", revision: "5359861c739e955e79d9a303bcbc70fb988958b1",
        files: ["ggml-large-v3-turbo-q5_0.bin"], localName: "ggml-large-v3-turbo-q5_0.bin", bytes: 574_041_195
    )

    static let translationModels = [hyMT2Small, hyMT3Small, hyMT2Large, hyMT2SmallMLX, hyMT2LargeMLX, translateGemma]
    static let speechModels = [sileroVAD, smartTurn]
    static let recognitionModels = [nemotronLatin, nemotronMultilingual, whisper]
    static let catalog = translationModels + speechModels + recognitionModels + [supertonic3]
}

/// Downloads and stores on-device models. Keeps translation runners and the selected speech model in memory.
@MainActor
@Observable
final class LocalModelStore: NeuralSpeechRendering {
    static let shared = LocalModelStore()

    enum State: Equatable {
        case notDownloaded
        case downloading(Double)
        /// Checking the files against their pinned SHA-256 (after a download or an import).
        case verifying
        case ready
        case failed(String)
    }

    private(set) var states: [String: State] = [:]
    /// Why the last manual import of a model was refused (shown next to its Choose button).
    private(set) var importErrors: [String: String] = [:]
    let nemotron = NemotronPreloader(directory: LocalModelStore.directory, defaults: SettingsStore.defaultSuite) {
        try await NemotronRecognizer.loadWeights(from: $0)
    }
    @ObservationIgnored private var selectedSpeechModel: LocalModel?
    @ObservationIgnored private var downloads: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var transfers: [String: URLSessionDownloadTask] = [:]
    @ObservationIgnored private var runners: [String: any CompletionRunner] = [:]
    @ObservationIgnored private var voiceRenderer: SupertonicSpeech?
    @ObservationIgnored private let log = Logger(subsystem: "UniversalTranslator", category: "models")

    nonisolated static var directory: URL {
        // Test hook: another models folder (an empty one checks what a first run asks for).
        if let path = ProcessInfo.processInfo.environment["UT_MODELS_DIR"] {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Universal Translator/Models", isDirectory: true)
    }

    /// Whether a model can be loaded within the memory the system lets this app use (always on a Mac).
    static func fitsInMemory(_ model: LocalModel) -> Bool {
        Double(model.bytes) * 1.25 < Double(Platform.modelMemoryBudget)
    }

    init() {
        for model in LocalModel.catalog { states[model.id] = isDownloaded(model) ? .ready : .notDownloaded }
    }

    func path(_ model: LocalModel) -> URL { Self.directory.appendingPathComponent(model.localName) }

    /// Bytes on disk (0 if not downloaded).
    func sizeOnDisk(_ model: LocalModel) -> Int64 {
        let url = path(model)
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else {
            return (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    func isDownloaded(_ model: LocalModel) -> Bool {
        let url = path(model)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        if model == .supertonic3 { return SupertonicSpeech.isInstalled(at: url) }
        return true
    }

    func state(_ model: LocalModel) -> State { states[model.id] ?? .notDownloaded }

    var isVoiceModelInstalled: Bool { state(.supertonic3) == .ready }

    func renderVoice(_ request: NeuralSpeechRequest) async throws -> Data {
        guard isVoiceModelInstalled else { throw SupertonicSpeech.Failure.missingAssets }
        let renderer = voiceRenderer ?? SupertonicSpeech(directory: path(.supertonic3))
        voiceRenderer = renderer
        return try await renderer.render(request)
    }

    func selectSpeechModel(for settings: AppSettings) {
        selectedSpeechModel = settings.listeningRecognizer == .nemotron ? .speech(for: settings) : nil
        updateSpeechPreload()
    }

    private func updateSpeechPreload() {
        nemotron.select(selectedSpeechModel.flatMap { isDownloaded($0) ? $0 : nil })
    }

    /// Starts downloading in the background (progress is published in `states`).
    func download(_ model: LocalModel) {
        guard downloads[model.id] == nil, !isDownloaded(model) else { return }
        downloads[model.id] = Task { await self.perform(model) }
    }

    /// Downloads the model if needed and waits for it.
    func ensureDownloaded(_ model: LocalModel) async throws {
        if isDownloaded(model) { return }
        download(model)
        await downloads[model.id]?.value
        guard isDownloaded(model) else {
            if case .failed(let message) = state(model) { throw LocalModelError.downloadFailed(model.name, message) }
            throw CancellationError()
        }
    }

    private func perform(_ model: LocalModel) async {
        states[model.id] = .downloading(0)
        let staging = Self.directory.appendingPathComponent(".download-\(model.id)", isDirectory: true)
        do {
            try? FileManager.default.removeItem(at: staging)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            var done: Int64 = 0
            for file in model.files {
                try Task.checkCancellation()
                let bytesBeforeFile = done
                let destination = model.isSingleFile
                    ? staging.appendingPathComponent(file)
                    : staging.appendingPathComponent(model.localName).appendingPathComponent(file)
                try await fetch(model.url(for: file), to: destination, id: model.id) { [weak self] received in
                    guard let self, case .downloading(let current) = states[model.id] else { return }
                    let fraction = min(1, Double(bytesBeforeFile + received) / Double(max(model.bytes, 1)))
                    if fraction > current { states[model.id] = .downloading(fraction) }
                }
                done += (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            }
            states[model.id] = .verifying
            let downloaded = staging.appendingPathComponent(model.localName)
            try await Task.detached(priority: .userInitiated) { try Self.verify(model, at: downloaded) }.value
            try Task.checkCancellation()
            try? FileManager.default.removeItem(at: path(model))
            try FileManager.default.moveItem(at: downloaded, to: path(model))
            try? FileManager.default.removeItem(at: staging)
            #if os(iOS)
            // Models can be downloaded again; they don't belong in device backups.
            var folder = Self.directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? folder.setResourceValues(values)
            #endif
            states[model.id] = .ready
            if model == selectedSpeechModel { updateSpeechPreload() }
            log.info("Downloaded \(model.name, privacy: .public)")
        } catch {
            try? FileManager.default.removeItem(at: staging)
            let cancelled = (error as? URLError)?.code == .cancelled || error is CancellationError
            states[model.id] = cancelled ? .notDownloaded : .failed(error.localizedDescription)
            log.error("Download of \(model.name, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        }
        downloads[model.id] = nil
        transfers[model.id] = nil
    }

    /// One file, with progress in bytes received (reported on the main actor).
    private func fetch(_ url: URL, to destination: URL, id: String,
                       progress: @escaping @MainActor (Int64) -> Void) async throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        var observation: NSKeyValueObservation?
        defer { observation?.invalidate() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let task = URLSession.shared.downloadTask(with: url) { location, response, error in
                if let error { return continuation.resume(throwing: error) }
                if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                    return continuation.resume(throwing: LocalModelError.http(http.statusCode))
                }
                guard let location else { return continuation.resume(throwing: URLError(.badServerResponse)) }
                do {
                    try? FileManager.default.removeItem(at: destination)
                    try FileManager.default.moveItem(at: location, to: destination)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            observation = task.observe(\.countOfBytesReceived) { task, _ in
                let received = task.countOfBytesReceived
                Task { @MainActor in progress(received) }
            }
            transfers[id] = task
            task.resume()
        }
    }

    // MARK: Manual import and verification

    /// Installs a model downloaded by hand (see `LocalModel.downloadCommands`): the file, or the model's folder.
    func importModel(_ model: LocalModel, from url: URL) async {
        guard downloads[model.id] == nil else { return }
        let before = state(model)
        states[model.id] = .verifying
        importErrors[model.id] = nil
        let directory = Self.directory
        do {
            try await Task.detached(priority: .userInitiated) { try Self.install(model, from: url, into: directory) }.value
            states[model.id] = .ready
            if model == selectedSpeechModel { updateSpeechPreload() }
            log.info("Imported \(model.name, privacy: .public)")
            DebugLog.write("IMPORT \(model.id) ok")
        } catch {
            states[model.id] = before
            importErrors[model.id] = error.localizedDescription
            log.error("Import of \(model.name, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            DebugLog.write("IMPORT \(model.id) failed: \(error.localizedDescription)")
        }
    }

    /// Checks every file of `model` at `url` (the file itself, or the model's folder) against its pinned SHA-256
    /// (or `checksums`, for tests).
    nonisolated static func verify(_ model: LocalModel, at url: URL, checksums: [String: String]? = nil) throws {
        let pinned = checksums ?? model.sha256
        var problems: [String] = []
        for file in model.files {
            let path = model.isSingleFile ? url : url.appendingPathComponent(file)
            guard FileManager.default.fileExists(atPath: path.path) else { problems.append("\(file) is missing"); continue }
            guard let expected = pinned[file] else { problems.append("\(file) has no pinned checksum"); continue }
            if try sha256(of: path) != expected { problems.append("\(file) doesn't match its checksum") }
        }
        if !problems.isEmpty { throw LocalModelError.verificationFailed(model.name, problems) }
    }

    nonisolated static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Verifies a hand-downloaded model and copies it into `directory`, through a staging folder like a download,
    /// so a failed import leaves nothing behind. Only the model's own files are copied.
    nonisolated static func install(_ model: LocalModel, from url: URL, into directory: URL,
                                    checksums: [String: String]? = nil) throws {
        try verify(model, at: url, checksums: checksums)
        let fm = FileManager.default
        let staging = directory.appendingPathComponent(".import-\(model.id)", isDirectory: true)
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        let staged = staging.appendingPathComponent(model.localName)
        if model.isSingleFile {
            try fm.copyItem(at: url, to: staged)
        } else {
            for file in model.files {
                let to = staged.appendingPathComponent(file)
                try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: url.appendingPathComponent(file), to: to)
            }
        }
        let destination = directory.appendingPathComponent(model.localName)
        try? fm.removeItem(at: destination)
        try fm.moveItem(at: staged, to: destination)
    }

    func cancelDownload(_ model: LocalModel) {
        transfers[model.id]?.cancel()
        downloads[model.id]?.cancel()
    }

    /// Releases every loaded model (call when the app quits).
    func unloadAll() {
        voiceRenderer = nil
        selectedSpeechModel = nil
        nemotron.select(nil)
        runners.values.forEach { $0.close() }
        runners = [:]
    }

    /// The translation models currently in memory.
    var loadedTranslationModels: [LocalModel] { LocalModel.catalog.filter { runners[$0.id] != nil } }
    /// The second-pass model freed because macOS ran short of memory (shown in Settings until it loads again).
    private(set) var releasedForMemory: LocalModel?

    /// Frees one translation model's memory; it loads again on next use. llama.cpp waits for a running completion
    /// and freeing has once taken over 10 s (at quit), so it's done off the main thread.
    func unload(_ model: LocalModel, reason: String) {
        guard let runner = runners.removeValue(forKey: model.id) else { return }
        DebugLog.write("MEMORY released \(model.id) (\(reason))")
        log.info("Released \(model.name, privacy: .public) (\(reason, privacy: .public))")
        Task.detached(priority: .utility) { runner.close() }
    }

    /// Frees every translation model in memory except `keep` (the speech models stay: Nemotron's Core ML load is
    /// slow, see NemotronPreloader). Models stayed loaded after the settings stopped using them: on 2026-12-22 the
    /// 1.8B and 7B (5.5 GB) were held with the live translator switched to None. `pausedSecondPass`: the second pass
    /// dropped for memory, which Settings names if it's among those freed.
    func unloadTranslationModels(except keep: [LocalModel] = [], reason: String, pausedSecondPass: LocalModel? = nil) {
        for model in loadedTranslationModels where !keep.contains(model) {
            if model == pausedSecondPass { releasedForMemory = model }
            unload(model, reason: reason)
        }
    }

    /// The second pass wasn't loaded because macOS was short of memory (Settings says so until it loads again).
    func secondPassPausedForMemory(_ model: LocalModel) { releasedForMemory = model }

    /// Test hook: puts a runner in memory as if `model` had been loaded.
    func adopt(_ runner: any CompletionRunner, for model: LocalModel) { runners[model.id] = runner }

    func delete(_ model: LocalModel) {
        if model == .supertonic3 { voiceRenderer = nil }
        runners[model.id]?.close()
        runners[model.id] = nil
        try? FileManager.default.removeItem(at: path(model))
        states[model.id] = .notDownloaded
        if model == selectedSpeechModel { nemotron.select(nil) }
    }

    /// The loaded translation model, loading it on first use (a second or two).
    func runner(_ model: LocalModel) async throws -> any CompletionRunner {
        if let runner = runners[model.id] { return runner }
        guard isDownloaded(model) else { throw LocalModelError.notDownloaded(model.name) }
        // iOS ends an app that goes over its memory limit; refuse instead.
        guard Self.fitsInMemory(model) else { throw LocalModelError.tooLarge(model.name) }
        let url = path(model)
        let started = Date()
        let runner: any CompletionRunner = try await Task.detached(priority: .userInitiated) {
            switch model.engine {
            case .llamaCpp: try LlamaRunner(modelPath: url.path, contextLength: model.contextLength, label: model.id)
            case .mlx: try await MLXRunner.load(directory: url, contextLength: model.contextLength, label: model.id)
            }
        }.value
        log.info("Loaded \(model.name, privacy: .public) in \(Date().timeIntervalSince(started), format: .fixed(precision: 2)) s")
        DebugLog.write("MEMORY loaded \(model.id)")
        if releasedForMemory == model { releasedForMemory = nil }
        runners[model.id] = runner
        return runner
    }
}

enum LocalModelError: LocalizedError {
    case notDownloaded(String)
    case downloadFailed(String, String)
    case http(Int)
    case tooLarge(String)
    case verificationFailed(String, [String])

    var errorDescription: String? {
        switch self {
        case .notDownloaded(let name):
            return "\(name) isn't downloaded yet. Download it in Settings → Translation."
        case .downloadFailed(let name, let reason):
            return "\(name) couldn't be downloaded: \(reason)"
        case .http(let code):
            return "The server returned HTTP \(code)."
        case .tooLarge(let name):
            return "\(name) needs more memory than this device lets an app use. Choose a smaller model."
        case .verificationFailed(let name, let problems):
            return "\(name) didn't pass its checksum check (\(problems.joined(separator: "; "))). Download it again."
        }
    }
}

/// Translation with an on-device model. Supports prefix forcing: the committed
/// translation is appended after the prompt, and the model continues it.
@MainActor
final class LocalLLMTranslator: SentenceTranslator {
    let supportsPrefix = true
    private let model: LocalModel
    private let sourceLanguage: Locale.Language
    private let targetName: String
    private let targetCode: String
    private let glossary: [GlossaryEntry]
    private let style: String
    private var runner: (any CompletionRunner)?
    /// The previous hypothesis, used as the speculative draft for the next update of the same utterance.
    private var lastHypothesis = ""

    init(model: LocalModel, sourceLanguage: Locale.Language, targetCode: String, glossary: [GlossaryEntry] = [], style: String = "") {
        self.model = model
        self.sourceLanguage = sourceLanguage
        self.targetName = LanguageNames.name(targetCode)
        self.targetCode = targetCode
        self.glossary = glossary
        self.style = style
    }

    var qualityKey: String { "\(model.id)-\(targetCode)" }

    /// New tokens generated per live update. Enough look-ahead for the agreement check (research uses
    /// 16–24); shorter keeps updates fast under GPU load and the provisional tail steadier.
    static let liveTokenBudget = 12

    private func prompt(_ source: String, context: [TranslationContext]) -> String {
        if model == .translateGemma {
            return TranslateGemma.prompt(source: source, from: sourceLanguage, to: Locale.Language(identifier: targetCode),
                                  context: context, glossary: glossary, style: style)
        }
        return HyMT2Prompt.make(source: source, targetName: targetName, targetCode: targetCode, context: context,
                                glossary: glossary, style: style, format: model.promptFormat)
    }

    func prepare() async throws {
        let runner = try await LocalModelStore.shared.runner(model)
        self.runner = runner
        // Process the instructions once so the first caption doesn't pay for it.
        await runner.prewarm(prompt: prompt("Hello.", context: []))
    }

    func translate(source: String, prefix: String, context: [TranslationContext], isFinal: Bool) async throws -> String {
        if runner == nil { try await prepare() }
        guard let runner else { return source }
        let prompt = prompt(source, context: context) + prefix
        // Live steps only need the next few words: they're shown provisionally and agreed on next time.
        // Generating a whole speculative ending is slower and makes the provisional tail churn.
        let budget = isFinal ? HyMT2Prompt.maxTokens(forSource: source) : Self.liveTokenBudget
        // Draft: what the previous update said after the committed prefix (same utterance only).
        let draft = lastHypothesis.hasPrefix(prefix) && lastHypothesis.count > prefix.count
            ? String(lastHypothesis.dropFirst(prefix.count)) : nil
        let result = try await runner.complete(prompt: prompt, maxTokens: budget, draft: draft, healPrefix: !prefix.isEmpty,
                                               stop: model == .translateGemma ? PromptTemplate.gemma.stop : model.promptFormat.stop)
        DebugLog.write(String(format: "LLM %@ prompt %d tok %.0fms, gen %d tok (%d from draft) %.0fms", model.id,
                              result.promptTokensProcessed, result.promptMilliseconds,
                              result.generatedTokens, result.draftTokensAccepted, result.generationMilliseconds))
        let hypothesis = prefix + result.text.trimmingCharacters(in: .newlines)
        lastHypothesis = isFinal ? "" : hypothesis
        return hypothesis
    }

    func cancelInFlight() {
        runner?.cancel()
    }

    /// The on-device model this translator runs on.
    var localModel: LocalModel { model }
}
