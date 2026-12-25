import SwiftUI
import TranslatorCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Layout values the window controller shares with the SwiftUI content.
@MainActor
@Observable
final class OverlayLayout {
    var width: CGFloat = 900
}

struct OverlayRootView: View {
    let settings: SettingsStore
    let captions: CaptionStore
    let layout: OverlayLayout
    var onHeightChange: (CGFloat) -> Void

    private var o: OverlaySettings { settings.settings.overlay }

    var body: some View {
        VStack(alignment: o.alignment.horizontal, spacing: 0) {
            if showsContent {
                CaptionBox(o: o, captions: captions, privacy: PrivacyStatus.of(settings.settings), isUnlocked: false,
                           textWidth: layout.width - (o.backgroundStyle == .box ? 2 * o.paddingH : 0),
                           direction: .init(source: settings.settings.sourceLocale, target: settings.settings.targetLanguage))
                    .frame(maxWidth: o.backgroundStyle == .box && !fixedWidth ? nil : .infinity, alignment: o.alignment.frame)
            }
        }
        .frame(width: layout.width, alignment: o.alignment.frame)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeightChange($0) }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: o.anchor.isTop ? .top : .bottom)
        .opacity(o.opacity)
    }

    private var fixedWidth: Bool { o.fixedWidthBox }

    private var showsContent: Bool {
        captions.hasVisibleText || captions.status != .idle
    }
}

/// The styled caption block: original text, translation (committed, fading-in, revised and provisional
/// runs), background, status dot and lag badge.
struct CaptionBox: View {
    let o: OverlaySettings
    let captions: CaptionStore
    let privacy: PrivacyStatus
    let isUnlocked: Bool
    /// Widest the text can be laid out, used to keep only the last N lines of rolling captions.
    let textWidth: CGFloat
    let direction: TextDirections
    @State private var marquee = MarqueeState()

    /// Each line's language: which way it reads, so the marquee scrolls toward where its text starts, and which
    /// reading aid it gets.
    struct TextDirections {
        var sourceRightToLeft = false
        var targetRightToLeft = false
        var source = ""
        var target = ""

        init(source: String, target: String) {
            self.source = source
            self.target = target
            sourceRightToLeft = Locale.Language(identifier: source).characterDirection == .rightToLeft
            targetRightToLeft = Locale.Language(identifier: target).characterDirection == .rightToLeft
        }
    }

    private var reduceMotion: Bool { Platform.reduceMotion }

    /// The reading aids on for each line's language (nil when none). Drawn by Core Text, so on the Mac only.
    private func aids(_ lane: MarqueeState.Lane) -> [ReadingAid]? {
        #if os(macOS)
        let aids = o.readingAids(for: lane == .translation ? direction.target : direction.source)
        return aids.isEmpty ? nil : aids
        #else
        return nil
        #endif
    }
    /// A scrolling ticker would ignore Reduce Motion, so captions roll instead.
    private var isMarquee: Bool { o.layout == .marquee && !reduceMotion }

