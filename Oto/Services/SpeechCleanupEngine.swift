//
//  SpeechCleanupEngine.swift
//  Oto
//
//  Deterministic, zero-LLM speech transcript cleaner (<1 ms):
//    1. Protects URLs, emails, file paths, and inline code spans verbatim.
//    2. Optional spoken formatting commands ("new line", "new paragraph").
//    3. Locale-aware filler word cleanup (um, uh, ah, er, erm, hmm, isolated
//       "you know" / "like") with safe non-English guards (never strips German
//       "er"/"um" or Portuguese "um") and empty-utterance fail-safe.
//    4. Self-correction / reversal resolution ("no wait actually...",
//       "wait no...", "scratch that...", "actually make that...", "sorry I
//       meant...", "or rather...", boundary-isolated "I mean...").
//    5. Immediate stutter / duplicate-word collapse ("I I think" -> "I think")
//       with natural-English allowlist ("had had", "that that", "very very").
//    6. Automatic punctuation & casing normalization (comma-scar repair,
//       sentence-initial & "I" capitalization, question vs statement endings).
//
//  Designed for both final transcripts and live real-time streaming updates
//  (`isStreamingPartial: true` suppresses premature terminal punctuation and
//  incomplete trailing reversal cues so the live caption never flickers).
//

import Foundation

