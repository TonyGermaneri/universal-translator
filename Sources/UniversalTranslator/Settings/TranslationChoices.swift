import Foundation

/// What Settings → Translation offers, as functions of the settings so tier1 can check every answer (with and without
/// Apple's models). Every model name and size comes from the catalog (`LocalModel`), never from typed-in text.

/// The one Live translation picker: which translator, and for the on-device one which model. It's a view over the
/// stored `translation.backend` and `translation.liveModel`, so settings saved before it need no migration.
enum LiveChoice: String, CaseIterable, Identifiable {
    case hyMT3, hyMT2, translateGemma, apple, appleIntelligence, lmStudio, off

    var id: String { rawValue }

    var kind: TranslatorKind {
        switch self {
        case .hyMT3, .hyMT2, .translateGemma: return .localLLM
        case .apple: return .apple
        case .appleIntelligence: return .appleIntelligence
        case .lmStudio: return .lmStudio
        case .off: return .none
        }
    }

    var isOnDevice: Bool { kind == .localLLM }

    /// The entries in order: the on-device models (TranslateGemma alone for a Croatian pair), then the other
    /// translators this system offers.
    static func choices(for s: AppSettings, hasAppleModels: Bool) -> [LiveChoice] {
        let onDevice: [LiveChoice] = s.includesCroatian ? [.translateGemma] : [.hyMT3, .hyMT2]
        let others: [LiveChoice] = [.apple, .appleIntelligence, .lmStudio, .off]
        return onDevice + others.filter { TranslatorKind.choices(hasAppleModels: hasAppleModels).contains($0.kind) }
    }

    /// The entry for what the settings load: the model `LocalModel.live(for:)` picks, so under MLX a stored Hy-MT3
    /// reads as the Hy-MT2 it runs.
    static func current(_ s: AppSettings) -> LiveChoice {
        switch s.translation.backend {
        case .localLLM:
            switch LocalModel.live(for: s) {
            case .translateGemma: return .translateGemma
            case .hyMT3Small: return .hyMT3
            default: return .hyMT2
            }
        case .apple: return .apple
        case .appleIntelligence: return .appleIntelligence
        case .lmStudio: return .lmStudio
        case .none: return .off
        }
    }

    /// Stores a choice. Only a Hy-MT entry changes `liveModel`; the others keep it for when on-device comes back.
    static func apply(_ choice: LiveChoice, to s: inout AppSettings) {
        s.translation.backend = choice.kind
        switch choice {
        case .hyMT3: s.translation.liveModel = .hyMT3
        case .hyMT2: s.translation.liveModel = .hyMT2
        default: break
        }
    }

    /// Hy-MT3 needs llama.cpp: Tencent publishes no MLX build. Its entry stays in the list, greyed out.
    static func isEnabled(_ choice: LiveChoice, in s: AppSettings) -> Bool {
        choice != .hyMT3 || s.translation.localEngine == .llamaCpp
    }

    static func title(_ choice: LiveChoice, in s: AppSettings, device: String = Platform.deviceName) -> String {
        switch choice {
        case .hyMT3:
            return "\(LocalModel.hyMT3Small.name), on this \(device) "
                + (isEnabled(.hyMT3, in: s) ? "(recommended)" : "(needs the llama.cpp engine)")
        case .hyMT2: return "\(LocalModel.hyMT2Small.name), on this \(device)"
        case .translateGemma: return "\(LocalModel.translateGemma.name), on this \(device)"
        case .apple: return "Apple Translation, on this \(device) (fastest)"
        case .appleIntelligence: return "Apple Intelligence, on this \(device)"
        case .lmStudio: return "LM Studio (or another OpenAI-compatible server)"
        case .off: return "Off (transcription only)"
        }
    }
}

/// The Second pass picker: `RevisionBackend` with titles that say which model runs and the memory it adds.
enum SecondPassChoice {
    /// A Croatian pair has one on-device model (TranslateGemma) for both passes: no second 1.8B, and no second pass
    /// with it when it's already the live translator.
    static func choices(for s: AppSettings, hasAppleModels: Bool) -> [RevisionBackend] {
        let all = RevisionBackend.choices(hasAppleModels: hasAppleModels)
        guard s.includesCroatian else { return all }
        return all.filter { $0 != .localLLMSmall && ($0 != .localLLMLarge || s.translation.backend != .localLLM) }
    }

    /// The entry for the stored second pass; for a Croatian pair, the one that loads the same TranslateGemma.
    static func current(_ s: AppSettings) -> RevisionBackend {
        let revision = s.translation.revision
        guard s.includesCroatian, revision == .localLLMLarge || revision == .localLLMSmall else { return revision }
        return s.translation.backend == .localLLM ? .off : .localLLMLarge
    }

