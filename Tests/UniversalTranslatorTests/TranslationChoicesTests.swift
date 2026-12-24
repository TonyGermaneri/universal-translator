import Foundation
import Testing
@testable import UniversalTranslator

/// Settings → Translation: one Live translation picker naming each model (over the stored backend + liveModel),
/// Second pass titles that say which model runs and the memory it adds, Hy-MT3 greyed out on MLX, and download rows
/// only for the models the choices load. Names and sizes come from the catalog.
@MainActor
@Suite struct TranslationChoicesTests {
    private func settings(_ backend: TranslatorKind = .localLLM, live: LiveModel = .hyMT2, revision: RevisionBackend = .localLLMLarge,
                          engine: LocalEngine = .llamaCpp, croatian: Bool = false) -> AppSettings {
        var s = AppSettings()
        s.translation.backend = backend
        s.translation.liveModel = live
        s.translation.revision = revision
        s.translation.localEngine = engine
        if croatian { s.targetLanguage = "hr" }
        return s
    }

    // MARK: Live translation

    @Test func oneLivePickerNamesEachModel() {
        #expect(LiveChoice.choices(for: settings(), hasAppleModels: true) == [.hyMT3, .hyMT2, .apple, .appleIntelligence, .lmStudio, .off])
        #expect(LiveChoice.choices(for: settings(), hasAppleModels: false) == [.hyMT3, .hyMT2, .lmStudio, .off])
        #expect(LiveChoice.choices(for: settings(croatian: true), hasAppleModels: true) == [.translateGemma, .apple, .appleIntelligence, .lmStudio, .off])
        #expect(LiveChoice.choices(for: settings(croatian: true), hasAppleModels: false) == [.translateGemma, .lmStudio, .off])
    }

    @Test func thePickerShowsWhatTheStoredSettingsLoad() {
        #expect(LiveChoice.current(settings(live: .hyMT2)) == .hyMT2)
        #expect(LiveChoice.current(settings(live: .hyMT3)) == .hyMT3)
        #expect(LiveChoice.current(settings(live: .hyMT3, engine: .mlx)) == .hyMT2, "MLX runs Hy-MT2 whatever is stored")
        #expect(LiveChoice.current(settings(live: .hyMT3, croatian: true)) == .translateGemma)
        let others: [(TranslatorKind, LiveChoice)] = [(.apple, .apple), (.appleIntelligence, .appleIntelligence), (.lmStudio, .lmStudio), (.none, .off)]
        for (kind, choice) in others {
            #expect(LiveChoice.current(settings(kind, live: .hyMT3)) == choice)
        }
    }

    @Test func choosingAnEntryStoresItAndNothingElse() {
        for croatian in [false, true] {
            for choice in LiveChoice.choices(for: settings(croatian: croatian), hasAppleModels: true) {
                for stored in LiveModel.allCases {
                    var s = settings(live: stored, croatian: croatian)
                    let before = s
                    LiveChoice.apply(choice, to: &s)
                    #expect(LiveChoice.current(s) == choice, "\(choice) reads back")
                    #expect(s.translation.backend == choice.kind)
                    let expectedModel: LiveModel = choice == .hyMT3 ? .hyMT3 : choice == .hyMT2 ? .hyMT2 : stored
                    #expect(s.translation.liveModel == expectedModel, "\(choice) keeps the stored live model unless it names one")
                    var rest = s
                    rest.translation.backend = before.translation.backend
                    rest.translation.liveModel = before.translation.liveModel
                    #expect(rest == before, "\(choice) changed another setting")
                }
            }
        }
    }

