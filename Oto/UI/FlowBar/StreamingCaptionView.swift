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

    /// Memoized last layout result so repeated polls with unchanged text skip
    /// TextKit entirely.
    @MainActor
    private static var lastMeasureCache: (committed: String, volatile: String, metrics: StreamingCaptionMetrics)?

    @MainActor
    static var font: NSFont { .systemFont(ofSize: 13.5, weight: .medium) }

    /// Fast O(1) first-strong-bidi detection for RTL scripts (Hebrew, Arabic,
    /// Syriac, Thaana, NKo, presentation forms).
    nonisolated static func isRTL(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            // Strong RTL blocks
            if (0x0590...0x08FF).contains(v)
                || (0xFB1D...0xFDFF).contains(v)
                || (0xFE70...0xFEFF).contains(v)
                || (0x10800...0x10FFF).contains(v)
                || (0x1E800...0x1EFFF).contains(v)
            {
                return true
            }
            // Strong LTR blocks (Basic Latin letters, Latin Extended, Greek,
            // Cyrillic, CJK, Hangul, Kana, Thai, Devanagari, etc.)
            if (0x0041...0x005A).contains(v)
                || (0x0061...0x007A).contains(v)
                || (0x00C0...0x02AF).contains(v)
                || (0x0370...0x052F).contains(v)
                || (0x0900...0x1FFF).contains(v)
                || (0x3040...0x30FF).contains(v)
                || (0x3400...0x9FFF).contains(v)
                || (0xAC00...0xD7AF).contains(v)
                || (0xF900...0xFAFF).contains(v)
            {
                return false
            }
        }
        return false
    }

    @MainActor
    static func paragraphStyle(for text: String = "") -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        style.lineBreakMode = .byWordWrapping
        style.alignment = .natural
        style.baseWritingDirection = text.isEmpty ? .natural : (isRTL(text) ? .rightToLeft : .leftToRight)
        return style
    }

    /// Computes bounded pill size and the visible ≤3-line tail slice for the
    /// current committed + volatile transcript.
    @MainActor
    static func measure(
        committed: String,
        volatile: String
    ) -> StreamingCaptionMetrics {
        if let cached = lastMeasureCache,
           cached.committed == committed,
           cached.volatile == volatile
        {
            return cached.metrics
        }

        let rawCommitted = committed.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawVolatile = volatile.trimmingCharacters(in: .whitespacesAndNewlines)

        // O(1) tail slice on volatile & committed text so a 10,000-word speech
        // or runaway volatile partial lays out in microseconds.
        var didTruncateTop = false
        let workingCommitted: String
        let workingVolatile: String
        if rawVolatile.count > maxTailCharacters {
            workingCommitted = ""
            workingVolatile = Self.tailSlice(rawVolatile)
            didTruncateTop = true
        } else {
            workingVolatile = rawVolatile
            if rawCommitted.count > maxTailCharacters {
                workingCommitted = Self.tailSlice(rawCommitted)
                didTruncateTop = true
            } else {
                workingCommitted = rawCommitted
            }
        }

        let (combined, splitUTF16) = joinForDisplay(committed: workingCommitted, volatile: workingVolatile)
        guard !combined.isEmpty else {
            let empty = StreamingCaptionMetrics(
                pillWidth: VisualizerMath.dictationWidth,
                pillHeight: VisualizerMath.pillHeight,
                visibleCommitted: "",
                visibleVolatile: "",
                didTruncateTop: false,
                lineCount: 0
            )
            lastMeasureCache = (committed, volatile, empty)
            return empty
        }

        let maxTextWidth = maxWidth - horizontalPadding * 2
        let caretReserve = caretLeadingGap + caretWidth + 6
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .paragraphStyle: paragraphStyle(for: combined),
        ]

        // Reserve a small trailing non-breaking pad so the caret never collides
        // with the capsule's trailing inner edge.
        let measureString = combined + "\u{00A0}\u{00A0}"
        let (storage, container, layoutManager) = measureScratch
        storage.setAttributedString(NSAttributedString(string: measureString, attributes: attrs))
        container.size = NSSize(width: maxTextWidth, height: .greatestFiniteMagnitude)
        layoutManager.textContainerChangedGeometry(container)
        layoutManager.ensureLayout(for: container)

        let combinedUTF16Len = (combined as NSString).length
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
            if charRange.location < combinedUTF16Len || lineCharRanges.isEmpty {
                lineCharRanges.append(charRange)
                lineUsedWidths.append(usedRect.width)
                lineHeights.append(usedRect.height)
            }
            glyphIndex = NSMaxRange(effectiveRange)
        }

        var visibleCommitted = workingCommitted
        var visibleVolatile = workingVolatile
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
                visibleVolatile = workingVolatile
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

        let metrics = StreamingCaptionMetrics(
            pillWidth: clampedWidth,
            pillHeight: clampedHeight,
            visibleCommitted: visibleCommitted,
            visibleVolatile: visibleVolatile,
            didTruncateTop: didTruncateTop,
            lineCount: keptCount
        )
        lastMeasureCache = (committed, volatile, metrics)
        return metrics
    }

    nonisolated private static func tailSlice(_ text: String) -> String {
        let cutStart = text.index(text.endIndex, offsetBy: -maxTailCharacters)
        if CohereStreamingStabilizer.isSpaceless(text[cutStart]) {
            return String(text[cutStart...])
        } else if let nextSpace = text[cutStart...].firstIndex(where: \.isWhitespace) {
            return String(text[text.index(after: nextSpace)...])
        } else {
            return String(text[cutStart...])
        }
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
            || volatile.first.map({ ",.;:!?".contains($0) }) == true
            || committed.last.map(CohereStreamingStabilizer.isSpaceless) == true
            || volatile.first.map(CohereStreamingStabilizer.isSpaceless) == true)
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
        let normalized: String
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
        let (shift, matchedCount) = Self.alignOverlap(previousSlices: words, currentSlices: newWords)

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
        return CohereStreamingStabilizer.joinTokens(
            words.indices.filter { !animating.contains($0) }.map { words[$0].text }
        )
    }

    /// Text of words currently animating into focus (for headless test assertions).
    var revealingText: String {
        guard !words.isEmpty, !bursts.isEmpty else { return "" }
        var animating = Set<Int>()
        for burst in bursts {
            for idx in burst.wordRange { animating.insert(idx) }
        }
        return CohereStreamingStabilizer.joinTokens(
            words.indices.filter { animating.contains($0) }.map { words[$0].text }
        )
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
        let prevNorm = previous.map(LiveTranscriptStabilizer.normalizeWord)
        let currNorm = current.map(LiveTranscriptStabilizer.normalizeWord)
        return alignOverlapPrepared(
            previous: previous, prevNorm: prevNorm,
            current: current, currNorm: currNorm
        )
    }

    private static func alignOverlap(previousSlices: [WordSlice], currentSlices: [WordSlice]) -> (shift: Int, matchedCount: Int) {
        guard !previousSlices.isEmpty, !currentSlices.isEmpty else { return (0, 0) }
        return alignOverlapPrepared(
            previous: previousSlices.map(\.text), prevNorm: previousSlices.map(\.normalized),
            current: currentSlices.map(\.text), currNorm: currentSlices.map(\.normalized)
        )
    }

    private static func alignOverlapPrepared(
        previous: [String],
        prevNorm: [String],
        current: [String],
        currNorm: [String]
    ) -> (shift: Int, matchedCount: Int) {
        guard !previous.isEmpty, !current.isEmpty else { return (0, 0) }

        @inline(__always)
        func matches(_ p: Int, _ c: Int) -> Bool {
            if previous[p] == current[c] { return true }
            let np = prevNorm[p]
            return !np.isEmpty && np == currNorm[c]
        }

        let directLimit = min(previous.count, current.count)
        let firstMatches = matches(0, 0)
        var directMatches = 0
        for i in 0..<directLimit where matches(i, i) {
            directMatches += 1
        }

        // Start with the direct (shift == 0) candidate so normal appends and
        // in-place edits stay settled, but never short-circuit before checking
        // scroll shifts (repeated words like "the" can collide at index 0 even
        // when line 1 scrolled off the top).
        var bestShift = 0
        var bestLimit = (firstMatches || directMatches >= 2) ? directLimit : 0
        var bestScore = directMatches

        if previous.count >= 2, current.count >= 2 {
            // Cap scroll shift search so dense CJK/Thai windows (~360 chars)
            // never scan quadratically on every partial update.
            let maxShift = min(previous.count - 1, 80)
            for shift in 1..<maxShift {
                guard matches(shift, 0) else { continue }
                let limit = min(previous.count - shift, current.count)
                var leadingConsecutive = 0
                while leadingConsecutive < limit && matches(shift + leadingConsecutive, leadingConsecutive) {
                    leadingConsecutive += 1
                }
                guard leadingConsecutive >= 2 else { continue }
                var totalMatches = leadingConsecutive
                if leadingConsecutive < limit {
                    for i in leadingConsecutive..<limit where matches(shift + i, i) {
                        totalMatches += 1
                    }
                }
                // Strictly better alignment beats shift == 0; ties stay unshifted.
                if totalMatches > bestScore {
                    bestShift = shift
                    bestLimit = limit
                    bestScore = totalMatches
                }
            }
        }
        return (bestShift, bestLimit)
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
            if CohereStreamingStabilizer.isSpaceless(text[idx]) {
                let next = text.index(after: idx)
                let nsRange = NSRange(idx..<next, in: text)
                if nsRange.location + nsRange.length <= ns.length {
                    let word = String(text[idx])
                    slices.append(WordSlice(
                        text: word,
                        normalized: LiveTranscriptStabilizer.normalizeWord(word),
                        utf16Range: nsRange
                    ))
                }
                idx = next
                continue
            }
            let start = idx
            while idx < text.endIndex, !text[idx].isWhitespace, !CohereStreamingStabilizer.isSpaceless(text[idx]) {
                idx = text.index(after: idx)
            }
            let word = String(text[start..<idx])
            let nsRange = NSRange(start..<idx, in: text)
            if nsRange.location + nsRange.length <= ns.length {
                slices.append(WordSlice(
                    text: word,
                    normalized: LiveTranscriptStabilizer.normalizeWord(word),
                    utf16Range: nsRange
                ))
            }
        }
        return slices
    }
}

