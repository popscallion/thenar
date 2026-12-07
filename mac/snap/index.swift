// Copyright (c) 2026 The syndactyl authors
// SPDX-License-Identifier: Apache-2.0
//
// The index: the targets of the window under the pointer, read from its accessibility tree once and reused, instead of
// sampling points around the pointer. Each element counts only if it is visible: inside its scroll areas' visible
// frames, on a screen, and in the window that is topmost at the element's centre. The menu bar (its menus and icons)
// and the Dock are indexed the same way.

import AppKit
import ApplicationServices

struct WinInfo { let pid: pid_t; let frame: CGRect; let layer: Int; let owner: String }

/// On-screen windows front to back, other than this app's.
func windowsFrontToBack() -> [WinInfo] {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return [] }
    let me = ProcessInfo.processInfo.processIdentifier
    return list.compactMap { w in
        guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me,
              let layer = w[kCGWindowLayer as String] as? Int, layer < 1000,
              (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
              let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { return nil }
        return WinInfo(pid: pid, frame: CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0,
                                               height: b["Height"] ?? 0),
                       layer: layer, owner: w[kCGWindowOwnerName as String] as? String ?? "")
    }
}

final class Index {
    let key: String
    let pid: pid_t
    let targets: [Target]
    let built: Date
    let ms: Double
    let nodes: Int
    init(key: String, pid: pid_t, targets: [Target], ms: Double, nodes: Int) {
        self.key = key; self.pid = pid; self.targets = targets; self.built = Date(); self.ms = ms; self.nodes = nodes
    }
}

var indexes = [String: Index]()   // used on the scan queue only
var manualAccessibilitySet = Set<pid_t>()
var indexDirty = false            // set on a click or a new touch: rebuild before the next use
let indexMaxAge: TimeInterval = 1.0

/// Electron apps expose their whole accessibility tree only when asked.
func askForAccessibility(_ pid: pid_t, _ app: AXUIElement) {
    guard !manualAccessibilitySet.contains(pid) else { return }
    manualAccessibilitySet.insert(pid)
    guard let url = NSRunningApplication(processIdentifier: pid)?.bundleURL else { return }
    let electron = url.appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
    if FileManager.default.fileExists(atPath: electron.path) {
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        if settings.log { say("asked \(url.lastPathComponent) to expose its accessibility tree") }
    }
}

/// Walk from root, collecting visible targets. clip: what of the subtree can be on screen.
func collect(_ root: AXUIElement, clip: CGRect, into found: inout [Target], nodes: inout Int, deadline: Date) {
    var stack: [(AXUIElement, CGRect, Int)] = [(root, clip, 0)]
    while let (e, c, depth) = stack.popLast() {
        nodes += 1
        if nodes > 4000 || Date() > deadline { return }
        guard let role = attr(e, kAXRoleAttribute) as? String else { continue }
        if let hidden = attr(e, "AXHidden") as? Bool, hidden { continue }
        let f = frameOf(e)
        var clipHere = c
        if let f = f, role == "AXScrollArea" || role == "AXWindow" || role == "AXMenu" { clipHere = c.intersection(f) }
        if let f = f, !clipHere.isNull, !stopRoles.contains(role) || role == "AXMenuBar" {
            if clipHere.contains(CGPoint(x: f.midX, y: f.midY)), let t = candidate(e, role: role),
               !found.contains(where: { sameTarget($0, t) }) {
                found.append(t)
            }
        }
        if depth < 40, !clipHere.isNull {
            for k in (attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? []).reversed() {
                stack.append((k, clipHere, depth + 1))
            }
        }
    }
}

