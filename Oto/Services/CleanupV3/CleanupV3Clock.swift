import Foundation

/// Dotted, 24-hour military, and split-range clock formatting (`src/dictation/cleanup/v2/clock.rs`).
nonisolated enum CleanupV3Clock {
    private static let leads: Set<String> = [
        "at", "by", "around", "until", "till", "til", "before", "after", "from", "between",
    ]
    private static let meridiems: Set<String> = [
        "am", "pm", "a.m", "p.m", "a.m.", "p.m.",
    ]
    private static let amountLeads: Set<String> = [
        "priced", "trading", "trades", "traded", "valued", "sold", "selling",
        "costs", "cost", "rated", "capped", "pegged", "peaked", "pinned",
        "locked", "measured", "clocked", "benchmarked", "stayed",
    ]
    private static let amountFollowers: Set<String> = [
        "percent", "percentage", "per", "times", "x", "a", "an", "each", "apiece",
        "points", "point", "gb", "mb", "kb", "tb", "ms", "ns", "us", "ghz", "mhz",
        "khz", "hz", "fps", "db", "px", "rem", "em", "people", "words", "lines",
        "items", "requests", "records", "users", "files", "rows", "columns",
        "ports", "years", "dollars",
    ]
    private static let nonTimeLeads: Set<String> = [
        "in", "since", "year", "port", "rfc", "iso", "over", "under",
    ]
    private static let directTimeAnchors: Set<String> = [
        "hours", "local", "utc", "gmt", "est", "pst", "cet",
    ]
    private static let possessiveTimeAnchors: Set<String> = [
        "your", "my", "our",
    ]
    private static let sentenceWrappers: Set<Unicode.Scalar> = [
        "\"", "'", "(", ")", "[", "]", "}", "\u{201d}", "\u{2019}",
    ]
    private static let sentenceEnds: Set<Unicode.Scalar> = [".", "?", "!"]
    private static let trailingPunct: Set<Unicode.Scalar> = [",", ".", "?", "!", ";", ":"]

    static func endsSentence(_ word: String) -> Bool {
        let view = word.unicodeScalars
        var idx = view.endIndex
        while idx > view.startIndex {
            let prev = view.index(before: idx)
            if !sentenceWrappers.contains(view[prev]) {
                return sentenceEnds.contains(view[prev])
            }
            idx = prev
        }
        return false
    }

    private static func isAmount(_ word: String) -> Bool {
        let normalized = CleanupV3ITN.norm(word)
        return CleanupV3ITN.isAmountWord(normalized) || amountFollowers.contains(normalized)
    }

    private static func isTimeAnchor(next: String, following: String) -> Bool {
        let n = CleanupV3ITN.norm(next)
        if directTimeAnchors.contains(n) { return true }
        return possessiveTimeAnchors.contains(n) && CleanupV3ITN.norm(following) == "time"
    }

    private static func hasTimeContext(before: String, lead: String, next: String, following: String) -> Bool {
        let normLead = CleanupV3ITN.norm(lead)
        let normBefore = CleanupV3ITN.norm(before)
        return !nonTimeLeads.contains(normLead)
            && !nonTimeLeads.contains(normBefore)
            && !amountLeads.contains(normBefore)
            && !isAmount(next)
            && (leads.contains(normLead) || isTimeAnchor(next: next, following: following))
    }

    private static func militaryTime(_ word: String, anchored: Bool) -> String? {
        let (core, suffix) = splitTrailingPunct(word)
        guard core.utf8.count == 4,
              core.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else {
            return nil
        }
        let hhText = String(core.prefix(2))
        let mmText = String(core.suffix(2))
        guard let hour = UInt32(hhText), let minute = UInt32(mmText),
              hour <= 23, minute <= 59,
              anchored || (hour != 19 && hour != 20) else {
            return nil
        }
        return "\(hhText):\(mmText)\(suffix)"
    }

    @inline(__always)
    private static func isClockLeadByte(_ b: UInt8) -> Bool {
        switch b {
        case 0x28, 0x22, 0x27, 0x5B: true // ( " ' [
        default: false
        }
    }

    @inline(__always)
    private static func isClockTrailByte(_ b: UInt8) -> Bool {
        switch b {
        case 0x2C, 0x2E, 0x3F, 0x21, 0x3B, 0x3A, 0x29, 0x22, 0x27, 0x5D: true // , . ? ! ; : ) " ' ]
        default: false
        }
    }

    /// Pure UTF-8 scanner matching `^([("'\[ ]*)(\d{1,2})\.([0-5]\d)(am|pm)?([,.?!;:)"'\]]*)$`
    /// (case-insensitive, without space in lead).
    private static func parseClockDot(
        _ word: String
    ) -> (prefix: Substring, hour: Substring, minute: Substring, meridiem: Substring, trail: Substring)? {
        let utf8 = word.utf8
        guard !utf8.isEmpty else { return nil }
        var idx = utf8.startIndex
        let end = utf8.endIndex
        while idx < end && isClockLeadByte(utf8[idx]) {
            idx = utf8.index(after: idx)
        }
        let hourStart = idx
        var hourDigits = 0
        while idx < end && hourDigits < 2 && utf8[idx] >= 0x30 && utf8[idx] <= 0x39 {
            idx = utf8.index(after: idx)
            hourDigits += 1
        }
        guard hourDigits >= 1, idx < end, utf8[idx] == 0x2E else { return nil }
        let hourEnd = idx
        idx = utf8.index(after: idx) // skip '.'

        let minStart = idx
        guard idx < end, utf8[idx] >= 0x30 && utf8[idx] <= 0x35 else { return nil }
        idx = utf8.index(after: idx)
        guard idx < end, utf8[idx] >= 0x30 && utf8[idx] <= 0x39 else { return nil }
        idx = utf8.index(after: idx)
        let minEnd = idx

        let merStart = idx
        if idx < end {
            let b0 = utf8[idx] | 0x20
            if b0 == 0x61 || b0 == 0x70 { // 'a' or 'p'
                let i1 = utf8.index(after: idx)
                if i1 < end && (utf8[i1] | 0x20) == 0x6D { // 'm'
                    idx = utf8.index(after: i1)
                }
            }
        }
        let merEnd = idx

        let trailStart = idx
        while idx < end && isClockTrailByte(utf8[idx]) {
            idx = utf8.index(after: idx)
        }
        guard idx == end else { return nil }
        return (
            prefix: Substring(utf8[..<hourStart]),
            hour: Substring(utf8[hourStart..<hourEnd]),
            minute: Substring(utf8[minStart..<minEnd]),
            meridiem: Substring(utf8[merStart..<merEnd]),
            trail: Substring(utf8[trailStart..<end])
        )
    }

    private static func clockTime(beforeLead: String, lead: String, word: String, next: String) -> String? {
        guard word.utf8.contains(0x2E),
              let parsed = parseClockDot(word),
              let hour = UInt32(parsed.hour),
              (1...23).contains(hour) else {
            return nil
        }
        let follows = parsed.trail.isEmpty
            ? CleanupV3ITN.norm(next).replacingOccurrences(of: "\u{2019}", with: "'")
            : ""
        if CleanupV3ITN.isAmountWord(follows) || amountFollowers.contains(follows) {
            return nil
        }
        let timed = !parsed.meridiem.isEmpty || meridiems.contains(follows) || follows == "o'clock"
        if !timed && (!leads.contains(CleanupV3ITN.norm(lead)) || amountLeads.contains(CleanupV3ITN.norm(beforeLead))) {
            return nil
        }
        return "\(parsed.prefix)\(parsed.hour):\(parsed.minute)\(parsed.meridiem)\(parsed.trail)"
    }

    @discardableResult
    static func clockTimes(_ words: inout [String]) -> Bool {
        // Fast skip: if no word contains an ASCII digit, neither militaryTime
        // nor clockTime can ever match.
        let hasAnyDigit = words.contains { word in
            word.utf8.contains { $0 >= 0x30 && $0 <= 0x39 }
        }
        guard hasAnyDigit else { return false }

        var changed = false
        let read = words
        for at in words.indices {
            let word = read[at]
            guard word.utf8.contains(where: { $0 >= 0x30 && $0 <= 0x39 }) else { continue }
            var lead = at >= 1 ? read[at - 1] : ""
            var beforeLead = at >= 2 ? read[at - 2] : ""
            if !lead.isEmpty && endsSentence(lead) {
                lead = ""
                beforeLead = ""
            }
            let next = at + 1 < read.count ? read[at + 1] : ""
            let following = at + 2 < read.count ? read[at + 2] : ""
            let military: String? = hasTimeContext(
                before: beforeLead,
                lead: lead,
                next: next,
                following: following
            ) ? militaryTime(word, anchored: isTimeAnchor(next: next, following: following)) : nil
            if let written = military ?? clockTime(beforeLead: beforeLead, lead: lead, word: word, next: next),
               written != word {
                words[at] = written
                changed = true
            }
        }
        return changed
    }

    /// Formats clocks while preserving untouched whitespace, including v3 atoms (`clock.rs::format_text`).
    static func formatText(_ text: String) -> String {
        // Digit fast-skip BEFORE tokenizing: clockTimes and the range
        // rewrite both require ASCII digits, so digit-free text (the
        // overwhelming majority) returns untouched without span building.
        guard text.utf8.contains(where: { $0 >= 0x30 && $0 <= 0x39 }) else { return text }
        var spans: [(range: Range<String.Index>, raw: String)] = []
        var cursor = text.startIndex
        while cursor < text.endIndex {
            while cursor < text.endIndex,
                  text[cursor].unicodeScalars.allSatisfy(\.properties.isWhitespace) {
                cursor = text.index(after: cursor)
            }
            let start = cursor
            while cursor < text.endIndex,
                  !text[cursor].unicodeScalars.allSatisfy(\.properties.isWhitespace) {
                cursor = text.index(after: cursor)
            }
            if start < cursor {
                spans.append((start..<cursor, String(text[start..<cursor])))
            }
        }
        guard !spans.isEmpty else { return text }

        let raw = spans.map(\.raw)
        var words = raw
        var changed = clockTimes(&words)

        var i = 0
        while i + 3 < raw.count {
            let h1 = UInt8(raw[i])
            let h2: UInt8? = raw[i + 2].hasSuffix(",") ? UInt8(raw[i + 2].dropLast()) : nil
            let (minute, minuteTrail) = splitTrailingPunct(raw[i + 3])
            let mm = UInt8(minute)
            let lead = i >= 1 ? raw[i - 1] : ""
            let before = i >= 2 ? raw[i - 2] : ""
            let next = i + 4 < raw.count ? raw[i + 4] : ""
            let following = i + 5 < raw.count ? raw[i + 5] : ""
            if (raw[i + 1] == "to" || raw[i + 1] == "until" || raw[i + 1] == "through"),
               raw[i].utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
               let h1, h1 <= 23,
               let h2, h2 <= 23,
               minute.utf8.count == 2,
               minute.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
               let mm, mm <= 55, mm % 5 == 0,
               !endsSentence(lead),
               hasTimeContext(before: before, lead: lead, next: next, following: following) {
                let h2Prefix = String(raw[i + 2].dropLast())
                words[i] = "\(raw[i]):00"
                words[i + 2] = "\(h2Prefix):\(minute)\(minuteTrail)"
                words[i + 3] = ""
                changed = true
                i += 4
                continue
            }
            i += 1
        }

        guard changed else { return text }

        var out = ""
        var end = text.startIndex
        for (idx, span) in spans.enumerated() {
            if !words[idx].isEmpty {
                out.append(contentsOf: text[end..<span.range.lowerBound])
                out.append(words[idx])
            }
            end = span.range.upperBound
        }
        out.append(contentsOf: text[end...])
        return out
    }

    private static func splitTrailingPunct(_ word: String) -> (String, String) {
        let view = word.unicodeScalars
        var end = view.endIndex
        while end > view.startIndex {
            let prev = view.index(before: end)
            if trailingPunct.contains(view[prev]) {
                end = prev
            } else {
                break
            }
        }
        if end == view.endIndex {
            return (word, "")
        }
        return (String(view[..<end]), String(view[end...]))
    }
}