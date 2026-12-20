//
//  AppNames.swift
//  Oto
//
//  Phase 12: bundle ID → human name in exactly one place. Retry confirm,
//  menu feedback, and History rows all name the same app the same way:
//  a running app's localized name, falling back to the raw ID (never
//  "Unknown", never empty). Pure over NSWorkspace (headless-safe:
//  unknown IDs fall back without a window).
//

import AppKit
import Foundation
import Synchronization

enum AppNames {
    private nonisolated static let cache = Mutex<[String: String?]>([:])

    /// Localized name of a running app, else an installed app via
    /// LaunchServices, else the raw bundle ID, else "Unknown app".
    /// Caches negative lookups too so unknown bundle IDs don't re-hit
    /// LaunchServices IPC on every redraw.
    nonisolated static func displayName(forBundleID bundleID: String?) -> String {
        guard let bundleID, !bundleID.isEmpty else { return "Unknown app" }
        if let hit = cache.withLock({ $0[bundleID] }) {
            return hit ?? bundleID
        }
        var resolved: String?
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first,
           let name = app.localizedName, !name.isEmpty
        {
            resolved = name
        } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let name = FileManager.default.displayName(atPath: url.path)
            if !name.isEmpty {
                resolved = name.hasSuffix(".app") ? String(name.dropLast(4)) : name
            }
        }
        cache.withLock { map in
            if map.count >= 256 { map.removeAll(keepingCapacity: true) }
            map[bundleID] = .some(resolved)
        }
        return resolved ?? bundleID
    }

    /// Retry mismatch gate: confirm only when both sides are known and
    /// differ. Unknown on either side posts without interrogating (the
    /// person pressed Retry looking at their target — they are the check).
    nonisolated static func shouldConfirmRetry(frontmost: String?, expected: String?) -> Bool {
        guard let frontmost, !frontmost.isEmpty,
              let expected, !expected.isEmpty
        else { return false }
        return frontmost != expected
    }
}
