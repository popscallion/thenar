// Copyright (c) 2026 The syndactyl authors
// SPDX-License-Identifier: Apache-2.0
//
// The index: the targets of the window under the pointer, read from its accessibility tree once and reused, instead of
// sampling points around the pointer. Each element counts only if it is visible: inside its scroll areas' visible
// frames, on a screen, and in the window that is topmost at the element's centre. The menu bar (its menus and icons)
// and the Dock are indexed the same way.

import AppKit
import ApplicationServices

struct WinInfo { let pid: pid_t; let frame: CGRect; let layer: Int; let owner: String; var id: CGWindowID = 0 }

/// On-screen windows front to back, other than this app's.
func windowsFrontToBack() -> [WinInfo] {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return [] }
    let me = ProcessInfo.processInfo.processIdentifier
    return list.compactMap { w in
        guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me,
              let layer = w[kCGWindowLayer as String] as? Int, layer < 1000,
              // Below 0.95: an overlay drawn over other windows, not a window (a dimming app's full-screen veil sits
              // just behind the front window, and every window under it would read as covered).
              (w[kCGWindowAlpha as String] as? Double ?? 1) >= 0.95,
              let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { return nil }
        return WinInfo(pid: pid, frame: CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0,
                                               height: b["Height"] ?? 0),
                       layer: layer, owner: w[kCGWindowOwnerName as String] as? String ?? "",
                       id: w[kCGWindowNumber as String] as? CGWindowID ?? 0)
    }
}

/// The window on top at p (wins front to back), and whether it is w.
func topWindow(at p: CGPoint, in wins: [WinInfo]) -> WinInfo? { wins.first { $0.frame.contains(p) } }
func onTop(_ pid: pid_t, _ frame: CGRect, at p: CGPoint, in wins: [WinInfo]) -> Bool {
    guard let top = topWindow(at: p, in: wins) else { return false }
    return top.pid == pid && top.frame == frame
}

final class Index {
    let key: String
    let pid: pid_t
    let targets: [Target]
    let built: Date
    let ms: Double
    let nodes: Int
    let window: CGRect
    let frame: CGRect      // the window's own frame, unclipped: which window this is in the stacking order
    let areas: [CGRect]
    let sheets: [CGRect]
    let windowID: CGWindowID   // the window server's id: text recognition captures this window's own image
    init(key: String, pid: pid_t, targets: [Target], ms: Double, nodes: Int, window: CGRect, frame: CGRect,
         areas: [CGRect] = [], sheets: [CGRect] = [], windowID: CGWindowID = 0) {
        self.key = key; self.pid = pid; self.targets = targets; self.built = Date(); self.ms = ms; self.nodes = nodes
        self.window = window; self.frame = frame; self.areas = areas; self.sheets = sheets; self.windowID = windowID
    }
}

var indexes = [String: Index]()   // used on the scan queue only
var menuIcons = [Target]()         // every app's menu bar icons, refreshed in the background

/// Read every app's menu bar icons (slow: one call per app), off the scan's path.
func refreshMenuIcons() {
    var found = [Target]()
    var nodes = 0
    let deadline = Date().addingTimeInterval(3)
    let screen = NSScreen.screens.reduce(CGRect.null) { $0.union(CGRect(x: $1.frame.minX, y: 0, width: $1.frame.width, height: 60)) }
    for ra in NSWorkspace.shared.runningApplications {
        let app = AXUIElementCreateApplication(ra.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.05)
        if let extras = attr(app, "AXExtrasMenuBar") {
            collect(extras as! AXUIElement, clip: screen, into: &found, nodes: &nodes, deadline: deadline)
        }
    }
    snap.queue.async { menuIcons = found }
}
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

/// An element's children for the walk. A big table, outline or list (a mail list of 184,000 messages, a long Finder
/// list) exposes only the rows on screen, as its visible rows, and may list no children at all: read those instead.
func childrenOf(_ e: AXUIElement, role: String) -> [AXUIElement] {
    if role == "AXTable" || role == "AXOutline" || role == "AXList" || role == "AXGrid" {
        if let rows = attr(e, "AXVisibleRows") as? [AXUIElement], !rows.isEmpty {
            // The header and other non-row children still come from the children, when there are few.
            let kids = attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? []
            let rest = kids.count <= 50 ? kids.filter { (attr($0, kAXRoleAttribute) as? String) != "AXRow" } : []
            return rest + rows
        }
        if let vis = attr(e, "AXVisibleChildren") as? [AXUIElement], !vis.isEmpty { return vis }
    }
    return attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? []
}