    var body: some View {
        let _ = captions.effectsVersion
        let _ = captions.refreshVersion
        if isMarquee {
            // Each marquee line runs its own timeline.
            let _ = syncMarquee()
            content(now: Date())
        } else {
            // Re-render at animation rate only while words are fading in or a revision is highlighted.
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !captions.hasActiveEffects(at: Date()))) { context in
                content(now: context.date)
            }
        }
    }

    private func content(now: Date) -> some View {
        let showsSource = o.showSource && (isMarquee ? !marquee.source.isEmpty : !sourceLine.isEmpty)
        return VStack(alignment: o.alignment.horizontal, spacing: o.fontSize * 0.18) {
            if showsSource, o.sourceAbove { source(now: now) }
            translation(now: now)
            if case .preparing = captions.status, LocalModelStore.shared.nemotron.state.isLoading {
                NemotronPreparationView()
                    .frame(width: min(300, max(1, textWidth)))
                    .foregroundStyle(o.textColor.color)
                    .tint(o.textColor.color)
                    .padding(.horizontal, isMarquee && o.backgroundStyle == .box ? o.paddingH : 0)
            }
            if showsSource, !o.sourceAbove { source(now: now) }
        }
        .multilineTextAlignment(o.alignment.text)
        // The marquee runs to the box edges and fades out there.
        .padding(.horizontal, o.backgroundStyle == .box && !isMarquee ? o.paddingH : 0)
        .padding(.vertical, o.backgroundStyle == .box ? o.paddingV : 0)
        .frame(minWidth: o.backgroundStyle == .box ? o.fontSize * 3 : 0)
        .background { background }
        .overlay(alignment: .topLeading) { statusDot }
        .overlay(alignment: .topTrailing) { lagBadge }
        .overlay(alignment: .bottomTrailing) { diagnosticBadge }
    }

    /// Listening diagnostics (Settings → General → Diagnostics): the app's last decision and the input level.
    @ViewBuilder private var diagnosticBadge: some View {
        if !captions.diagnostic.isEmpty {
            Text(captions.diagnostic)
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(Color.black.opacity(0.55)))
                .padding(4)
        }
    }

    // MARK: Runs

    /// A piece of caption text with its style.
    struct Run {
        enum Kind { case committed, fresh(Double), revised(Double), ghost }
        var text: String
        var kind: Kind
    }

    private var paragraph: ArraySlice<CaptionStore.Sentence> { Self.shown(captions) }

    /// The sentences the caption lines show: two-way captions' reverse sentences swapped, so each line keeps to one
    /// language.
    static func shown(_ captions: CaptionStore) -> ArraySlice<CaptionStore.Sentence> { captions.displayedParagraph }

    /// The paragraph as styled runs, in reading order.
    private func runs(now: Date) -> [Run] {
        var result: [Run] = []
        var previousText = ""
        for sentence in paragraph {
            var pieces = sentenceRuns(sentence, now: now)
            if !o.showProvisional { pieces.removeAll { if case .ghost = $0.kind { return true }; return false } }
            let text = pieces.map(\.text).joined()
            guard !text.isEmpty else { continue }
            // Separate sentences the way the target script does.
            if !previousText.isEmpty, TextJoiner.join(previousText, text) != previousText + text,
               let first = pieces.first, !first.text.hasPrefix(" ") {
                pieces[0].text = " " + first.text
            }
            result += pieces
            previousText = text
        }
        return result
    }

    private func sentenceRuns(_ s: CaptionStore.Sentence, now: Date) -> [Run] {
        let chars = Array(s.committed)
        var runs: [Run] = []
        // Fade-in: characters committed in the last moments go from provisional to full strength.
        let sinceGrew = now.timeIntervalSince(s.committedGrewAt)
        let fadeStart = (o.fadeInNewWords && !reduceMotion && sinceGrew < CaptionStore.fadeInDuration)
            ? min(s.committedLengthBefore, chars.count) : chars.count
        let fade = min(1, max(0, sinceGrew / CaptionStore.fadeInDuration))
        // Revision highlight: changed characters glow, then fade back to the text color.
        var highlighted = Set<Int>()
        var glow = 0.0
        if o.highlightRevisions, let revisedAt = s.revisedAt {
            let t = now.timeIntervalSince(revisedAt)
            if t < CaptionStore.highlightDuration {
                // Hold briefly, then ease back to the text color; never fully saturated.
                glow = 0.75 * (reduceMotion ? 1 : 1 - max(0, (t - 0.5) / (CaptionStore.highlightDuration - 0.5)))
                for range in s.revisedRanges { highlighted.formUnion(range.clamped(to: 0..<chars.count)) }
            }
        }
        var current = ""
        var currentKind: Run.Kind = .committed
        func kindAt(_ i: Int) -> Run.Kind {
            if highlighted.contains(i) { return .revised(glow) }
            if i >= fadeStart { return .fresh(fade) }
            return .committed
        }
        func same(_ a: Run.Kind, _ b: Run.Kind) -> Bool {
            switch (a, b) {
            case (.committed, .committed), (.ghost, .ghost): return true
            case (.fresh, .fresh), (.revised, .revised): return true
            default: return false
            }
        }
        for (i, ch) in chars.enumerated() {
            let kind = kindAt(i)
            if !current.isEmpty, !same(kind, currentKind) {
                runs.append(Run(text: current, kind: currentKind))
                current = ""
            }
            currentKind = kind
            current.append(ch)
        }
        if !current.isEmpty { runs.append(Run(text: current, kind: currentKind)) }
        if !s.isFinished, !s.ghost.isEmpty { runs.append(Run(text: s.ghost, kind: .ghost)) }
        return runs
    }

    /// Keeps only the runs that fall on the last `maxLines` wrapped lines.
    private func fitted(_ runs: [Run], maxLines: Int) -> [Run] {
        let measured = NSMutableAttributedString()
        for run in runs {
            let italic: Bool = { if case .ghost = run.kind { return o.provisionalItalic }; return false }()
            measured.append(NSAttributedString(string: run.text, attributes: [
                .font: nsFont(scale: 1, italic: italic), .paragraphStyle: paragraphStyle,
            ]))
        }
        #if os(macOS)
        let lines = CaptionFitter.lines(aids(.translation).map { Ruby.annotated(measured, aids: $0) } ?? measured, width: textWidth)
        #else
        let lines = CaptionFitter.lines(measured, width: textWidth)
        #endif
        guard lines.count > maxLines else { return runs }
        // The reading-speed limit may keep a line that hasn't been on screen long enough.
        captions.governor.charactersPerSecond = o.readingSpeed
        captions.governor.extraLines = o.readingExtraLines
        let now = ProcessInfo.processInfo.systemUptime
        let (count, recheck) = captions.governor.visibleCount(lines: lines.map(\.text), maxLines: maxLines, now: now)
        if let recheck { captions.scheduleRefresh(at: recheck) }
        let start = lines[lines.count - count].start
        guard start > 0 else { return runs }
        var remaining = start
        var result: [Run] = []
        for run in runs {
            let length = run.text.utf16.count
            if remaining >= length {
                remaining -= length
                continue
            }
            var trimmed = run
            if remaining > 0 {
                trimmed.text = String(run.text.utf16.dropFirst(remaining)) ?? run.text
                remaining = 0
            }
            result.append(trimmed)
        }
        return result
    }

    private func attributed(_ runs: [Run], override: Color?) -> AttributedString {
        var out = AttributedString()
        for run in runs {
            var piece = AttributedString(run.text)
            switch run.kind {
            case .committed:
                piece.foregroundColor = override ?? o.textColor.color
            case .fresh(let t):
                let opacity = o.provisionalOpacity + (1 - o.provisionalOpacity) * t
                piece.foregroundColor = override ?? o.textColor.color.opacity(opacity)
            case .revised(let glow):
                piece.foregroundColor = override ?? mix(o.textColor, o.revisionColor, glow)
            case .ghost:
                piece.foregroundColor = override ?? o.textColor.color.opacity(o.provisionalOpacity)
                if o.provisionalItalic { piece.font = font(scale: 1).italic() }
            }
            out += piece
        }
        return out
    }

    private func mix(_ a: RGBA, _ b: RGBA, _ t: Double) -> Color { mixed(a, b, t).color }

    private func mixed(_ a: RGBA, _ b: RGBA, _ t: Double) -> RGBA {
        let t = min(max(t, 0), 1)
        return RGBA(a.r + (b.r - a.r) * t, a.g + (b.g - a.g) * t, a.b + (b.b - a.b) * t, a.a + (b.a - a.a) * t)
    }

    #if os(macOS)
    /// `attributed(_:override:)` for Core Text, with the reading aids applied.
    private func rubyAttributed(_ runs: [Run], override: NSColor?, aids: [ReadingAid]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let text = o.textColor
        for run in runs {
            var italic = false
            let color: NSColor
            switch run.kind {
            case .committed:
                color = override ?? text.nsColor
            case .fresh(let t):
                color = override ?? text.nsColor.withAlphaComponent(text.a * (o.provisionalOpacity + (1 - o.provisionalOpacity) * t))
            case .revised(let glow):
                color = override ?? mixed(text, o.revisionColor, glow).nsColor
            case .ghost:
                color = override ?? text.nsColor.withAlphaComponent(text.a * o.provisionalOpacity)
                italic = o.provisionalItalic
            }
            out.append(rubyRun(run.text, font: nsFont(scale: 1, italic: italic), color: color))
        }
        return Ruby.annotated(out, aids: aids)
    }

    /// The original speech for Core Text, with the reading aids applied.
    private func rubySource(_ text: String, override: NSColor?, aids: [ReadingAid]) -> NSAttributedString {
        Ruby.annotated(rubyRun(text, font: nsFont(scale: o.sourceScale, weight: .regular), color: override ?? o.sourceColor.nsColor),
                       aids: aids)
    }

    private func rubyRun(_ text: String, font: NSFont, color: NSColor) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = o.lineSpacing
        style.alignment = o.alignment == .leading ? .left : o.alignment == .trailing ? .right : .center
        return NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: color, NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor,
            .paragraphStyle: style,
        ])
    }
    #endif

    // MARK: Translation

    private func statusMessage(hasText: Bool) -> String? {
        switch captions.status {
        case .preparing(let message): return message
        case .error(let message): return message
        case .listening where !hasText: return isUnlocked ? "Caption preview" : "Listening…"
        case .paused where !hasText: return "Paused"
        case .idle where isUnlocked && !hasText: return "Caption preview"
        default: return nil
        }
    }

    @ViewBuilder private func translation(now: Date) -> some View {
        let hasText = isMarquee ? marquee.hasText(includingSource: o.showSource) : captions.hasVisibleText
        if let statusMessage = statusMessage(hasText: hasText) {
            styled { color in
                Text(statusMessage).foregroundColor(color ?? o.textColor.color.opacity(0.7))
            }
            .font(font(scale: 0.6))
            .padding(.horizontal, isMarquee && o.backgroundStyle == .box ? o.paddingH : 0)
            // Across the caption width, so the lag badge in the corner doesn't sit on top of it.
            .frame(maxWidth: o.backgroundStyle == .box ? nil : .infinity, alignment: o.alignment.frame)
        } else if isMarquee {
            marqueeLane(.translation)
        } else if o.layout == .stacked {
            stackedLines(now: now)
        } else {
            let visible = fitted(runs(now: now), maxLines: o.maxLines)
            #if os(macOS)
            if let aids = aids(.translation) {
                styledRuby { color in rubyAttributed(visible, override: color, aids: aids) }
                    .transaction { $0.animation = nil }
            } else {
                styled { color in Text(attributed(visible, override: color)) }
                    .fixedSize(horizontal: false, vertical: true)
                    .font(font(scale: 1))
                    .transaction { $0.animation = nil }
            }
            #else
            styled { color in Text(attributed(visible, override: color)) }
                .fixedSize(horizontal: false, vertical: true)
                .font(font(scale: 1))
                .transaction { $0.animation = nil }
            #endif
        }
    }

    @ViewBuilder private func stackedLines(now: Date) -> some View {
        let lines = Array(paragraph.suffix(max(1, o.maxLines)))
        VStack(alignment: o.alignment.horizontal, spacing: o.lineSpacing + 2) {
            ForEach(Array(lines.enumerated()), id: \.element.id) { index, sentence in
                let isLatest = index == lines.count - 1
                stackedLine(sentenceRuns(sentence, now: now))
                    .opacity(isLatest ? 1 : o.olderLineOpacity)
                    .transition(lineTransition)
            }
        }
        .animation(o.textAnimation == .none ? nil : .easeOut(duration: o.animationDuration), value: lines.map(\.id))
    }

    @ViewBuilder private func stackedLine(_ runs: [Run]) -> some View {
        #if os(macOS)
        if let aids = aids(.translation) {
            styledRuby { color in rubyAttributed(runs, override: color, aids: aids) }
        } else {
            styled { color in Text(attributed(runs, override: color)) }.font(font(scale: 1))
        }
        #else
        styled { color in Text(attributed(runs, override: color)) }.font(font(scale: 1))
        #endif
    }

    private var lineTransition: AnyTransition {
        switch o.textAnimation {
        case .none: return .identity
        case .fade: return .opacity
        case .slideUp: return .asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity), removal: .opacity)
        }
    }

    // MARK: Source

    private var sourceLine: String {
        let committed = paragraph.reduce("") { TextJoiner.join($0, $1.source) }
        return TextJoiner.join(committed, captions.liveSource)
    }

    @ViewBuilder private func source(now: Date) -> some View {
        if isMarquee {
            marqueeLane(.source)
        } else {
            rolledSource
        }
    }

    @ViewBuilder private var rolledSource: some View {
        let text = CaptionFitter.recentTail(sourceLine)
        let plain = NSAttributedString(string: text, attributes: [
            .font: nsFont(scale: o.sourceScale, weight: .regular), .paragraphStyle: paragraphStyle,
        ])
        #if os(macOS)
        let attributed = aids(.source).map { Ruby.annotated(plain, aids: $0) } ?? plain
        #else
        let attributed = plain
        #endif
        let start = CaptionFitter.tailStart(attributed, width: textWidth, maxLines: o.sourceMaxLines)
        let visible = start > 0 ? (String(text.utf16.dropFirst(start)) ?? text) : text
        #if os(macOS)
        if let aids = aids(.source) {
            styledRuby { color in rubySource(visible, override: color, aids: aids) }
                .transaction { $0.animation = nil }
        } else {
            plainSource(visible)
        }
        #else
        plainSource(visible)
        #endif
    }

    private func plainSource(_ visible: String) -> some View {
        styled { color in
            Text(visible).foregroundColor(color ?? o.sourceColor.color)
        }
        .fixedSize(horizontal: false, vertical: true)
        .font(font(scale: o.sourceScale, weight: .regular))
        .transaction { $0.animation = nil }
    }

    // MARK: Marquee

    /// The full overlay width: the marquee runs to the box edges.
    private var marqueeWidth: CGFloat { textWidth + (o.backgroundStyle == .box ? 2 * o.paddingH : 0) }

    /// Width over which text fades in and out at the ends of the marquee.
    private var marqueeFade: CGFloat { max(o.fontSize * 0.8, o.backgroundStyle == .box ? o.paddingH : 0) }

    /// Brings the tapes up to date with the captions; returns whether there is anything on them.
    private func syncMarquee() -> Bool {
        let m = marquee
        if m.clearCount != captions.clearCount {
            m.reset()
            m.clearCount = captions.clearCount
        }
        let aids = [aids(.translation), aids(.source)].map { $0.map(ReadingAid.stored) ?? "-" }.joined(separator: "|")
        let fontKey = "\(o.fontFamily)|\(o.fontSize)|\(o.fontWeight)|\(o.provisionalItalic)|\(o.sourceScale)|\(o.showProvisional)|\(aids)"
        if m.fontKey != fontKey {
            m.widths = [:]
            m.fontKey = fontKey
        }
        let viewport = Double(marqueeWidth)
        // The speed setting is in characters per second; an average character is about half an em wide. Catching
        // up never goes past 30 characters per second, which is about as fast as moving text can be read. The
        // original speech moves with the translation so the two lines don't drift apart.
        for lane in [MarqueeState.Lane.translation, .source] {
            var tape = m.tape(lane)
            tape.speed = o.marqueeSpeed * 0.5 * o.fontSize
            tape.maximumSpeed = max(tape.speed, 30 * 0.5 * o.fontSize)
            tape.gap = o.fontSize * 0.4 * (lane == .translation ? 1 : o.sourceScale)
            tape.trailingInset = Double(marqueeFade)
            m.setTape(lane, tape)
        }

        var translations: [(id: UUID, width: Double)] = []
        var sources: [(id: UUID, width: Double)] = []
        for sentence in paragraph {
            // Sentences that already scrolled away stay listed (so they aren't shown again) but aren't measured.
            if m.translation.hasScrolledAway(sentence.id) {
                translations.append((sentence.id, 0))
            } else {
                m.sentences[sentence.id] = sentence
                let runs = marqueeRuns(sentence, now: .distantFuture)
                if !runs.isEmpty {
                    let key = runs.map { run in run.text + (isGhost(run) ? "\u{1}" : "") }.joined()
                    translations.append((sentence.id, m.width(.translation, sentence.id, key: key) { measure(runs, lane: .translation) }))
                }
            }
            if m.source.hasScrolledAway(sentence.id) {
                sources.append((sentence.id, 0))
            } else if o.showSource, !sentence.source.isEmpty {
                m.sentences[sentence.id] = sentence
                sources.append((sentence.id, m.width(.source, sentence.id, key: sentence.source) {
                    measure([Run(text: sentence.source, kind: .committed)], lane: .source)
                }))
            }
        }
        m.translation.update(translations, viewport: viewport)
        if o.showSource {
            m.liveSource = captions.liveSource
            if !m.liveSource.isEmpty {
                let text = m.liveSource
                sources.append((MarqueeState.liveID, m.width(.source, MarqueeState.liveID, key: text) {
                    measure([Run(text: text, kind: .committed)], lane: .source)
                }))
            }
            m.source.update(sources, viewport: viewport, transient: MarqueeState.liveID)
        } else if !m.source.isEmpty {
            m.source.reset()
        }
        m.prune()
        return m.hasText(includingSource: o.showSource)
    }

    private func marqueeRuns(_ sentence: CaptionStore.Sentence, now: Date) -> [Run] {
        var runs = sentenceRuns(sentence, now: now)
        if !o.showProvisional { runs.removeAll(where: isGhost) }
        return runs
    }

    private func isGhost(_ run: Run) -> Bool {
        if case .ghost = run.kind { return true }
        return false
    }

    /// Natural single-line width of a lane's styled runs, readings included.
    private func measure(_ runs: [Run], lane: MarqueeState.Lane) -> Double {
        #if os(macOS)
        if let aids = aids(lane) {
            return Ruby.lineWidth(of: lane == .translation
                ? rubyAttributed(runs, override: nil, aids: aids)
                : rubySource(runs.map(\.text).joined(), override: nil, aids: aids))
        }
        #endif
        return lane == .translation ? measure(runs, scale: 1) : measure(runs, scale: o.sourceScale, weight: .regular)
    }

    /// Natural single-line width of styled runs.
    private func measure(_ runs: [Run], scale: Double, weight: PlatformFont.Weight? = nil) -> Double {
        let measured = NSMutableAttributedString()
        for run in runs {
            measured.append(NSAttributedString(string: run.text, attributes: [
                .font: nsFont(scale: scale, weight: weight, italic: isGhost(run) && o.provisionalItalic),
            ]))
        }
        return Double(ceil(measured.size().width))
    }

    /// One scrolling line. Its timeline only moves a strip of text; the strip re-renders when the text changes
    /// (or while words fade in), which keeps scrolling cheap.
    private func marqueeLane(_ lane: MarqueeState.Lane) -> some View {
        let scale = lane == .translation ? 1 : o.sourceScale
        let rightToLeft = lane == .translation ? direction.targetRightToLeft : direction.sourceRightToLeft
        let viewport = Double(marqueeWidth)
        // Room above and below the line for the outline and shadow, which the edge fade would otherwise clip.
        let bleed = o.strokeWidth + (o.shadowEnabled ? o.shadowRadius : 0) + o.fontSize * scale * 0.25
        return Text(verbatim: "Ag")
            .font(font(scale: scale))
            .hidden()
            .padding(.bottom, rubyHeight(lane))
            .frame(width: marqueeWidth)
            .overlay(alignment: .leading) {
                TimelineView(.animation(paused: marquee.tape(lane).isEmpty)) { context in
                    let tape = stepMarquee(lane, now: context.date)
                    let origin = tape.segments.first?.start ?? tape.offset
                    let effects = lane == .translation && captions.hasActiveEffects(at: context.date)
                    MarqueeStrip(box: self, lane: lane, rightToLeft: rightToLeft, effectsAt: effects ? context.date : nil,
                                 pieces: tape.segments.map { .init(id: $0.id, start: $0.start - origin, width: $0.width) },
                                 sentences: lane == .translation ? tape.segments.map { marquee.sentences[$0.id] } : [],
                                 texts: lane == .source ? tape.segments.map { marquee.sourceText($0.id) } : [])
                        .equatable()
                        .offset(x: rightToLeft ? viewport + tape.offset - origin : origin - tape.offset)
                }
            }
            .padding(.vertical, bleed)
            .mask { edgeFade }
            .padding(.vertical, -bleed)
            .transaction { $0.animation = nil }
    }

    /// Extra height under a marquee line for its readings.
    private func rubyHeight(_ lane: MarqueeState.Lane) -> CGFloat {
        #if os(macOS)
        guard aids(lane)?.contains(where: { $0.kind == .readings }) == true else { return 0 }
        return Ruby.extraHeight(font: lane == .translation ? nsFont(scale: 1) : nsFont(scale: o.sourceScale, weight: .regular))
        #else
        return 0
        #endif
    }

    /// Moves a tape on to `now` and tells the overlay how long text will still be crossing the screen.
    private func stepMarquee(_ lane: MarqueeState.Lane, now: Date) -> MarqueeTape<UUID> {
        let m = marquee
        let time = now.timeIntervalSinceReferenceDate
        var dt = m.lastFrame[lane].map { time - $0 } ?? 0
        if dt > 0.25 { dt = 1.0 / 60 } // the timeline was paused
        m.lastFrame[lane] = time
        let wasMoving = !m.tape(lane).isEmpty
        let viewport = Double(marqueeWidth)
        switch lane {
        case .translation: m.translation.advance(by: dt, viewport: viewport)
        case .source: m.source.advance(by: dt, viewport: viewport)
        }
        let remaining = max(m.translation.remainingTime, m.source.remainingTime)
        let uptime = ProcessInfo.processInfo.systemUptime
        captions.scrollingUntil = remaining > 0 ? uptime + remaining : 0
        // Everything has scrolled away: render once more so the timeline pauses.
        if wasMoving, m.tape(lane).isEmpty { captions.scheduleRefresh(at: uptime + 0.02) }
        return m.tape(lane)
    }

    /// A marquee line's text at fixed places along the tape. Equal strips aren't rendered again.
    private struct MarqueeStrip: View, Equatable {
        struct Piece: Equatable {
            let id: UUID
            let start: Double
            let width: Double
        }

        let box: CaptionBox
        let lane: MarqueeState.Lane
        let rightToLeft: Bool
        /// Set while words are fading in or a revision is highlighted.
        let effectsAt: Date?
        let pieces: [Piece]
        let sentences: [CaptionStore.Sentence?]
        let texts: [String]

        static func == (a: Self, b: Self) -> Bool {
            a.lane == b.lane && a.rightToLeft == b.rightToLeft && a.effectsAt == b.effectsAt && a.pieces == b.pieces
                && a.sentences == b.sentences && a.texts == b.texts && a.box.o == b.box.o
        }

        var body: some View {
            ZStack(alignment: .leading) {
                ForEach(Array(pieces.enumerated()), id: \.element.id) { i, piece in
                    segment(i)
                        .fixedSize()
                        .offset(x: rightToLeft ? -piece.start - piece.width : piece.start)
                }
            }
        }

        @ViewBuilder private func segment(_ i: Int) -> some View {
            #if os(macOS)
            if let aids = box.aids(lane) {
                if lane == .translation {
                    let runs = sentences[i].map { box.marqueeRuns($0, now: effectsAt ?? .distantFuture) } ?? []
                    box.styledRuby { color in box.rubyAttributed(runs, override: color, aids: aids) }
                } else {
                    box.styledRuby { color in box.rubySource(texts[i], override: color, aids: aids) }
                }
            } else {
                plainSegment(i)
            }
            #else
            plainSegment(i)
            #endif
        }

        @ViewBuilder private func plainSegment(_ i: Int) -> some View {
            let o = box.o
            if lane == .translation {
                let runs = sentences[i].map { box.marqueeRuns($0, now: effectsAt ?? .distantFuture) } ?? []
                box.styled { color in Text(box.attributed(runs, override: color)) }
                    .font(box.font(scale: 1))
            } else {
                box.styled { color in Text(texts[i]).foregroundColor(color ?? o.sourceColor.color) }
                    .font(box.font(scale: o.sourceScale, weight: .regular))
            }
        }
    }

    private var edgeFade: some View {
        HStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing).frame(width: marqueeFade)
            Rectangle().fill(.black)
            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: marqueeFade)
        }
    }

    // MARK: Styling

    private var paragraphStyle: NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = o.lineSpacing
        return style
    }

    private func font(scale: Double, weight: Font.Weight? = nil) -> Font {
        let size = max(8, o.fontSize * scale)
        let w = weight ?? o.fontWeight.weight
        if o.fontFamily.isEmpty { return .system(size: size, weight: w) }
        return .custom(o.fontFamily, size: size).weight(w)
    }

    /// AppKit/UIKit equivalent of `font(scale:weight:)`, for measuring line breaks.
    private func nsFont(scale: Double, weight: PlatformFont.Weight? = nil, italic: Bool = false) -> PlatformFont {
        .caption(family: o.fontFamily, size: max(8, o.fontSize * scale), weight: weight ?? o.fontWeight.nsWeight, italic: italic)
    }

    /// Renders text with optional outline (stroke) and shadow.
    private func styled(_ make: @escaping (Color?) -> Text) -> some View {
        OutlinedText(make: make, strokeWidth: o.strokeWidth, strokeColor: o.strokeColor.color, lineSpacing: o.lineSpacing)
            .compositingGroup()
            .shadow(color: o.shadowEnabled ? o.shadowColor.color : .clear, radius: o.shadowEnabled ? o.shadowRadius : 0, x: 0, y: 1)
    }

    #if os(macOS)
    /// `styled(_:)` for text with readings, drawn by Core Text.
    private func styledRuby(_ make: @escaping (NSColor?) -> NSAttributedString) -> some View {
        OutlinedRubyText(make: make, strokeWidth: o.strokeWidth, strokeColor: o.strokeColor.nsColor)
            .compositingGroup()
            .shadow(color: o.shadowEnabled ? o.shadowColor.color : .clear, radius: o.shadowEnabled ? o.shadowRadius : 0, x: 0, y: 1)
    }
    #endif

    @ViewBuilder private var background: some View {
        if o.backgroundStyle == .box {
            let shape = RoundedRectangle(cornerRadius: o.cornerRadius, style: .continuous)
            ZStack {
                if o.backgroundBlur {
                    VisualEffectBackground().clipShape(shape)
                }
                shape.fill(o.backgroundColor.color)
            }
            .overlay {
                if o.borderWidth > 0 { shape.strokeBorder(o.borderColor.color, lineWidth: o.borderWidth) }
            }
        }
    }

    @ViewBuilder private var statusDot: some View {
        if o.showStatusIndicator, captions.status != .idle {
            HStack(spacing: 4) {
                StatusDot(status: captions.status, speaking: captions.isSpeaking)
                if o.showPrivacyIndicator {
                    Image(systemName: privacy.symbol)
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(privacy.leavesMac ? Color.orange : Color.white.opacity(0.45))
                        .help(privacy.summary)
                }
            }
            .padding(o.backgroundStyle == .box ? 7 : 0)
            .offset(x: o.backgroundStyle == .box ? 0 : -24)
        }
    }

    @ViewBuilder private var lagBadge: some View {
        if captions.status == .paused, captions.hasVisibleText {
            Label("Paused", systemImage: "pause.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(Color.gray.opacity(0.6)))
                .padding(6)
        } else if o.showLagIndicator, captions.status == .listening, captions.lag >= 2.5 {
            Text(String(format: "%.0f s behind", captions.lag))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(Color.orange.opacity(0.55)))
                .padding(6)
        }
    }
}

