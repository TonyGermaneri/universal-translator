import Dispatch
import Foundation

/// When the app gives back the translation models' memory. llama.cpp's Metal buffers are wired memory, which macOS
/// can't compress or swap: measured 2026-12-03 (M4, 24 GB), listening with Hy-MT2 1.8B + 7B wired 7.3 GB more than
/// with the app quit (2.3 GB without the 7B), and nothing was freed by Stop Listening. Only the app can free it.
/// macOS's pressure level is signal enough: on 2026-12-17 (same Mac), taking memory from it, it read 'warning' about
/// 3 s before the first swap-out, or after 167 MB when memory went faster, so there's no separate swap watch (tier3
/// memory_squeeze checks the app reacts to real pressure).
enum MemoryPressureLevel: String, Equatable, Sendable {
    case normal, warning, critical

    /// From `kern.memorystatus_vm_pressure_level`: 1 normal, 2 warning, 4 critical.
    init(kernelLevel: Int32) {
        switch kernelLevel {
        case 4: self = .critical
        case 2: self = .warning
        default: self = .normal
        }
    }
}

/// What to free when macOS reports memory pressure.
enum ModelRelease: Equatable {
    case none
    /// The second-pass model; live captions continue on the live model alone.
    case secondPass
    /// Every translation model (they load again at the next Start).
    case all

    static func onPressure(_ level: MemoryPressureLevel, listening: Bool) -> ModelRelease {
        guard level != .normal else { return .none }
        return listening ? .secondPass : .all
    }

    /// Whether a start or settings change may load an on-device second pass: not while macOS reports pressure. The
    /// response to pressure fires when the level changes, so re-enabling the 7B during a warning kept it loaded.
    static func allowsSecondPass(_ level: MemoryPressureLevel) -> Bool { level == .normal }

    /// The models to keep after the translators are set up: the ones they run on, nothing else.
    static func inUse(live: LocalModel?, reviser: LocalModel?) -> [LocalModel] {
        [live, reviser].compactMap { $0 }
    }

    /// The second-pass model whose memory can be freed: an on-device model the live translator doesn't also use.
    static func freeableSecondPass(reviser: LocalModel?, live: LocalModel?) -> LocalModel? {
        guard let reviser, reviser != live else { return nil }
        return reviser
    }
}

/// Frees the models a while after listening stops, so they don't stay in memory while the app sits idle;
/// starting again within the delay keeps them.
@MainActor
final class IdleRelease {
    nonisolated static let defaultDelay: Duration = .seconds(90)
    /// Test hook: `UT_IDLE_RELEASE=<seconds>`.
    nonisolated static var configuredDelay: Duration {
        ProcessInfo.processInfo.environment["UT_IDLE_RELEASE"].flatMap(Double.init).map { .milliseconds(Int($0 * 1000)) }
            ?? defaultDelay
    }

    /// "90 s", for Settings.
    nonisolated static var delayDescription: String { "\(defaultDelay.components.seconds) s" }

    let delay: Duration
    private let release: @MainActor () -> Void
    /// Waits out the delay. Tests pass one they end themselves: timed sleeps failed on a loaded CI runner.
    private let wait: @MainActor (Duration) async -> Void
    private var pending: Task<Void, Never>?

    init(delay: Duration = IdleRelease.configuredDelay,
         wait: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) },
         release: @escaping @MainActor () -> Void) {
        self.delay = delay
        self.wait = wait
        self.release = release
    }

    var isScheduled: Bool { pending != nil }

    func listeningStopped() {
        pending?.cancel()
        pending = Task { [delay, wait] in
            await wait(delay)
            guard !Task.isCancelled else { return }
            pending = nil
            release()
        }
    }

    func listeningStarted() {
        pending?.cancel()
        pending = nil
    }
}

/// Reports changes in macOS's memory-pressure level, read once a second. Not
/// `DispatchSource.makeMemoryPressureSource`: on macOS 15.8 (2026-12-17) neither the app nor a bare process with
/// only that source got any event while `kern.memorystatus_vm_pressure_level` read 2 (warning) for 11 s; the kernel
/// notifies only the processes it picks. One sysctl a second costs nothing measurable.
@MainActor
final class MemoryPressureMonitor {
    nonisolated static let interval: Duration = .seconds(1)
    private let read: () -> MemoryPressureLevel
    private let onChange: @MainActor (MemoryPressureLevel) -> Void
    private var last: MemoryPressureLevel = .normal
    /// Set by the test hook: the level stays this for the rest of the run, whatever macOS reports.
    private var faked: MemoryPressureLevel?
    private var timer: Task<Void, Never>?

    /// The level as last read (what a new start or settings change has to respect).
    var level: MemoryPressureLevel { last }

    init(read: @escaping () -> MemoryPressureLevel = MemoryPressureMonitor.systemLevel, polling: Bool = true,
         onChange: @escaping @MainActor (MemoryPressureLevel) -> Void) {
        self.read = read
        self.onChange = onChange
        if polling {
            timer = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.interval)
                    self?.poll()
                }
            }
        }
        // Test hook: `UT_MEMORY_PRESSURE_AT=<seconds>[:warning|critical]` reports pressure that long after launch and
        // keeps it for the rest of the run (simulating it system-wide needs root).
        if let spec = ProcessInfo.processInfo.environment["UT_MEMORY_PRESSURE_AT"] {
            let parts = spec.split(separator: ":")
            if let delay = parts.first.flatMap({ Double($0) }) {
                let level = parts.count > 1 ? MemoryPressureLevel(rawValue: String(parts[1])) ?? .warning : .warning
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    MainActor.assumeIsolated {
                        self?.faked = level
                        self?.poll()
                    }
                }
            }
        }
    }

    /// Reads the level and reports it if it changed since the last read.
    func poll() {
        let level = faked ?? read()
        guard level != last else { return }
        last = level
        onChange(level)
    }

    /// macOS's level now (`normal` if it can't be read).
    nonisolated static func systemLevel() -> MemoryPressureLevel {
        systemLevelRaw().map(MemoryPressureLevel.init(kernelLevel:)) ?? .normal
    }

    /// `kern.memorystatus_vm_pressure_level` (1, 2 or 4), or nil if the sysctl fails.
    nonisolated static func systemLevelRaw() -> Int32? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("kern.memorystatus_vm_pressure_level", &value, &size, nil, 0) == 0 ? value : nil
    }

    deinit { timer?.cancel() }
}
