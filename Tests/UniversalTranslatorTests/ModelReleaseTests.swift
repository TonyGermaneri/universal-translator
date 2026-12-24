import Foundation
import LocalLLM
import os
import Testing
@testable import UniversalTranslator

/// A runner that only records whether it was closed.
private final class FakeRunner: CompletionRunner {
    private let state = OSAllocatedUnfairLock(initialState: false)
    var closed: Bool { state.withLock { $0 } }
    func complete(prompt: String, maxTokens: Int, draft: String?, healPrefix: Bool, stop: [String]) async throws -> LocalCompletion {
        LocalCompletion(text: "", promptTokensProcessed: 0, generatedTokens: 0, promptMilliseconds: 0, generationMilliseconds: 0)
    }
    func cancel() {}
    func close() { state.withLock { $0 = true } }
}

/// Measured 2026-12-03: the translation models' wired memory (7.3 GB with the 7B) stayed until quit. They're freed a
/// while after listening stops, and under memory pressure (the second pass while listening, everything otherwise).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct ModelReleaseTests {
    @Test func pressureFreesTheSecondPassWhileListeningAndEverythingOtherwise() {
        #expect(ModelRelease.onPressure(.normal, listening: true) == .none)
        #expect(ModelRelease.onPressure(.normal, listening: false) == .none)
        #expect(ModelRelease.onPressure(.warning, listening: true) == .secondPass)
        #expect(ModelRelease.onPressure(.critical, listening: true) == .secondPass)
        #expect(ModelRelease.onPressure(.warning, listening: false) == .all)
        #expect(ModelRelease.onPressure(.critical, listening: false) == .all)
    }

    @Test func theLiveModelIsNeverFreedAsTheSecondPass() {
        #expect(ModelRelease.freeableSecondPass(reviser: .hyMT2Large, live: .hyMT2Small) == .hyMT2Large)
        #expect(ModelRelease.freeableSecondPass(reviser: .hyMT2Small, live: .hyMT2Small) == nil)
        // Not an on-device model (Apple, LM Studio): nothing of the app's to free.
        #expect(ModelRelease.freeableSecondPass(reviser: nil, live: .hyMT2Small) == nil)
        // An LM Studio live translator with an on-device second pass.
        #expect(ModelRelease.freeableSecondPass(reviser: .hyMT2Large, live: nil) == .hyMT2Large)
    }

    /// Delays the tests end themselves, oldest first. Timed sleeps (a 100 ms delay checked at 60 ms) failed on a
    /// loaded CI runner (2026-12-18), where the suite took 6 s.
    @MainActor private final class ManualWait {
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private(set) var asked: [Duration] = []
        var count: Int { waiting.count }
        func wait(_ delay: Duration) async {
            asked.append(delay)
            await withCheckedContinuation { waiting.append($0) }
        }
        /// Ends the oldest delay still running.
        func endOldest() {
            guard !waiting.isEmpty else {
                Issue.record("no delay was running to end")
                return
            }
            waiting.removeFirst().resume()
        }
    }

    /// Lets the scheduled tasks run until `condition` holds (no clock involved).
    private func settle(_ condition: () -> Bool) async {
        for _ in 0..<10_000 where !condition() { await Task.yield() }
    }

    @Test func modelsAreFreedOnceTheDelayEnds() async {
        var released = 0
        let clock = ManualWait()
        let idle = IdleRelease(delay: .seconds(90), wait: clock.wait) { released += 1 }
        idle.listeningStopped()
        #expect(idle.isScheduled)
        await settle { clock.count == 1 }
        #expect(clock.asked == [.seconds(90)], "the release didn't wait for its delay")
        #expect(released == 0, "freed before the delay")
        clock.endOldest()
        await settle { released == 1 }
        #expect(released == 1)
        #expect(!idle.isScheduled)
    }

    @Test func startingAgainWithinTheDelayKeepsTheModels() async {
        var released = 0
        let clock = ManualWait()
        let idle = IdleRelease(delay: .seconds(90), wait: clock.wait) { released += 1 }
        idle.listeningStopped()
        await settle { clock.count == 1 }
        idle.listeningStarted()
        clock.endOldest()
        await settle { !idle.isScheduled && released > 0 }
        #expect(released == 0, "a Start within the delay didn't keep the models")
        // Stop, start, stop: the delay counts from the last stop, and frees once.
        idle.listeningStopped()
        await settle { clock.count == 1 }
        idle.listeningStarted()
        idle.listeningStopped()
        await settle { clock.count == 2 }
        clock.endOldest() // the first stop's delay
        await settle { released > 0 }
        #expect(released == 0, "the delay didn't restart at the last stop")
        clock.endOldest()
        await settle { released == 1 }
        #expect(released == 1)
        // Stopped again with no start between (a start that failed): the delay restarts too.
        idle.listeningStopped()
        await settle { clock.count == 1 }
        idle.listeningStopped()
        await settle { clock.count == 2 }
        clock.endOldest()
        await settle { released > 1 }
        #expect(released == 1, "the delay didn't restart at the second stop")
        clock.endOldest()
        await settle { released == 2 }
        #expect(released == 2)
    }

    /// The app's own wait really waits (with a short delay; only "eventually" is timed, so a slow runner can't fail it).
    @Test func theRealWaitFreesAfterItsDelay() async {
        var released = 0
        let idle = IdleRelease(delay: .milliseconds(50)) { released += 1 }
        idle.listeningStopped()
        #expect(released == 0)
        for _ in 0..<3000 where released == 0 { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(released == 1)
    }

    @Test func theDefaultDelayIsNinetySeconds() {
        #expect(IdleRelease.defaultDelay == .seconds(90))
        #expect(IdleRelease.delayDescription == "90 s")
    }

    @Test func pressureKeepsOnlyTheModelsInUse() async throws {
        let store = LocalModelStore()
        let small = FakeRunner(), large = FakeRunner()
        store.adopt(small, for: .hyMT2Small)
        store.adopt(large, for: .hyMT2Large)
        store.unloadTranslationModels(except: [.hyMT2Small], reason: "pressure", pausedSecondPass: .hyMT2Large)
        #expect(store.loadedTranslationModels == [.hyMT2Small])
        #expect(store.releasedForMemory == .hyMT2Large)
        try await waitUntil { large.closed }
        #expect(!small.closed)
    }

    /// 2026-12-22, on a call: the live translator switched to None left the 1.8B and 7B loaded (5.5 GB) and macOS's
    /// warning freed nothing, because the second pass wasn't running. Pressure frees what isn't in use, and Settings
    /// names only a second pass that was actually dropped.
    @Test func modelsNoLongerInUseAreFreedWithoutSayingTheSecondPassPaused() async throws {
        let store = LocalModelStore()
        let small = FakeRunner(), large = FakeRunner()
        store.adopt(small, for: .hyMT2Small)
        store.adopt(large, for: .hyMT2Large)
        store.unloadTranslationModels(except: [], reason: "pressure", pausedSecondPass: nil)
        #expect(store.loadedTranslationModels.isEmpty)
        #expect(store.releasedForMemory == nil)
        try await waitUntil { small.closed && large.closed }
    }

    @Test func onlyTheTranslatorsModelsAreKept() {
        #expect(ModelRelease.inUse(live: .hyMT2Small, reviser: .hyMT2Large) == [.hyMT2Small, .hyMT2Large])
        #expect(ModelRelease.inUse(live: .hyMT2Small, reviser: nil) == [.hyMT2Small])
        #expect(ModelRelease.inUse(live: nil, reviser: nil) == [], "no live translator: nothing to keep")
    }

    @Test func noSecondPassIsLoadedUnderPressure() {
        #expect(ModelRelease.allowsSecondPass(.normal))
        #expect(!ModelRelease.allowsSecondPass(.warning))
        #expect(!ModelRelease.allowsSecondPass(.critical))
    }

    @Test func theMonitorRemembersTheLevel() {
        var levels: [MemoryPressureLevel] = [.warning, .warning, .normal]
        let monitor = MemoryPressureMonitor(read: { levels.removeFirst() }, polling: false) { _ in }
        #expect(monitor.level == .normal)
        monitor.poll()
        #expect(monitor.level == .warning)
        monitor.poll()
        #expect(monitor.level == .warning, "a level that didn't change was forgotten")
        monitor.poll()
        #expect(monitor.level == .normal)
    }

    @Test func noSecondPassIsEstimatedWithoutALiveTranslator() {
        var s = AppSettings()
        s.translation.revision = .localLLMLarge
        s.translation.backend = .localLLM
        #expect(MemoryEstimate.of(s).parts.contains { $0.kind == .secondPass })
        s.translation.backend = .none
        #expect(!MemoryEstimate.of(s).parts.contains { $0.kind == .secondPass },
                "the estimate counted a second pass that doesn't run")
    }

    @Test func theTranslationTestHookReadsEachChange() {
        let changes = AppController.translationChanges("25:none,localLLMLarge;40.5:localLLM,off;9:bogus,off;x:localLLM,off")
        #expect(changes.map(\.at) == [25, 40.5])
        #expect(changes.map(\.backend) == [.none, .localLLM])
        #expect(changes.map(\.revision) == [.localLLMLarge, .off])
    }

    @Test func unloadingEverythingClosesEveryRunner() async throws {
        let store = LocalModelStore()
        let small = FakeRunner(), large = FakeRunner()
        store.adopt(small, for: .hyMT2Small)
        store.adopt(large, for: .hyMT2Large)
        store.unloadTranslationModels(reason: "idle")
        #expect(store.loadedTranslationModels.isEmpty)
        #expect(store.releasedForMemory == nil, "an idle release isn't a memory shortage")
        try await waitUntil { small.closed && large.closed }
    }

    @Test func settingsSayWhenTheSecondPassIsPaused() {
        #expect(MemorySection.pausedNote(nil) == nil)
        #expect(MemorySection.pausedNote(.hyMT2Large)?.contains(LocalModel.hyMT2Large.name) == true)
        #expect(MemorySection.advice(MemoryEstimate.of(AppSettings())).contains("freed 90 s after you stop listening"))
    }

    @Test func kernelLevelsMapToPressure() {
        #expect(MemoryPressureLevel(kernelLevel: 1) == .normal)
        #expect(MemoryPressureLevel(kernelLevel: 2) == .warning)
        #expect(MemoryPressureLevel(kernelLevel: 4) == .critical)
        #expect(MemoryPressureLevel(kernelLevel: 0) == .normal, "an unknown level isn't pressure")
    }

    /// The pressure DispatchSource never fired on macOS 15.8 while the level read 'warning' for 11 s (2026-12-17),
    /// so the level is read directly: the sysctl must exist and give one of its three values.
    @Test func macOSsPressureLevelCanBeRead() throws {
        let raw = try #require(MemoryPressureMonitor.systemLevelRaw(), "kern.memorystatus_vm_pressure_level can't be read")
        #expect([1, 2, 4].contains(raw), "unexpected pressure level \(raw)")
    }

    @Test func onlyChangesInTheLevelAreReported() {
        var levels: [MemoryPressureLevel] = [.normal, .warning, .warning, .critical, .normal, .normal]
        var reported: [MemoryPressureLevel] = []
        let monitor = MemoryPressureMonitor(read: { levels.removeFirst() }, polling: false) { reported.append($0) }
        for _ in 0..<6 { monitor.poll() }
        #expect(reported == [.warning, .critical, .normal])
    }

    @Test func theLevelIsReadEverySecond() {
        #expect(MemoryPressureMonitor.interval == .seconds(1))
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        // Up to 30 s: a loaded CI runner is slow (a close here took 7.4 s on 2026-12-23), and the check returns as
        // soon as it holds.
        for _ in 0..<3000 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition())
    }
}
