import Foundation
import Testing
@testable import UniversalTranslator

private struct LoadProbe: Sendable {
    struct Request: Sendable {
        let directory: URL
        let completion: CheckedContinuation<Int, Error>
    }

    let requests = AsyncStream.makeStream(of: Request.self)

    func load(_ directory: URL) async throws -> Int {
        try await withCheckedThrowingContinuation { completion in
            requests.continuation.yield(Request(directory: directory, completion: completion))
        }
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1))) struct NemotronPreloaderTests {
    private let probe = LoadProbe()
    private let suite = "NemotronPreloaderTests-\(UUID())"
    private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }
    private func preloader() -> NemotronPreloader<Int> {
        NemotronPreloader(directory: FileManager.default.temporaryDirectory, defaults: defaults) { [probe] url in
            try await probe.load(url)
        }
    }

    @Test func cancellingAListenerKeepsTheLoadForOtherLanguagesAndSessions() async throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let cache = preloader()
        var calls = probe.requests.stream.makeAsyncIterator()
        cache.select(.nemotron(for: "en-US"))
        let call = try #require(await calls.next())
        #expect(call.directory.lastPathComponent == LocalModel.nemotronLatin.localName)
        let stopped = Task { try await cache.prepared(for: .nemotronLatin) }
        let listening = Task { try await cache.prepared(for: .nemotronLatin) }
        await Task.yield()
        cache.select(.nemotron(for: "es-MX"))
        stopped.cancel()
        await #expect(throws: CancellationError.self) { try await stopped.value }
        call.completion.resume(returning: 17)
        #expect(try await listening.value == 17)
        #expect(try await cache.prepared(for: .nemotron(for: "fr-FR")) == 17)
        guard case .ready = cache.state else { Issue.record("Loaded weights should be ready"); return }
    }

    @Test func onlyTheLatestVariantLoadsAfterANonInterruptibleLoad() async throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let cache = preloader()
        var calls = probe.requests.stream.makeAsyncIterator()
        cache.select(.nemotronLatin)
        let old = try #require(await calls.next())
        let listener = Task { try await cache.prepared(for: .nemotronLatin) }
        await Task.yield()
        cache.select(nil)
        #expect(cache.state == .idle)
        cache.select(.nemotronMultilingual)
        cache.select(.nemotronLatin)
        cache.select(.nemotronMultilingual)
        await #expect(throws: CancellationError.self) { try await listener.value }
        guard case .queued = cache.state else { Issue.record("Must wait for the previous Core ML load"); return }
        old.completion.resume(returning: 1)
        let next = try #require(await calls.next())
        #expect(next.directory.lastPathComponent == LocalModel.nemotronMultilingual.localName)
        next.completion.resume(returning: 2)
        #expect(try await cache.prepared(for: .nemotronMultilingual) == 2)
        cache.select(nil)
        await #expect(throws: CancellationError.self) { try await cache.prepared(for: .nemotronMultilingual) }
    }

    @Test func failedPreloadCanBeRetriedAndOnlySuccessfulTimingsPersist() async throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let cache = preloader()
        var calls = probe.requests.stream.makeAsyncIterator()
        cache.select(.nemotronLatin)
        let first = try #require(await calls.next())
        guard case .loading(let timing) = cache.state else { Issue.record("Expected loading state"); return }
        #expect(timing.previousDuration == nil)
        let listener = Task { try await cache.prepared(for: .nemotronLatin) }
        await Task.yield()
        first.completion.resume(throwing: CocoaError(.fileReadCorruptFile))
        await #expect(throws: CocoaError.self) { try await listener.value }
        guard case .failed = cache.state else { Issue.record("Load error should be visible"); return }
        let retry = Task { try await cache.prepared(for: .nemotronLatin) }
        let second = try #require(await calls.next())
        second.completion.resume(returning: 3)
        #expect(try await retry.value == 3)
        guard case .ready(let duration) = cache.state else { Issue.record("Retry should succeed"); return }

        let relaunched = preloader()
        relaunched.select(.nemotronLatin)
        let third = try #require(await calls.next())
        guard case .loading(let nextTiming) = relaunched.state else { Issue.record("Expected a fresh load"); return }
        #expect(nextTiming.previousDuration == duration)
        third.completion.resume(returning: 4)
        #expect(try await relaunched.prepared(for: .nemotronLatin) == 4)
        relaunched.select(.nemotronMultilingual)
        let other = try #require(await calls.next())
        guard case .loading(let otherTiming) = relaunched.state else { Issue.record("Expected a different load"); return }
        #expect(otherTiming.previousDuration == nil)
        other.completion.resume(returning: 5)
        #expect(try await relaunched.prepared(for: .nemotronMultilingual) == 5)
    }

    @Test func meterShowsElapsedTimeAndOnlyEstimatesWithinThePreviousLoadDuration() {
        let first = NemotronLoadTiming(startedAt: 100, previousDuration: nil)
        #expect(first.estimatedFraction(at: 115) == nil)
        #expect(first.detail(at: 115) == "0:15 elapsed")
        let later = NemotronLoadTiming(startedAt: 100, previousDuration: 60)
        #expect(later.estimatedFraction(at: 115) == 0.25)
        #expect(later.detail(at: 115) == "0:15 elapsed · about 0:45 left")
        #expect(later.estimatedFraction(at: 160) == nil)
        #expect(later.detail(at: 165) == "1:05 elapsed · last load 1:00")
    }
}