/// Crisp, single-purpose persistent TextKit view for live captions.
/// Reuses ONE `NSTextStorage` + `NSTextContainer` + `NSLayoutManager` for both
/// rendering and caret geometry (eliminating redundant layout passes), and
/// mutates ONLY `.foregroundColor` attributes during reveal bursts so glyphs
/// never re-layout on vsync ticks. Mouse-transparent so press-drag passes
/// straight through to `PillContentView`.
@MainActor
private final class CaptionPassView: NSView {
    private let textStorage = NSTextStorage()
    private let textContainer: NSTextContainer = {
        let c = NSTextContainer(size: NSSize(width: 1, height: CGFloat.greatestFiniteMagnitude))
        c.lineFragmentPadding = 0
        return c
    }()
    private let layoutManager = NSLayoutManager()

    private var storedText = ""
    private var lastContainerWidth: CGFloat = 0
    private var hadBurstColors = false

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("CaptionPassView has no nib")
    }

    func clear() {
        guard !storedText.isEmpty else { return }
        storedText = ""
        hadBurstColors = false
        textStorage.setAttributedString(NSAttributedString())
        needsDisplay = true
    }

    func update(
        text: String,
        width: CGFloat,
        burstStyles: [(ranges: [NSRange], color: NSColor)]
    ) {
        guard !text.isEmpty else {
            clear()
            return
        }

        let safeWidth = max(1, width)
        let widthChanged = abs(safeWidth - lastContainerWidth) > 0.5
        let textChanged = text != storedText

        if textChanged {
            storedText = text
            let attr = NSAttributedString(string: text, attributes: [
                .font: StreamingCaptionLayout.font,
                .paragraphStyle: StreamingCaptionLayout.paragraphStyle(for: text),
                .foregroundColor: NSColor.white,
            ])
            let fullLen = attr.length
            lastContainerWidth = safeWidth
            textContainer.size = NSSize(width: safeWidth, height: CGFloat.greatestFiniteMagnitude)
            textStorage.setAttributedString(attr)
            if fullLen > 0 {
                layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: fullLen))
                for style in burstStyles {
                    for range in style.ranges where range.location >= 0 && NSMaxRange(range) <= fullLen {
                        layoutManager.addTemporaryAttribute(.foregroundColor, value: style.color, forCharacterRange: range)
                    }
                }
            }
            hadBurstColors = !burstStyles.isEmpty
            layoutManager.textContainerChangedGeometry(textContainer)
            needsDisplay = true
            return
        }

        if widthChanged {
            lastContainerWidth = safeWidth
            textContainer.size = NSSize(width: safeWidth, height: CGFloat.greatestFiniteMagnitude)
            layoutManager.textContainerChangedGeometry(textContainer)
            needsDisplay = true
        }

        // Fast color-only update using temporary attributes: skips
        // NSTextStorage.processEditing() completely while keeping single-pass rendering.
        if !burstStyles.isEmpty || hadBurstColors {
            let fullLen = textStorage.length
            if fullLen > 0 {
                if hadBurstColors {
                    layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: fullLen))
                }
                for style in burstStyles {
                    for range in style.ranges where range.location >= 0 && NSMaxRange(range) <= fullLen {
                        layoutManager.addTemporaryAttribute(.foregroundColor, value: style.color, forCharacterRange: range)
                    }
                }
            }
            hadBurstColors = !burstStyles.isEmpty
            needsDisplay = true
        }
    }

    func caretPosition(in width: CGFloat) -> CGPoint? {
        guard !storedText.isEmpty, width > 0 else { return nil }
        let safeWidth = max(1, width)
        if abs(safeWidth - lastContainerWidth) > 0.5 {
            lastContainerWidth = safeWidth
            textContainer.size = NSSize(width: safeWidth, height: CGFloat.greatestFiniteMagnitude)
            layoutManager.textContainerChangedGeometry(textContainer)
        }
        layoutManager.ensureLayout(for: textContainer)

        let glyphCount = layoutManager.numberOfGlyphs
        guard glyphCount > 0 else { return nil }

        let isRTL = StreamingCaptionLayout.isRTL(storedText)
        let halfW = StreamingCaptionLayout.caretWidth / 2

        // Trailing newline: place caret at the start of the new line fragment
        // instead of sticking at the end of the previous line.
        if storedText.hasSuffix("\n") {
            let extra = layoutManager.extraLineFragmentRect
            if !extra.isEmpty {
                let rawX = isRTL ? extra.maxX - halfW : extra.minX + halfW
                let clampedX = min(max(halfW, rawX), max(halfW, safeWidth - halfW))
                return CGPoint(x: clampedX, y: extra.midY)
            }
            let lastLine = layoutManager.lineFragmentRect(forGlyphAt: glyphCount - 1, effectiveRange: nil)
            let lineH = layoutManager.defaultLineHeight(for: StreamingCaptionLayout.font)
            let rawX = isRTL ? safeWidth - halfW : halfW
            return CGPoint(x: rawX, y: lastLine.maxY + lineH / 2)
        }

        // Find last non-newline glyph so trailing line breaks never misplace the caret.
        let nsText = storedText as NSString
        var targetGlyph = glyphCount - 1
        while targetGlyph > 0 {
            let charIdx = layoutManager.characterIndexForGlyph(at: targetGlyph)
            if charIdx < nsText.length {
                let unit = nsText.character(at: charIdx)
                if unit == 0x0A || unit == 0x0D {
                    targetGlyph -= 1
                    continue
                }
            }
            break
        }

        let glyphRect = layoutManager.boundingRect(
            forGlyphRange: NSRange(location: targetGlyph, length: 1),
            in: textContainer
        )
        let lineRect = layoutManager.lineFragmentRect(forGlyphAt: targetGlyph, effectiveRange: nil)

        var bidiLevel: UInt8 = 0
        let filled = layoutManager.getGlyphs(
            in: NSRange(location: targetGlyph, length: 1),
            glyphs: nil,
            properties: nil,
            characterIndexes: nil,
            bidiLevels: &bidiLevel
        )
        let glyphIsRTL = filled > 0 ? (bidiLevel % 2 == 1) : isRTL

        let rawX: CGFloat
        if glyphIsRTL {
            rawX = glyphRect.minX - StreamingCaptionLayout.caretLeadingGap - halfW
        } else {
            rawX = glyphRect.maxX + StreamingCaptionLayout.caretLeadingGap + halfW
        }
        let clampedX = min(max(halfW, rawX), max(halfW, safeWidth - halfW))
        return CGPoint(x: clampedX, y: lineRect.midY)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard textStorage.length > 0 else { return }
        layoutManager.ensureLayout(for: textContainer)
        let glyphRange = layoutManager.glyphRange(for: textContainer)
        guard glyphRange.length > 0 else { return }
        layoutManager.drawGlyphs(forGlyphRange: glyphRange, at: .zero)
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
    /// Prevents `layout()` from triggering a wasted stale-text TextKit pass
    /// when `PillContentView` resizes the caption frame right before `update(...)`.
    var suppressLayoutPaint = false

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
        suppressLayoutPaint = false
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
        if textChanged {
            setAccessibilityValue(tracker.currentText)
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
        suppressLayoutPaint = false
        stopRevealLink()
        caretLayer.removeAnimation(forKey: Self.caretBlinkKey)
        isCaretBlinking = false
        hasCaretPosition = false
        lastPaintedHadBursts = false
        tracker.reset()
        captionView.clear()
    }

    override func layout() {
        super.layout()
        let textRect = bounds
        if captionView.frame != textRect { captionView.frame = textRect }
        if !suppressLayoutPaint, abs(bounds.width - lastLayoutWidth) > 0.5 {
            lastLayoutWidth = bounds.width
            paintCaption(at: CACurrentMediaTime())
            updateCaretTarget(reduceMotion: lastReduceMotion)
            if !lastReduceMotion {
                syncRevealLinkIfNeeded()
            }
        }
        updateTopFadeMask()
    }

    // MARK: - Demand-only 120 Hz single-pass reveal & caret glide

    private func syncRevealLinkIfNeeded() {
        let caretMoving = hasCaretPosition
            && !caretLayer.isHidden
            && (abs(targetCaretPosition.x - currentCaretPosition.x) > 0.25
                || abs(targetCaretPosition.y - currentCaretPosition.y) > 0.25)
        let needsFrames = !tracker.bursts.isEmpty || caretMoving
        guard needsFrames, window != nil else {
            if !needsFrames { stopRevealLink() }
            return
        }
        guard revealLink == nil else { return }
        lastTickTimestamp = CACurrentMediaTime()
        let target = WeakCaptionLinkTarget(owner: self)
        let link = displayLink(target: target, selector: #selector(WeakCaptionLinkTarget.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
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
            let dy = targetCaretPosition.y - currentCaretPosition.y
            if abs(dx) > 0.25 || abs(dy) > 0.25 {
                let factor = CGFloat(1.0 - exp(-dt * 28.0))
                currentCaretPosition.x += dx * factor
                currentCaretPosition.y += dy * factor
                applyCaretPosition(currentCaretPosition)
                caretStillMoving = abs(targetCaretPosition.x - currentCaretPosition.x) > 0.25
                    || abs(targetCaretPosition.y - currentCaretPosition.y) > 0.25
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
            captionView.clear()
            return
        }

        var burstStyles: [(ranges: [NSRange], color: NSColor)] = []
        if !lastReduceMotion, !tracker.bursts.isEmpty {
            burstStyles.reserveCapacity(tracker.bursts.count)
            for burst in tracker.bursts {
                let progress = max(0, min(1, (now - burst.startedAt) / burst.duration))
                let eased = 1 - pow(1 - progress, 3)
                let alpha = StreamingWordRevealTracker.startAlpha
                    + (1.0 - StreamingWordRevealTracker.startAlpha) * CGFloat(eased)
                let color = NSColor.white.withAlphaComponent(alpha)
                burstStyles.append((ranges: tracker.utf16Ranges(for: burst), color: color))
            }
            lastPaintedHadBursts = true
        } else {
            lastPaintedHadBursts = false
        }

        captionView.update(text: combined, width: bounds.width, burstStyles: burstStyles)
    }

    private func updateCaretTarget(reduceMotion: Bool) {
        guard let target = captionView.caretPosition(in: bounds.width) else {
            caretLayer.isHidden = true
            hasCaretPosition = false
            return
        }
        caretLayer.isHidden = false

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
            let targetFrame = captionView.bounds.insetBy(dx: -8, dy: -4)
            let needsMask = captionView.layer?.mask !== topFadeMask
            let needsFrame = topFadeMask.frame != targetFrame
            guard needsMask || needsFrame else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if needsFrame { topFadeMask.frame = targetFrame }
            if needsMask { captionView.layer?.mask = topFadeMask }
            CATransaction.commit()
        } else if captionView.layer?.mask != nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            captionView.layer?.mask = nil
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
