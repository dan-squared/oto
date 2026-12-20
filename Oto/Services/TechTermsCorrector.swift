//
//  TechTermsCorrector.swift
//  Oto
//
//  Deterministic, zero-model tech & acronym normalizer adapted from
//  anomalyco/hex `src/dictation/tech_words.rs` (MIT License).
//
//  Two sub-millisecond passes over English transcripts:
//  1. Joins spoken letter runs into standard acronyms/terms ("a p i" -> "API",
//     "p r s" -> "PRs", "c i c d" -> "CI/CD", "Air P O D s" -> "AirPods").
//     Never joins pure "a"/"I" runs; longest matching run wins ("a p r" -> "a PR").
//  2. Recases unambiguous tech/brand spellings ("github" -> "GitHub",
//     "swiftui" -> "SwiftUI", "npm" -> "npm", "macos" -> "macOS", "api" -> "API")
//     while leaving ambiguous English words ("cd", "ram", "id", "os"), URLs,
//     emails, file paths, and inline `code` untouched. User Dictionary always wins.
//

import Foundation
import Synchronization

nonisolated enum TechTermsCorrector: Sendable {
    private struct Term: Sendable {
        let written: String
        let recase: Bool
        let plural: Bool
        let lettersKey: String

        init(_ written: String, recase: Bool, plural: Bool) {
            self.written = written
            self.recase = recase
            self.plural = plural
            self.lettersKey = written.lowercased().filter(\.isLetter)
        }
    }

    private static let builtInTerms: [Term] = [
        // Acronyms & protocols
        Term("AI", recase: false, plural: true),
        Term("ANE", recase: true, plural: false),
        Term("API", recase: true, plural: true),
        Term("AWS", recase: true, plural: false),
        Term("CD", recase: false, plural: true),
        Term("CDN", recase: true, plural: true),
        Term("CI", recase: false, plural: false),
        Term("CI/CD", recase: true, plural: false),
        Term("CLI", recase: true, plural: true),
        Term("CPU", recase: true, plural: true),
        Term("CSS", recase: true, plural: false),
        Term("CSV", recase: true, plural: true),
        Term("DNS", recase: true, plural: false),
        Term("DOM", recase: false, plural: false),
        Term("EOF", recase: true, plural: false),
        Term("FPS", recase: true, plural: false),
        Term("GCP", recase: true, plural: false),
        Term("GPU", recase: true, plural: true),
        Term("gRPC", recase: true, plural: false),
        Term("GUI", recase: true, plural: true),
        Term("HFP", recase: true, plural: false),
        Term("HTML", recase: true, plural: false),
        Term("HTTP", recase: true, plural: false),
        Term("HTTPS", recase: true, plural: false),
        Term("IDE", recase: true, plural: false),
        Term("iOS", recase: true, plural: false),
        Term("IP", recase: false, plural: true),
        Term("iPadOS", recase: true, plural: false),
        Term("JSON", recase: true, plural: false),
        Term("JWT", recase: true, plural: true),
        Term("LLM", recase: true, plural: true),
        Term("macOS", recase: true, plural: false),
        Term("MCP", recase: true, plural: true),
        Term("ML", recase: false, plural: false),
        Term("NDA", recase: true, plural: true),
        Term("NPU", recase: true, plural: true),
        Term("OAuth", recase: true, plural: false),
        Term("OCR", recase: true, plural: false),
        Term("OS", recase: false, plural: false),
        Term("PDF", recase: true, plural: true),
        Term("PNG", recase: true, plural: true),
        Term("PR", recase: false, plural: true),
        Term("QA", recase: false, plural: false),
        Term("RAM", recase: false, plural: false),
        Term("REST", recase: false, plural: false),
        Term("RGB", recase: true, plural: false),
        Term("SDK", recase: true, plural: true),
        Term("SEO", recase: true, plural: false),
        Term("SQL", recase: true, plural: false),
        Term("SSH", recase: true, plural: false),
        Term("SSL", recase: true, plural: false),
        Term("SSO", recase: true, plural: false),
        Term("SVG", recase: true, plural: true),
        Term("TCC", recase: true, plural: false),
        Term("TCP", recase: true, plural: false),
        Term("TLS", recase: true, plural: false),
        Term("UDP", recase: true, plural: false),
        Term("UI", recase: false, plural: true),
        Term("URI", recase: true, plural: true),
        Term("URL", recase: true, plural: true),
        Term("USB", recase: true, plural: false),
        Term("UTF", recase: true, plural: false),
        Term("UUID", recase: true, plural: true),
        Term("UX", recase: true, plural: false),
        Term("VM", recase: false, plural: true),
        Term("VPN", recase: true, plural: true),
        Term("WASM", recase: true, plural: false),
        Term("XML", recase: true, plural: false),
        Term("YAML", recase: true, plural: false),

        // Unambiguous brands, tools, and frameworks
        Term("AirPods", recase: true, plural: false),
        Term("Anthropic", recase: true, plural: false),
        Term("AppKit", recase: true, plural: false),
        Term("AVFoundation", recase: true, plural: false),
        Term("Cloudflare", recase: true, plural: false),
        Term("CoreAudio", recase: true, plural: false),
        Term("CoreML", recase: true, plural: false),
        Term("Docker", recase: false, plural: false),
        Term("FastAPI", recase: true, plural: false),
        Term("Figma", recase: true, plural: false),
        Term("GitHub", recase: true, plural: false),
        Term("GitLab", recase: true, plural: false),
        Term("GraphQL", recase: true, plural: false),
        Term("Homebrew", recase: true, plural: false),
        Term("iCloud", recase: true, plural: false),
        Term("iMessage", recase: true, plural: false),
        Term("iPad", recase: true, plural: true),
        Term("iPhone", recase: true, plural: true),
        Term("JavaScript", recase: true, plural: false),
        Term("kubectl", recase: true, plural: false),
        Term("Kubernetes", recase: true, plural: false),
        Term("LinkedIn", recase: true, plural: false),
        Term("MacBook", recase: true, plural: true),
        Term("MongoDB", recase: true, plural: false),
        Term("MySQL", recase: true, plural: false),
        Term("Next.js", recase: true, plural: false),
        Term("Node.js", recase: true, plural: false),
        Term("npm", recase: true, plural: false),
        Term("NumPy", recase: true, plural: false),
        Term("OpenAI", recase: true, plural: false),
        Term("pnpm", recase: true, plural: false),
        Term("PostgreSQL", recase: true, plural: false),
        Term("PyTorch", recase: true, plural: false),
        Term("Redis", recase: true, plural: false),
        Term("SQLite", recase: true, plural: false),
        Term("Supabase", recase: true, plural: false),
        Term("SwiftUI", recase: true, plural: false),
        Term("Tailwind", recase: false, plural: false),
        Term("TestFlight", recase: true, plural: false),
        Term("TypeScript", recase: true, plural: false),
        Term("Vercel", recase: true, plural: false),
        Term("Vite", recase: false, plural: false),
        Term("VSCode", recase: true, plural: false),
        Term("WebAssembly", recase: true, plural: false),
        Term("WebGPU", recase: true, plural: false),
        Term("WebSocket", recase: true, plural: true),
        Term("WhatsApp", recase: true, plural: false),
        Term("Xcode", recase: true, plural: false),
        Term("YouTube", recase: true, plural: false),
    ]

    private static let byLetters: [String: Term] = {
        var map: [String: Term] = [:]
        for term in builtInTerms {
            map[term.lettersKey] = term
        }
        return map
    }()

    private static let pluralByLetters: [String: Term] = {
        var map: [String: Term] = [:]
        for term in builtInTerms where term.plural {
            map[term.lettersKey + "s"] = term
        }
        return map
    }()

    /// Multi-word spoken phrases with a unique standard spelling.
    private static let multiWordPhrases: [(tokens: [String], written: String)] = [
        (["air", "p", "o", "d", "s"], "AirPods"),
        (["air", "p", "o", "d"], "AirPods"),
        (["air", "pods"], "AirPods"),
        (["air", "pod"], "AirPod"),
        (["c", "i", "c", "d"], "CI/CD"),
        (["ci", "cd"], "CI/CD"),
        (["core", "m", "l"], "Core ML"),
        (["core", "ml"], "Core ML"),
        (["swift", "u", "i"], "SwiftUI"),
        (["swift", "ui"], "SwiftUI"),
        (["next", "j", "s"], "Next.js"),
        (["node", "j", "s"], "Node.js"),
        (["vs", "code"], "VS Code"),
        (["v", "s", "code"], "VS Code"),
        (["open", "a", "i"], "OpenAI"),
        (["open", "ai"], "OpenAI"),
        (["git", "hub"], "GitHub"),
        (["git", "lab"], "GitLab"),
        (["graph", "q", "l"], "GraphQL"),
        (["type", "script"], "TypeScript"),
        (["java", "script"], "JavaScript"),
        (["mac", "o", "s"], "macOS"),
        (["mac", "os"], "macOS"),
        (["i", "o", "s"], "iOS"),
        (["x", "code"], "Xcode"),
        (["chat", "g", "p", "t"], "ChatGPT"),
    ]

    private static let protectedSpanRegex = try! NSRegularExpression(
        pattern: "`[^`]+`|(?:https?://|www\\.)[^\\s<>()\"']+|[A-Za-z0-9._%+\\-]+@[A-Za-z0-9.\\-]+\\.[A-Za-z]{2,}|(?:~|\\.{1,2})?/[\\p{L}\\p{N}._\\-+%@:,/]+",
        options: [.caseInsensitive]
    )

    private struct Token {
        let range: Range<String.Index>
        let raw: Substring
        let leadPunct: Substring
        let core: Substring
        let possessive: Substring
        let trailPunct: Substring
        let lowerCore: String
        /// True when `raw` looks like a single spoken letter ("a", "P.", "i").
        let singleLetter: Character?
        let isProtected: Bool
    }

    static func apply(
        to text: String,
        userVocabulary: [String] = [],
        locale: Locale? = nil
    ) -> String {
        guard !text.isEmpty else { return text }
        let lang = locale?.language.languageCode?.identifier.lowercased() ?? "en"
        guard lang == "en" else { return text }

        // User-listed terms override built-in spellings when their letters match.
        // Keyed on ALPHANUMERICS (letters-only keys collapsed "oauth2" onto
        // "oauth", corrupting both). Cached single-entry by exact vocabulary
        // array: rebuilt from scratch on every dictation otherwise.
        let userByLetters = Self.cachedUserByLetters(userVocabulary)

        let protectedRanges = findProtectedRanges(in: text)
        let tokens = tokenize(text, protectedRanges: protectedRanges)
        guard !tokens.isEmpty else { return text }

        var output = ""
        output.reserveCapacity(text.count)
        var cursor = text.startIndex
        var i = 0

        while i < tokens.count {
            let token = tokens[i]
            if token.isProtected {
                i += 1
                continue
            }

            // 1. Multi-word spoken phrase match ("air p o d" -> "AirPods", "ci cd" -> "CI/CD").
            if let (span, replacement) = matchMultiWord(tokens: tokens, at: i, userByLetters: userByLetters) {
                let first = tokens[i]
                let last = tokens[i + span - 1]
                output.append(contentsOf: text[cursor..<first.range.lowerBound])
                output.append(contentsOf: first.leadPunct)
                output.append(replacement)
                output.append(contentsOf: last.possessive)
                output.append(contentsOf: last.trailPunct)
                cursor = last.range.upperBound
                i += span
                continue
            }

            // 2. Spoken letter runs ("a p i", "A. P. I.", "p r s" -> "API", "PRs").
            if let (span, replacement) = matchSpokenLetters(tokens: tokens, at: i, userByLetters: userByLetters) {
                let first = tokens[i]
                let last = tokens[i + span - 1]
                // Drop the abbreviation dot on dotted runs ("A. P. I. keys" -> "API keys")
                // unless it terminates the sentence (end of text or next word starts capitalized).
                let nextIndex = i + span
                let dropAbbrevDot = first.trailPunct == "."
                    && last.trailPunct == "."
                    && nextIndex < tokens.count
                    && tokens[nextIndex].core.first?.isLowercase == true
                output.append(contentsOf: text[cursor..<first.range.lowerBound])
                output.append(contentsOf: first.leadPunct)
                output.append(replacement)
                output.append(contentsOf: last.possessive)
                if !dropAbbrevDot {
                    output.append(contentsOf: last.trailPunct)
                }
                cursor = last.range.upperBound
                i += span
                continue
            }

            // 3. Single-token unambiguous recase ("github" -> "GitHub", "apis" -> "APIs").
            if let replacement = matchSingleToken(token, userByLetters: userByLetters) {
                if replacement != token.core {
                    // Dotted acronym mid-sentence ("a.p.i. keys" or "a.p.i., which"):
                    // drop the leading abbreviation dot while keeping any following
                    // punctuation (e.g. comma), unless it ends the sentence.
                    let trailAfterAbbrevDot: Substring
                    if token.core.contains("."), token.trailPunct.hasPrefix(".") {
                        let rest = token.trailPunct.dropFirst()
                        let endsSentence = rest.isEmpty
                            && (i + 1 >= tokens.count || tokens[i + 1].core.first?.isLowercase != true)
                        trailAfterAbbrevDot = endsSentence ? token.trailPunct : rest
                    } else {
                        trailAfterAbbrevDot = token.trailPunct
                    }
                    output.append(contentsOf: text[cursor..<token.range.lowerBound])
                    output.append(contentsOf: token.leadPunct)
                    output.append(replacement)
                    output.append(contentsOf: token.possessive)
                    output.append(contentsOf: trailAfterAbbrevDot)
                    cursor = token.range.upperBound
                }
            }

            i += 1
        }

        if cursor == text.startIndex {
            return text
        }
        output.append(contentsOf: text[cursor..<text.endIndex])
        return output
    }

    // MARK: - Private matching

    private static let leadChars: Set<Character> = ["(", "[", "{", "\"", "'", "“", "‘"]
    private static let trailChars: Set<Character> = [",", ".", "?", "!", ";", ":", ")", "]", "}", "\"", "'", "”", "’"]
    private static let multiWordByFirst: [String: [(tokens: [String], written: String, lettersKey: String)]] = {
        var map: [String: [(tokens: [String], written: String, lettersKey: String)]] = [:]
        for phrase in multiWordPhrases {
            guard let first = phrase.tokens.first else { continue }
            let key = phrase.written.lowercased().filter { $0.isLetter || $0.isNumber }
            map[first, default: []].append((phrase.tokens, phrase.written, key))
        }
        return map
    }()

    private static func matchMultiWord(
        tokens: [Token],
        at start: Int,
        userByLetters: [String: String]
    ) -> (span: Int, replacement: String)? {
        guard let candidates = multiWordByFirst[tokens[start].lowerCore] else { return nil }
        for phrase in candidates {
            let count = phrase.tokens.count
            guard start + count <= tokens.count else { continue }
            var matched = true
            for offset in 0..<count {
                let tok = tokens[start + offset]
                if tok.isProtected { matched = false; break }
                if offset > 0 && !tok.leadPunct.isEmpty { matched = false; break }
                if offset < count - 1 {
                    let allowedInner = tok.trailPunct.isEmpty || tok.trailPunct == "."
                    if !allowedInner || !tok.possessive.isEmpty { matched = false; break }
                }
                if tok.lowerCore != phrase.tokens[offset] {
                    matched = false
                    break
                }
            }
            if matched {
                return (count, userByLetters[phrase.lettersKey] ?? phrase.written)
            }
        }
        return nil
    }

    private static func matchSpokenLetters(
        tokens: [Token],
        at start: Int,
        userByLetters: [String: String]
    ) -> (span: Int, replacement: String)? {
        guard tokens[start].singleLetter != nil else { return nil }
        let maxRun = min(6, tokens.count - start)
        guard maxRun >= 2 else { return nil }

        // Try longest run first so "a p r" matches "PR" after skipping "a",
        // while "a p i" matches "API" as a 3-letter run.
        var best: (span: Int, replacement: String)?
        for len in stride(from: maxRun, through: 2, by: -1) {
            var letters = ""
            var valid = true
            var allAOrI = true
            for offset in 0..<len {
                let tok = tokens[start + offset]
                if tok.isProtected { valid = false; break }
                if offset > 0 && !tok.leadPunct.isEmpty { valid = false; break }
                if offset < len - 1 {
                    let allowedInner = tok.trailPunct.isEmpty || tok.trailPunct == "."
                    if !allowedInner || !tok.possessive.isEmpty { valid = false; break }
                }
                guard let ch = tok.singleLetter else { valid = false; break }
                if ch != "a" && ch != "i" { allAOrI = false }
                letters.append(ch)
            }
            guard valid, !allAOrI else { continue }

            // Direct acronym match (user dictionary wins over built-in list).
            if let userWritten = userByLetters[letters] {
                best = (len, userWritten)
                break
            }
            if let term = byLetters[letters] {
                best = (len, term.written)
                break
            }
            // Spoken plural acronym ("p r s" -> "PRs", "a p i s" -> "APIs").
            if letters.count >= 3, let term = pluralByLetters[letters] {
                best = (len, term.written + "s")
                break
            }
        }
        return best
    }

    private static func matchSingleToken(
        _ token: Token,
        userByLetters: [String: String]
    ) -> String? {
        let lower = token.lowerCore
        guard lower.count >= 2 else { return nil }

        // Compact dotted acronym like "a.p.i." or "u.r.l."
        if token.core.contains(".") {
            let parts = lower.split(separator: ".", omittingEmptySubsequences: true)
            if parts.count >= 2, parts.allSatisfy({ $0.count == 1 && $0.first?.isLetter == true }) {
                let joined = parts.joined()
                if let userWritten = userByLetters[joined] { return userWritten }
                if let term = byLetters[joined] { return term.written }
            }
        }

        guard lower.allSatisfy(\.isLetter) else { return nil }
        // Only allow `userByLetters` to override known built-in entries (never
        // arbitrary ordinary lowercase English words like "us" or "linear").
        if let term = byLetters[lower] {
            if let userWritten = userByLetters[lower] {
                return userWritten
            }
            if term.recase {
                return term.written
            }
        }
        if let term = pluralByLetters[lower] {
            if let userWritten = userByLetters[lower] {
                return userWritten
            }
            if term.recase {
                return term.written + "s"
            }
        }
        return nil
    }

    // MARK: - Tokenization & span protection

    /// Single-entry cache for the user-vocabulary letters map, keyed by the
    /// exact vocabulary array (equality is cheap vs. rebuilding per call).
    private static let userByLettersCache = Mutex<(vocabulary: [String], map: [String: String])?>(nil)

    private static func isDottedAcronym(_ word: String) -> Bool {
        guard word.contains(".") else { return false }
        let parts = word.split(separator: ".", omittingEmptySubsequences: true)
        return parts.count >= 2 && parts.allSatisfy { $0.count == 1 && $0.first?.isLetter == true }
    }

    private static func hasInternalSpecialPunct(_ word: String) -> Bool {
        guard word.count >= 3 else { return false }
        let inner = word.dropFirst().dropLast()
        return inner.contains { $0 == "/" || $0 == "." || $0 == "'" || $0 == "’" }
    }

    private static func cachedUserByLetters(_ vocabulary: [String]) -> [String: String] {
        if let hit = userByLettersCache.withLock({ $0 }), hit.vocabulary == vocabulary {
            return hit.map
        }
        var map: [String: String] = [:]
        for term in vocabulary {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            // Single-token entries only: collapsing multi-word replacements
            // ("foo bar" -> "foobar") would falsely rewrite unrelated single tokens.
            guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { continue }
            // Skip entries with internal `/`, `.`, `'` unless they are dotted acronyms (e.g. "U.S.", "A.P.I.").
            if hasInternalSpecialPunct(trimmed) && !isDottedAcronym(trimmed) {
                continue
            }
            let key = trimmed.lowercased().filter { $0.isLetter || $0.isNumber }
            if !key.isEmpty, map[key] == nil {
                map[key] = trimmed
            }
        }
        userByLettersCache.withLock { $0 = (vocabulary, map) }
        return map
    }

    private static func containsWWWCaseInsensitive(_ text: String) -> Bool {
        let bytes = text.utf8
        guard bytes.count >= 4 else { return false }
        var idx = bytes.startIndex
        while idx < bytes.endIndex {
            let b0 = bytes[idx]
            if b0 == 0x77 || b0 == 0x57 {
                let i1 = bytes.index(after: idx)
                guard i1 < bytes.endIndex else { return false }
                let b1 = bytes[i1]
                if b1 == 0x77 || b1 == 0x57 {
                    let i2 = bytes.index(after: i1)
                    guard i2 < bytes.endIndex else { return false }
                    let b2 = bytes[i2]
                    if b2 == 0x77 || b2 == 0x57 {
                        let i3 = bytes.index(after: i2)
                        guard i3 < bytes.endIndex else { return false }
                        if bytes[i3] == 0x2E { return true }
                    }
                }
            }
            idx = bytes.index(after: idx)
        }
        return false
    }

    private static func findProtectedRanges(in text: String) -> [Range<String.Index>] {
        // Fast skip: protected spans require at least one of `, ://, @, / or "www.".
        // Bare `.` and bare `:` are excluded so ordinary sentences and times
        // never pay for a regex scan or veto dotted acronyms like "a.p.i.".
        let hasMarker = text.utf8.contains { b in
            b == 0x60 || b == 0x40 || b == 0x2F
        } || text.contains("://") || containsWWWCaseInsensitive(text)
        guard hasMarker else { return [] }
        let nsText = text as NSString
        let full = NSRange(location: 0, length: nsText.length)
        return protectedSpanRegex.matches(in: text, options: [], range: full).compactMap {
            Range($0.range, in: text)
        }
    }

    private static func tokenize(_ text: String, protectedRanges: [Range<String.Index>]) -> [Token] {
        var result: [Token] = []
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
            let range = start..<idx
            let raw = text[range]
            let isProtected = protectedRanges.contains { $0.overlaps(range) }
                || raw.contains("://")
                || raw.contains("@")
                || raw.contains("/")
                || raw.hasPrefix("--")
            let (lead, coreWithPoss, trail) = peelPunctuation(raw)
            let (core, poss) = peelPossessive(coreWithPoss)
            let lowerCore = core.lowercased()
            let singleLetter: Character? = {
                if lowerCore.count == 1, let ch = lowerCore.first, ch.isLetter, poss.isEmpty {
                    return ch
                }
                return nil
            }()
            result.append(Token(
                range: range,
                raw: raw,
                leadPunct: lead,
                core: core,
                possessive: poss,
                trailPunct: trail,
                lowerCore: lowerCore,
                singleLetter: singleLetter,
                isProtected: isProtected
            ))
        }
        return result
    }

    private static func peelPunctuation(_ raw: Substring) -> (lead: Substring, core: Substring, trail: Substring) {
        var start = raw.startIndex
        var end = raw.endIndex
        while start < end, leadChars.contains(raw[start]) {
            start = raw.index(after: start)
        }
        while end > start {
            let prev = raw.index(before: end)
            if trailChars.contains(raw[prev]) {
                end = prev
            } else {
                break
            }
        }
        return (raw[..<start], raw[start..<end], raw[end...])
    }

    private static func peelPossessive(_ core: Substring) -> (base: Substring, possessive: Substring) {
        for suffix in ["'s", "’s"] where core.count > 2 && core.hasSuffix(suffix) {
            let split = core.index(core.endIndex, offsetBy: -2)
            return (core[..<split], core[split...])
        }
        return (core, core[core.endIndex..<core.endIndex])
    }
}