/// Walk from root, collecting visible targets. clip: what of the subtree can be on screen.
func collect(_ root: AXUIElement, clip: CGRect, into found: inout [Target], nodes: inout Int, deadline: Date) {
    var areas = [CGRect](), sheets = [CGRect]()
    collect(root, clip: clip, into: &found, nodes: &nodes, deadline: deadline, areas: &areas, sheets: &sheets)
}

/// The same, also gathering the visible frames of scroll areas (the panes a walk stays in first) and sheets (a modal
/// sheet: only what is in it counts).
func collect(_ root: AXUIElement, clip: CGRect, into found: inout [Target], nodes: inout Int, deadline: Date,
             areas: inout [CGRect], sheets: inout [CGRect]) {
    var stack: [(AXUIElement, CGRect, Int, Bool)] = [(root, clip, 0, false)]
    while let (e, c, depth, inWeb) = stack.popLast() {
        nodes += 1
        if nodes > 4000 || Date() > deadline { return }
        guard let role = attr(e, kAXRoleAttribute) as? String else { continue }
        if let hidden = attr(e, "AXHidden") as? Bool, hidden { continue }
        let f = frameOf(e)
        var clipHere = c
        if let f = f, role == "AXScrollArea" || role == "AXWindow" || role == "AXMenu" { clipHere = c.intersection(f) }
        if let f = f, !clipHere.isNull {
            // Panes the app reports: its scroll areas, and the regions web content marks for screen readers (navigation,
            // main, a side panel), which web apps that report no scroll area still have.
            // (A region does not clip what is inside it, so its own frame is used, as far as it can be seen.)
            if role == "AXScrollArea", clipHere.width > 40, clipHere.height > 40 { areas.append(clipHere) }
            if role == "AXGroup", (attr(e, kAXSubroleAttribute) as? String)?.hasPrefix("AXLandmark") ?? false {
                let seen = f.intersection(clipHere)
                if seen.width > 40, seen.height > 40 { areas.append(seen) }
            }
            // A modal: a native sheet, or a dialog in web content (role=dialog / alertdialog, the same in WebKit and
            // Chromium): only what is in it counts.
            if role == "AXSheet" {
                sheets.append(c.intersection(f))
            } else if role == "AXGroup", let sub = attr(e, kAXSubroleAttribute) as? String,
                      sub == "AXApplicationDialog" || sub == "AXApplicationAlertDialog", f.width > 40, f.height > 40 {
                sheets.append(c.intersection(f))
            }
        }
        if let f = f, !clipHere.isNull, !stopRoles.contains(role) || role == "AXMenuBar" {
            // In a web page every element has AXPress (Chromium, Electron), so a generic one there says nothing: only
            // real controls, links and rows count (paragraphs, code blocks and text lines were outlined otherwise).
            // Rows and cells of a table in a web page are data, not a list to pick from (a chat's markdown tables).
            if clipHere.contains(CGPoint(x: f.midX, y: f.midY)), !(inWeb && genericRoles.contains(role)),
               !(inWeb && (role == "AXRow" || role == "AXCell")),
               let t = candidate(e, role: role),
               !found.contains(where: { sameTarget($0, t) }) {
                found.append(t)
            }
        }
        if role == "AXMenu" && f == nil { continue }   // a closed menu: its items are not on screen
        if depth < 40, !clipHere.isNull {
            for k in childrenOf(e, role: role).reversed() {
                stack.append((k, clipHere, depth + 1, inWeb || role == "AXWebArea"))
            }
        }
    }
}

