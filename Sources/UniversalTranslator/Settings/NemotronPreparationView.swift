import SwiftUI

/// The same warm-up is visible before listening in Settings and while listening starts in the caption box.
struct NemotronPreparationView: View {
    var showsResult = false

    var body: some View {
        let preloader = LocalModelStore.shared.nemotron
        switch preloader.state {
        case .queued(let since):
            meter("Speech model queued", timing: NemotronLoadTiming(startedAt: since, previousDuration: nil))
        case .loading(let timing):
            meter("Loading speech model", timing: timing)
        case .ready(let duration) where showsResult:
            let time = duration < 1 ? "under 1 s" : NemotronLoadTiming.clock(duration)
            Label("Speech model ready · loaded in \(time)", systemImage: "checkmark.circle")
                .font(.caption)
        case .failed(let message) where showsResult:
            VStack(alignment: .leading, spacing: 4) {
                Text("Speech model failed to load. \(message)").font(.caption)
                Button("Retry Load") { preloader.retry() }
            }
        default:
            EmptyView()
        }
    }

    private func meter(_ title: String, timing: NemotronLoadTiming) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let now = ProcessInfo.processInfo.systemUptime
            let detail = timing.detail(at: now)
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: timing.estimatedFraction(at: now))
                    .progressViewStyle(.linear)
                Text("\(title) · \(detail)")
                    .font(.caption)
                    .monospacedDigit()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue(detail)
        }
    }
}
