//
//  StreamingCaptionView.swift
//  Oto
//
//  GPU-rendered live preview caption view for the expanded Liquid Glass Flow
//  Bar. Uses a single-pass, zero-flicker monotonic per-word opacity glide:
//  - Every genuinely new trailing word glides smoothly from soft translucent
//    ink (0.08 opacity) to crisp pure white (1.0 opacity) over 160 ms cubic
//    ease-out at display vsync in ONE single `CaptionPassView` — zero
//    Core Image filter overlays, zero subview churn, zero gamma handoff pop.
//  - Already-shown words NEVER re-animate on later partials, in-place word
//    corrections, or 3-line top-scroll shifts.
//  - Followed by a smoothly gliding, render-server blinking caret (`|`).
//
//  Bounded for arbitrarily long (1-hour+) speeches: measures only the trailing
//  character window (~360 chars) and slices to at most `maxLines` (3 lines) so
//  layout stays O(1) and the Flow Bar never grows past its height ceiling.
//

import AppKit
import QuartzCore

/// Result of laying out live preview text within bounded Liquid Glass
/// dimensions. Pure value, unit-tested in `FlowBarStreamingTests`.
nonisolated struct StreamingCaptionMetrics: Equatable, Sendable {
    /// Target Liquid Glass capsule width (pt).
    let pillWidth: CGFloat
    /// Target Liquid Glass capsule height (pt).
    let pillHeight: CGFloat
    /// Visible committed portion after 3-line tail windowing.
    let visibleCommitted: String
    /// Visible trailing portion after 3-line tail windowing.
    let visibleVolatile: String
    /// True when earlier text scrolled above the 3-line window.
    let didTruncateTop: Bool
    /// Number of laid-out lines (1...3).
    let lineCount: Int

    nonisolated static func == (lhs: StreamingCaptionMetrics, rhs: StreamingCaptionMetrics) -> Bool {
        lhs.pillWidth == rhs.pillWidth
            && lhs.pillHeight == rhs.pillHeight
            && lhs.visibleCommitted == rhs.visibleCommitted
            && lhs.visibleVolatile == rhs.visibleVolatile
            && lhs.didTruncateTop == rhs.didTruncateTop
            && lhs.lineCount == rhs.lineCount
    }
}

/// Pure TextKit layout + 3-line tail windowing for live preview captions.
enum StreamingCaptionLayout {
    nonisolated static let horizontalPadding: CGFloat = 18
    nonisolated static let verticalPadding: CGFloat = 12
    nonisolated static let minWidth: CGFloat = 176
    nonisolated static let maxWidth: CGFloat = 432
    nonisolated static let maxLines: Int = 3
    nonisolated static let maxCornerRadius: CGFloat = 22
    nonisolated static let lineSpacing: CGFloat = 3.5
    nonisolated static let caretWidth: CGFloat = 2.0
    nonisolated static let caretHeight: CGFloat = 15.0
    nonisolated static let caretLeadingGap: CGFloat = 3.5
    /// O(1) guard for 1-hour speeches: never feed more than the trailing 360
    /// characters into TextKit.
    nonisolated static let maxTailCharacters: Int = 360