    /// The on-device model a second pass runs (the large one, or the live model again).
    static func model(_ revision: RevisionBackend, in s: AppSettings) -> LocalModel? {
        switch revision {
        case .localLLMLarge: return LocalModel.reviser(for: s)
        case .localLLMSmall: return LocalModel.live(for: s)
        default: return nil
        }
    }

    /// The memory this second pass adds while listening, by the memory estimate (nothing when it reuses the live model).
    static func addedBytes(_ revision: RevisionBackend, in s: AppSettings) -> Int64 {
        var with = s, without = s
        with.translation.revision = revision
        without.translation.revision = .off
        return MemoryEstimate.of(with).bytes - MemoryEstimate.of(without).bytes
    }

    static func title(_ revision: RevisionBackend, in s: AppSettings, device: String = Platform.deviceName) -> String {
        switch revision {
        case .off:
            return LiveChoice.current(s) == .hyMT3 ? "Off (recommended with \(LocalModel.hyMT3Small.name))" : "Off"
        case .localLLMLarge, .localLLMSmall:
            guard let model = model(revision, in: s) else { return "" }
            let added = addedBytes(revision, in: s)
            if added == 0 { return "\(model.name) again (the live model, no extra memory)" }
            return "\(model.name), on this \(device) (+\(MemoryEstimate.gigabytes(added)))"
        case .appleHighFidelity: return "Apple Translation, high fidelity (on this \(device))"
        case .appleIntelligence: return "Apple Intelligence, on this \(device)"
        case .lmStudio: return "LM Studio (or another OpenAI-compatible server)"
        }
    }

    /// The memory line under the picker, from the same estimate.
    static func memoryNote(in s: AppSettings) -> String? {
        if s.includesCroatian, s.translation.backend == .localLLM {
            return "\(LocalModel.translateGemma.name) is the only on-device model for Croatian, so it isn't offered again as a second pass."
        }
        let revision = current(s)
        guard let model = model(revision, in: s) else { return nil }
        let added = addedBytes(revision, in: s)
        if added == 0 { return "\(model.name) is loaded once for both passes, so the second pass adds no memory." }
        return "\(model.name) adds about \(MemoryEstimate.gigabytes(added)) while listening. See the bar below."
    }
}

/// The on-device translation models Settings lists: a row for each model the choices load, and rows (to delete or
/// watch) for others already on disk or downloading, so a model not in use offers no download.
enum TranslationModelRows {
    static func inUse(_ s: AppSettings) -> [LocalModel] {
        var models: [LocalModel] = []
        if s.translation.backend == .localLLM { models.append(LocalModel.live(for: s)) }
        // With live translation off there's nothing to revise (LiveTranslationController skips the second pass).
        if s.translation.backend != .none, let second = SecondPassChoice.model(SecondPassChoice.current(s), in: s),
           !models.contains(second) {
            models.append(second)
        }
        return models
    }

    /// Other translation models that are on disk or on their way (`isPresent`), so they can still be deleted.
    static func others(_ s: AppSettings, isPresent: (LocalModel) -> Bool) -> [LocalModel] {
        let used = inUse(s)
        return LocalModel.translationModels.filter { !used.contains($0) && isPresent($0) }
    }

    /// Download sizes for the engine note, as the download buttons show them.
    static func size(_ model: LocalModel) -> String {
        ByteCountFormatter.string(fromByteCount: model.bytes, countStyle: .file)
    }

    static func engineNote(_ engine: LocalEngine) -> String {
        switch engine {
        case .llamaCpp:
            return "llama.cpp runs Tencent's own 4-bit builds (\(LocalModel.hyMT3Small.name) \(size(.hyMT3Small)), "
                + "\(LocalModel.hyMT2Small.name) \(size(.hyMT2Small)), \(LocalModel.hyMT2Large.name) \(size(.hyMT2Large))). "
                + "Recommended: the fastest live captions."
        case .mlx:
            return "MLX is Apple's machine-learning framework. Its Hy-MT2 1.8B is 8-bit (\(size(.hyMT2SmallMLX))), which stays "
                + "closer to Tencent's full-precision model, but live captions are about 20% slower than with llama.cpp. "
                + "The 7B is 4-bit (\(size(.hyMT2LargeMLX))). Both are community conversions of Tencent's models. "
                + "\(LocalModel.hyMT3Small.name) needs llama.cpp: there's no MLX build of it."
        }
    }
}