/// Opt-in timing of the installed model and full Start Listening path using the app's file input.
@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["UT_TEST_NEMOTRON_LOAD"] == "1"))
func installedNemotronStartsWarmListeningSessions() async throws {
    let models = LocalModelStore.shared
    try #require(models.isDownloaded(.nemotronLatin))
    let file = try #require(ProcessInfo.processInfo.environment["UT_AUDIO_FILE"])
    try #require(FileManager.default.fileExists(atPath: file))
    let suite = "NemotronListeningTests-\(UUID())"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = SettingsStore(defaults: defaults)
    store.settings.sourceLocale = "en-US"
    store.settings.translation.backend = .none
    store.settings.timing.neuralVAD = models.isDownloaded(.sileroVAD)
    store.settings.timing.smartTurn = models.isDownloaded(.smartTurn)
    let captions = CaptionStore()
    let controller = TranslatorController(settings: store, captions: captions)
    defer { models.unloadAll() }
    #expect(models.nemotron.model == .nemotronLatin)
    #expect(captions.status == .idle)

    func wait(for status: CaptionStore.Status, action: () -> Void) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            controller.onStateChange = {
                if captions.status == status {
                    controller.onStateChange = nil
                    done.resume()
                } else if case .error(let message) = captions.status {
                    controller.onStateChange = nil
                    done.resume(throwing: NSError(domain: "NemotronListeningTests", code: 1,
                                                  userInfo: [NSLocalizedDescriptionKey: message]))
                }
            }
            action()
        }
    }

    // Stop after the recognizer has been selected. The background load should still serve a later Start.
    controller.start()
    while captions.status == .preparing("Preparing translation…") { try await Task.sleep(for: .milliseconds(10)) }
    try #require(captions.status.isActive)
    try await wait(for: .idle) { controller.stop() }
    #expect(!controller.isListening)
    let shared = try await models.nemotron.prepared(for: .nemotronLatin)
    guard case .ready(let duration) = models.nemotron.state else { Issue.record("Expected a ready model"); return }
    print(String(format: "Nemotron Latin background load: %.3f s", duration))

    for locale in ["en-US", "es-ES"] {
        store.settings.sourceLocale = locale
        let initial = ProcessInfo.processInfo.systemUptime
        try await wait(for: .listening) { controller.start() }
        let elapsed = ProcessInfo.processInfo.systemUptime - initial
        print(String(format: "Warm Start Listening (%@, file input, transcription only): %.3f s", locale, elapsed))
        let reused = try await models.nemotron.prepared(for: .nemotron(for: locale))
        #expect(shared.encoder === reused.encoder)
        try await wait(for: .idle) { controller.stop() }
    }
    store.settings.sourceLocale = "ja-JP"
    #expect(models.nemotron.model == (models.isDownloaded(.nemotronMultilingual) ? .nemotronMultilingual : nil))
    store.settings.recognizer = .appleSpeech
    #expect(models.nemotron.state == .idle)
}