    /// Reusable TextKit stack for `measure` — avoids allocating a storage,
    /// container, and layout manager on every live partial.
    @MainActor
    private static let measureScratch: (NSTextStorage, NSTextContainer, NSLayoutManager) = {
        let storage = NSTextStorage()
        let container = NSTextContainer(size: NSSize(width: 1, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        let layoutManager = NSLayoutManager()
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        return (storage, container, layoutManager)
    }()

    @MainActor
    static var font: NSFont { .systemFont(ofSize: 13.5, weight: .medium) }

    @MainActor
    static func paragraphStyle() -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        style.lineBreakMode = .byWordWrapping
        style.alignment = .left
        return style
    }

    /// Computes bounded pill size and the visible ≤3-line tail slice for the
    /// current committed + volatile transcript.
    @MainActor
    static func measure(
        committed: String,
        volatile: String
    ) -> StreamingCaptionMetrics {
        let rawCommitted = committed.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawVolatile = volatile.trimmingCharacters(in: .whitespacesAndNewlines)

        // O(1) tail slice on committed text so a 10,000-word speech lays out in microseconds.
        var didTruncateTop = false
        let workingCommitted: String
        if rawCommitted.count > maxTailCharacters {
            let cutStart = rawCommitted.index(rawCommitted.endIndex, offsetBy: -maxTailCharacters)
            if let nextSpace = rawCommitted[cutStart...].firstIndex(where: \.isWhitespace) {
                workingCommitted = String(rawCommitted[rawCommitted.index(after: nextSpace)...])
            } else {
                workingCommitted = String(rawCommitted[cutStart...])
            }
            didTruncateTop = true
        } else {
            workingCommitted = rawCommitted
        }

        let (combined, splitUTF16) = joinForDisplay(committed: workingCommitted, volatile: rawVolatile)
        guard !combined.isEmpty else {
            return StreamingCaptionMetrics(
                pillWidth: VisualizerMath.dictationWidth,
                pillHeight: VisualizerMath.pillHeight,
                visibleCommitted: "",
                visibleVolatile: "",
                didTruncateTop: false,
                lineCount: 0
            )
        }

        let maxTextWidth = maxWidth - horizontalPadding * 2
        let caretReserve = caretLeadingGap + caretWidth + 6
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .paragraphStyle: paragraphStyle(),
        ]

        // Reserve a small trailing non-breaking pad so the caret never collides
        // with the capsule's right inner edge.
        let measureString = combined + "\u{00A0}\u{00A0}"
        let (storage, container, layoutManager) = measureScratch
        storage.setAttributedString(NSAttributedString(string: measureString, attributes: attrs))
        container.size = NSSize(width: maxTextWidth, height: .greatestFiniteMagnitude)
        layoutManager.textContainerChangedGeometry(container)
        layoutManager.ensureLayout(for: container)

        var lineCharRanges: [NSRange] = []
        var lineUsedWidths: [CGFloat] = []
        var lineHeights: [CGFloat] = []
        let totalGlyphs = layoutManager.numberOfGlyphs
        var glyphIndex = 0
        while glyphIndex < totalGlyphs {
            var effectiveRange = NSRange()
            let usedRect = layoutManager.lineFragmentUsedRect(
                forGlyphAt: glyphIndex,
                effectiveRange: &effectiveRange
            )
            let charRange = layoutManager.characterRange(forGlyphRange: effectiveRange, actualGlyphRange: nil)
            lineCharRanges.append(charRange)
            lineUsedWidths.append(usedRect.width)
            lineHeights.append(usedRect.height)
            glyphIndex = NSMaxRange(effectiveRange)
        }

        let combinedUTF16Len = (combined as NSString).length
        var visibleCommitted = workingCommitted
        var visibleVolatile = rawVolatile
        var keptCount = lineCharRanges.count
        var measuredTextWidth: CGFloat = 0
        var measuredTextHeight: CGFloat = 0

        if lineCharRanges.count > maxLines {
            didTruncateTop = true
            let dropLines = lineCharRanges.count - maxLines
            let visibleStartUTF16 = min(lineCharRanges[dropLines].location, combinedUTF16Len)
            let nsCombined = combined as NSString

            if visibleStartUTF16 < splitUTF16 {
                let cLen = max(0, splitUTF16 - visibleStartUTF16)
                visibleCommitted = nsCombined
                    .substring(with: NSRange(location: visibleStartUTF16, length: cLen))
                    .trimmingCharacters(in: .whitespaces)
                visibleVolatile = rawVolatile
            } else {
                visibleCommitted = ""
                let vStart = min(visibleStartUTF16, combinedUTF16Len)
                visibleVolatile = nsCombined
                    .substring(from: vStart)
                    .trimmingCharacters(in: .whitespaces)
            }
            let tailWidths = lineUsedWidths.suffix(maxLines)
            let tailHeights = lineHeights.suffix(maxLines)
            measuredTextWidth = tailWidths.max() ?? maxTextWidth
            measuredTextHeight = tailHeights.reduce(0, +)
            keptCount = maxLines
        } else {
            measuredTextWidth = lineUsedWidths.max() ?? 0
            measuredTextHeight = lineHeights.reduce(0, +)
            keptCount = max(1, lineCharRanges.count)
        }

        let desiredWidth: CGFloat
        if keptCount == 1 {
            desiredWidth = ceil(measuredTextWidth + caretReserve) + horizontalPadding * 2
        } else {
            desiredWidth = max(
                ceil(measuredTextWidth + caretReserve * 0.5) + horizontalPadding * 2,
                maxWidth * 0.82
            )
        }
        let clampedWidth = min(maxWidth, max(minWidth, desiredWidth))
        let minCardHeight: CGFloat = 42
        let maxCardHeight: CGFloat = 88
        let clampedHeight = min(maxCardHeight, max(minCardHeight, ceil(measuredTextHeight) + verticalPadding * 2))

        return StreamingCaptionMetrics(
            pillWidth: clampedWidth,
            pillHeight: clampedHeight,
            visibleCommitted: visibleCommitted,
            visibleVolatile: visibleVolatile,
            didTruncateTop: didTruncateTop,
            lineCount: keptCount
        )
    }