/// The index for what is under p, built or reused.
func indexAt(_ p: CGPoint, maxAge: TimeInterval = indexMaxAge, wins given: [WinInfo]? = nil) -> Index? {
    let wins = given ?? windowsFrontToBack()
    guard let w = topWindow(at: p, in: wins) else { return nil }
    let screens = NSScreen.screens.map { s -> CGRect in
        let h = NSScreen.screens.first?.frame.height ?? s.frame.height
        return CGRect(x: s.frame.minX, y: h - s.frame.maxY, width: s.frame.width, height: s.frame.height)
    }
    let onScreen = screens.reduce(CGRect.null) { $0.union($1) }
    let system = w.layer == 20 || w.layer == 24 || w.layer == 25   // the Dock, the menu bar, its icons (open menus, at 101, belong to their app)
    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
    let key = system ? (w.layer == 20 ? "dock" : "menu bar \(front)") : "\(w.pid) \(Int(w.frame.minX)),\(Int(w.frame.minY)) \(Int(w.frame.width))x\(Int(w.frame.height))"
    if let ix = indexes[key], !indexDirty, Date().timeIntervalSince(ix.built) < (system ? 2 : maxAge) { return ix }

    let t0 = Date()
    var found = [Target]()
    var nodes = 0
    var areas = [CGRect](), sheets = [CGRect]()
    let deadline = t0.addingTimeInterval(0.4)
    if system && w.layer != 20 {
        // The menu bar: the frontmost app's menus (closed menus skipped, so this is small), plus every app's icons from
        // a list kept up to date in the background (reading every app here took 1.8 s and froze the scan).
        if let front = NSWorkspace.shared.frontmostApplication {
            let app = AXUIElementCreateApplication(front.processIdentifier)
            AXUIElementSetMessagingTimeout(app, 0.1)
            if let bar = attr(app, kAXMenuBarAttribute) {
                collect(bar as! AXUIElement, clip: onScreen, into: &found, nodes: &nodes, deadline: deadline)
            }
        }
        found += menuIcons
    } else if system {   // the Dock
        if let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first {
            let app = AXUIElementCreateApplication(dock.processIdentifier)
            AXUIElementSetMessagingTimeout(app, 0.1)
            collect(app, clip: onScreen, into: &found, nodes: &nodes, deadline: deadline)
        }
    } else {
        // Start from what is under the pointer: the open menu, sheet or window it is in, read alone.
        let app = AXUIElementCreateApplication(w.pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        askForAccessibility(w.pid, app)
        var root: AXUIElement = app
        var hit: AXUIElement?
        if AXUIElementCopyElementAtPosition(app, Float(p.x), Float(p.y), &hit) == .success, var cur = hit {
            for _ in 0..<60 {
                let role = attr(cur, kAXRoleAttribute) as? String ?? ""
                if role == "AXMenu" || role == "AXWindow" || role == "AXSheet" || role == "AXPopover" { root = cur; break }
                guard let parent = attr(cur, kAXParentAttribute) else { break }
                cur = parent as! AXUIElement
            }
        }
        if CFEqual(root, app) {   // no hit: the app's window matching this one's frame
            let axWins = attr(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
            if let m = axWins.first(where: { aw in
                guard let f = frameOf(aw) else { return false }
                return abs(f.minX - w.frame.minX) < 3 && abs(f.minY - w.frame.minY) < 3 && abs(f.width - w.frame.width) < 3
            }) { root = m }
        }
        collect(root, clip: w.frame.intersection(onScreen), into: &found, nodes: &nodes, deadline: deadline,
                areas: &areas, sheets: &sheets)
    }
    let ms = Date().timeIntervalSince(t0) * 1000
    // A modal sheet: only what is inside it counts.
    if !sheets.isEmpty, settings.log { say("modal in \(w.owner): \(sheets.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" })") }
    if !sheets.isEmpty { found = found.filter { t in sheets.contains { $0.contains(CGPoint(x: t.frame.midX, y: t.frame.midY)) } } }
    let ix = Index(key: key, pid: w.pid, targets: found, ms: ms, nodes: nodes, window: w.frame.intersection(onScreen),
                   frame: w.frame, areas: areas, sheets: sheets, windowID: system ? 0 : w.id)
    indexes[key] = ix
    if indexes.count > 40 { indexes = indexes.filter { Date().timeIntervalSince($0.value.built) < 30 } }
    if settings.log || settings.probe {
        say(String(format: "index %@ (%@): %d targets from %d nodes in %.0f ms", key, w.owner, found.count, nodes, ms))
    }
    return ix
}

var coveredSaid = Set<String>()     // scan queue only: covered targets already logged
var shownCache = [String: (shown: Bool, at: Date)]()   // scan queue only: whether each target is on top at its centre,
// and when that was asked (an answer lasts 1 s: a toast or dialog can appear without a click, touch or scroll)
func shown(_ t: Target) -> Bool? { shownCache[shownKey(t)]?.shown }
func shownAge(_ t: Target) -> TimeInterval { shownCache[shownKey(t)].map { Date().timeIntervalSince($0.at) } ?? .infinity }
func shownKey(_ t: Target) -> String {
    "\(t.role) \(Int(t.frame.minX)),\(Int(t.frame.minY)) \(Int(t.frame.width))x\(Int(t.frame.height))"
}

/// Whether the app finds this target (or something inside it) at the target's centre; nil if it cannot say.
/// Asks the system first (it answers with whatever is on screen there, whichever process drew it: a save panel, an
/// extension's view), then the app; the target is shown if either answer is it or lies inside it.
let systemWide = AXUIElementCreateSystemWide()
/// What the last check saw (for the "covered" log line): each hit test's owner and role, or its error.
var lastHitSeen = ""
let ownPid = ProcessInfo.processInfo.processIdentifier

func shownAt(_ t: Target, pid: pid_t) -> Bool? {
    var seen = [String]()
    func hitAt(_ root: AXUIElement) -> AXUIElement? {
        AXUIElementSetMessagingTimeout(root, 0.05)
        var e: AXUIElement?
        let r = AXUIElementCopyElementAtPosition(root, Float(t.frame.midX), Float(t.frame.midY), &e)
        if r != .success || e == nil { seen.append("error \(r.rawValue)") }
        return r == .success ? e : nil
    }
    func matches(_ hitOrNil: AXUIElement?) -> Bool? {
        guard var cur = hitOrNil else { return nil }
        var hitPid: pid_t = 0
        AXUIElementGetPid(cur, &hitPid)
        seen.append("pid \(hitPid) \((attr(cur, kAXRoleAttribute) as? String) ?? "?")")
        // snap's own outline and trail lie over the targets they mark: they never cover anything.
        if hitPid == ownPid { return nil }
        let hit = cur
        for _ in 0..<10 {
            if (attr(cur, kAXRoleAttribute) as? String) == t.role, let f = frameOf(cur),
               abs(f.minX - t.frame.minX) < 2, abs(f.minY - t.frame.minY) < 2,
               abs(f.width - t.frame.width) < 2, abs(f.height - t.frame.height) < 2 { return true }
            guard let parent = attr(cur, kAXParentAttribute) else { break }
            cur = parent as! AXUIElement
        }
        // A control shown only while its row is hovered (a session row's "…") answers with the row it sits in: a row,
        // link or cell of the same app that holds the target is the target's own row, not something over it.
        if hitPid == pid, let r = attr(hit, kAXRoleAttribute) as? String, ["AXLink", "AXRow", "AXCell", "AXButton"].contains(r),
           let hf = frameOf(hit), hf.insetBy(dx: -1, dy: -1).contains(t.frame), hf.size != t.frame.size { return true }
        // A hit on something that holds the target (its row, its pane: Chromium answers a container while its own
        // hit test has not caught up) is nothing in front of it.
        if var up = t.element {
            for _ in 0..<12 {
                guard let parent = attr(up, kAXParentAttribute) else { break }
                up = parent as! AXUIElement
                if CFEqual(up, hit) { return true }
            }
        }
        return false
    }
    let sysHit = hitAt(systemWide)
    let viaSystem = matches(sysHit)
    if viaSystem == true { return true }
    // Another app's window answered at the target's centre: the target lies under it. (The app's own hit test, asked
    // next, would find the target regardless of what lies over its window.)
    var sysPid: pid_t = 0
    if let h = sysHit { AXUIElementGetPid(h, &sysPid) }
    if sysPid != 0, sysPid != ownPid, sysPid != pid {
        lastHitSeen = "system: " + (seen.first ?? "-") + "; another app on top"
        return false
    }
    let viaApp = matches(hitAt(AXUIElementCreateApplication(pid)))
    if viaApp == true { return true }
    lastHitSeen = "system: " + (seen.first ?? "-") + "; app: " + (seen.count > 1 ? seen[1] : "-")
    return viaSystem == nil && viaApp == nil ? nil : false
}

/// Nested duplicates, by the ruled rules: a generic inside any other target goes; an inner row goes; a control inside a
/// control goes; a control inside a row goes unless the pointer is on or next to it, in which case the row goes.
func dedupe(_ found: [Target], at p: CGPoint) -> [Target] {
    func inside(_ a: Target, _ b: Target) -> Bool { !sameTarget(a, b) && b.frame.insetBy(dx: -1, dy: -1).contains(a.frame) }
    var drop = Set<Int>()
    for (i, t) in found.enumerated() {
        for (j, o) in found.enumerated() where i != j && inside(t, o) {
            switch (t.kind, o.kind) {
            case (.generic, _), (.row, .row): drop.insert(i)
            case (.control, _): if distance(p, t.frame) > innerControlReach { drop.insert(i) } else { drop.insert(j) }
            default: break
            }
        }
    }
    return found.enumerated().filter { !drop.contains($0.offset) }.map { $0.element }
}

/// The targets around p, from the index: every visible target within `radius` of p, not yet deduplicated (that depends
/// on the point the choice is made at), and whether p is over editable text.
struct Pool {
    var targets: [Target]
    var at: CGPoint
    var when: TimeInterval
    var editableFrame: CGRect? = nil   // the editable text the app finds under the pointer
    var editableHow = ""               // for the log: the hit test's answer, and whether the index filled in
    var containers: [CGRect] = []      // scroll areas, marked regions, windows and sheets: where a pane stop's box comes from
    var containerPids: [pid_t] = []    // the app each container belongs to
    var windows: [WinInfo] = []        // on screen, front to back: what lies over what
    /// Whether pt is in editable text: the one test (the pointer moves freely there, and nothing is outlined).
    func inText(_ pt: CGPoint) -> Bool { editableFrame?.contains(pt) ?? false }
}

func indexPool(at p: CGPoint, radius: CGFloat) -> Pool {
    let now = ProcessInfo.processInfo.systemUptime
    let dirty = indexDirty   // after a click, a touch or a scroll: the window under the pointer is read again
    if dirty { shownCache.removeAll(); indexDirty = false }
    if shownCache.count > 2000 { shownCache.removeAll() }
    let wins = windowsFrontToBack()
    guard let ix = indexAt(p, maxAge: dirty ? 0 : indexMaxAge, wins: wins) else { return Pool(targets: [], at: p, when: now) }
    // Lines cross windows: the menu bar, the Dock, and the windows a walk can step into from here (kept for 3 s; the
    // window under the pointer for 1 s).
    var others = [Index]()
    var seen: Set<String> = [ix.key]
    func add(_ q: CGPoint) {
        guard let o = indexAt(q, maxAge: 3, wins: wins), !seen.contains(o.key) else { return }
        seen.insert(o.key)
        others.append(o)
    }
    for w in wins where w.layer == 24 || w.layer == 25 {
        if distance(p, w.frame) <= radius { add(CGPoint(x: min(max(p.x, w.frame.minX + 1), w.frame.maxX - 1), y: w.frame.midY)); break }
    }
    if let d = wins.first(where: { $0.layer == 20 && $0.frame.height < 200 }), distance(p, d.frame) <= radius {
        add(CGPoint(x: d.frame.midX, y: d.frame.midY))
    }
    // In each of the four directions from p, the first other window on top along the way: read at the point where the
    // line first meets it, so a window mostly covered by others is reached wherever a strip of it shows that way.
    for (ux, uy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] as [(CGFloat, CGFloat)] {
        var d: CGFloat = 20
        while d <= radius {
            let q = CGPoint(x: p.x + ux * d, y: p.y + uy * d)
            if let w = topWindow(at: q, in: wins), w.layer == 0, !(w.pid == ix.pid && w.frame == ix.frame) { add(q); break }
            d += 20
        }
    }
    var near = [Target]()
    for x in [ix] + others {
        var all = x.targets
        let system = x.key.hasPrefix("menu bar") || x.key == "dock"
        if !system {
            // Recognised text names unnamed targets in every window read. As targets of its own it walks only in the
            // window under the pointer: this filter is for walking only; the recogniser keeps every window's text
            // (Recognizer.results, by window), which a search across all visible windows is to use in full.
            if let r = Recognizer.shared.results[x.key] {
                all = mergeText(x.targets, lines: r.lines, window: x.window, ownTargets: x === ix)
            }
            // Recognised for every window read here, one at a time, the window under the pointer first (it is asked for
            // first on every fetch, so it wins whenever recognition is free).
            Recognizer.shared.request(key: x.key, frame: x.window, windowID: x.windowID)
        }
        var mine = all.filter { distance(p, $0.frame) <= radius }
        // Visible only where this window is topmost (by window, not by app: a sheet is a window of the same app over its
        // page), checked against this fetch's window list, not the one the index was built with (up to 3 s old).
        if !system { mine = mine.filter { onTop(x.pid, x.frame, at: CGPoint(x: $0.frame.midX, y: $0.frame.midY), in: wins) } }
        // Covered inside its own window (an overlay, a collapsed or scrolled-away part the tree still lists): ask the
        // app what is at each target's centre, nearest first, a few per fetch, and drop those answering with another.
        if !system {
            // Checked continuously, a little each fetch: never-checked first, then the oldest answers (older than 0.5 s),
            // nearest first; an answer is kept until checked again.
            let until = Date().addingTimeInterval(x === ix ? 0.015 : 0.005)
            let order = mine.filter { $0.role != "text" && shownAge($0) > 0.5 }
                .sorted { (shown($0) == nil ? 0 : 1, distance(p, $0.frame)) < (shown($1) == nil ? 0 : 1, distance(p, $1.frame)) }
            for t in order {
                if Date() > until { break }
                let v = shownAt(t, pid: x.pid) ?? true
                shownCache[shownKey(t)] = (v, Date())
                if !v, settings.log, coveredSaid.insert(shownKey(t)).inserted { say("covered: \(t.role) \"\(t.label)\" \(shownKey(t)) (\(lastHitSeen))") }
            }
            // A target counts unless it has been seen covered. (Counting only those seen on top left holes in a walk's
            // line while the checks caught up, and the walk jumped over them.)
            mine = mine.filter { shown($0) != false }
        }
        near += mine
    }
    // Editable text under the pointer: the pointer moves freely in it.
    var editableFrame: CGRect?
    let app = AXUIElementCreateApplication(ix.pid)
    AXUIElementSetMessagingTimeout(app, 0.05)
    var e: AXUIElement?
    let hit = AXUIElementCopyElementAtPosition(app, Float(p.x), Float(p.y), &e)
    if hit == .success, var cur = e {
        for _ in 0..<8 {
            let role = attr(cur, kAXRoleAttribute) as? String ?? ""
            if editableRoles.contains(role) { editableFrame = frameOf(cur); break }
            if stopRoles.contains(role) { break }
            guard let parent = attr(cur, kAXParentAttribute) else { break }
            cur = parent as! AXUIElement
        }
    }
    // The app's hit test is the first answer; it can come back empty from a busy app (a 50 ms limit) with the pointer
    // standing still, which turned text mode off and on every fetch at a field's edge. The field read into the index
    // (kept for a second) answers then.
    var how = editableFrame != nil ? "hit" : "hit \(hit.rawValue)"
    if editableFrame == nil {
        editableFrame = near.filter { editableRoles.contains($0.role) && $0.frame.contains(p) }
            .min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }?.frame
        if editableFrame != nil { how += ", index" }
    }
    if settings.probe {
        say("probe at \(Int(p.x)),\(Int(p.y)): \(ix.targets.count) indexed, \(others.count) more windows, \(near.count) near\(editableFrame != nil ? ", editable" : "")")
    }
    var containers = [CGRect](), owners = [pid_t]()
    for x in [ix] + others {
        let mine = x.areas + x.sheets + [x.window]
        containers += mine
        owners += Array(repeating: x.pid, count: mine.count)
    }
    return Pool(targets: near, at: p, when: now,
                editableFrame: editableFrame, editableHow: how, containers: containers, containerPids: owners, windows: wins)
}
