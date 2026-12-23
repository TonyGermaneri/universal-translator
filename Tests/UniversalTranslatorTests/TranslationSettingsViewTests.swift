#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import UniversalTranslator

/// Settings → Translation as SwiftUI builds it: the page is hosted in a window offscreen and its pop-up buttons are
/// read back (entries, selection, which entries can't be chosen). Found while writing these: `.disabled` on a picker
/// entry is ignored on macOS 15 (the entry stays choosable); `.selectionDisabled` greys it out.
@MainActor
@Suite(.serialized) struct TranslationSettingsViewTests {
    struct PopUp {
        let selected: String
        let entries: [String]
        let disabled: [String]
        let enabled: Bool
    }

    /// The page's pop-up buttons in order (Live translation, then Second pass), and whether an Engine control is shown.
    /// `choose` picks an entry of one pop-up button (by its index on the page) the way a click does.
    private func page(choose: (popUp: Int, entry: String)? = nil, into result: ((AppSettings) -> Void)? = nil,
                      _ change: (inout AppSettings) -> Void) async throws -> (popUps: [PopUp], engineShown: Bool) {
        let suite = "ut.tier1.translation-settings-view"
        UserDefaults().removePersistentDomain(forName: suite)
        let store = SettingsStore(defaults: UserDefaults(suiteName: suite)!)
        change(&store.settings)
        let size = NSRect(x: 0, y: 0, width: 700, height: 2400)  // tall enough that the Form builds every row
        let host = NSHostingView(rootView: TranslationSettingsView(store: store).frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: size, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        // Wait without blocking the main actor (a nested run loop held it, and other suites' main-actor tests timed
        // out behind it on CI): SwiftUI lays the page out while this task sleeps.
        try await Task.sleep(for: .seconds(1))
        var popUps: [PopUp] = []
        var engineShown = false
        func walk(_ view: NSView) {
            if let p = view as? NSPopUpButton {
                p.menu?.update()
                popUps.append(PopUp(selected: p.titleOfSelectedItem ?? "", entries: p.itemArray.map(\.title),
                                    disabled: p.itemArray.filter { !$0.isEnabled }.map(\.title), enabled: p.isEnabled))
            }
            if let s = view as? NSSegmentedControl, (0..<s.segmentCount).contains(where: { s.label(forSegment: $0) == "llama.cpp" }) {
                engineShown = true
            }
            view.subviews.forEach(walk)
        }
        walk(host)
        if let choose {
            var buttons: [NSPopUpButton] = []
            func find(_ view: NSView) {
                if let p = view as? NSPopUpButton { buttons.append(p) }
                view.subviews.forEach(find)
            }
            find(host)
            if buttons.indices.contains(choose.popUp), let index = buttons[choose.popUp].itemArray.firstIndex(where: { $0.title == choose.entry }) {
                let button = buttons[choose.popUp]
                button.selectItem(at: index)
                if let item = button.selectedItem, let action = item.action { NSApp.sendAction(action, to: item.target, from: item) }
                try await Task.sleep(for: .milliseconds(500))
            }
        }
        result?(store.settings)
        window.close()
        UserDefaults().removePersistentDomain(forName: suite)
        return (popUps, engineShown)
    }

    private func onDevice(_ s: inout AppSettings, live: LiveModel = .hyMT2, engine: LocalEngine = .llamaCpp) {
        s.translation.backend = .localLLM
        s.translation.liveModel = live
        s.translation.localEngine = engine
    }

    @Test func oneLivePickerNamesEachModel() async throws {
        var expected = AppSettings()
        onDevice(&expected, live: .hyMT3)
        let (popUps, _) = try await page { onDevice(&$0, live: .hyMT3) }
        let live = try #require(popUps.first)
        #expect(live.entries == LiveChoice.choices(for: expected, hasAppleModels: Platform.hasAppleModels).map { LiveChoice.title($0, in: expected) })
        #expect(live.selected == "Hy-MT3 1.8B, on this Mac (recommended)")
        #expect(live.disabled.isEmpty)
        #expect(!popUps.contains { $0.entries.contains { $0.hasPrefix("Hy-MT2 1.8B") } && $0.entries.count == LiveModel.allCases.count },
                "no separate Live model picker")
    }