    nonisolated static func joinForDisplay(committed: String, volatile: String) -> (combined: String, splitUTF16: Int) {
        if committed.isEmpty {
            return (volatile, 0)
        }
        if volatile.isEmpty {
            return (committed, (committed as NSString).length)
        }
        let needsSpace = !(committed.hasSuffix("\n")
            || volatile.hasPrefix("\n")
            || volatile.first.map({ ",.;:!?".contains($0) }) == true)
        let separator = needsSpace ? " " : ""
        let combined = committed + separator + volatile
        let split = (committed + separator as NSString).length
        return (combined, split)
    }
}

/// Pure monotonic per-word arrival tracker for smooth GPU focus-in reveals.
/// Guarantees that already-revealed words NEVER re-blur when later partials
/// arrive or when older lines scroll off the 3-line ceiling.
nonisolated struct StreamingWordRevealTracker: Sendable {
    struct WordSlice: Equatable, Sendable {
        let text: String
        let utf16Range: NSRange
    }

    struct Burst: Equatable, Sendable {
        let id: UInt64
        var wordRange: Range<Int>
        let startedAt: CFTimeInterval
        let duration: CFTimeInterval

        var expiresAt: CFTimeInterval { startedAt + duration }
    }

    static let revealDuration: CFTimeInterval = 0.16
    /// Cap initial burst count when a long pre-existing sentence renders all at
    /// once so only the trailing words glide into focus.
    static let maxInitialBurstWords: Int = 3
    /// Starting alpha for newly arrived words (smoothly eases to 1.0).
    static let startAlpha: CGFloat = 0.08

    private(set) var currentText: String = ""
    private(set) var words: [WordSlice] = []
    private(set) var bursts: [Burst] = []
    private var nextID: UInt64 = 1

    mutating func reset() {
        currentText = ""
        words = []
        bursts = []
    }

    @discardableResult
    mutating func pruneExpired(at now: CFTimeInterval) -> Bool {
        let before = bursts.count
        bursts.removeAll { now >= $0.expiresAt }
        return bursts.count != before
    }

    /// Updates the tracker with the latest visible text and returns any newly
    /// created reveal burst (for genuinely new/revised trailing words).
    @discardableResult
    mutating func update(
        text: String,
        now: CFTimeInterval,
        reduceMotion: Bool
    ) -> Burst? {
        pruneExpired(at: now)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            reset()
            return nil
        }

        if reduceMotion {
            currentText = trimmed
            words = Self.tokenize(trimmed)
            bursts = []
            return nil
        }

        if trimmed == currentText {
            return nil
        }

        let newWords = Self.tokenize(trimmed)
        let (shift, matchedCount) = Self.alignOverlap(previous: words.map(\.text), current: newWords.map(\.text))

        // Preserve any still-animating bursts inside the surviving matched prefix
        // (shifted if older lines scrolled off the top of the 3-line window).
        var carried: [Burst] = []
        for burst in bursts {
            let shiftedLower = burst.wordRange.lowerBound - shift
            let shiftedUpper = burst.wordRange.upperBound - shift
            let clampedLower = max(0, shiftedLower)
            let clampedUpper = min(matchedCount, shiftedUpper)
            if clampedLower < clampedUpper, now < burst.expiresAt {
                carried.append(Burst(
                    id: burst.id,
                    wordRange: clampedLower..<clampedUpper,
                    startedAt: burst.startedAt,
                    duration: burst.duration
                ))
            }
        }

        var created: Burst?
        if matchedCount < newWords.count {
            let revealStart: Int
            if words.isEmpty && newWords.count > Self.maxInitialBurstWords {
                revealStart = newWords.count - Self.maxInitialBurstWords
            } else {
                revealStart = matchedCount
            }
            let burst = Burst(
                id: nextID,
                wordRange: revealStart..<newWords.count,
                startedAt: now,
                duration: Self.revealDuration
            )
            nextID &+= 1
            carried.append(burst)
            created = burst
        }

        currentText = trimmed
        words = newWords
        bursts = carried
        return created
    }

    /// UTF-16 ranges of words currently settled (sharp white, zero blur).
    func settledUTF16Ranges() -> [NSRange] {
        guard !words.isEmpty else { return [] }
        var animating = Set<Int>()
        for burst in bursts {
            for idx in burst.wordRange {
                animating.insert(idx)
            }
        }
        return words.indices.compactMap { animating.contains($0) ? nil : words[$0].utf16Range }
    }

    /// UTF-16 ranges for a single in-flight burst.
    func utf16Ranges(for burst: Burst) -> [NSRange] {
        burst.wordRange.compactMap { idx in
            words.indices.contains(idx) ? words[idx].utf16Range : nil
        }
    }

    /// Text of settled words (for headless test assertions).
    var settledText: String {
        guard !words.isEmpty else { return "" }
        var animating = Set<Int>()
        for burst in bursts {
            for idx in burst.wordRange { animating.insert(idx) }
        }
        return words.indices
            .filter { !animating.contains($0) }
            .map { words[$0].text }
            .joined(separator: " ")
    }

    /// Text of words currently animating into focus (for headless test assertions).
    var revealingText: String {
        guard !words.isEmpty, !bursts.isEmpty else { return "" }
        var animating = Set<Int>()
        for burst in bursts {
            for idx in burst.wordRange { animating.insert(idx) }
        }
        return words.indices
            .filter { animating.contains($0) }
            .map { words[$0].text }
            .joined(separator: " ")
    }

    /// Smooth cubic ease-out opacity for word at `index` at media time `now`.
    /// Settled words return `1.0`; newly arrived words glide `0.08 -> 1.0`.
    func wordAlpha(at index: Int, now: CFTimeInterval) -> CGFloat {
        for burst in bursts where burst.wordRange.contains(index) {
            let progress = max(0, min(1, (now - burst.startedAt) / burst.duration))
            let eased = 1 - pow(1 - progress, 3)
            return Self.startAlpha + (1.0 - Self.startAlpha) * CGFloat(eased)
        }
        return 1.0
    }

    // MARK: - Overlap alignment & tokenization

    /// Finds the overlap between `previous` and `current` words, handling:
    /// - Normal appends and in-place corrections (`shift == 0`): keeps EVERY
    ///   already-visible word index (`0 ..< min(previous.count, current.count)`)
    ///   settled so editing an earlier word never flashes or re-animates the tail.
    /// - 3-line top-scroll shifts (`shift > 0`): preserves all scrolled-up words
    ///   settled and animates only genuinely newly revealed trailing words.
    static func alignOverlap(previous: [String], current: [String]) -> (shift: Int, matchedCount: Int) {
        guard !previous.isEmpty, !current.isEmpty else { return (0, 0) }

        let directLimit = min(previous.count, current.count)
        let firstMatches = LiveTranscriptStabilizer.wordsMatch(previous[0], current[0])
        var directMatches = 0
        for i in 0..<directLimit where LiveTranscriptStabilizer.wordsMatch(previous[i], current[i]) {
            directMatches += 1
        }
        if firstMatches || directMatches >= 2 {
            return (0, directLimit)
        }

        // Scroll path: line 1 rolled off the top of the 3-line window. Find the
        // earliest shift where at least 2 consecutive normalized words align.
        guard previous.count >= 2, current.count >= 2 else { return (0, 0) }
        for shift in 1..<(previous.count - 1) {
            guard LiveTranscriptStabilizer.wordsMatch(previous[shift], current[0]) else { continue }
            var matched = 0
            let limit = min(previous.count - shift, current.count)
            while matched < limit
                && LiveTranscriptStabilizer.wordsMatch(previous[shift + matched], current[matched])
            {
                matched += 1
            }
            if matched >= 2 {
                return (shift, limit)
            }
        }
        return (0, 0)
    }

    static func tokenize(_ text: String) -> [WordSlice] {
        var slices: [WordSlice] = []
        let ns = text as NSString
        var idx = text.startIndex
        while idx < text.endIndex {
            while idx < text.endIndex, text[idx].isWhitespace {
                idx = text.index(after: idx)
            }
            guard idx < text.endIndex else { break }
            let start = idx
            while idx < text.endIndex, !text[idx].isWhitespace {
                idx = text.index(after: idx)
            }
            let word = String(text[start..<idx])
            let nsRange = NSRange(start..<idx, in: text)
            if nsRange.location + nsRange.length <= ns.length {
                slices.append(WordSlice(text: word, utf16Range: nsRange))
            }
        }
        return slices
    }
}

