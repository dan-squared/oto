import Foundation

/// One lossless atom slice and its trailing separator (`src/dictation/cleanup/v2/atoms.rs`).
nonisolated struct CleanupV3Atom: Equatable, Sendable {
    let core: String
    let trailingSep: String
}

/// Lossless scalar-level atomizer (`src/dictation/cleanup/v2/atoms.rs`).
///
/// ASCII punctuation stays attached to its word; CJK ideographs and full-width punctuation
/// become individual atoms; U+2014, U+2013, and `--` belong to the preceding atom's separator;
/// URLs (`://`), emails (`@`), and leading CLI flags (`--`) stay opaque.
nonisolated struct CleanupV3Atoms: Equatable, Sendable {
    let leading: String
    let items: [CleanupV3Atom]

    static func cjk(_ scalar: Unicode.Scalar) -> Bool {
        let u = scalar.value
        return (0x3400...0x4DBF).contains(u)
            || (0x4E00...0x9FFF).contains(u)
            || (0xF900...0xFAFF).contains(u)
            || (0x20000...0x323AF).contains(u)
            || (0x3000...0x303F).contains(u)
            || (0xFF01...0xFF60).contains(u)
            || (0xFFE0...0xFFEE).contains(u)
    }

    init(_ text: String) {
        let scalars = text.unicodeScalars
        let endIdx = scalars.endIndex
        var first = scalars.startIndex
        while first < endIdx && scalars[first].properties.isWhitespace {
            first = scalars.index(after: first)
        }
        self.leading = first == scalars.startIndex ? "" : String(scalars[scalars.startIndex..<first])

        var built: [CleanupV3Atom] = []
        var pos = first
        while pos < endIdx {
            // Find the enclosing whitespace-delimited run ONCE so a CJK run of
            // length N is scanned in O(N) instead of O(N^2) with per-char String allocs.
            var runEnd = pos
            while runEnd < endIdx && !scalars[runEnd].properties.isWhitespace {
                runEnd = scalars.index(after: runEnd)
            }
            let opaque = Self.isOpaqueRun(scalars, start: pos, end: runEnd)
            if opaque {
                let coreEnd = runEnd
                var sepEnd = coreEnd
                while sepEnd < endIdx {
                    let ch = scalars[sepEnd]
                    if ch.properties.isWhitespace || ch == "\u{2014}" || ch == "\u{2013}" {
                        sepEnd = scalars.index(after: sepEnd)
                    } else if sepEnd == coreEnd && Self.startsWithDoubleHyphen(scalars, at: sepEnd) {
                        sepEnd = scalars.index(sepEnd, offsetBy: 2)
                    } else {
                        break
                    }
                }
                built.append(CleanupV3Atom(
                    core: String(scalars[pos..<coreEnd]),
                    trailingSep: sepEnd == coreEnd ? "" : String(scalars[coreEnd..<sepEnd])
                ))
                pos = sepEnd
                continue
            }

            while pos < runEnd {
                let start = pos
                let firstScalar = scalars[pos]
                pos = scalars.index(after: pos)
                if !Self.cjk(firstScalar) {
                    while pos < runEnd {
                        let ch = scalars[pos]
                        if Self.cjk(ch)
                            || ch == "\u{2014}"
                            || ch == "\u{2013}"
                            || Self.startsWithDoubleHyphen(scalars, at: pos) {
                            break
                        }
                        pos = scalars.index(after: pos)
                    }
                }
                let coreEnd = pos
                while pos < endIdx {
                    let ch = scalars[pos]
                    if ch.properties.isWhitespace || ch == "\u{2014}" || ch == "\u{2013}" {
                        pos = scalars.index(after: pos)
                    } else if pos == coreEnd && Self.startsWithDoubleHyphen(scalars, at: pos) {
                        pos = scalars.index(pos, offsetBy: 2)
                    } else {
                        break
                    }
                }
                let sep: String
                if pos == coreEnd {
                    sep = ""
                } else {
                    let slice = scalars[coreEnd..<pos]
                    sep = (slice.count == 1 && slice.first == " ") ? " " : String(slice)
                }
                built.append(CleanupV3Atom(
                    core: String(scalars[start..<coreEnd]),
                    trailingSep: sep
                ))
                // If separator consumed past `runEnd` (whitespace), outer loop starts next run.
                if pos > runEnd {
                    break
                }
            }
        }
        self.items = built
    }

    private static func isOpaqueRun(
        _ scalars: String.UnicodeScalarView,
        start: String.UnicodeScalarView.Index,
        end: String.UnicodeScalarView.Index
    ) -> Bool {
        let next = scalars.index(after: start)
        if next < end, scalars[start] == "-", scalars[next] == "-" {
            return true
        }
        var i = start
        while i < end {
            let s = scalars[i]
            if s == "@" { return true }
            if s == ":" {
                let s1 = scalars.index(after: i)
                if s1 < end, scalars[s1] == "/" {
                    let s2 = scalars.index(after: s1)
                    if s2 < end, scalars[s2] == "/" {
                        return true
                    }
                }
            }
            i = scalars.index(after: i)
        }
        return false
    }

    /// Words passed to BPE (`core + trailing_sep.trim_end()`).
    func modelWords() -> [String] {
        items.map { atom in
            let trimmed = Self.trimEndWhitespace(atom.trailingSep)
            return trimmed.isEmpty ? atom.core : (atom.core + trimmed)
        }
    }

    private static func startsWithDoubleHyphen(
        _ scalars: String.UnicodeScalarView,
        at index: String.UnicodeScalarView.Index
    ) -> Bool {
        guard scalars[index] == "-" else { return false }
        let next = scalars.index(after: index)
        return next < scalars.endIndex && scalars[next] == "-"
    }

    static func trimEndWhitespace(_ text: String) -> String {
        if text.isEmpty || text == " " { return "" }
        let view = text.unicodeScalars
        var end = view.endIndex
        while end > view.startIndex {
            let prev = view.index(before: end)
            if view[prev].properties.isWhitespace {
                end = prev
            } else {
                break
            }
        }
        return end == view.endIndex ? text : String(view[..<end])
    }
}