nonisolated enum SpeechCleanupEngine: Sendable {

    // MARK: - Pre-compiled static regexes (zero per-call compilation)

    private static let urlRegex = try! NSRegularExpression(
        pattern: "(?:https?://|www\\.)[^\\s<>()\"']+",
        options: [.caseInsensitive]
    )
    private static let emailRegex = try! NSRegularExpression(
        pattern: "[A-Za-z0-9._%+\\-]+@[A-Za-z0-9.\\-]+\\.[A-Za-z]{2,}",
        options: []
    )
    private static let pathRegex = try! NSRegularExpression(
        pattern: "(?:~|\\.{1,2})?/[\\p{L}\\p{N}._\\-+%@:,/]+",
        options: []
    )
    private static let backtickRegex = try! NSRegularExpression(
        pattern: "`[^`]+`",
        options: []
    )

    // Spoken formatting commands (English, opt-in)
    private static let newParagraphRegex = try! NSRegularExpression(
        pattern: "(?i)(?:[,;]?\\s*)\\bnew\\s+paragraph\\b\\s*[,;.]?\\s*",
        options: []
    )
    private static let newLineRegex = try! NSRegularExpression(
        pattern: "(?i)(?:[,;]?\\s*)\\bnew\\s+line\\b\\s*[,;.]?\\s*",
        options: []
    )

    // English Tier-1 unambiguous vocal fillers (never load-bearing content words).
    // Note: "uh-huh" / "mm-hmm" (affirmative), "mm" (millimeters), and uppercase
    // "ER" (Emergency Room) are intentionally excluded.
    private static let englishPrimaryFillerRegex = try! NSRegularExpression(
        pattern: "(?i)(?<![\\p{L}\\p{N}'\\-])(?-i:(?!ER(?![\\p{L}\\p{N}'\\-])))(?:u+m+h*|u+h+(?!-huh)|e+r+m*|a+h+(?!a)|h+m+|m+m+m+)(?![\\p{L}\\p{N}'\\-])(?:\\s*[,\\-—])?",
        options: []
    )
    // Conservative multi-language fillers (avoids German "er"/"um", Portuguese "um", "mm", etc.)
    private static let universalFillerRegex = try! NSRegularExpression(
        pattern: "(?i)(?<![\\p{L}\\p{N}'\\-])(?:u+h+h*|u+m+m+|e+r+m+|e+u+h+|h+m+m*)(?![\\p{L}\\p{N}'\\-])(?:\\s*[,\\-—])?",
        options: []
    )
    // English Tier-2 discourse fillers ONLY when syntactically isolated by commas
    // or at utterance start with a trailing comma. Uses a positive lookahead on
    // the trailing comma in mid-sentence so consecutive fillers (", like, you know, ")
    // both match in a single pass. Never strips "I like apples" or "Do you know him?".
    private static let englishDiscourseFillerRegex = try! NSRegularExpression(
        pattern: "(?i)(?:^\\s*(?:you\\s+know|like|so\\s+like)\\s*,\\s*|\\s*,\\s*(?:you\\s+know|like)(?=\\s*,))",
        options: []
    )

    // Reversal / self-correction cues (longest phrases first so "no wait actually"
    // wins over "no wait" or "actually").
    private static let reversalCueRegex = try! NSRegularExpression(
        pattern: "(?i)(?:(?:[,;—–\\-]|\\.\\.\\.|[.!?])\\s*|\\s+)(no[\\s,]+wait[\\s,]+actually|wait[\\s,]+no[\\s,]+actually|actually[\\s,]+no[\\s,]+wait|no[\\s,]+actually|wait[\\s,]+actually|actually[\\s,]+make\\s+that|sorry[\\s,]+i\\s+meant|sorry[\\s,]+no|no[\\s,]+wait|wait[\\s,]+no|scratch\\s+that|never\\s+mind|nevermind|make\\s+that|or\\s+rather)(?:\\s*[,;—–:\\-])?(?=\\s|$)",
        options: []
    )
    // Boundary-isolated "I mean" cue: only fires after punctuation (comma/period/dash)
    // so normal prose like "What I mean is..." is never altered.
    private static let iMeanCueRegex = try! NSRegularExpression(
        pattern: "(?i)(?:[,;—–\\-]|\\.\\.\\.|[.!?])\\s*(i\\s+mean)(?:\\s*[,;—–:\\-])?(?=\\s)",
        options: []
    )

    // Immediate stutter / duplicate-word repetition: "the the", "I, I", "we we".
    private static let stutterRegex = try! NSRegularExpression(
        pattern: "(?i)(?<![\\p{L}\\p{N}'\\-])([\\p{L}]+(?:'[\\p{L}]+)?)\\s*,?\\s+\\1(?![\\p{L}\\p{N}'\\-])",
        options: []
    )

    // Punctuation & casing hygiene (spacing/orphan punctuation runs in a single pass below)
    private static let pronounIRegex = try! NSRegularExpression(
        pattern: "(?<![\\p{L}\\p{N}'’_])i(?=(?:'(?:m|ve|ll|d)|’(?:m|ve|ll|d))?(?![\\p{L}\\p{N}'’_]|\\.[\\p{L}]))",
        options: []
    )
    private static let sentenceStartCapRegex = try! NSRegularExpression(
        pattern: "(?:^|[.!?]\\s+|\\n+)([\\p{Ll}])",
        options: []
    )

    // Legitimate English doubled words that stutter collapse must preserve.
    private static let allowedDoubles: Set<String> = [
        "had", "that", "very", "really", "ha", "bye", "no", "so", "much",
    ]

    // Function / anchor words used to scope partial-clause reversal replacements
    // (e.g. "meet on Tuesday, no wait actually on Thursday" -> anchor "on").
    private static let anchorWords: Set<String> = [
        "on", "at", "in", "to", "for", "from", "by", "with", "about", "after",
        "before", "around", "until", "by", "as", "into", "of", "the", "a", "an",
        "my", "your", "our", "their", "this", "that",
    ]

    // Pronouns / clause starters indicating the post-cue phrase is a full clause restart.
    private static let clauseStarters: Set<String> = [
        "i", "i'm", "i'll", "i've", "i'd", "we", "we're", "we'll", "we've",
        "let's", "lets", "you", "you're", "he", "she", "they", "it", "it's",
        "there", "here", "please", "can", "could", "would", "should", "will",
        "do", "don't", "did", "send", "make", "book", "schedule", "call",
        "tell", "ask", "put", "set", "order", "cancel", "change", "move",
    ]

    // Question starters for English automatic question-mark restoration.
    private static let questionFirstWords: Set<String> = [
        "who", "what", "where", "when", "why", "how",
        "is", "are", "was", "were", "am",
        "do", "does", "did",
        "can", "could", "would", "should", "will", "shall",
        "have", "has", "had",
        "won't", "can't", "don't", "doesn't", "didn't", "isn't", "aren't",
        "wasn't", "weren't", "haven't", "hasn't", "wouldn't", "couldn't", "shouldn't",
    ]

    private static let nonQuestionPrefixes: [String] = [
        "how to ", "what a ", "what an ", "where to ", "when to ", "why to ",
        "how much i ", "how nice", "how great", "how cool",
    ]

    private static let trailingQuestionTags: [String] = [
        "right", "isn't it", "aren't they", "don't you", "didn't you",
        "won't you", "can't we", "shouldn't we", "you know",
    ]

    // MARK: - Public API

    /// Cleans a raw or streaming speech transcript deterministically.
    ///
    /// - Parameters:
    ///   - raw: Incoming transcript text.
    ///   - locale: Active dictation locale (`nil` defaults to English rules).
    ///   - settings: Feature toggles (`SpeechCleanupSettings`).
    ///   - isStreamingPartial: When `true`, skips trailing terminal punctuation
    ///     and suppresses incomplete trailing reversal cues to avoid flicker.
    nonisolated static func clean(
        _ raw: String,
        locale: Locale? = nil,
        settings: SpeechCleanupSettings = .current(),
        isStreamingPartial: Bool = false
    ) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, settings.isAnyEnabled else {
            return trimmed
        }

        let langCode = resolvedLanguageCode(for: locale)
        let isEnglish = langCode == "en"

        // 1. Extract protected spans (URLs, emails, paths, inline code) so cleanup
        // never mutates technical tokens.
        let (masked, protectedSpans) = protectSpans(in: trimmed)
        var text = masked

        // 2. Spoken formatting commands (opt-in, English).
        if settings.spokenFormatting, isEnglish {
            text = applySpokenFormatting(text)
        }

        // 3. Filler word removal (locale-aware).
        if settings.removeFillers {
            let beforeFillers = text
            text = removeFillers(text, languageCode: langCode)
            // Fail-safe: never erase the entire utterance if user literally said "Um".
            if !hasAlphanumeric(text) {
                text = beforeFillers
            }
        }

        // 4. Reversals / self-corrections (English).
        if settings.handleReversals, isEnglish {
            let beforeReversals = text
            text = resolveReversals(text, isStreamingPartial: isStreamingPartial)
            if !hasAlphanumeric(text) {
                text = beforeReversals
            }
        }

        // 5. Immediate stutter / word repetition collapse.
        if settings.removeRepetitions {
            text = removeStutters(text)
        }

        // 6. Punctuation & casing hygiene.
        if settings.autoPunctuation {
            text = normalizePunctuationAndCasing(
                text,
                isEnglish: isEnglish,
                isStreamingPartial: isStreamingPartial
            )
        } else {
            // Even with auto-punctuation off, clean up double spaces / orphan
            // punctuation scars left behind by filler or reversal removal.
            text = repairSpacingAndOrphanPunctuation(text)
        }

        // 7. Restore protected spans verbatim and do final whitespace trim.
        text = restoreSpans(in: text, spans: protectedSpans)
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        // Ultimate fail-safe: if every stage somehow left an empty string from
        // non-empty spoken input, return original trimmed text.
        return text.isEmpty ? trimmed : text
    }

    /// Lightweight filler-only pass used to match voice-triggered snippets even
    /// when preceded by a vocal filler (e.g., "um my email" -> "my email").
    nonisolated static func stripLeadingFillers(_ raw: String, locale: Locale? = nil) -> String {
        let langCode = resolvedLanguageCode(for: locale)
        let stripped = removeFillers(raw, languageCode: langCode)
        return repairSpacingAndOrphanPunctuation(stripped)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Stage 1: Span Protection

    private nonisolated static func protectSpans(in text: String) -> (String, [String]) {
        guard text.contains("://") || text.contains("www.") || text.contains("@")
            || text.contains("/") || text.contains("`")
        else {
            return (text, [])
        }
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        var matches: [NSRange] = []
        if text.contains("`") {
            matches += backtickRegex.matches(in: text, options: [], range: full).map(\.range)
        }
        if text.contains("://") || text.contains("www.") {
            matches += urlRegex.matches(in: text, options: [], range: full).map(\.range)
        }
        if text.contains("@") {
            matches += emailRegex.matches(in: text, options: [], range: full).map(\.range)
        }
        if text.contains("/") {
            matches += pathRegex.matches(in: text, options: [], range: full).map(\.range)
        }
        guard !matches.isEmpty else { return (text, []) }

        // Deduplicate & select non-overlapping longest matches.
        matches.sort {
            if $0.location != $1.location { return $0.location < $1.location }
            return $0.length > $1.length
        }
        var accepted: [NSRange] = []
        var cursor = 0
        for r in matches where r.location >= cursor {
            accepted.append(r)
            cursor = r.location + r.length
        }

        let mutable = NSMutableString(string: text)
        var spans = [String](repeating: "", count: accepted.count)
        for idx in (0..<accepted.count).reversed() {
            let r = accepted[idx]
            spans[idx] = ns.substring(with: r)
            // Use an alphabetic-free sentinel that won't trigger word/casing regexes.
            mutable.replaceCharacters(in: r, with: "\u{E000}\(idx)\u{E001}")
        }
        return (mutable as String, spans)
    }

    private nonisolated static func restoreSpans(in text: String, spans: [String]) -> String {
        guard !spans.isEmpty else { return text }
        var out = text
        for (idx, original) in spans.enumerated() {
            out = out.replacingOccurrences(of: "\u{E000}\(idx)\u{E001}", with: original)
        }
        return out
    }

    // MARK: - Stage 2: Spoken Formatting

    private nonisolated static func applySpokenFormatting(_ text: String) -> String {
        var out = replace(newParagraphRegex, in: text, with: "\n\n")
        out = replace(newLineRegex, in: out, with: "\n")
        return out
    }

    // MARK: - Stage 3: Filler Word Removal

    private nonisolated static func removeFillers(_ text: String, languageCode: String) -> String {
        var out = text
        if languageCode == "en" {
            out = replace(englishDiscourseFillerRegex, in: out, with: ", ")
            out = replace(englishPrimaryFillerRegex, in: out, with: "")
        } else {
            // Non-English locales: only strip unambiguous vocal hesitation sounds
            // (uh, umm, erm, hmm) — never valid words like German "er"/"um" or
            // Portuguese "um".
            out = replace(universalFillerRegex, in: out, with: "")
        }
        return out
    }

    // MARK: - Stage 4: Reversals / Self-Corrections

    private nonisolated static func resolveReversals(
        _ input: String,
        isStreamingPartial: Bool
    ) -> String {
        var text = input
        // Iterate up to 32 times so long multi-sentence dictations with many
        // self-corrections or chained reversals resolve completely while
        // guaranteeing a strict upper bound. `searchFrom` advances past
        // unresolvable matches (cue with no preceding speech) instead of
        // abandoning later reversals, and resets after each applied edit
        // (the text before the match is rewritten).
        var searchFrom = 0
        for _ in 0..<32 {
            guard let match = nextReversalMatch(in: text, from: searchFrom) else { break }
            let ns = text as NSString
            let prefix = ns.substring(to: match.range.location)
            let cue = ns.substring(with: match.cueRange).lowercased()
            let suffixRaw = ns.substring(from: match.range.location + match.range.length)
            let suffix = suffixRaw
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: ",;:-—–"))
                .trimmingCharacters(in: .whitespacesAndNewlines)

            // No spoken content before the cue: cannot reverse anything —
            // skip THIS match and keep scanning after it.
            guard hasAlphanumeric(prefix) else {
                searchFrom = match.cueRange.location + match.cueRange.length
                continue
            }

            // Streaming guard: if the user is mid-reversal and hasn't finished
            // saying the replacement yet, leave the partial intact to prevent flicker.
            if isStreamingPartial, !hasAlphanumeric(suffix) {
                break
            }

            // "scratch that" / "never mind" at the very end drops the last clause
            // only if there is an earlier clause to preserve.
            if !hasAlphanumeric(suffix) {
                if cue.contains("scratch that") || cue.contains("never mind") || cue.contains("nevermind") {
                    if let dropped = dropLastClauseIfMultiple(in: prefix) {
                        text = dropped
                        continue
                    }
                }
                break
            }

            // Split suffix into the immediate replacement segment (up to next
            // sentence boundary or reversal cue) and any trailing sentences.
            text = applyReversal(prefix: prefix, cue: cue, suffix: suffix)
            searchFrom = 0
        }
        return text
    }

    private struct ReversalMatch {
        let range: NSRange
        let cueRange: NSRange
    }

    private nonisolated static func nextReversalMatch(in text: String) -> ReversalMatch? {
        nextReversalMatch(in: text, from: 0)
    }

    private nonisolated static func nextReversalMatch(in text: String, from start: Int) -> ReversalMatch? {
        let ns = text as NSString
        let clampedStart = min(max(0, start), ns.length)
        let full = NSRange(location: clampedStart, length: ns.length - clampedStart)
        let primary = reversalCueRegex.firstMatch(in: text, options: [], range: full)
        let iMean = iMeanCueRegex.firstMatch(in: text, options: [], range: full)

        let chosen: NSTextCheckingResult?
        switch (primary, iMean) {
        case (let a?, let b?):
            chosen = a.range.location <= b.range.location ? a : b
        case (let a?, nil):
            chosen = a
        case (nil, let b?):
            chosen = b
        case (nil, nil):
            return nil
        }
        guard let chosen, chosen.numberOfRanges >= 2 else { return nil }
        return ReversalMatch(range: chosen.range, cueRange: chosen.range(at: 1))
    }

    private nonisolated static func dropLastClauseIfMultiple(in prefix: String) -> String? {
        // Find the last sentence terminator inside prefix.
        let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let boundary = trimmed.lastIndex(where: { $0 == "." || $0 == "!" || $0 == "?" || $0 == "\n" }) else {
            return nil
        }
        let kept = String(trimmed[...boundary]).trimmingCharacters(in: .whitespacesAndNewlines)
        return hasAlphanumeric(kept) ? kept : nil
    }

    private nonisolated static func applyReversal(
        prefix: String,
        cue: String,
        suffix: String
    ) -> String {
        // Separate any already-completed earlier sentences from the active clause
        // being corrected.
        let (earlierSentences, activeClause) = splitLastSentence(prefix)
        let activeTrimmed = activeClause.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeWords = tokenizeWords(activeTrimmed)
        let suffixClause = firstClause(of: suffix)
        let suffixWords = tokenizeWords(suffixClause)

        guard !activeWords.isEmpty, !suffixWords.isEmpty else {
            return joinSentences(earlierSentences, suffix)
        }

        // Case 1: Full-clause reset ("scratch that", "never mind") OR the
        // replacement begins with a clause starter (subject/imperative verb) and
        // has >= 2 words, OR the replacement repeats the active clause's opening word.
        let firstSuffixLower = suffixWords[0].normalized
        let firstActiveLower = activeWords[0].normalized
        let isFullResetCue = cue.contains("scratch that") || cue.contains("never mind") || cue.contains("nevermind")
        if isFullResetCue
            || (suffixWords.count >= 2 && clauseStarters.contains(firstSuffixLower))
            || (suffixWords.count >= 2 && firstSuffixLower == firstActiveLower)
        {
            return joinSentences(earlierSentences, suffix)
        }

        // Case 2: Shared prepositional / determiner anchor near the tail of the
        // active clause (e.g. "Let's meet on Tuesday" + "on Thursday" -> "Let's meet on Thursday";
        // "Put it in the folder" + "on the desktop" -> replace from last preposition "in").
        if anchorWords.contains(firstSuffixLower) {
            // Exact matching anchor word in active clause (search backwards).
            if let anchorIdx = activeWords.lastIndex(where: { $0.normalized == firstSuffixLower }) {
                let keptPrefix = sliceBefore(word: activeWords[anchorIdx], in: activeTrimmed)
                let combined = keptPrefix.isEmpty ? suffix : "\(keptPrefix) \(suffix)"
                return joinSentences(earlierSentences, combined)
            }
            // Different preposition ("in the folder" -> "on the desktop"): replace
            // from the last preposition in activeClause.
            let prepositions: Set<String> = ["on", "at", "in", "to", "for", "from", "by", "with", "into", "about"]
            if prepositions.contains(firstSuffixLower),
               let prepIdx = activeWords.lastIndex(where: { prepositions.contains($0.normalized) })
            {
                let keptPrefix = sliceBefore(word: activeWords[prepIdx], in: activeTrimmed)
                let combined = keptPrefix.isEmpty ? suffix : "\(keptPrefix) \(suffix)"
                return joinSentences(earlierSentences, combined)
            }
        }

        // Case 3: Shared trailing unit / head word (e.g. "for 5 minutes" + "10 minutes"
        // -> replace "5 minutes" with "10 minutes").
        if suffixWords.count >= 2,
           let lastSuffixWord = suffixWords.last?.normalized,
           let matchIdx = activeWords.lastIndex(where: { $0.normalized == lastSuffixWord })
        {
            let replaceStart = max(0, matchIdx - (suffixWords.count - 1))
            let keptPrefix = sliceBefore(word: activeWords[replaceStart], in: activeTrimmed)
            let combined = keptPrefix.isEmpty ? suffix : "\(keptPrefix) \(suffix)"
            return joinSentences(earlierSentences, combined)
        }

        // Case 4: Short tail-phrase replacement (1–3 words, e.g. "Send it to Bob"
        // + "Alice" -> "Send it to Alice"; "at 3 pm" + "4 pm" -> "at 4 pm").
        if suffixWords.count <= 3, activeWords.count > suffixWords.count {
            let replaceCount = suffixWords.count
            let replaceStart = activeWords.count - replaceCount
            let keptPrefix = sliceBefore(word: activeWords[replaceStart], in: activeTrimmed)
            let combined = keptPrefix.isEmpty ? suffix : "\(keptPrefix) \(suffix)"
            return joinSentences(earlierSentences, combined)
        }

        // Default: replace the entire active clause cleanly.
        return joinSentences(earlierSentences, suffix)
    }

    private struct WordToken {
        let range: Range<String.Index>
        let raw: String
        let normalized: String
    }

    private static let tokenEdgeTrimChars = CharacterSet(charactersIn: "'’-")
    private static let terminalPunctSet: Set<Character> = [".", "!", "?", ":", ";", "…", "。", "！", "？"]

    private nonisolated static func tokenizeWords(_ text: String) -> [WordToken] {
        var tokens: [WordToken] = []
        var idx = text.startIndex
        while idx < text.endIndex {
            // Skip non-word characters, stopping at protected-span sentinels
            // (U+E000…idx…U+E001) so sentinels preceded by whitespace or
            // punctuation are tokenized atomically and never leak raw U+E000.
            while idx < text.endIndex, !isWordChar(text[idx]), text[idx] != "\u{E000}" {
                idx = text.index(after: idx)
            }
            guard idx < text.endIndex else { break }
            if text[idx] == "\u{E000}" {
                var end = idx
                while end < text.endIndex, text[end] != "\u{E001}" {
                    end = text.index(after: end)
                }
                if end < text.endIndex {
                    let raw = String(text[idx...end])
                    let after = text.index(after: end)
                    tokens.append(WordToken(range: idx..<after, raw: raw, normalized: raw.lowercased()))
                    idx = after
                    continue
                }
                idx = text.index(after: idx)
                continue
            }
            let start = idx
            while idx < text.endIndex, isWordChar(text[idx]) || text[idx] == "'" || text[idx] == "’" || text[idx] == "-" {
                idx = text.index(after: idx)
            }
            let raw = String(text[start..<idx]).trimmingCharacters(in: tokenEdgeTrimChars)
            if !raw.isEmpty {
                let norm = raw.lowercased().replacingOccurrences(of: "’", with: "'")
                tokens.append(WordToken(range: start..<idx, raw: raw, normalized: norm))
            }
        }
        return tokens
    }

    private nonisolated static func isWordChar(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber
    }

    private nonisolated static func sliceBefore(word: WordToken, in text: String) -> String {
        String(text[..<word.range.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static func splitLastSentence(_ prefix: String) -> (earlier: String, active: String) {
        let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        // Find the last sentence-ending punctuation followed by whitespace (or newline).
        var lastEnd: String.Index?
        var i = trimmed.startIndex
        while i < trimmed.endIndex {
            let ch = trimmed[i]
            if ch == "." || ch == "!" || ch == "?" || ch == "\n" {
                let next = trimmed.index(after: i)
                if next < trimmed.endIndex, (ch == "\n" || trimmed[next].isWhitespace) {
                    lastEnd = next
                }
            }
            i = trimmed.index(after: i)
        }
        guard let split = lastEnd else {
            return ("", trimmed)
        }
        let earlier = String(trimmed[..<split]).trimmingCharacters(in: .whitespacesAndNewlines)
        let active = String(trimmed[split...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (earlier, active)
    }

    private nonisolated static func firstClause(of suffix: String) -> String {
        // Stop at the EARLIEST of first sentence terminator / next reversal
        // cue so clause-length heuristics measure only the replacement
        // phrase itself. (Checking terminator first across the whole suffix
        // let a cue before a later period inflate the measured clause.)
        let terminatorClause = suffix.firstIndex(where: { $0 == "." || $0 == "!" || $0 == "?" || $0 == "\n" })
            .map { String(suffix[..<$0]) }
        let cueClause = nextReversalMatch(in: suffix).map {
            (suffix as NSString).substring(to: $0.range.location)
        }
        switch (terminatorClause, cueClause) {
        case let (a?, b?):
            return a.utf16.count <= b.utf16.count ? a : b
        case let (a?, nil):
            return a
        case let (nil, b?):
            return b
        case (nil, nil):
            return suffix
        }
    }

    private nonisolated static func joinSentences(_ earlier: String, _ current: String) -> String {
        let a = earlier.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        if a.hasSuffix("\n") { return a + b }
        return "\(a) \(b)"
    }

    // MARK: - Stage 5: Stutter / Repetition Collapse

    private nonisolated static func removeStutters(_ input: String) -> String {
        var text = input
        // Up to 4 passes handles triple stutters ("I I I think" -> "I think").
        for _ in 0..<4 {
            let ns = text as NSString
            let full = NSRange(location: 0, length: ns.length)
            let matches = stutterRegex.matches(in: text, options: [], range: full)
            guard !matches.isEmpty else { break }

            let mutable = NSMutableString(string: text)
            var changed = false
            for match in matches.reversed() {
                guard match.numberOfRanges >= 2 else { continue }
                let wordRange = match.range(at: 1)
                let word = ns.substring(with: wordRange)
                if allowedDoubles.contains(word.lowercased()) {
                    continue
                }
                mutable.replaceCharacters(in: match.range, with: word)
                changed = true
            }
            if !changed { break }
            text = mutable as String
        }
        return text
    }

    // MARK: - Stage 6: Automatic Punctuation & Casing

    /// Single-pass equivalent of the former five sequential regex passes
    /// (multi-comma collapse → comma-before-terminal drop → space-before-
    /// punct removal → missing-space insertion → leading-punct strip →
    /// punct-after-newline drop → multi-space collapse → trim). Composition
    /// order matters and is preserved: comma runs resolve BEFORE the
    /// terminal-drop check (",, ." → "."), missing space inserts only on
    /// direct punct+letter adjacency for , ; ! ? (never . or :), and a
    /// single pending space is emitted only before real content.
    private static let leadingStripSet: Set<Character> = [",", ";", ":", "-", "—", "–"]
    private static let spaceBeforePunctSet: Set<Character> = [",", ".", ";", ":", "!", "?"]
    private static let missingSpaceAfterSet: Set<Character> = [",", ";", "!", "?"]
    private static let afterNewlineDropSet: Set<Character> = [",", ";", ":"]

    private nonisolated static func repairSpacingAndOrphanPunctuation(_ input: String) -> String {
        let chars = Array(input)
        let count = chars.count
        guard count > 0 else { return "" }

        var out = ""
        out.reserveCapacity(count)
        var idx = 0

        // Leading purge (only when the text opens with a strippable char).
        let first = chars[0]
        if first.isWhitespace || leadingStripSet.contains(first) {
            while idx < count, chars[idx].isWhitespace || leadingStripSet.contains(chars[idx]) {
                idx += 1
            }
        }

        var pendingSpace = false
        func flushPendingSpace() {
            if pendingSpace {
                out.append(" ")
                pendingSpace = false
            }
        }

        while idx < count {
            let ch = chars[idx]

            if ch == " " || ch == "\t" {
                pendingSpace = true
                idx += 1
                continue
            }

            if ch == "\n" {
                flushPendingSpace()
                out.append("\n")
                idx += 1
                // Drop repeated `[ \t]*[,;:]+[ \t]*` runs right after the newline
                // (e.g. `"hello\n, , world"` after filler deletion).
                while true {
                    var j = idx
                    while j < count, chars[j] == " " || chars[j] == "\t" { j += 1 }
                    var k = j
                    while k < count, afterNewlineDropSet.contains(chars[k]) { k += 1 }
                    if k > j {
                        while k < count, chars[k] == " " || chars[k] == "\t" { k += 1 }
                        idx = k
                    } else {
                        break
                    }
                }
                continue
            }

            if ch == "," {
                // Scan the comma run: commas separated by whitespace.
                var commas = 0
                var probe = idx
                while probe < count {
                    if chars[probe] == "," {
                        commas += 1
                        probe += 1
                        while probe < count, chars[probe].isWhitespace { probe += 1 }
                    } else {
                        break
                    }
                }
                let isTerminal = probe < count && (chars[probe] == "." || chars[probe] == "!" || chars[probe] == "?")
                if isTerminal {
                    // Comma(s) before terminal punctuation: drop entirely.
                    let term = chars[probe]
                    pendingSpace = false
                    out.append(term)
                    if missingSpaceAfterSet.contains(term), probe + 1 < count, chars[probe + 1].isLetter {
                        out.append(" ")
                    }
                    idx = probe + 1
                } else {
                    // Space before comma removed; run collapses to one comma.
                    pendingSpace = false
                    out.append(",")
                    if commas >= 2 {
                        // Trailing whitespace of the run was consumed by the
                        // pattern; missing-space inserts before a letter.
                        if probe < count, chars[probe].isLetter {
                            out.append(" ")
                        }
                        idx = probe
                    } else {
                        // Single comma: missing-space only on DIRECT adjacency.
                        if idx + 1 < count, chars[idx + 1].isLetter {
                            out.append(" ")
                        }
                        idx += 1
                    }
                }
                continue
            }

            if spaceBeforePunctSet.contains(ch) {
                pendingSpace = false
                out.append(ch)
                if missingSpaceAfterSet.contains(ch), idx + 1 < count, chars[idx + 1].isLetter {
                    out.append(" ")
                }
                idx += 1
                continue
            }

            flushPendingSpace()
            out.append(ch)
            idx += 1
        }

        // Trailing pending space is the old final trim's trailing half
        // (leading was stripped above when applicable).
        return out
    }

    private nonisolated static func normalizePunctuationAndCasing(
        _ input: String,
        isEnglish: Bool,
        isStreamingPartial: Bool
    ) -> String {
        var out = repairSpacingAndOrphanPunctuation(input)
        guard !out.isEmpty else { return out }

        // Capitalize standalone English "i" / "i'm" / "i've" / "i'll" / "i'd".
        if isEnglish {
            out = replace(pronounIRegex, in: out, with: "I")
        }

        // Capitalize first letter of utterance and after sentence terminators / newlines.
        out = capitalizeSentenceStarts(out)

        // Add terminal punctuation on final (non-streaming) multi-word sentences.
        if !isStreamingPartial {
            out = ensureTerminalPunctuation(out, isEnglish: isEnglish)
        }
        return out
    }

    private nonisolated static func capitalizeSentenceStarts(_ text: String) -> String {
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        let matches = sentenceStartCapRegex.matches(in: text, options: [], range: full)
        guard !matches.isEmpty else { return text }

        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            guard match.numberOfRanges >= 2 else { continue }
            let letterRange = match.range(at: 1)
            let letter = ns.substring(with: letterRange)
            mutable.replaceCharacters(in: letterRange, with: letter.localizedUppercase)
        }
        return mutable as String
    }

    private nonisolated static func ensureTerminalPunctuation(_ text: String, isEnglish: Bool) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return trimmed }

        // Already ends with punctuation or closing quote/bracket after punctuation.
        if terminalPunctSet.contains(last) {
            return trimmed
        }
        if (last == "\"" || last == "'" || last == "”" || last == "’" || last == ")"),
           trimmed.count >= 2
        {
            let prev = trimmed[trimmed.index(before: trimmed.index(before: trimmed.endIndex))]
            if terminalPunctSet.contains(prev) {
                return trimmed
            }
        }
        // Strip dangling trailing comma before adding terminal punctuation.
        var base = trimmed
        while base.last == "," {
            base.removeLast()
            base = base.trimmingCharacters(in: .whitespaces)
        }
        guard !base.isEmpty else { return trimmed }

        // Inspect only the final sentence/line for question vs statement.
        let (earlier, lastSentence) = splitLastSentence(base)
        let words = tokenizeWords(lastSentence)
        // Avoid forcing a period onto standalone 1–2 word fragments / commands
        // (e.g. "OK", "Hello world"), while still punctuating multi-sentence
        // or multi-line utterances whose final line is short.
        let minWordsForPeriod = earlier.isEmpty ? 3 : 2
        guard words.count >= minWordsForPeriod else { return base }

        if isEnglish, looksLikeEnglishQuestion(lastSentence: lastSentence, words: words) {
            return base + "?"
        }
        return base + "."
    }

    private static let whQuestionWords: Set<String> = [
        "what", "where", "when", "why", "how", "which",
    ]
    private static let cleftSubjectWords: Set<String> = [
        "i", "i'm", "i've", "i'll", "i'd", "we", "we're", "we've", "we'll",
        "you", "you're", "you've", "he", "she", "they", "it", "this", "that", "there",
    ]

    private nonisolated static func looksLikeEnglishQuestion(
        lastSentence: String,
        words: [WordToken]
    ) -> Bool {
        guard let first = words.first?.normalized else { return false }
        let lowerSentence = lastSentence.lowercased()
        for prefix in nonQuestionPrefixes where lowerSentence.hasPrefix(prefix) {
            return false
        }
        if questionFirstWords.contains(first) {
            // Declarative WH-cleft clauses like "What I mean is...", "Where we
            // went was...", "When you finish..." have a subject pronoun right
            // after the WH-word rather than an inverted auxiliary.
            if whQuestionWords.contains(first),
               words.count >= 2,
               cleftSubjectWords.contains(words[1].normalized)
            {
                return false
            }
            return true
        }
        for tag in trailingQuestionTags where lowerSentence.hasSuffix(", \(tag)") || lowerSentence.hasSuffix(" \(tag)") {
            return true
        }
        return false
    }

    // MARK: - Helpers

    private nonisolated static func resolvedLanguageCode(for locale: Locale?) -> String {
        guard let locale else { return "en" }
        return locale.language.languageCode?.identifier.lowercased() ?? "en"
    }

    private nonisolated static func hasAlphanumeric(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v < 0x80 {
                if (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A) {
                    return true
                }
            } else if scalar.properties.isAlphabetic || scalar.properties.numericType != nil {
                return true
            }
        }
        return false
    }

    private nonisolated static func replace(
        _ regex: NSRegularExpression,
        in text: String,
        with template: String
    ) -> String {
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }
}
