//
//  StreamingCaptionView.swift
//  Oto
//
//  GPU-rendered live preview caption view for the expanded Liquid Glass Flow
//  Bar. Uses a monotonic per-word focus-in reveal:
//  - Every genuinely new word glides smoothly from soft frosted blur (3.5 pt,
//    0.35 opacity) to razor-sharp white (0 pt, 1.0 opacity) over 220 ms
//    ease-out directly on the Core Animation render server.
//  - Once a word has entered, it NEVER re-blurs on subsequent partial updates
//    or when older lines scroll off the 3-line top ceiling (zero flicker).
//  - Followed by a crisp render-server blinking caret (`|`).
//
//  Bounded for arbitrarily long (1-hour+) speeches: measures only the trailing
//  character window (~360 chars) and slices to at most `maxLines` (3 lines) so
//  layout stays O(1) and the Flow Bar never grows past its height ceiling.
//

import AppKit
import CoreImage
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
        let storage = NSTextStorage(string: measureString, attributes: attrs)
        let container = NSTextContainer(size: NSSize(width: maxTextWidth, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        let layoutManager = NSLayoutManager()
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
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

    static let revealDuration: CFTimeInterval = 0.22
    /// Cap initial burst count when a long pre-existing sentence renders all at
    /// once so only the trailing words glide into focus.
    static let maxInitialBurstWords: Int = 3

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

    // MARK: - Overlap alignment & tokenization

    /// Finds the overlap between `previous` and `current` words, handling both
    /// normal appends (`shift == 0`) and 3-line top-scroll shifts (`shift > 0`)
    /// so scrolling lines never re-blur.
    static func alignOverlap(previous: [String], current: [String]) -> (shift: Int, matchedCount: Int) {
        guard !previous.isEmpty, !current.isEmpty else { return (0, 0) }

        // Fast path: unchanged start of visible window (`shift == 0`).
        var prefixMatch = 0
        let directLimit = min(previous.count, current.count)
        while prefixMatch < directLimit && previous[prefixMatch] == current[prefixMatch] {
            prefixMatch += 1
        }
        if prefixMatch > 0 {
            return (0, prefixMatch)
        }

        // Scroll path: line 1 rolled off the top of the 3-line window. Find the
        // earliest shift where at least 2 consecutive words match `current`'s start.
        guard previous.count >= 2, current.count >= 2 else { return (0, 0) }
        for shift in 1..<(previous.count - 1) {
            guard previous[shift] == current[0] else { continue }
            var matched = 0
            let limit = min(previous.count - shift, current.count)
            while matched < limit && previous[shift + matched] == current[matched] {
                matched += 1
            }
            if matched >= 2 {
                return (shift, matched)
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
        didSet { needsDisplay = true }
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

/// Self-contained Liquid Glass live preview caption surface:
/// - Sharp settled white text (`settledView`, zero Core Image filters)
/// - Per-word smooth GPU focus-in overlays (`3.5 pt blur, 0.35 opacity` ->
///   `0 pt blur, 1.0 opacity` over `220 ms` ease-out, never re-blurring)
/// - Crisp render-server blinking caret (`|`) right after the final glyph.
@MainActor
final class StreamingCaptionView: NSView {
    private let settledView = CaptionPassView()
    private var burstViews: [UInt64: CaptionPassView] = [:]
    private let caretLayer = CALayer()
    private let topFadeMask = CAGradientLayer()

    private var tracker = StreamingWordRevealTracker()
    private var lastTruncatedTop = false
    private var lastReduceMotion = false
    private var isCaretBlinking = false
    private var lastLayoutWidth: CGFloat = 0
    private var pruneTask: Task<Void, Never>?

    private nonisolated static let startBlurRadius: CGFloat = 3.5
    private nonisolated static let startOpacity: Float = 0.35
    private nonisolated static let focusFilterName = "otoFocusBlur"
    private nonisolated static let focusBlurAnimKey = "oto.stream.focus.blur"
    private nonisolated static let focusOpacityAnimKey = "oto.stream.focus.opacity"
    private nonisolated static let caretBlinkKey = "oto.stream.caret.blink"

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.backgroundColor = NSColor.clear.cgColor

        settledView.wantsLayer = true
        settledView.layer?.backgroundColor = NSColor.clear.cgColor
        addSubview(settledView)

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
            syncBurstViews(newlyCreated: newBurst)
            rebuildAttributedPasses()
            scheduleNextPrune(now: now)
        }

        updateTopFadeMask()
        updateCaretMotion(reduceMotion: reduceMotion, resetBright: textChanged)
        positionCaret()
    }

    func stopAnimations() {
        pruneTask?.cancel()
        pruneTask = nil
        caretLayer.removeAnimation(forKey: Self.caretBlinkKey)
        isCaretBlinking = false
        for (_, view) in burstViews {
            view.layer?.removeAllAnimations()
            view.removeFromSuperview()
        }
        burstViews.removeAll()
        tracker.reset()
        settledView.attributedText = NSAttributedString()
    }

    override func layout() {
        super.layout()
        let textRect = bounds
        if settledView.frame != textRect { settledView.frame = textRect }
        for (_, view) in burstViews where view.frame != textRect {
            view.frame = textRect
        }
        if abs(bounds.width - lastLayoutWidth) > 0.5 {
            lastLayoutWidth = bounds.width
            rebuildAttributedPasses()
        }
        updateTopFadeMask()
        positionCaret()
    }

    // MARK: - Per-word GPU reveal passes

    private func syncBurstViews(newlyCreated: StreamingWordRevealTracker.Burst?) {
        let activeIDs = Set(tracker.bursts.map(\.id))
        for (id, view) in burstViews where !activeIDs.contains(id) {
            view.layer?.removeAllAnimations()
            view.removeFromSuperview()
            burstViews.removeValue(forKey: id)
        }

        guard let created = newlyCreated, burstViews[created.id] == nil else { return }
        let overlay = CaptionPassView(frame: bounds)
        overlay.wantsLayer = true
        overlay.layerUsesCoreImageFilters = true
        overlay.layer?.backgroundColor = NSColor.clear.cgColor
        overlay.layer?.masksToBounds = false

        // Model layer sits at the final crisp state (0 pt blur, 1.0 opacity) so
        // removing the overlay at completion is pixel-identical to `settledView`.
        if let blur = CIFilter(name: "CIGaussianBlur") {
            blur.name = Self.focusFilterName
            blur.setValue(0.0, forKey: kCIInputRadiusKey)
            overlay.layer?.filters = [blur]
        }
        overlay.layer?.opacity = 1.0
        addSubview(overlay)

        let easeOut = CAMediaTimingFunction(name: .easeOut)
        let blurAnim = CABasicAnimation(keyPath: "filters.\(Self.focusFilterName).inputRadius")
        blurAnim.fromValue = Self.startBlurRadius
        blurAnim.toValue = 0.0
        blurAnim.duration = created.duration
        blurAnim.timingFunction = easeOut
        overlay.layer?.add(blurAnim, forKey: Self.focusBlurAnimKey)

        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = Self.startOpacity
        opacityAnim.toValue = 1.0
        opacityAnim.duration = created.duration
        opacityAnim.timingFunction = easeOut
        overlay.layer?.add(opacityAnim, forKey: Self.focusOpacityAnimKey)

        burstViews[created.id] = overlay
    }

    private func scheduleNextPrune(now: CFTimeInterval) {
        pruneTask?.cancel()
        guard let earliest = tracker.bursts.map(\.expiresAt).min() else {
            pruneTask = nil
            return
        }
        let remaining = max(0.01, earliest - now)
        let nanos = Int64((remaining * 1_000_000_000).rounded())
        pruneTask = Task { [weak self] in
            try? await Task.sleep(for: .nanoseconds(nanos))
            guard !Task.isCancelled, let self else { return }
            let t = CACurrentMediaTime()
            if self.tracker.pruneExpired(at: t) {
                self.syncBurstViews(newlyCreated: nil)
                self.rebuildAttributedPasses()
            }
            self.scheduleNextPrune(now: t)
        }
    }

    private func rebuildAttributedPasses() {
        lastLayoutWidth = bounds.width
        let combined = tracker.currentText
        guard !combined.isEmpty else {
            settledView.attributedText = NSAttributedString()
            for (_, view) in burstViews {
                view.attributedText = NSAttributedString()
            }
            return
        }

        let font = StreamingCaptionLayout.font
        let style = StreamingCaptionLayout.paragraphStyle()

        func makePass(visibleRanges: [NSRange]) -> NSAttributedString {
            let attr = NSMutableAttributedString(string: combined, attributes: [
                .font: font,
                .paragraphStyle: style,
                .foregroundColor: NSColor.clear,
            ])
            for range in visibleRanges {
                attr.addAttribute(.foregroundColor, value: NSColor.white, range: range)
            }
            return attr
        }

        settledView.attributedText = makePass(visibleRanges: tracker.settledUTF16Ranges())
        for burst in tracker.bursts {
            if let overlay = burstViews[burst.id] {
                overlay.attributedText = makePass(visibleRanges: tracker.utf16Ranges(for: burst))
            }
        }
    }

    private func positionCaret() {
        let combined = tracker.currentText
        guard !combined.isEmpty, bounds.width > 0 else {
            caretLayer.isHidden = true
            return
        }
        caretLayer.isHidden = false

        let attrs: [NSAttributedString.Key: Any] = [
            .font: StreamingCaptionLayout.font,
            .paragraphStyle: StreamingCaptionLayout.paragraphStyle(),
        ]
        let storage = NSTextStorage(string: combined, attributes: attrs)
        let container = NSTextContainer(size: NSSize(width: bounds.width, height: max(bounds.height, 200)))
        container.lineFragmentPadding = 0
        let layoutManager = NSLayoutManager()
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: container)

        let glyphCount = layoutManager.numberOfGlyphs
        guard glyphCount > 0 else {
            caretLayer.isHidden = true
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
        let centerY = lineRect.midY

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        caretLayer.position = CGPoint(x: clampedX, y: centerY)
        CATransaction.commit()
    }

    private func updateTopFadeMask() {
        if lastTruncatedTop, bounds.height > 44 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            topFadeMask.frame = bounds.insetBy(dx: -8, dy: -4)
            layer?.mask = topFadeMask
            CATransaction.commit()
        } else if layer?.mask != nil {
            layer?.mask = nil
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
    var volatileBlurEnabled: Bool {
        burstViews.values.contains { !($0.layer?.filters?.isEmpty ?? true) }
    }
    var caretVisible: Bool { !caretLayer.isHidden }
    var caretAnimating: Bool { caretLayer.animation(forKey: Self.caretBlinkKey) != nil }
}