    @Test func settingsSavedBeforeThePickerReadWithoutMigration() throws {
        let old = try SettingsStore.decodeMergingDefaults(Data(#"{"translation":{"backend":"localLLM"}}"#.utf8))
        #expect(LiveChoice.current(old) == .hyMT2)
        let chosen = try SettingsStore.decodeMergingDefaults(Data(#"{"translation":{"backend":"localLLM","liveModel":"hyMT3"}}"#.utf8))
        #expect(LiveChoice.current(chosen) == .hyMT3)
        let lmStudio = try SettingsStore.decodeMergingDefaults(Data(#"{"translation":{"backend":"lmStudio","liveModel":"hyMT3"}}"#.utf8))
        #expect(LiveChoice.current(lmStudio) == .lmStudio && lmStudio.translation.liveModel == .hyMT3)
    }

    @Test func hyMT3IsGreyedOutOnMLX() {
        #expect(LiveChoice.isEnabled(.hyMT3, in: settings()))
        #expect(!LiveChoice.isEnabled(.hyMT3, in: settings(engine: .mlx)))
        #expect(LiveChoice.choices(for: settings(engine: .mlx), hasAppleModels: true).contains(.hyMT3), "still listed under MLX")
        for choice in LiveChoice.allCases where choice != .hyMT3 {
            #expect(LiveChoice.isEnabled(choice, in: settings(engine: .mlx)))
        }
        #expect(LiveChoice.title(.hyMT3, in: settings(engine: .mlx), device: "Mac") == "Hy-MT3 1.8B, on this Mac (needs the llama.cpp engine)")
    }

    @Test func liveTitlesNameTheModel() {
        let s = settings()
        #expect(LiveChoice.title(.hyMT3, in: s, device: "Mac") == "\(LocalModel.hyMT3Small.name), on this Mac (recommended)")
        #expect(LiveChoice.title(.hyMT2, in: s, device: "Mac") == "\(LocalModel.hyMT2Small.name), on this Mac")
        #expect(LiveChoice.title(.translateGemma, in: settings(croatian: true), device: "Mac") == "TranslateGemma 4B, on this Mac")
        #expect(LiveChoice.title(.off, in: s, device: "Mac") == "Off (transcription only)")
        #expect(Set(LiveChoice.allCases.map { LiveChoice.title($0, in: s, device: "Mac") }).count == LiveChoice.allCases.count)
    }

    // MARK: Second pass

    @Test func secondPassTitlesSayWhichModelAndHowMuchMemory() {
        let gb = MemoryEstimate.gigabytes
        #expect(SecondPassChoice.title(.localLLMLarge, in: settings(), device: "Mac") == "Hy-MT2 7B, on this Mac (+\(gb(LocalModel.hyMT2Large.bytes)))")
        #expect(SecondPassChoice.title(.localLLMLarge, in: settings(engine: .mlx), device: "Mac")
                == "\(LocalModel.hyMT2LargeMLX.name), on this Mac (+\(gb(LocalModel.hyMT2LargeMLX.bytes)))")
        // The 1.8B option is the live model again, named as the one that runs.
        #expect(SecondPassChoice.title(.localLLMSmall, in: settings(live: .hyMT3), device: "Mac") == "Hy-MT3 1.8B again (the live model, no extra memory)")
        #expect(SecondPassChoice.title(.localLLMSmall, in: settings(live: .hyMT2), device: "Mac") == "Hy-MT2 1.8B again (the live model, no extra memory)")
        // Not the live model: it's loaded for the second pass alone, and says so.
        #expect(SecondPassChoice.title(.localLLMSmall, in: settings(.lmStudio), device: "Mac") == "Hy-MT2 1.8B, on this Mac (+\(gb(LocalModel.hyMT2Small.bytes)))")
        for revision in RevisionBackend.allCases {
            #expect(!SecondPassChoice.title(revision, in: settings(), device: "Mac").contains("best"), "no quality claim")
        }
    }

    @Test func offIsRecommendedOnlyWithHyMT3() {
        #expect(SecondPassChoice.title(.off, in: settings(live: .hyMT3)) == "Off (recommended with Hy-MT3 1.8B)")
        #expect(SecondPassChoice.title(.off, in: settings(live: .hyMT2)) == "Off")
        #expect(SecondPassChoice.title(.off, in: settings(live: .hyMT3, engine: .mlx)) == "Off", "MLX runs Hy-MT2")
        #expect(SecondPassChoice.title(.off, in: settings(.apple, live: .hyMT3)) == "Off")
    }

    @Test func addedMemoryComesFromTheEstimate() {
        #expect(SecondPassChoice.addedBytes(.localLLMLarge, in: settings()) == LocalModel.hyMT2Large.bytes)
        #expect(SecondPassChoice.addedBytes(.localLLMSmall, in: settings(live: .hyMT3)) == 0)
        #expect(SecondPassChoice.addedBytes(.localLLMSmall, in: settings(.apple)) == LocalModel.hyMT2Small.bytes)
        #expect(SecondPassChoice.addedBytes(.appleHighFidelity, in: settings()) == 0)
        #expect(SecondPassChoice.memoryNote(in: settings()) == "Hy-MT2 7B adds about \(MemoryEstimate.gigabytes(LocalModel.hyMT2Large.bytes)) while listening. See the bar below.")
        #expect(SecondPassChoice.memoryNote(in: settings(revision: .localLLMSmall))?.contains("adds no memory") == true)
        #expect(SecondPassChoice.memoryNote(in: settings(revision: .off)) == nil)
    }

    @Test func croatianHasOneOnDeviceModelForBothPasses() {
        let onDevice = settings(croatian: true)
        #expect(SecondPassChoice.choices(for: onDevice, hasAppleModels: true) == [.off, .appleHighFidelity, .appleIntelligence, .lmStudio])
        #expect(SecondPassChoice.current(onDevice) == .off)
        let apple = settings(.apple, croatian: true)
        #expect(SecondPassChoice.choices(for: apple, hasAppleModels: true) == [.off, .localLLMLarge, .appleHighFidelity, .appleIntelligence, .lmStudio])
        #expect(SecondPassChoice.current(settings(.apple, revision: .localLLMSmall, croatian: true)) == .localLLMLarge)
        #expect(SecondPassChoice.title(.localLLMLarge, in: apple, device: "Mac").hasPrefix("TranslateGemma 4B, on this Mac (+"))
        #expect(SecondPassChoice.choices(for: settings(), hasAppleModels: true) == RevisionBackend.allCases)
        #expect(SecondPassChoice.memoryNote(in: onDevice)?.contains("only on-device model for Croatian") == true)
    }

    // MARK: Download rows

    @Test func rowsOnlyForTheModelsTheChoicesLoad() {
        #expect(TranslationModelRows.inUse(settings()) == [.hyMT2Small, .hyMT2Large])
        #expect(TranslationModelRows.inUse(settings(revision: .off)) == [.hyMT2Small], "no 7B row with the second pass off")
        #expect(TranslationModelRows.inUse(settings(live: .hyMT3, revision: .off)) == [.hyMT3Small])
        #expect(TranslationModelRows.inUse(settings(live: .hyMT3, revision: .localLLMSmall)) == [.hyMT3Small])
        #expect(TranslationModelRows.inUse(settings(engine: .mlx)) == [.hyMT2SmallMLX, .hyMT2LargeMLX])
        #expect(TranslationModelRows.inUse(settings(.apple, revision: .appleHighFidelity)).isEmpty)
        #expect(TranslationModelRows.inUse(settings(.apple, revision: .localLLMSmall)) == [.hyMT2Small])
        #expect(TranslationModelRows.inUse(settings(.none)).isEmpty, "nothing to revise with translation off")
        #expect(TranslationModelRows.inUse(settings(croatian: true)) == [.translateGemma])
        #expect(TranslationModelRows.inUse(settings(.apple, croatian: true)) == [.translateGemma])
    }

    @Test func modelsOnDiskButUnusedStayDeletable() {
        let s = settings(live: .hyMT3, revision: .off)
        let present: Set<String> = [LocalModel.hyMT3Small.id, LocalModel.hyMT2Large.id, LocalModel.hyMT2SmallMLX.id]
        #expect(TranslationModelRows.others(s) { present.contains($0.id) } == [.hyMT2Large, .hyMT2SmallMLX])
        #expect(TranslationModelRows.others(s) { _ in false }.isEmpty)
    }

    @Test func memoryEstimateHasNoSecondPassWithTranslationOff() {
        #expect(!MemoryEstimate.of(settings(.none)).parts.contains { $0.kind == .secondPass })
        #expect(MemoryEstimate.of(settings(.apple)).parts.contains { $0.kind == .secondPass })
    }

    // MARK: No typed-in figures

    @Test func engineNotesTakeSizesFromTheCatalog() {
        let llama = TranslationModelRows.engineNote(.llamaCpp)
        for model in [LocalModel.hyMT3Small, .hyMT2Small, .hyMT2Large] {
            #expect(llama.contains("\(model.name) \(TranslationModelRows.size(model))"))
        }
        let mlx = TranslationModelRows.engineNote(.mlx)
        #expect(mlx.contains(TranslationModelRows.size(.hyMT2SmallMLX)) && mlx.contains(TranslationModelRows.size(.hyMT2LargeMLX)))
        #expect(mlx.contains("Hy-MT3 1.8B needs llama.cpp"))
    }

    @Test func noHandTypedSizesOrQualityClaims() throws {
        let settingsDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/UniversalTranslator/Settings").standardized
        let size = try Regex(#"\d+(\.\d+)?\s?GB"#)
        for file in ["TranslationSettingsView.swift", "TranslationChoices.swift", "MemorySection.swift"] {
            let text = try String(contentsOf: settingsDir.appendingPathComponent(file), encoding: .utf8)
            #expect(text.firstMatch(of: size) == nil, "\(file) types in a size: take it from LocalModel.bytes")
            #expect(!text.contains("best quality"), "\(file) claims best quality")
            #expect(!text.contains("Hy-MT2 applies"), "\(file) names one model for all of them")
        }
    }
}