/// Crisp, single-purpose TextKit drawing view for one pass (settled white text
/// or one smoothly focusing reveal burst). Mouse-transparent so press-drag
/// passes straight through to `PillContentView`.
@MainActor
private final class CaptionPassView: NSView {
    var attributedText = NSAttributedString() {
        didSet {
            guard !attributedText.isEqual(to: oldValue) else { return }
            needsDisplay = true
        }
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard attributedText.length > 0 else { return }
        attributedText.draw(
            with: bounds,
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
    }
}

/// Weak trampoline for `StreamingCaptionView`'s demand-only reveal display link.
@MainActor
private final class WeakCaptionLinkTarget: NSObject {
    weak var owner: StreamingCaptionView?

    init(owner: StreamingCaptionView) {
        self.owner = owner
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let owner else {
            link.invalidate()
            return
        }
        owner.stepReveal(link)
    }
}

/// Self-contained Liquid Glass live preview caption surface:
/// - Single `CaptionPassView` drawing settled words at crisp 1.0 white and
///   genuinely new trailing words smoothly easing `0.08 -> 1.0` opacity at
///   display vsync (zero Core Image filter overlays, zero layer handoff pop).
/// - Smoothly gliding, render-server blinking caret (`|`) after the final glyph.
/// - Demand-only `CADisplayLink`: runs ONLY during the 160 ms fade-in / caret
///   glide window and invalidates automatically to 0% idle CPU once settled.
@MainActor
final class StreamingCaptionView: NSView {
    private let captionView = CaptionPassView()
    /// Reusable TextKit stack for caret geometry (avoids per-render allocs).
    private let caretStorage = NSTextStorage()
    private let caretContainer: NSTextContainer = {
        let c = NSTextContainer(size: NSSize(width: 1, height: 200))
        c.lineFragmentPadding = 0
        return c
    }()
    private lazy var caretLayout: NSLayoutManager = {
        let lm = NSLayoutManager()
        lm.addTextContainer(caretContainer)
        caretStorage.addLayoutManager(lm)
        return lm
    }()
    private let caretLayer = CALayer()
    private let topFadeMask = CAGradientLayer()

