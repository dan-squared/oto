//
//  RealTargetCapture.swift
//  Oto
//

import AppKit
import CoreGraphics
import Foundation

/// Real target capture (Phase 4). Reads the frontmost app synchronously at
/// session start — before any Oto UI can appear — plus a best-effort screen
/// for Phase 6's Flow Bar. Never re-resolved at insertion time (02).
///
/// The screen follows the Yap `FocusedWindow` lesson (MIT, Oto-owned): anchor
/// to the focused window's screen, not the mouse — on multi-monitor setups
/// the cursor is often on a display the person isn't looking at. Chain is
/// focused-window → mouse → nil; every step is nil-tolerant.
final class RealTargetCapture: TargetCapturing {
    /// Synchronous snapshot read: reads `NSWorkspace.shared.frontmostApplication`
    /// ONCE so PID and display lookup never split across apps, and resolves
    /// display geometry via thread-safe CoreGraphics (never touching AppKit
    /// `NSScreen`/`NSEvent` off-main).
    nonisolated func capture() -> TargetApplication {
        let app = NSWorkspace.shared.frontmostApplication
        let pid = app?.processIdentifier
        let bundleID: String? = app?.bundleIdentifier
        return TargetApplication(
            bundleIdentifier: bundleID,
            processIdentifier: pid,
            windowIdentifier: nil,
            displayID: Self.screenDisplayID(pid: pid)
        )
    }

    func isAlive(_ target: TargetApplication) async -> Bool {
        guard let pid = target.processIdentifier else { return false }
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return !app.isTerminated
    }

    // MARK: - Screen (best-effort, nil-tolerant, thread-safe CoreGraphics)

    nonisolated private static func screenDisplayID(pid: pid_t?) -> CGDirectDisplayID? {
        if let pid, let id = focusedWindowDisplayID(pid: pid) { return id }
        return mouseDisplayID()
    }

    private nonisolated static let excludedWindowLayers: Set<Int> = [
        Int(CGWindowLevelForKey(.dockWindow)),
        Int(CGWindowLevelForKey(.mainMenuWindow)),
        Int(CGWindowLevelForKey(.statusWindow)),
    ]

    nonisolated private static func focusedWindowDisplayID(pid: pid_t) -> CGDirectDisplayID? {
        // Read window geometry from the WindowServer's front-to-back list
        // instead of AX (no target IPC, no AX-trust dependency, no main-thread
        // round trip). Covers normal windows plus floating/popup panels so
        // Spotlight/Raycast-style launchers resolve the same way.
        guard let infos = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return nil }
        for info in infos {
            guard let owner = info[kCGWindowOwnerPID as String] as? Int32,
                  owner == pid,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any]
            else { continue }
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            guard layer >= 0, !excludedWindowLayers.contains(layer) else { continue }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha >= 0.05 else { continue }
            let x = (boundsDict["X"] as? NSNumber)?.doubleValue ?? 0
            let y = (boundsDict["Y"] as? NSNumber)?.doubleValue ?? 0
            let width = (boundsDict["Width"] as? NSNumber)?.doubleValue ?? 0
            let height = (boundsDict["Height"] as? NSNumber)?.doubleValue ?? 0
            guard width >= 32, height >= 32 else { continue }
            let windowRect = CGRect(x: x, y: y, width: width, height: height)
            if let id = displayID(for: windowRect) { return id }
        }
        return nil
    }

    /// Picks the display with maximum intersection area against `rect`,
    /// falling back to the display containing the rect's center point.
    nonisolated private static func displayID(for rect: CGRect) -> CGDirectDisplayID? {
        let maxDisplays: UInt32 = 16
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(maxDisplays))
        var count: UInt32 = 0
        if CGGetDisplaysWithRect(rect, maxDisplays, &displays, &count) == .success, count > 0 {
            var bestID: CGDirectDisplayID = displays[0]
            var bestArea: CGFloat = -1
            for index in 0..<Int(count) {
                let candidate = displays[index]
                let overlap = CGDisplayBounds(candidate).intersection(rect)
                let area = overlap.isNull ? 0 : overlap.width * overlap.height
                if area > bestArea {
                    bestArea = area
                    bestID = candidate
                }
            }
            return bestID
        }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        return displayID(for: center)
    }

    nonisolated private static func displayID(for point: CGPoint) -> CGDirectDisplayID? {
        var display: CGDirectDisplayID = 0
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(point, 1, &display, &count) == .success, count > 0 else {
            return nil
        }
        return display
    }

    nonisolated private static func mouseDisplayID() -> CGDirectDisplayID? {
        guard let point = CGEvent(source: nil)?.location else { return nil }
        return displayID(for: point)
    }
}
