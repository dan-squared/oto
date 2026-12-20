import Foundation

/// Span categories emitted by Cleanup Tagger v3's BIO span head (`src/dictation/cleanup/v2/itn.rs`).
nonisolated enum CleanupV3SpanKind: CaseIterable, Equatable, Sendable {
    case number
    case unit
    case email
    case url
    case code
}

/// Deterministic inverse text normalization (ITN) grammars (`src/dictation/cleanup/v2/itn.rs`).
///
/// Only intact surviving spans tagged by the model are formatted; unrecognized spans return `nil`
/// so the caller keeps the words as heard.
nonisolated enum CleanupV3ITN {
    private static let onesTable: [String: UInt64] = [
        "zero": 0, "oh": 0, "one": 1, "two": 2, "three": 3, "four": 4,
        "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
        "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14,
        "fifteen": 15, "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19,
    ]

    private static let tensTable: [String: UInt64] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50,
        "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
    ]

    private static let scalesTable: [String: UInt64] = [
        "thousand": 1_000,
        "million": 1_000_000,
        "billion": 1_000_000_000,
    ]

    private static let ordinalsTable: [String: (value: UInt64, suffix: String)] = [
        "first": (1, "st"), "second": (2, "nd"), "third": (3, "rd"), "fourth": (4, "th"),
        "fifth": (5, "th"), "sixth": (6, "th"), "seventh": (7, "th"), "eighth": (8, "th"),
        "ninth": (9, "th"), "tenth": (10, "th"), "eleventh": (11, "th"), "twelfth": (12, "th"),
        "thirteenth": (13, "th"), "fourteenth": (14, "th"), "fifteenth": (15, "th"),
        "sixteenth": (16, "th"), "seventeenth": (17, "th"), "eighteenth": (18, "th"),
        "nineteenth": (19, "th"), "twentieth": (20, "th"), "thirtieth": (30, "th"),
        "fortieth": (40, "th"), "fiftieth": (50, "th"), "sixtieth": (60, "th"),
        "seventieth": (70, "th"), "eightieth": (80, "th"), "ninetieth": (90, "th"),
    ]

    private static let currenciesTable: [String: String] = [
        "dollar": "$", "dollars": "$", "buck": "$", "bucks": "$",
        "euro": "\u{20ac}", "euros": "\u{20ac}",
        "pound": "\u{a3}", "pounds": "\u{a3}",
    ]

    private static let unitsTable: [String: String] = [
        "millisecond": "millisecond", "milliseconds": "milliseconds", "ms": "ms",
        "second": "second", "seconds": "seconds", "sec": "s", "secs": "s",
        "minute": "minute", "minutes": "minutes", "min": "min", "mins": "min",
        "hour": "hour", "hours": "hours", "hr": "hr", "hrs": "hrs",
        "kilogram": "kg", "kilograms": "kg", "kilo": "kg", "kilos": "kg",
        "gram": "g", "grams": "g",
        "milligram": "milligram", "milligrams": "milligrams",
        "pound": "lb", "pounds": "lb", "ounce": "oz", "ounces": "oz",
        "kilometer": "km", "kilometers": "km", "kilometre": "km", "kilometres": "km",
        "meter": "m", "meters": "m", "metre": "m", "metres": "m",
        "centimeter": "cm", "centimeters": "cm", "millimeter": "mm", "millimeters": "mm",
        "mile": "mi", "miles": "mi", "foot": "ft", "feet": "ft", "inch": "in", "inches": "in",
        "byte": "B", "bytes": "B", "kilobyte": "KB", "kilobytes": "KB",
        "megabyte": "MB", "megabytes": "MB", "meg": "MB", "megs": "MB",
        "gigabyte": "GB", "gigabytes": "GB", "gig": "GB", "gigs": "GB",
        "terabyte": "TB", "terabytes": "TB",
        "hertz": "Hz", "kilohertz": "kHz", "megahertz": "MHz", "gigahertz": "GHz",
        "watt": "W", "watts": "W", "kilowatt": "kW", "kilowatts": "kW",
        "volt": "V", "volts": "V", "amp": "A", "amps": "A",
        "pixel": "px", "pixels": "px", "mph": "mph",
    ]

    private static let symbolsTable: [String: String] = [
        "at": "@", "dot": ".", "period": ".", "point": ".", "slash": "/", "backslash": "\\",
        "colon": ":", "dash": "-", "hyphen": "-", "minus": "-", "underscore": "_",
        "plus": "+", "hash": "#", "pound": "#", "question": "?", "equals": "=",
        "ampersand": "&", "tilde": "~",
    ]

    private static let webTLDs: Set<String> = [
        "com", "org", "net", "io", "dev", "ai", "co", "app", "edu", "gov",
        "ly", "gg", "xyz", "me", "uk", "ca", "de", "fr", "jp", "sh", "so", "to",
    ]

    private static let quoteBracketScalars: Set<Unicode.Scalar> = [
        "\"", "'", "(", ")", "[", "]", "{", "}", "\u{201c}", "\u{201d}", "\u{2018}", "\u{2019}", "`",
    ]
    private static let trailingPunctScalars: Set<Unicode.Scalar> = [
        ",", ".", "?", "!", ";", ":",
    ]
    private static let leadWrapScalars: Set<Unicode.Scalar> = [
        "(", "[", "{", "\"", "'", "\u{201c}", "\u{2018}", "\u{2014}", "\u{2013}",
    ]
    private static let trailWrapScalars: Set<Unicode.Scalar> = [
        ",", ".", "?", "!", ":", ";", ")", "]", "}", "\u{201d}", "\u{2019}", "'", "\"",
    ]
    private static let clockAnchors: Set<String> = ["hours", "local", "utc", "gmt"]

    @inline(__always)
    private static func isAsciiDigit(_ b: UInt8) -> Bool {
        b >= 0x30 && b <= 0x39
    }

    @inline(__always)
    private static func isAsciiLower(_ b: UInt8) -> Bool {
        b >= 0x61 && b <= 0x7A
    }

    @inline(__always)
    private static func isAsciiQuoteBracket(_ b: UInt8) -> Bool {
        switch b {
        case 0x22, 0x27, 0x28, 0x29, 0x5B, 0x5D, 0x60, 0x7B, 0x7D: true
        default: false
        }
    }

    @inline(__always)
    private static func isAsciiTrailingPunct(_ b: UInt8) -> Bool {
        switch b {
        case 0x21, 0x2C, 0x2E, 0x3A, 0x3B, 0x3F: true
        default: false
        }
    }

    @inline(__always)
    private static func isAllDigits(_ text: String) -> Bool {
        let utf8 = text.utf8
        return !utf8.isEmpty && utf8.allSatisfy(isAsciiDigit)
    }

    @inline(__always)
    private static func isSingleDigit(_ text: String) -> Bool {
        let utf8 = text.utf8
        return utf8.count == 1 && utf8.first.map(isAsciiDigit) == true
    }

    private static func isGroupedOrPlainInteger(_ text: String) -> Bool {
        isGroupedOrPlainIntegerBytes(text.utf8)
    }

    private static func isGroupedOrPlainIntegerBytes<C: Collection>(_ bytes: C) -> Bool where C.Element == UInt8 {
        guard !bytes.isEmpty else { return false }
        var hasComma = false
        for b in bytes {
            if b == 0x2C {
                hasComma = true
                break
            } else if !isAsciiDigit(b) {
                return false
            }
        }
        if !hasComma { return true }
        var groupLen = 0
        var firstGroup = true
        for b in bytes {
            if b == 0x2C {
                if firstGroup {
                    guard (1...3).contains(groupLen) else { return false }
                    firstGroup = false
                } else {
                    guard groupLen == 3 else { return false }
                }
                groupLen = 0
            } else if isAsciiDigit(b) {
                groupLen += 1
            } else {
                return false
            }
        }
        return !firstGroup && groupLen == 3
    }

    private static func isDecimal(_ text: String) -> Bool {
        let utf8 = text.utf8
        guard let dot = utf8.firstIndex(of: 0x2E) else { return false }
        let left = utf8[..<dot]
        let right = utf8[utf8.index(after: dot)...]
        return !right.isEmpty && isGroupedOrPlainIntegerBytes(left) && right.allSatisfy(isAsciiDigit)
    }

    private static func isWritten(_ text: String) -> Bool {
        let utf8 = text.utf8
        guard !utf8.isEmpty else { return false }
        // Time form: ^\d{1,2}:\d{2}(?:am|pm)?$
        if let colon = utf8.firstIndex(of: 0x3A) {
            let hh = utf8[..<colon]
            guard (1...2).contains(hh.count), hh.allSatisfy(isAsciiDigit) else { return false }
            let afterColon = utf8[utf8.index(after: colon)...]
            guard afterColon.count >= 2 else { return false }
            let m0 = afterColon.startIndex
            let m1 = afterColon.index(after: m0)
            guard isAsciiDigit(afterColon[m0]), isAsciiDigit(afterColon[m1]) else { return false }
            let tail = afterColon[afterColon.index(after: m1)...]
            if tail.isEmpty { return true }
            if tail.count == 2 {
                let s0 = tail[tail.startIndex]
                let s1 = tail[tail.index(after: tail.startIndex)]
                return (s0 == 0x61 || s0 == 0x70) && s1 == 0x6D
            }
            return false
        }

        // Number / currency / percent / ordinal / k form:
        // ^[$€£]?\d[\d,]*(?:\.\d+)?(?:%|k|st|nd|rd|th)?$
        var idx = utf8.startIndex
        let end = utf8.endIndex
        let first = utf8[idx]
        if first == 0x24 { // '$'
            idx = utf8.index(after: idx)
        } else if first == 0xE2 { // '€' = E2 82 AC
            let i1 = utf8.index(after: idx)
            guard i1 < end, utf8[i1] == 0x82 else { return false }
            let i2 = utf8.index(after: i1)
            guard i2 < end, utf8[i2] == 0xAC else { return false }
            idx = utf8.index(after: i2)
        } else if first == 0xC2 { // '£' = C2 A3
            let i1 = utf8.index(after: idx)
            guard i1 < end, utf8[i1] == 0xA3 else { return false }
            idx = utf8.index(after: i1)
        }
        guard idx < end, isAsciiDigit(utf8[idx]) else { return false }
        idx = utf8.index(after: idx)
        while idx < end && (isAsciiDigit(utf8[idx]) || utf8[idx] == 0x2C) {
            idx = utf8.index(after: idx)
        }
        if idx < end && utf8[idx] == 0x2E {
            idx = utf8.index(after: idx)
            let fracStart = idx
            while idx < end && isAsciiDigit(utf8[idx]) {
                idx = utf8.index(after: idx)
            }
            guard idx > fracStart else { return false }
        }
        let tail = utf8[idx...]
        if tail.isEmpty { return true }
        if tail.count == 1 {
            let b = tail[tail.startIndex]
            return b == 0x25 || b == 0x6B // '%' or 'k'
        }
        if tail.count == 2 {
            let s0 = tail[tail.startIndex]
            let s1 = tail[tail.index(after: tail.startIndex)]
            return (s0 == 0x73 && s1 == 0x74)
                || (s0 == 0x6E && s1 == 0x64)
                || (s0 == 0x72 && s1 == 0x64)
                || (s0 == 0x74 && s1 == 0x68)
        }
        return false
    }

    private static func extractHostTLD(_ host: String) -> Substring? {
        let utf8 = host.utf8
        guard utf8.count >= 4 else { return nil }
        var idx = utf8.endIndex
        var tldCount = 0
        while idx > utf8.startIndex {
            let prev = utf8.index(before: idx)
            if isAsciiLower(utf8[prev]) {
                idx = prev
                tldCount += 1
            } else {
                break
            }
        }
        guard tldCount >= 2, idx > utf8.startIndex else { return nil }
        let dotIdx = utf8.index(before: idx)
        guard utf8[dotIdx] == 0x2E, dotIdx > utf8.startIndex else { return nil }
        let preDot = utf8[utf8.index(before: dotIdx)]
        guard isAsciiLower(preDot) || isAsciiDigit(preDot) else { return nil }
        return Substring(utf8[idx...])
    }

    private static func hasCodeMark(_ text: String) -> Bool {
        text.utf8.contains { b in
            switch b {
            case 0x5F, 0x2F, 0x2D, 0x2E, 0x3A, 0x40, 0x23, 0x3D, 0x7E, 0x2B: true
            default: false
            }
        }
    }

    private static func isIdentifier(_ text: String) -> Bool {
        let utf8 = text.utf8
        guard let first = utf8.first, isAsciiLower(first) else { return false }
        return utf8.dropFirst().allSatisfy { isAsciiLower($0) || isAsciiDigit($0) }
    }

    static func isDigitWord(_ word: String) -> Bool {
        if let value = onesTable[word] { return value < 10 }
        return false
    }

    private static func digitWord(_ word: String) -> UInt64? {
        guard let value = onesTable[word], value < 10 else { return nil }
        return value
    }

    static func isAmountWord(_ word: String) -> Bool {
        unitsTable[word] != nil || currenciesTable[word] != nil
    }

    /// Quotes and brackets off both ends, trailing punctuation off, lowercased (`itn.rs::norm`).
    static func norm(_ token: String) -> String {
        let utf8 = token.utf8
        guard !utf8.isEmpty else { return "" }
        var isASCII = true
        var hasUpper = false
        for b in utf8 {
            if b >= 0x80 {
                isASCII = false
                break
            }
            if b >= 0x41 && b <= 0x5A {
                hasUpper = true
            }
        }
        if isASCII {
            var start = utf8.startIndex
            var end = utf8.endIndex
            while start < end && isAsciiQuoteBracket(utf8[start]) {
                start = utf8.index(after: start)
            }
            while end > start && isAsciiQuoteBracket(utf8[utf8.index(before: end)]) {
                end = utf8.index(before: end)
            }
            while end > start && isAsciiTrailingPunct(utf8[utf8.index(before: end)]) {
                end = utf8.index(before: end)
            }
            guard start < end else { return "" }
            if !hasUpper {
                if start == utf8.startIndex && end == utf8.endIndex {
                    return token
                }
                return String(Substring(utf8[start..<end]))
            }
            var lowered: [UInt8] = []
            lowered.reserveCapacity(utf8.distance(from: start, to: end))
            var idx = start
            while idx < end {
                let b = utf8[idx]
                lowered.append((b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b)
                idx = utf8.index(after: idx)
            }
            return String(decoding: lowered, as: UTF8.self)
        }
        let scalars = Array(token.unicodeScalars)
        var start = 0
        while start < scalars.count && quoteBracketScalars.contains(scalars[start]) {
            start += 1
        }
        var end = scalars.count
        while end > start && quoteBracketScalars.contains(scalars[end - 1]) {
            end -= 1
        }
        while end > start && trailingPunctScalars.contains(scalars[end - 1]) {
            end -= 1
        }
        guard start < end else { return "" }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars[start..<end])
        return String(view).lowercased()
    }

    private static func norms(_ tokens: [String]) -> [String] {
        tokens.map(norm).filter { !$0.isEmpty }
    }

    private static func parseDigits(_ text: String) -> UInt64? {
        UInt64(text.replacingOccurrences(of: ",", with: ""))
    }

    private static func grouped(_ value: UInt64) -> String {
        let digits = String(value)
        var out = ""
        let count = digits.count
        for (index, ch) in digits.enumerated() {
            if index > 0 && (count - index) % 3 == 0 {
                out.append(",")
            }
            out.append(ch)
        }
        return out
    }

    private static func isDigitString(_ words: [String]) -> Bool {
        words.count >= 2 && words.allSatisfy { isDigitWord($0) || isSingleDigit($0) }
    }

    private static func digitString(_ words: [String]) -> String {
        words.map { word in
            if let value = digitWord(word) { return String(value) }
            return word
        }.joined()
    }

    private enum LastKind {
        case one, teen, ten, hundred, scale, num
    }

    private static func intWords(_ words: [String]) -> UInt64? {
        guard !words.isEmpty else { return nil }
        if words.count == 1 && isGroupedOrPlainInteger(words[0]) {
            return parseDigits(words[0])
        }
        if isDigitString(words) {
            return nil
        }
        var total: UInt64 = 0
        var current: UInt64 = 0
        var last: LastKind?
        var any = false

        for word in words {
            if word == "and" {
                guard any, last == .hundred || last == .scale else { return nil }
                continue
            }
            if isAllDigits(word) {
                guard last == nil, let parsed = UInt64(word) else { return nil }
                current = parsed
                last = .num
            } else if let value = onesTable[word] {
                if word == "oh" || last == .one || last == .teen || last == .num { return nil }
                if last == .ten && value >= 10 { return nil }
                let (sum, overflow) = current.addingReportingOverflow(value)
                guard !overflow else { return nil }
                current = sum
                last = value >= 10 ? .teen : .one
            } else if let value = tensTable[word] {
                if last == .one || last == .teen || last == .ten || last == .num { return nil }
                let (sum, overflow) = current.addingReportingOverflow(value)
                guard !overflow else { return nil }
                current = sum
                last = .ten
            } else if word == "hundred" {
                if last == .hundred { return nil }
                if current == 0 {
                    current = 100
                } else if current < 100 {
                    current *= 100
                } else {
                    return nil
                }
                last = .hundred
            } else if let scale = scalesTable[word] {
                if last == .scale { return nil }
                let factor = max(1, current)
                let (scaled, mulOverflow) = factor.multipliedReportingOverflow(by: scale)
                guard !mulOverflow else { return nil }
                let (sum, addOverflow) = total.addingReportingOverflow(scaled)
                guard !addOverflow else { return nil }
                total = sum
                current = 0
                last = .scale
            } else {
                return nil
            }
            any = true
        }
        guard any else { return nil }
        let (finalValue, overflow) = total.addingReportingOverflow(current)
        return overflow ? nil : finalValue
    }

    private struct ParsedNumber {
        let whole: UInt64?
        let written: String
    }

    private static func numberValue(_ words: [String]) -> ParsedNumber? {
        guard !words.isEmpty else { return nil }
        if words.count == 1 && isDecimal(words[0]) {
            return ParsedNumber(whole: nil, written: words[0].replacingOccurrences(of: ",", with: ""))
        }
        if let point = words.firstIndex(of: "point") {
            let left = Array(words[..<point])
            let right = Array(words[(point + 1)...])
            guard !right.isEmpty else { return nil }
            let leftValue: UInt64
            if left.isEmpty {
                leftValue = 0
            } else {
                guard let parsed = intWords(left) else { return nil }
                leftValue = parsed
            }
            var fraction = ""
            for word in right {
                if let digit = digitWord(word) {
                    fraction.append(String(digit))
                } else if isAllDigits(word) {
                    fraction.append(word)
                } else {
                    return nil
                }
            }
            return ParsedNumber(whole: nil, written: "\(leftValue).\(fraction)")
        }
        guard let value = intWords(words) else { return nil }
        return ParsedNumber(whole: value, written: String(value))
    }

    private static func formatAmount(_ symbol: String, _ parsed: ParsedNumber) -> String {
        if let whole = parsed.whole {
            return whole >= 1000 ? "\(symbol)\(grouped(whole))" : "\(symbol)\(whole)"
        }
        return "\(symbol)\(parsed.written)"
    }

    private static func parseHour(_ word: String) -> UInt64? {
        guard let value = intWords([word]), (1...12).contains(value) else { return nil }
        return value
    }

    private static func formatTime(_ words: [String]) -> String? {
        guard words.count >= 2 else { return nil }
        var core = words
        var ampm = ""
        if let last = core.last, ["am", "pm", "a.m", "p.m"].contains(last) {
            ampm = core.removeLast().replacingOccurrences(of: ".", with: "")
        } else if core.count >= 3 {
            let tail0 = core[core.count - 2]
            let tail1 = core[core.count - 1]
            if (tail0 == "a" && tail1 == "m") || (tail0 == "p" && tail1 == "m") {
                ampm = tail0 + tail1
                core.removeLast(2)
            }
        }
        guard !core.isEmpty else { return nil }
        let clockAnchor = core.last.map { clockAnchors.contains($0) } ?? false
        if clockAnchor {
            core.removeLast()
        }
        guard !core.isEmpty else { return nil }
        func suffixed(_ text: String) -> String {
            ampm.isEmpty ? text : "\(text) \(ampm)"
        }
        let secondNorm = core.count >= 2 ? core[1].replacingOccurrences(of: "\u{2019}", with: "'") : ""
        if core.count == 2 && secondNorm == "o'clock" {
            return parseHour(core[0]).map { suffixed("\($0):00") }
        }
        if !ampm.isEmpty && core.count == 1 {
            return parseHour(core[0]).map { "\($0) \(ampm)" }
        }
        if core.count >= 2 {
            let split: Int
            if core.count >= 3
                && core[0] == "twenty"
                && (core[1] == "one" || core[1] == "two" || core[1] == "three") {
                split = 2
            } else {
                split = 1
            }
            let hh: UInt64
            if ampm.isEmpty {
                guard let parsed = intWords(Array(core[..<split])), parsed <= 23 else { return nil }
                hh = parsed
            } else {
                guard split == 1, let parsed = parseHour(core[0]) else { return nil }
                hh = parsed
            }
            if ampm.isEmpty && !clockAnchor && (hh == 19 || hh == 20) {
                return nil
            }
            let rest = Array(core[split...])
            guard !rest.isEmpty else { return nil }
            if rest[0] == "oh" && rest.count == 2 {
                guard !ampm.isEmpty,
                      let mm = intWords(Array(rest.dropFirst())),
                      (1...9).contains(mm) else { return nil }
                return String(format: "%llu:%02llu %@", hh, mm, ampm)
            }
            let explicitMinutes = rest.count == 1
                && rest[0].utf8.count == 2
                && rest[0].utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
            guard let mm = intWords(rest),
                  mm <= 59,
                  explicitMinutes || mm >= 10 else {
                return nil
            }
            return suffixed(String(format: "%llu:%02llu", hh, mm))
        }
        return nil
    }

    /// English ordinal suffix for an arbitrary sum (11–13 mod 100 → "th").
    private static func ordinalSuffix(for value: UInt64) -> String {
        let lastTwo = value % 100
        if (11...13).contains(lastTwo) { return "th" }
        return switch value % 10 {
        case 1: "st"
        case 2: "nd"
        case 3: "rd"
        default: "th"
        }
    }

    static func number(_ tokens: [String]) -> String? {
        let normalized = norms(tokens)
        let count = normalized.count
        guard count > 0 else { return nil }

        if count == 1 && isWritten(normalized[0]) {
            return tokens.first(where: { !norm($0).isEmpty }) ?? tokens[0]
        }
        if count >= 4 && (normalized[count - 1] == "cent" || normalized[count - 1] == "cents") {
            if let at = normalized.firstIndex(where: { currenciesTable[$0] != nil }), at > 0 {
                let symbol = currenciesTable[normalized[at]] ?? ""
                var centsSlice = Array(normalized[(at + 1)..<(count - 1)])
                if centsSlice.first == "and" {
                    centsSlice.removeFirst()
                }
                if let whole = intWords(Array(normalized[..<at])),
                   let cents = intWords(centsSlice),
                   cents < 100 {
                    let wholeText = whole >= 1000 ? grouped(whole) : String(whole)
                    return String(format: "%@%@.%02llu", symbol, wholeText, cents)
                }
            }
        }
        if count >= 2,
           let symbol = currenciesTable[normalized[count - 1]],
           let parsed = numberValue(Array(normalized[..<(count - 1)])) {
            return formatAmount(symbol, parsed)
        }
        if count >= 2,
           normalized[count - 1] == "percent" || normalized[count - 1] == "percentage",
           let parsed = numberValue(Array(normalized[..<(count - 1)])) {
            return "\(parsed.written)%"
        }
        if let time = formatTime(normalized) {
            return time
        }
        if let ordinal = ordinalsTable[normalized[count - 1]] {
            if count == 1 {
                return "\(ordinal.value)\(ordinal.suffix)"
            }
            if let prefix = intWords(Array(normalized[..<(count - 1)])) {
                // Reject non-compound combinations like "one second" or "five first"
                // while preserving "twenty first" (21st), "one hundred and first" (101st),
                // "one hundred eleventh" (111th), and "one hundred ten third" (113th).
                let validPrefix = ordinal.value < 10
                    ? (prefix >= 20 && prefix % 10 == 0)
                    : (prefix >= 100 && prefix % 100 == 0)
                if validPrefix {
                    let (sum, overflow) = prefix.addingReportingOverflow(ordinal.value)
                    if !overflow {
                        // Suffix recomputed from the SUM, not the last word:
                        // "...ten third" sums to 113 → "113th", never "113rd".
                        return "\(sum)\(Self.ordinalSuffix(for: sum))"
                    }
                }
            }
        }
        if count >= 2,
           normalized[count - 1] == "k" || normalized[count - 1] == "grand",
           let value = intWords(Array(normalized[..<(count - 1)])) {
            return "\(value)k"
        }
        if isDigitString(normalized) {
            return digitString(normalized)
        }
        if count >= 3 && normalized[count - 2] == "oh" {
            let last = normalized[count - 1]
            let digit: UInt64? = digitWord(last) ?? (isSingleDigit(last) ? UInt64(last) : nil)
            if let prefix = intWords(Array(normalized[..<(count - 2)])),
               let digit,
               (10...99).contains(prefix) {
                return "\(prefix)0\(digit)"
            }
        }
        return numberValue(normalized)?.written
    }

    static func unit(_ tokens: [String]) -> String? {
        let normalized = norms(tokens)
        let count = normalized.count
        guard count >= 2 else { return nil }
        if count >= 3,
           normalized[count - 2] == "degree" || normalized[count - 2] == "degrees",
           normalized[count - 1] == "fahrenheit" || normalized[count - 1] == "celsius",
           let parsed = numberValue(Array(normalized[..<(count - 2)])) {
            let scale = normalized[count - 1] == "fahrenheit" ? "\u{b0}F" : "\u{b0}C"
            return "\(parsed.written) \(scale)"
        }
        guard let written = unitsTable[normalized[count - 1]],
              let parsed = numberValue(Array(normalized[..<(count - 1)])) else {
            return nil
        }
        if ["second", "minute", "hour", "milligram"].contains(normalized[count - 1]),
           let whole = parsed.whole, whole != 1 {
            return nil
        }
        return "\(parsed.written) \(written)"
    }

    private static func symbolJoin(_ words: [String]) -> String {
        var out = ""
        var index = 0
        while index < words.count {
            let word = words[index]
            let next = index + 1 < words.count ? words[index + 1] : nil
            if word == "forward" && next == "slash" {
                out.append("/")
                index += 2
                continue
            }
            if word == "colon" && next == "colon" {
                out.append("::")
                index += 2
                continue
            }
            out.append(symbolsTable[word] ?? word)
            index += 1
        }
        return out
    }

    static func email(_ tokens: [String]) -> String? {
        let normalized = norms(tokens)
        guard !normalized.isEmpty else { return nil }
        let atIndex = normalized.firstIndex(of: "at")
        if atIndex == nil && !normalized.joined().contains("@") {
            return nil
        }
        if let atIndex {
            let local = Array(normalized[..<atIndex])
            guard !local.isEmpty else { return nil }
            if local.count >= 2 {
                for i in 0..<(local.count - 1) {
                    if symbolsTable[local[i]] == nil && symbolsTable[local[i + 1]] == nil {
                        return nil
                    }
                }
            }
        }
        let joined = symbolJoin(normalized)
        guard joined.filter({ $0 == "@" }).count == 1,
              let atPos = joined.firstIndex(of: "@") else {
            return nil
        }
        let local = joined[..<atPos]
        let domain = joined[joined.index(after: atPos)...]
        guard !local.isEmpty, domain.contains("."),
              let lastDot = domain.lastIndex(of: ".") else {
            return nil
        }
        let tld = domain[domain.index(after: lastDot)...]
        guard tld.unicodeScalars.count >= 2 && tld.unicodeScalars.allSatisfy(\.properties.isAlphabetic) else {
            return nil
        }
        return joined
    }

    static func url(_ tokens: [String]) -> String? {
        let normalized = norms(tokens)
        guard !normalized.isEmpty else { return nil }
        let joined = symbolJoin(normalized)
        let hasScheme = joined.hasPrefix("http://") || joined.hasPrefix("https://") || joined.hasPrefix("www.")
        let host = String(joined.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
        let bare: Bool
        if let tld = extractHostTLD(host) {
            bare = webTLDs.contains(String(tld)) && (joined.contains("/") || normalized.contains("dot"))
        } else {
            bare = false
        }
        return (hasScheme || bare) ? joined : nil
    }

    static func code(_ tokens: [String]) -> String? {
        let normalized = norms(tokens)
        guard !normalized.isEmpty else { return nil }
        if normalized.contains(where: { symbolsTable[$0] != nil || $0 == "forward" }) {
            let joined = symbolJoin(normalized)
            return hasCodeMark(joined) ? joined : nil
        }
        if (2...6).contains(normalized.count) && normalized.allSatisfy(isIdentifier) {
            var out = normalized[0]
            for word in normalized.dropFirst() {
                if let first = word.first {
                    out.append(String(first).uppercased())
                    out.append(contentsOf: word.dropFirst())
                }
            }
            return out
        }
        return nil
    }

    static func format(_ kind: CleanupV3SpanKind, tokens: [String]) -> String? {
        switch kind {
        case .number: number(tokens)
        case .unit: unit(tokens)
        case .email: email(tokens)
        case .url: url(tokens)
        case .code: code(tokens)
        }
    }

    static func formatWithPunctuation(_ kind: CleanupV3SpanKind, tokens: [String]) -> String? {
        guard !tokens.isEmpty else { return format(kind, tokens: tokens) }
        var cores = tokens
        var lead = ""
        let first = cores[0]
        let firstScalars = first.unicodeScalars
        var leadEnd = firstScalars.startIndex
        while leadEnd < firstScalars.endIndex && leadWrapScalars.contains(firstScalars[leadEnd]) {
            leadEnd = firstScalars.index(after: leadEnd)
        }
        if leadEnd > firstScalars.startIndex && leadEnd < firstScalars.endIndex {
            lead = String(firstScalars[..<leadEnd])
            cores[0] = String(firstScalars[leadEnd...])
        }
        let lastIndex = cores.count - 1
        let last = cores[lastIndex]
        let lastScalars = last.unicodeScalars
        var trailStart = lastScalars.endIndex
        while trailStart > lastScalars.startIndex {
            let prev = lastScalars.index(before: trailStart)
            if trailWrapScalars.contains(lastScalars[prev]) {
                trailStart = prev
            } else {
                break
            }
        }
        var trail = ""
        if trailStart < lastScalars.endIndex && trailStart > lastScalars.startIndex {
            trail = String(lastScalars[trailStart...])
            cores[lastIndex] = String(lastScalars[..<trailStart])
        }
        return format(kind, tokens: cores).map { "\(lead)\($0)\(trail)" }
    }
}