/// Text drawn several times around itself in the stroke color, then once on top in its own colors.
struct OutlinedText: View {
    let make: (Color?) -> Text
    let strokeWidth: Double
    let strokeColor: Color
    let lineSpacing: Double

    var body: some View {
        ZStack {
            if strokeWidth > 0 {
                let offsets = Self.offsets(strokeWidth: strokeWidth)
                ForEach(offsets.indices, id: \.self) { i in
                    make(strokeColor).lineSpacing(lineSpacing).offset(x: offsets[i].width, y: offsets[i].height)
                }
            }
            make(nil).lineSpacing(lineSpacing)
        }
    }

    /// Where the outline copies go around the text.
    static func offsets(strokeWidth: Double) -> [CGSize] {
        let steps = strokeWidth > 2 ? 16 : 8
        return (0..<steps).map { i in
            let angle = Double(i) / Double(steps) * 2 * .pi
            return CGSize(width: cos(angle) * strokeWidth, height: sin(angle) * strokeWidth)
        }
    }
}

struct StatusDot: View {
    let status: CaptionStore.Status
    let speaking: Bool
    @State private var pulse = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .scaleEffect(speaking && pulse ? 1.35 : 1)
            .opacity(speaking ? 1 : 0.75)
            .shadow(color: color.opacity(0.8), radius: speaking ? 4 : 0)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) { pulse = true }
            }
    }

    private var color: Color {
        switch status {
        case .error: return .red
        case .preparing: return .orange
        case .listening: return speaking ? Color(red: 1, green: 0.27, blue: 0.27) : .green
        case .idle: return .gray
        case .paused: return .yellow
        }
    }
}