/// The index for what is under p, built or reused.
func indexAt(_ p: CGPoint) -> Index? {
    let wins = windowsFrontToBack()
    guard let w = wins.first(where: { $0.frame.contains(p) }) else { return nil }
    let screens = NSScreen.screens.map { s -> CGRect in
        let h = NSScreen.screens.first?.frame.height ?? s.frame.height
        return CGRect(x: s.frame.minX, y: h - s.frame.maxY, width: s.frame.width, height: s.frame.height)
    }
    let onScreen = screens.reduce(CGRect.null) { $0.union($1) }
    let system = w.layer == 20 || w.layer == 24 || w.layer == 25   // the Dock, the menu bar, its icons (open menus, at 101, belong to their app)
    let key = system ? "system \(w.layer)" : "\(w.pid) \(Int(w.frame.minX)),\(Int(w.frame.minY)) \(Int(w.frame.width))x\(Int(w.frame.height))"
    if let ix = indexes[key], !indexDirty, Date().timeIntervalSince(ix.built) < (system ? 3 : indexMaxAge) { return ix }
    indexDirty = false

    let t0 = Date()
    var found = [Target]()
    var nodes = 0
    let deadline = t0.addingTimeInterval(0.4)
    if system {
        if w.layer == 20 {   // the Dock
            if let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first {
                let app = AXUIElementCreateApplication(dock.processIdentifier)
                AXUIElementSetMessagingTimeout(app, 0.1)
                collect(app, clip: onScreen, into: &found, nodes: &nodes, deadline: deadline)
            }
        } else {             // the menu bar: the frontmost app's menus, every app's icons
            for ra in NSWorkspace.shared.runningApplications {
                let app = AXUIElementCreateApplication(ra.processIdentifier)
                AXUIElementSetMessagingTimeout(app, 0.05)
                if ra.isActive, let bar = attr(app, kAXMenuBarAttribute) {
                    collect(bar as! AXUIElement, clip: onScreen, into: &found, nodes: &nodes, deadline: deadline)
                }
                if let extras = attr(app, "AXExtrasMenuBar") {
                    collect(extras as! AXUIElement, clip: onScreen, into: &found, nodes: &nodes, deadline: deadline)
                }
            }
        }
    } else {
        let app = AXUIElementCreateApplication(w.pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        askForAccessibility(w.pid, app)
        // The app's window matching this one's frame; else the whole app (menus and panels at other layers).
        let axWins = attr(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        let match = axWins.first { aw in
            guard let f = frameOf(aw) else { return false }
            return abs(f.minX - w.frame.minX) < 3 && abs(f.minY - w.frame.minY) < 3 && abs(f.width - w.frame.width) < 3
        }
        collect(match ?? app, clip: w.frame.intersection(onScreen), into: &found, nodes: &nodes, deadline: deadline)
    }
    // Visible only where this window (or, for the system, nothing ordinary) is topmost.
    if !system {
        found = found.filter { t in
            let c = CGPoint(x: t.frame.midX, y: t.frame.midY)
            return wins.first(where: { $0.frame.contains(c) })?.pid == w.pid
        }
    }
    let ms = Date().timeIntervalSince(t0) * 1000
    let ix = Index(key: key, pid: w.pid, targets: found, ms: ms, nodes: nodes)
    indexes[key] = ix
    if indexes.count > 40 { indexes = indexes.filter { Date().timeIntervalSince($0.value.built) < 30 } }
    if settings.log || settings.probe {
        say(String(format: "index %@ (%@): %d targets from %d nodes in %.0f ms", key, w.owner, found.count, nodes, ms))
    }
    return ix
}

/// Nested duplicates, by the ruled rules: a generic inside any other target goes; an inner row goes; a control inside a
/// control goes; a control inside a row goes unless the pointer is on or next to it, in which case the row goes.
func dedupe(_ found: [Target], at p: CGPoint) -> [Target] {
    func inside(_ a: Target, _ b: Target) -> Bool { !sameTarget(a, b) && b.frame.insetBy(dx: -1, dy: -1).contains(a.frame) }
    var drop = Set<Int>()
    for (i, t) in found.enumerated() {
        for (j, o) in found.enumerated() where i != j && inside(t, o) {
            switch (t.kind, o.kind) {
            case (.generic, _), (.row, .row), (.control, .control): drop.insert(i)
            case (.control, _): if distance(p, t.frame) > innerControlReach { drop.insert(i) } else { drop.insert(j) }
            default: break
            }
        }
    }
    return found.enumerated().filter { !drop.contains($0.offset) }.map { $0.element }
}

/// What a click at p should hit, from the index.
func indexScan(at p: CGPoint, reach: CGFloat) -> ScanResult {
    guard let ix = indexAt(p) else { return .none }
    let near = ix.targets.filter { distance(p, $0.frame) <= max(reach, innerControlReach) }
    let kept = dedupe(near, at: p).map { ($0, score($0, p)) }.sorted { $0.1 < $1.1 }
    // Over text, documents and images not inside a target: an exact click.
    if !kept.contains(where: { $0.0.frame.contains(p) }) {
        let app = AXUIElementCreateApplication(ix.pid)
        AXUIElementSetMessagingTimeout(app, 0.05)
        var e: AXUIElement?
        if AXUIElementCopyElementAtPosition(app, Float(p.x), Float(p.y), &e) == .success, let leaf = e,
           let role = attr(leaf, kAXRoleAttribute) as? String, exactRoles.contains(role) {
            return .exact
        }
    }
    if settings.probe {
        say("probe at \(Int(p.x)),\(Int(p.y)): \(ix.targets.count) indexed, \(near.count) near, kept: " +
            kept.prefix(4).map { "\($0.0.role) \"\($0.0.label.prefix(30))\" s=\(Int($0.1))" }.joined(separator: " | "))
    }
    return kept.isEmpty ? .none : .targets(kept)
}
