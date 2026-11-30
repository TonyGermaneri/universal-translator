import Foundation
import Observation

struct NemotronLoadTiming: Equatable {
    let startedAt: TimeInterval   // system uptime
    let previousDuration: TimeInterval?

    func elapsed(at now: TimeInterval) -> TimeInterval { max(0, now - startedAt) }

    /// Core ML only reports completion. Draw an estimated bar while the last measured duration is credible.
    func estimatedFraction(at now: TimeInterval) -> Double? {
        let elapsed = elapsed(at: now)
        guard let previousDuration, previousDuration > elapsed else { return nil }
        return elapsed / previousDuration
    }

    func detail(at now: TimeInterval) -> String {
        let elapsed = elapsed(at: now)
        let text = "\(Self.clock(elapsed)) elapsed"
        guard let previousDuration else { return text }
        if previousDuration > elapsed {
            return text + " · about \(Self.clock(ceil(previousDuration - elapsed))) left"
        }
        return text + " · last load \(Self.clock(previousDuration))"
    }

    static func clock(_ seconds: TimeInterval) -> String {
        Duration.seconds(floor(seconds)).formatted(.time(pattern: .minuteSecond))
    }
}

enum NemotronLoadState: Equatable {
    case idle
    case queued(since: TimeInterval)
    case loading(NemotronLoadTiming)
    case ready(duration: TimeInterval)
    case failed(String)

    var isLoading: Bool {
        switch self {
        case .queued, .loading: return true
        default: return false
        }
    }
}

/// One resident set of weights for the selected variant. Each recognizer still creates its own stream state.
@MainActor
@Observable
final class NemotronPreloader<Weights: Sendable> {
    private(set) var model: LocalModel?
    private(set) var state: NemotronLoadState = .idle
    private let directory: URL
    private let defaults: UserDefaults
    private let load: @Sendable (URL) async throws -> Weights
    @ObservationIgnored private var weights: Weights?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var waiters: [UUID: CheckedContinuation<Weights, Error>] = [:]

    init(directory: URL, defaults: UserDefaults, load: @escaping @Sendable (URL) async throws -> Weights) {
        self.directory = directory
        self.defaults = defaults
        self.load = load
    }

    func select(_ next: LocalModel?) {
        guard model != next else { return }
        model = next
        schedule()
    }

    func retry() {
        if case .failed = state { schedule() }
    }

    /// Join the background load. Cancelling a listening request only detaches that listener.
    func prepared(for model: LocalModel) async throws -> Weights {
        try Task.checkCancellation()
        guard self.model == model else { throw CancellationError() }
        if let weights { return weights }
        retry()
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiters[id] = $0 }
        } onCancel: {
            Task { @MainActor in self.waiters.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
        }
    }

    private func schedule() {
        let previous = work
        previous?.cancel()
        finishWaiters(.failure(CancellationError()))
        weights = nil
        guard let model else { state = .idle; return }
        state = .queued(since: ProcessInfo.processInfo.systemUptime)
        let url = directory.appendingPathComponent(model.localName)
        let durationKey = "nemotron.loadSeconds.\(model.id).\(model.revision)"
        work = Task(priority: .utility) {
            // A Core ML load already inside the framework can take time to cancel. Keep large loads serial.
            await previous?.value
            guard !Task.isCancelled else { return }
            let previousDuration = defaults.double(forKey: durationKey)
            let timing = NemotronLoadTiming(startedAt: ProcessInfo.processInfo.systemUptime,
                                           previousDuration: previousDuration > 0 ? previousDuration : nil)
            state = .loading(timing)
            do {
                let result = try await load(url)
                guard !Task.isCancelled else { return }
                let duration = timing.elapsed(at: ProcessInfo.processInfo.systemUptime)
                weights = result
                defaults.set(duration, forKey: durationKey)
                state = .ready(duration: duration)
                finishWaiters(.success(result))
            } catch {
                guard !Task.isCancelled else { return }
                state = .failed(error.localizedDescription)
                finishWaiters(.failure(error))
            }
            work = nil
        }
    }

    private func finishWaiters(_ result: Result<Weights, Error>) {
        for waiter in waiters.values { waiter.resume(with: result) }
        waiters.removeAll()
    }
}
