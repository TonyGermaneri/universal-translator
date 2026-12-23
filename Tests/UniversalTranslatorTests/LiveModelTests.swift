import Foundation
import Testing
@testable import UniversalTranslator

/// Hy-MT3 1.8B as the live model on llama.cpp (Settings → Translation → Live model). Scored 2026-12-22 on the ja-JP
/// scripts alone: chrF 66.8 against Hy-MT2 1.8B's 63.3 and the Hy-MT2 7B second pass's 66.2.
@MainActor
@Suite struct LiveModelTests {
    private func settings(_ model: LiveModel, engine: LocalEngine = .llamaCpp) -> AppSettings {
        var s = AppSettings()
        s.translation.backend = .localLLM
        s.translation.localEngine = engine
        s.translation.liveModel = model
        return s
    }

    @Test func theChosenLiveModelIsTheOneLoaded() {
        #expect(LocalModel.live(for: settings(.hyMT2)) == .hyMT2Small)
        #expect(LocalModel.live(for: settings(.hyMT3)) == .hyMT3Small)
    }

    @Test func mlxKeepsHyMT2BecauseThereIsNoMLXBuildOfHyMT3() {
        #expect(LocalModel.live(for: settings(.hyMT3, engine: .mlx)) == .hyMT2SmallMLX)
    }

    @Test func croatianStillUsesTranslateGemma() {
        var s = settings(.hyMT3)
        s.targetLanguage = "hr"
        #expect(s.includesCroatian)
        #expect(LocalModel.live(for: s) == .translateGemma)
    }

    @Test func theSecondPassIsUnchanged() {
        #expect(LocalModel.reviser(for: settings(.hyMT3)) == .hyMT2Large)
    }

    @Test func listeningNeedsTheChosenModelDownloaded() {
        let s = settings(.hyMT3)
        #expect(TranslatorController.requiredModels(for: s).contains(.hyMT3Small))
        #expect(!TranslatorController.requiredModels(for: s).contains(.hyMT2Small))
    }

    @Test func theMemoryEstimateCountsTheChosenModel() {
        var s = settings(.hyMT3)
        s.translation.revision = .off
        let live = MemoryEstimate.of(s).parts.first { $0.kind == .live }
        #expect(live?.bytes == LocalModel.hyMT3Small.bytes)
    }

    @Test func settingsSavedBeforeTheChoiceExistedKeepHyMT2() throws {
        let loaded = try SettingsStore.decodeMergingDefaults(Data(#"{"translation":{"backend":"localLLM"}}"#.utf8))
        #expect(loaded.translation.liveModel == .hyMT2)
        #expect(LocalModel.live(for: loaded) == .hyMT2Small)
    }

    @Test func hyMT3IsPinnedLikeEveryOtherModel() {
        #expect(LocalModel.catalog.contains(.hyMT3Small))
        #expect(LocalModel.hyMT3Small.revision.count == 40)
        #expect(LocalModel.pinnedSHA256["hy-mt3-1.8b-q4"]?["Hy-MT3-1.8B-Q4_K_M.gguf"]
                == "bae6e591103654ff43ef0de7d1492f6e6df1f955505f6bb2cc52e86fc399a942")
        #expect(LocalModel.hyMT3Small.promptFormat == LocalModel.hyMT2Small.promptFormat,
                "Hy-MT3 shares Hy-MT2's chat template (checked in the GGUFs)")
    }
}