#if os(macOS)
struct VisualEffectBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}
#else
struct VisualEffectBackground: UIViewRepresentable {
    func makeUIView(context: Context) -> UIVisualEffectView {
        UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
    }

    func updateUIView(_ uiView: UIVisualEffectView, context: Context) {}
}
#endif

/// Works out which part of a caption is visible when only the last N wrapped lines fit.
enum CaptionFitter {
    /// UTF-16 offset where the last `maxLines` lines of `text` begin when wrapped to `width` (0 if it all fits).
    static func tailStart(_ text: NSAttributedString, width: CGFloat, maxLines: Int) -> Int {
        let all = lines(text, width: width)
        guard maxLines > 0, all.count > maxLines else { return 0 }
        return all[all.count - maxLines].start
    }

    /// The wrapped lines of `text` at `width`: UTF-16 start offset and text of each.
    static func lines(_ text: NSAttributedString, width: CGFloat) -> [(start: Int, text: String)] {
        guard text.length > 0, width > 20 else { return text.length > 0 ? [(0, text.string)] : [] }
        let storage = NSTextStorage(attributedString: text)
        let layoutManager = NSLayoutManager()
        // A couple of points of slack so SwiftUI never wraps where TextKit didn't.
        let container = NSTextContainer(size: CGSize(width: width - 3, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: container)

        var lineStarts: [Int] = []
        var glyphIndex = 0
        while glyphIndex < layoutManager.numberOfGlyphs {
            var range = NSRange()
            layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: &range)
            lineStarts.append(layoutManager.characterIndexForGlyph(at: range.location))
            glyphIndex = max(NSMaxRange(range), glyphIndex + 1)
        }
        let string = text.string as NSString
        return lineStarts.enumerated().map { i, start in
            let end = i + 1 < lineStarts.count ? lineStarts[i + 1] : string.length
            return (start, string.substring(with: NSRange(location: start, length: max(0, end - start))))
        }
    }

    /// Bounds the text measured on every update during a long, pause-free monologue.
    static func recentTail(_ text: String, limit: Int = 1200) -> String {
        guard text.count > limit else { return text }
        let tail = text.suffix(limit)
        if let space = tail.firstIndex(where: { $0.isWhitespace }), tail.distance(from: tail.startIndex, to: space) < 40 {
            return String(tail[tail.index(after: space)...])
        }
        return String(tail)
    }
}
