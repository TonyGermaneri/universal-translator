import Foundation
import TranslatorCore

/// What the speech pipeline hands its sentences to: one `LiveTranslationController` for one-way captions, a
/// `TwoWayRouter` over two of them for two-way captions.
@MainActor
protocol LiveCaptioning: AnyObject {
    var onSentenceFinished: (([Token], UUID) -> Void)? { get set }
    /// True while a final request is outstanding (used to drain on stop).
    var isBusy: Bool { get }
    func update(_ sentence: SourceFrontier.Sentence, speechEndedAgo: Double?, speechEnd: Double?, speechStartedAgo: Double?)
    func idle(silence: Double)
    func finalTranscript(_ text: String, for id: UUID)
}

extension LiveTranslationController: LiveCaptioning {}

/// Two-way captions: each sentence goes to the controller for the language it was spoken in (`TwoWayScript`), one
/// translating the settings' own direction, the other the reverse. Each keeps its own policy, context history and
/// second pass, so a prompt never sees the other language's sentences as context; both run on the same loaded models.
///
/// The pipeline hands over one sentence at a time (the next starts only once the previous is finished), so the two
/// never have a sentence in progress at once, except when a sentence turns out to be in the other language as it
/// grows (a short English start glued to Japanese: "Right. 次の…"): the first controller drops it and the other one
/// takes it over, caption included.
@MainActor
final class TwoWayRouter: LiveCaptioning {
    let pair: TwoWayPair
    private let controllers: [PairSide: LiveTranslationController]
    private var active: PairSide?
    /// Which controller finished each sentence, for its final transcript (the second pass).
    private var finishedBy: [UUID: PairSide] = [:]

    var onSentenceFinished: (([Token], UUID) -> Void)?

    /// `forward` translates "I speak" into "Translate to", `reverse` the other way.
    init(pair: TwoWayPair, forward: LiveTranslationController, reverse: LiveTranslationController) {
        self.pair = pair
        controllers = [pair.spokenSide: forward, pair.spokenSide.opposite: reverse]
        for (side, controller) in controllers {
            controller.onSentenceFinished = { [weak self] tokens, id in
                guard let self else { return }
                self.finishedBy[id] = side
                if self.finishedBy.count > 500 { self.finishedBy.removeAll() }
                if self.active == side { self.active = nil }
                self.onSentenceFinished?(tokens, id)
            }
        }
    }

    var isBusy: Bool { controllers.values.contains { $0.isBusy } }

    func update(_ sentence: SourceFrontier.Sentence, speechEndedAgo: Double?, speechEnd: Double?, speechStartedAgo: Double?) {
        // Nothing stable yet: the controller that gets the first words takes the speech start from them too.
        guard !sentence.tokens.isEmpty else { return }
        let side = TwoWayScript.side(of: sentence.tokens.map(\.text))
        if let active, active != side {
            DebugLog.write("TWOWAY sentence moved to \(side) | \(sentence.text)")
            controllers[active]?.abandonCurrent()
        }
        active = side
        // Live captions in either direction come before either second pass.
        controllers[side.opposite]?.yieldSecondPass()
        controllers[side]?.update(sentence, speechEndedAgo: speechEndedAgo, speechEnd: speechEnd,
                                  speechStartedAgo: speechStartedAgo)
    }

    func idle(silence: Double) {
        // Neither direction's second pass starts while either's live translation runs: they can run on the same model
        // (the live model re-translating the second listening pass's corrections), and cancelling one stops both.
        let busy = controllers.values.contains { $0.isBusy }
        controllers.values.forEach { $0.idle(silence: silence, blocked: busy) }
    }

    func finalTranscript(_ text: String, for id: UUID) {
        guard let side = side(finished: id) else { return }
        controllers[side]?.finalTranscript(text, for: id)
    }

    /// The controller for a language's speech.
    func controller(_ side: PairSide) -> LiveTranslationController? { controllers[side] }

    /// The language a finished sentence was spoken in.
    func side(finished id: UUID) -> PairSide? { finishedBy[id] }
}
