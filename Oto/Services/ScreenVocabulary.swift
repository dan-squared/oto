//
//  ScreenVocabulary.swift
//  Oto
//
//  Active-window ephemeral vocabulary extraction via macOS Accessibility,
//  adapted from anomalyco/hex `src/dictation/screen_vocabulary.rs` (MIT License).
//
//  Zero Screen Recording permission: reads only accessible text and document/
//  window titles from the target app's AX tree (same Accessibility permission
//  Oto already uses), skips Oto's own process and secure password fields, runs
//  in the background while you speak (zero press-to-ready latency), and never
//  persists or logs any extracted text.
//

import ApplicationServices
import Foundation
import Synchronization

nonisolated enum ScreenVocabulary: Sendable {
    static let maxTerms = 24
    private static let minChars = 3
    private static let maxChars = 32
    private static let minAcronymChars = 2
    private static let maxAcronymChars = 6
    private static let maxAXNodes = 80
    private static let maxAXTextBytes = 8_192
    private static let axTimeoutSeconds: Float = 0.08
    private static let captureBudgetSeconds: TimeInterval = 0.12

    private static let uiStopwords: Set<String> = [
        "recent", "sidebar", "settings", "search", "home", "file", "edit", "view",
        "window", "help", "new", "open", "save", "close", "share", "more", "today",
        "yesterday", "tomorrow", "cancel", "done", "delete", "remove", "copy", "paste",
        "info", "debug", "error", "warn", "warning", "todo", "fixme", "note", "trace",
        "inbox", "drafts", "sent", "trash", "archive", "notifications", "general",
        "account", "profile", "preferences", "untitled", "loading", "back", "next",
    ]

    private static let commonShortEnglish: Set<String> = [
        "am", "an", "as", "at", "be", "by", "do", "go", "he", "if", "in", "is",
        "it", "me", "my", "no", "of", "on", "or", "so", "to", "up", "us", "we",
        "the", "and", "for", "are", "but", "not", "you", "all", "can", "had", "her",
        "was", "one", "our", "out", "day", "get", "has", "him", "his", "how", "man",
        "now", "old", "see", "two", "way", "who", "did", "its", "let", "put", "say",
        "she", "too", "use", "that", "with", "have", "this", "will", "your", "from",
        "they", "know", "want", "been", "good", "much", "some", "time", "very", "when",
        "come", "here", "just", "like", "long", "make", "many", "more", "only", "over",
        "such", "take", "than", "them", "well", "were", "what", "into", "year", "work",
        "then", "also", "back", "even", "most", "give", "find", "keep", "last",
    ]

    private static let unitSuffixes: Set<String> = [
        "fps", "khz", "mhz", "ghz", "px", "kb", "mb", "gb", "tb", "ms", "hz", "db",
        "kw", "cm", "mm", "km", "kg", "mg", "ml", "ns", "us", "ps", "s", "x", "p",
        "m", "g", "h", "w", "v", "k", "b",
    ]

    private struct Candidate {
        let term: String
        var count: Int
        let tier: Int
        let firstIndex: Int
    }

    /// Pure extraction of up to `maxTerms` uncommon names, camelCase/PascalCase
    /// identifiers, and acronyms from `text` and `documentNames`, excluding any
    /// term already in `known` (case-insensitive).
    static func extract(
        from text: String,
        documentNames: [String] = [],
        excluding known: [String] = []
    ) -> [String] {
        let knownSet = Set(known.map { $0.lowercased() })
        var slots: [String: Int] = [:]
        var candidates: [Candidate] = []
        var tokenIndex = 0

        func ingest(_ source: String, boost: Int) {
            var nextStartsSentence = true
            var idx = source.startIndex
            while idx < source.endIndex {
                while idx < source.endIndex, source[idx].isWhitespace {
                    if source[idx] == "\n" || source[idx] == "\r" {
                        nextStartsSentence = true
                    }
                    idx = source.index(after: idx)
                }
                guard idx < source.endIndex else { break }
                let start = idx
                while idx < source.endIndex, !source[idx].isWhitespace {
                    idx = source.index(after: idx)
                }
                let raw = String(source[start..<idx])
                let (core, endsSentence) = peelToken(raw)
                let startsSentence = nextStartsSentence
                nextStartsSentence = endsSentence
                tokenIndex += 1

                guard !core.isEmpty,
                      !raw.contains("://"),
                      !raw.contains("@"),
                      !raw.hasPrefix("--")
                else { continue }

                // Split file-like tokens ("DictationCoordinator.swift" -> "DictationCoordinator").
                let subTokens = core.contains(".") && !core.hasPrefix(".")
                    ? core.split(separator: ".").map(String.init)
                    : [core]

                for piece in subTokens {
                    guard let tier = classify(piece, startsSentence: startsSentence) else { continue }
                    let key = piece.lowercased()
                    guard !knownSet.contains(key),
                          !uiStopwords.contains(key),
                          !(piece.count <= 4 && commonShortEnglish.contains(key))
                    else { continue }

                    if let existingIdx = slots[key] {
                        candidates[existingIdx].count += boost
                    } else {
                        slots[key] = candidates.count
                        candidates.append(Candidate(
                            term: piece,
                            count: boost,
                            tier: tier,
                            firstIndex: tokenIndex
                        ))
                    }
                }
            }
        }

        for doc in documentNames {
            ingest(doc, boost: 2)
        }
        ingest(text, boost: 1)

        candidates.sort { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
            return lhs.firstIndex < rhs.firstIndex
        }
        return Array(candidates.prefix(maxTerms).map(\.term))
    }

    /// Short-TTL 8-entry PID-keyed LRU cache: back-to-back dictations into
    /// recently used apps reuse the last capture (including empty results for
    /// opaque apps) instead of re-walking the AX tree. Short 5 s TTL avoids
    /// long staleness across tabs.
    private struct CacheEntry: Sendable {
        let pid: pid_t
        let known: [String]
        let takenAt: ContinuousClock.Instant
        let terms: [String]
    }
    private static let captureCache = Mutex<[CacheEntry]>([])
    private static let captureCacheMaxEntries = 8
    private static let captureCacheLifetime: Duration = .seconds(5)
    private static let maxTextReadChars = 1024

    private static let windowBatchAttrs: [String] = [
        kAXTitleAttribute,
        kAXDocumentAttribute,
    ]

    private static let nodeBatchAttrs: [String] = [
        kAXSubroleAttribute,
        kAXNumberOfCharactersAttribute,
        kAXTitleAttribute,
        kAXDescriptionAttribute,
        kAXChildrenAttribute,
    ]

    private static func cachedTerms(pid: pid_t, known: [String]) -> [String]? {
        captureCache.withLock { entries in
            guard let idx = entries.firstIndex(where: { $0.pid == pid }) else { return nil }
            let entry = entries[idx]
            guard entry.known == known, entry.takenAt.duration(to: .now) <= captureCacheLifetime else {
                entries.remove(at: idx)
                return nil
            }
            entries.remove(at: idx)
            entries.append(entry)
            return entry.terms
        }
    }

    private static func storeCachedTerms(pid: pid_t, known: [String], terms: [String]) {
        let entry = CacheEntry(pid: pid, known: known, takenAt: .now, terms: terms)
        captureCache.withLock { entries in
            entries.removeAll { $0.pid == pid }
            if entries.count >= captureCacheMaxEntries {
                entries.removeFirst()
            }
            entries.append(entry)
        }
    }

    /// Reads accessible text and window/document title from `pid`'s focused
    /// window within a strict 120 ms / 80-node budget using
    /// `AXUIElementCopyMultipleAttributeValues`. Never touches Screen
    /// Recording, never reads Oto itself, and skips secure password fields.
    static func captureForTarget(
        pid: pid_t,
        excluding known: [String] = []
    ) -> [String] {
        guard pid > 0,
              pid != ProcessInfo.processInfo.processIdentifier,
              AXIsProcessTrusted()
        else { return [] }

        if let hit = cachedTerms(pid: pid, known: known) {
            return hit
        }

        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(captureBudgetSeconds * 1000)))
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, axTimeoutSeconds)

        var windowRaw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            app, kAXFocusedWindowAttribute as CFString, &windowRaw
        ) == .success,
            let winRef = windowRaw,
            CFGetTypeID(winRef) == AXUIElementGetTypeID()
        else {
            storeCachedTerms(pid: pid, known: known, terms: [])
            return []
        }

        let window = unsafeDowncast(winRef, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(window, axTimeoutSeconds)

        var documentNames: [String] = []
        let winVals = copyMultiple(window, attrs: windowBatchAttrs)
        if let title = winVals[0] as? String, !title.isEmpty {
            documentNames.append(title)
        }
        if let doc = winVals[1] as? String, !doc.isEmpty {
            if let url = URL(string: doc) {
                documentNames.append(url.lastPathComponent)
            } else {
                documentNames.append((doc as NSString).lastPathComponent)
            }
        }

        // Seed BFS with the focused UI element before remaining window children
        // so the active editor/text field is always sampled within budget.
        var queue: [AXUIElement] = []
        queue.reserveCapacity(32)
        var focusedElement: AXUIElement?
        var focusedRaw: CFTypeRef?
        if AXUIElementCopyAttributeValue(
            app, kAXFocusedUIElementAttribute as CFString, &focusedRaw
        ) == .success,
            let fRef = focusedRaw,
            CFGetTypeID(fRef) == AXUIElementGetTypeID()
        {
            let focused = unsafeDowncast(fRef, to: AXUIElement.self)
            focusedElement = focused
            queue.append(focused)
        }
        queue.append(window)

        // BFS over accessible text nodes in the focused window (bounded nodes + bytes + deadline).
        var collected = ""
        collected.reserveCapacity(2048)
        var head = 0
        var visited = 0

        while head < queue.count,
              visited < maxAXNodes,
              collected.utf8.count < maxAXTextBytes,
              ContinuousClock.now < deadline
        {
            if Task.isCancelled {
                return []
            }
            let node = queue[head]
            head += 1
            visited += 1
            AXUIElementSetMessagingTimeout(node, axTimeoutSeconds)

            // Single batched Mach IPC for subrole + char count + title + description + children.
            let vals = copyMultiple(node, attrs: nodeBatchAttrs)
            if (vals[0] as? String) == (kAXSecureTextFieldSubrole as String) {
                continue
            }

            if let valueStr = readNodeValuePrefix(node, charCount: (vals[1] as? NSNumber)?.intValue),
               !valueStr.isEmpty
            {
                if !collected.isEmpty { collected.append("\n") }
                collected.append(String(valueStr.prefix(maxTextReadChars)))
            }

            if collected.utf8.count < maxAXTextBytes {
                for idx in 2...3 {
                    if let str = vals[idx] as? String, !str.isEmpty {
                        if !collected.isEmpty { collected.append("\n") }
                        collected.append(String(str.prefix(maxTextReadChars)))
                        if collected.utf8.count >= maxAXTextBytes { break }
                    }
                }
            }

            if visited < maxAXNodes,
               let rawChildren = vals[4] as? [AnyObject],
               !rawChildren.isEmpty
            {
                let remaining = min(maxAXNodes - visited, 24)
                var added = 0
                for child in rawChildren {
                    guard added < remaining else { break }
                    if CFGetTypeID(child) == AXUIElementGetTypeID() {
                        let el = unsafeDowncast(child, to: AXUIElement.self)
                        if let focusedElement, CFEqual(el, focusedElement) {
                            continue
                        }
                        queue.append(el)
                        added += 1
                    }
                }
            }
        }

        let terms = extract(from: collected, documentNames: documentNames, excluding: known)
        storeCachedTerms(pid: pid, known: known, terms: terms)
        return terms
    }

    private static func readNodeValuePrefix(_ element: AXUIElement, charCount: Int?) -> String? {
        if let charCount {
            if charCount <= 0 { return nil }
            if charCount > maxTextReadChars {
                var range = CFRange(location: 0, length: maxTextReadChars)
                if let rangeValue = AXValueCreate(.cfRange, &range) {
                    var sliceRaw: CFTypeRef?
                    if AXUIElementCopyParameterizedAttributeValue(
                        element,
                        kAXStringForRangeParameterizedAttribute as CFString,
                        rangeValue,
                        &sliceRaw
                    ) == .success,
                        let slice = sliceRaw as? String
                    {
                        return slice
                    }
                }
            }
        }
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &raw) == .success else {
            return nil
        }
        return raw as? String
    }

    private static func copyMultiple(_ element: AXUIElement, attrs: [String]) -> [AnyObject?] {
        let count = attrs.count
        var outRef: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(
            element, attrs as CFArray, AXCopyMultipleAttributeOptions(), &outRef
        )
        guard err == .success, let arr = outRef, CFArrayGetCount(arr) == count else {
            return Array(repeating: nil, count: count)
        }
        var results: [AnyObject?] = []
        results.reserveCapacity(count)
        for i in 0..<count {
            guard let ptr = CFArrayGetValueAtIndex(arr, i) else {
                results.append(nil)
                continue
            }
            let obj = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
            if CFGetTypeID(obj) == AXValueGetTypeID(),
               AXValueGetType(unsafeDowncast(obj, to: AXValue.self)) == .axError
            {
                results.append(nil)
            } else {
                results.append(obj)
            }
        }
        return results
    }

    // MARK: - Classification helpers

    private static func classify(_ token: String, startsSentence: Bool) -> Int? {
        let count = token.count
        guard count <= maxChars else { return nil }
        guard token.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "'" || $0 == "’" || $0 == "-" }) else {
            return nil
        }
        guard token.contains(where: \.isLetter) else { return nil }
        if isUnitMeasurement(token) { return nil }

        // Tier 0: camelCase / PascalCase identifier ("DictationCoordinator", "SwiftUI", "iPhone").
        let hasInnerUpper = token.dropFirst().contains(where: \.isUppercase)
        let hasLower = token.contains(where: \.isLowercase)
        if hasInnerUpper && hasLower && count >= minChars {
            return 0
        }

        // Tier 0: Alphanumeric technical token ("GPT4", "B2B", "M4Max", "H2").
        if token.contains(where: \.isNumber) && token.contains(where: \.isLetter) && count >= 2 {
            return 0
        }

        // Tier 0: All-caps acronym (2..6 letters, e.g., "AI", "UI", "API", "CoreML", "NVIDIA").
        if token.allSatisfy({ $0.isLetter && $0.isUppercase }),
           (minAcronymChars...maxAcronymChars).contains(count)
        {
            return 0
        }

        // Tier 1: Mid-sentence capitalized proper noun ("Krzysztof", "Supabase", "Vercel").
        if !startsSentence,
           count >= minChars,
           token.first?.isUppercase == true,
           hasLower
        {
            return 1
        }

        return nil
    }

    private static func isUnitMeasurement(_ token: String) -> Bool {
        guard token.first?.isNumber == true else { return false }
        let suffix = token.drop(while: { $0.isNumber || $0 == "." }).lowercased()
        return !suffix.isEmpty && unitSuffixes.contains(suffix)
    }

    // Static peel sets — these were rebuilt per token before.
    private static let peelLead: Set<Character> = ["(", "[", "{", "\"", "'", "“", "‘", "`"]
    private static let peelTrail: Set<Character> = [",", ".", "?", "!", ";", ":", ")", "]", "}", "\"", "'", "”", "’", "`"]
    private static let peelEnders: Set<Character> = [".", "?", "!", ":"]

    private static func peelToken(_ raw: String) -> (String, Bool) {
        let lead = peelLead
        let trail = peelTrail
        let enders = peelEnders
        var start = raw.startIndex
        var end = raw.endIndex
        while start < end, lead.contains(raw[start]) {
            start = raw.index(after: start)
        }
        var endsSentence = false
        while end > start {
            let prev = raw.index(before: end)
            let ch = raw[prev]
            if trail.contains(ch) {
                if enders.contains(ch) { endsSentence = true }
                end = prev
            } else {
                break
            }
        }
        var core = String(raw[start..<end])
        for poss in ["'s", "’s"] where core.count > 2 && core.hasSuffix(poss) {
            core = String(core.dropLast(2))
        }
        return (core, endsSentence)
    }
}