    @Test func choosingAnEntryStoresTheTranslatorAndTheModel() async throws {
        var stored: AppSettings?
        _ = try await page(choose: (0, "Hy-MT3 1.8B, on this Mac (recommended)"), into: { stored = $0 }) { $0.translation.backend = .lmStudio }
        #expect(stored?.translation.backend == .localLLM && stored?.translation.liveModel == .hyMT3)
        _ = try await page(choose: (0, "Off (transcription only)"), into: { stored = $0 }) { onDevice(&$0, live: .hyMT3) }
        #expect(stored?.translation.backend == TranslatorKind.none && stored?.translation.liveModel == .hyMT3, "the model is kept")
        _ = try await page(choose: (1, "Off (recommended with Hy-MT3 1.8B)"), into: { stored = $0 }) { onDevice(&$0, live: .hyMT3) }
        #expect(stored?.translation.revision == .off)
    }

    @Test func hyMT3IsGreyedOutOnMLX() async throws {
        let (popUps, _) = try await page { onDevice(&$0, live: .hyMT3, engine: .mlx) }
        let live = try #require(popUps.first)
        #expect(live.entries.first == "Hy-MT3 1.8B, on this Mac (needs the llama.cpp engine)")
        #expect(live.disabled == ["Hy-MT3 1.8B, on this Mac (needs the llama.cpp engine)"])
        #expect(live.selected == "Hy-MT2 1.8B, on this Mac", "MLX runs Hy-MT2, so that's what's shown")
    }

    @Test func secondPassSaysWhichModelAndTheMemory() async throws {
        var expected = AppSettings()
        onDevice(&expected, live: .hyMT3)
        let (popUps, _) = try await page { onDevice(&$0, live: .hyMT3) }
        #expect(popUps.count >= 2)
        let second = popUps[1]
        #expect(second.entries == SecondPassChoice.choices(for: expected, hasAppleModels: Platform.hasAppleModels)
                    .map { SecondPassChoice.title($0, in: expected) })
        #expect(second.entries.contains("Off (recommended with Hy-MT3 1.8B)"))
        #expect(second.entries.contains("Hy-MT3 1.8B again (the live model, no extra memory)"))
        #expect(second.selected == "Hy-MT2 7B, on this Mac (+\(MemoryEstimate.gigabytes(LocalModel.hyMT2Large.bytes)))",
                "the default second pass is unchanged")
        #expect(second.enabled)
    }

    @Test func secondPassIsGreyedOutWithTranslationOff() async throws {
        let (popUps, _) = try await page { $0.translation.backend = .none }
        #expect(popUps.first?.selected == "Off (transcription only)")
        #expect(popUps.count >= 2 && !popUps[1].enabled)
    }

    @Test func croatianNamesTranslateGemma() async throws {
        let (popUps, _) = try await page { onDevice(&$0); $0.targetLanguage = "hr" }
        let live = try #require(popUps.first)
        #expect(live.selected == "TranslateGemma 4B, on this Mac")
        #expect(!live.entries.contains { $0.hasPrefix("Hy-MT") })
    }

    /// A test that spins a nested run loop holds the main actor: on CI (2026-12-23) SpeechOutputTests and
    /// SupertonicSpeechTests, which poll on the main actor with 3-5 s deadlines, timed out behind this suite's first
    /// version. Wait with `Task.sleep` instead.
    @Test func noTestBlocksTheMainActorWithANestedRunLoop() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let pattern = "RunLoop.main" + ".run("
        for file in try FileManager.default.contentsOfDirectory(atPath: dir.path) where file.hasSuffix(".swift") {
            let text = try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)
            #expect(!text.contains(pattern), "\(file) spins the main run loop")
        }
    }

    @Test func theEngineIsUnderAdvanced() async throws {
        // Collapsed by default: the Engine control isn't built until Advanced is opened. (A Form's disclosure
        // triangle is drawn by SwiftUI, not an AppKit control, so the Advanced group itself can't be found here.)
        #expect(try await !page { onDevice(&$0) }.engineShown)
    }
}
#endif