    private var tracker = StreamingWordRevealTracker()
    private var lastTruncatedTop = false
    private var lastReduceMotion = false
    private var isCaretBlinking = false
    private var lastLayoutWidth: CGFloat = 0

    private var revealLink: CADisplayLink?
    private var lastTickTimestamp: CFTimeInterval = 0
    private var hasCaretPosition = false
    private var currentCaretPosition: CGPoint = .zero
    private var targetCaretPosition: CGPoint = .zero
    private var lastPaintedHadBursts = false

    private nonisolated static let caretBlinkKey = "oto.stream.caret.blink"

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.backgroundColor = NSColor.clear.cgColor

        captionView.wantsLayer = true
        captionView.layer?.backgroundColor = NSColor.clear.cgColor
        addSubview(captionView)

        // Crisp rounded blinking caret (`|`) animated on the render server.
        caretLayer.bounds = CGRect(
            x: 0,
            y: 0,
            width: StreamingCaptionLayout.caretWidth,
            height: StreamingCaptionLayout.caretHeight
        )
        caretLayer.cornerRadius = StreamingCaptionLayout.caretWidth / 2
        caretLayer.backgroundColor = NSColor.white.withAlphaComponent(0.92).cgColor
        caretLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer?.addSublayer(caretLayer)

        // Subtle top fade mask used only when older lines scroll above the 3-line cap.
        topFadeMask.colors = [
            NSColor(white: 1, alpha: 0.28).cgColor,
            NSColor.white.cgColor,
            NSColor.white.cgColor,
        ]
        topFadeMask.locations = [0.0, 0.22, 1.0]
        topFadeMask.startPoint = CGPoint(x: 0.5, y: 0.0)
        topFadeMask.endPoint = CGPoint(x: 0.5, y: 1.0)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("StreamingCaptionView has no nib")
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            stopRevealLink()
        }
    }

    func update(
        committed: String,
        volatile: String,
        didTruncateTop: Bool,
        reduceMotion: Bool
    ) {
        let (combined, _) = StreamingCaptionLayout.joinForDisplay(
            committed: committed,
            volatile: volatile
        )
        let now = CACurrentMediaTime()
        let previousText = tracker.currentText
        let reduceChanged = reduceMotion != lastReduceMotion
        lastReduceMotion = reduceMotion
        lastTruncatedTop = didTruncateTop

        let newBurst = tracker.update(text: combined, now: now, reduceMotion: reduceMotion)
        let textChanged = tracker.currentText != previousText
        let widthChanged = abs(bounds.width - lastLayoutWidth) > 0.5

        if textChanged || reduceChanged || widthChanged || newBurst != nil {
            paintCaption(at: now)
        }

        updateTopFadeMask()
        updateCaretMotion(reduceMotion: reduceMotion, resetBright: textChanged)
        if textChanged || widthChanged || reduceChanged {
            updateCaretTarget(reduceMotion: reduceMotion)
        }

        if reduceMotion {
            stopRevealLink()
        } else {
            syncRevealLinkIfNeeded()
        }
    }

    func stopAnimations() {
        stopRevealLink()
        caretLayer.removeAnimation(forKey: Self.caretBlinkKey)
        isCaretBlinking = false
        hasCaretPosition = false
        lastPaintedHadBursts = false
        tracker.reset()
        captionView.attributedText = NSAttributedString()
    }

    override func layout() {
        super.layout()
        let textRect = bounds
        if captionView.frame != textRect { captionView.frame = textRect }
        if abs(bounds.width - lastLayoutWidth) > 0.5 {
            lastLayoutWidth = bounds.width
            paintCaption(at: CACurrentMediaTime())
            updateCaretTarget(reduceMotion: lastReduceMotion)
        }
        updateTopFadeMask()
    }

    // MARK: - Demand-only 120 Hz single-pass reveal & caret glide

    private func syncRevealLinkIfNeeded() {
        let caretMoving = hasCaretPosition
            && !caretLayer.isHidden
            && abs(targetCaretPosition.x - currentCaretPosition.x) > 0.25
        let needsFrames = !tracker.bursts.isEmpty || caretMoving
        guard needsFrames, window != nil else {
            if !needsFrames { stopRevealLink() }
            return
        }
        guard revealLink == nil else { return }
        lastTickTimestamp = CACurrentMediaTime()
        let target = WeakCaptionLinkTarget(owner: self)
        let link = displayLink(target: target, selector: #selector(WeakCaptionLinkTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        revealLink = link
    }

    private func stopRevealLink() {
        revealLink?.invalidate()
        revealLink = nil
        lastTickTimestamp = 0
    }

    fileprivate func stepReveal(_ link: CADisplayLink) {
        let now = link.timestamp
        let dt = lastTickTimestamp > 0 ? min(1.0 / 30.0, max(0.0, now - lastTickTimestamp)) : (1.0 / 60.0)
        lastTickTimestamp = now

        let hadBursts = !tracker.bursts.isEmpty
        _ = tracker.pruneExpired(at: now)
        if hadBursts || lastPaintedHadBursts {
            paintCaption(at: now)
        }

        var caretStillMoving = false
        if hasCaretPosition && !caretLayer.isHidden {
            let dx = targetCaretPosition.x - currentCaretPosition.x
            if abs(dx) > 0.25 {
                let factor = CGFloat(1.0 - exp(-dt * 28.0))
                currentCaretPosition.x += dx * factor
                currentCaretPosition.y = targetCaretPosition.y
                applyCaretPosition(currentCaretPosition)
                caretStillMoving = abs(targetCaretPosition.x - currentCaretPosition.x) > 0.25
            } else if currentCaretPosition != targetCaretPosition {
                currentCaretPosition = targetCaretPosition
                applyCaretPosition(currentCaretPosition)
            }
        }

        if tracker.bursts.isEmpty && !caretStillMoving {
            stopRevealLink()
        }
    }

    private func paintCaption(at now: CFTimeInterval) {
        lastLayoutWidth = bounds.width
        let combined = tracker.currentText
        guard !combined.isEmpty else {
            lastPaintedHadBursts = false
            captionView.attributedText = NSAttributedString()
            return
        }

        let font = StreamingCaptionLayout.font
        let style = StreamingCaptionLayout.paragraphStyle()
        let attr = NSMutableAttributedString(string: combined, attributes: [
            .font: font,
            .paragraphStyle: style,
            .foregroundColor: NSColor.white,
        ])

        if !lastReduceMotion, !tracker.bursts.isEmpty {
            for burst in tracker.bursts {
                let progress = max(0, min(1, (now - burst.startedAt) / burst.duration))
                let eased = 1 - pow(1 - progress, 3)
                let alpha = StreamingWordRevealTracker.startAlpha
                    + (1.0 - StreamingWordRevealTracker.startAlpha) * CGFloat(eased)
                let color = NSColor.white.withAlphaComponent(alpha)
                for range in tracker.utf16Ranges(for: burst) {
                    attr.addAttribute(.foregroundColor, value: color, range: range)
                }
            }
            lastPaintedHadBursts = true
        } else {
            lastPaintedHadBursts = false
        }

        captionView.attributedText = attr
    }

    private func updateCaretTarget(reduceMotion: Bool) {
        let combined = tracker.currentText
        guard !combined.isEmpty, bounds.width > 0 else {
            caretLayer.isHidden = true
            hasCaretPosition = false
            return
        }
        caretLayer.isHidden = false

        let attrs: [NSAttributedString.Key: Any] = [
            .font: StreamingCaptionLayout.font,
            .paragraphStyle: StreamingCaptionLayout.paragraphStyle(),
        ]
        let layoutManager = caretLayout
        let container = caretContainer
        let storage = caretStorage
        storage.setAttributedString(NSAttributedString(string: combined, attributes: attrs))
        container.size = NSSize(width: bounds.width, height: max(bounds.height, 200))
        layoutManager.textContainerChangedGeometry(container)
        layoutManager.ensureLayout(for: container)

        let glyphCount = layoutManager.numberOfGlyphs
        guard glyphCount > 0 else {
            caretLayer.isHidden = true
            hasCaretPosition = false
            return
        }
        let lastGlyph = glyphCount - 1
        let glyphRect = layoutManager.boundingRect(
            forGlyphRange: NSRange(location: lastGlyph, length: 1),
            in: container
        )
        let lineRect = layoutManager.lineFragmentRect(forGlyphAt: lastGlyph, effectiveRange: nil)

        let halfW = StreamingCaptionLayout.caretWidth / 2
        let rawX = glyphRect.maxX + StreamingCaptionLayout.caretLeadingGap + halfW
        let clampedX = min(bounds.width - halfW, rawX)
        let target = CGPoint(x: clampedX, y: lineRect.midY)

        targetCaretPosition = target
        let lineWrapped = hasCaretPosition && abs(target.y - currentCaretPosition.y) > 4
        if !hasCaretPosition || reduceMotion || lineWrapped || window == nil {
            hasCaretPosition = true
            currentCaretPosition = target
            applyCaretPosition(target)
        }
    }

    private func applyCaretPosition(_ point: CGPoint) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        caretLayer.position = point
        CATransaction.commit()
    }

    private func updateTopFadeMask() {
        if lastTruncatedTop, bounds.height > 44 {
            let targetFrame = bounds.insetBy(dx: -8, dy: -4)
            let needsMask = layer?.mask !== topFadeMask
            let needsFrame = topFadeMask.frame != targetFrame
            guard needsMask || needsFrame else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if needsFrame { topFadeMask.frame = targetFrame }
            if needsMask { layer?.mask = topFadeMask }
            CATransaction.commit()
        } else if layer?.mask != nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.mask = nil
            CATransaction.commit()
        }
    }

    private func updateCaretMotion(reduceMotion: Bool, resetBright: Bool) {
        if reduceMotion {
            caretLayer.removeAnimation(forKey: Self.caretBlinkKey)
            isCaretBlinking = false
            caretLayer.opacity = 0.85
            return
        }
        // Hold bright while text actively arrives, then smoothly pulse on the
        // render server (native macOS text-caret rhythm).
        if isCaretBlinking && !resetBright { return }
        caretLayer.removeAnimation(forKey: Self.caretBlinkKey)
        let anim = CAKeyframeAnimation(keyPath: "opacity")
        anim.values = [1.0, 1.0, 0.12, 0.12, 1.0]
        anim.keyTimes = [0.0, 0.42, 0.56, 0.86, 1.0]
        anim.duration = 0.95
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        caretLayer.opacity = 1.0
        caretLayer.add(anim, forKey: Self.caretBlinkKey)
        isCaretBlinking = true
    }

    // MARK: - Test hooks

    var visibleCommittedText: String { tracker.settledText }
    var visibleVolatileText: String { tracker.revealingText }
    /// True while newly arrived words are actively gliding in (always false
    /// under Reduce Motion).
    var revealAnimating: Bool {
        !lastReduceMotion && !tracker.bursts.isEmpty
    }
    var caretVisible: Bool { !caretLayer.isHidden }
    var caretAnimating: Bool { caretLayer.animation(forKey: Self.caretBlinkKey) != nil }
}
