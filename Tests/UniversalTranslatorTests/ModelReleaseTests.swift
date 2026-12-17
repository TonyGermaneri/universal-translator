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

    @Test func modelsAreFreedAfterTheDelayOnceListeningStops() async throws {
        var released = 0
        let idle = IdleRelease(delay: .milliseconds(100)) { released += 1 }
        idle.listeningStopped()
        #expect(idle.isScheduled)
        try await Task.sleep(for: .milliseconds(30))
        #expect(released == 0, "freed before the delay")
        try await Task.sleep(for: .milliseconds(250))
        #expect(released == 1)
        #expect(!idle.isScheduled)
    }

    @Test func startingAgainWithinTheDelayKeepsTheModels() async throws {
        var released = 0
        let idle = IdleRelease(delay: .milliseconds(100)) { released += 1 }
        idle.listeningStopped()
        try await Task.sleep(for: .milliseconds(30))
        idle.listeningStarted()
        try await Task.sleep(for: .milliseconds(250))
        #expect(released == 0)
        // Stop, start, stop: the delay counts from the last stop, and frees once.
        idle.listeningStopped()
        try await Task.sleep(for: .milliseconds(60))
        idle.listeningStarted()
        idle.listeningStopped()
        try await Task.sleep(for: .milliseconds(60))
        #expect(released == 0, "the delay didn't restart at the last stop")
        try await Task.sleep(for: .milliseconds(250))
        #expect(released == 1)
        // Stopped again with no start between (a start that failed): the delay restarts too.
        idle.listeningStopped()
        try await Task.sleep(for: .milliseconds(60))
        idle.listeningStopped()
        try await Task.sleep(for: .milliseconds(60))
        #expect(released == 1, "the delay didn't restart at the second stop")
        try await Task.sleep(for: .milliseconds(250))
        #expect(released == 2)
    }

    @Test func theDefaultDelayIsNinetySeconds() {
        #expect(IdleRelease.defaultDelay == .seconds(90))
        #expect(IdleRelease.delayDescription == "90 s")
    }

    @Test func unloadingClosesOnlyThatModelsRunner() async throws {
        let store = LocalModelStore()
        let small = FakeRunner(), large = FakeRunner()
        store.adopt(small, for: .hyMT2Small)
        store.adopt(large, for: .hyMT2Large)
        store.unload(.hyMT2Large, reason: "pressure")
        #expect(store.loadedTranslationModels == [.hyMT2Small])
        #expect(store.releasedForMemory == .hyMT2Large)
        try await waitUntil { large.closed }
        #expect(!small.closed)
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
        for _ in 0..<100 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition())
    }
}
