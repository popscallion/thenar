// Copyright (c) 2026 The syndactyl authors
// SPDX-License-Identifier: Apache-2.0
//
// syndactyl-snap: selection snapping for the remote's pointer. While the thumb is on the remote's touchpad (and for a
// moment after it lifts), the nearest clickable thing within a short reach of the pointer is outlined, and a click lands
// on it. Over text, documents and images the click goes exactly where the pointer is. The pointer itself moves as it
// always does (the receiver is an ordinary USB mouse, with macOS acceleration); only where a click lands changes.
//
// Inputs: distributed notifications "org.syndactyl.pad" with object "down" (the thumb landed) or "up" (it lifted),
// posted by the receiver's helper from the board's console. Needs Accessibility permission (reading what is on screen,
// and the event tap that moves a click).
//
// Settings (defaults write org.syndactyl.snap NAME VALUE; read every second): reach (points, 40), linger (seconds the
// outline and the snapping stay after a lift, 1.0), hold (milliseconds a click is held while its button-up is awaited,
// 40), enabled (1). "log" (1) prints each scan's time and target.

import AppKit
import ApplicationServices
import CoreGraphics

// MARK: - Settings

struct Settings {
    var reach: CGFloat = 40
    var linger: TimeInterval = 1.0
    var holdMs: Int = 40
    var enabled = true
    var log = false
    var probe = false

    static func read() -> Settings {
        let d = UserDefaults.standard   // the app's own domain, org.syndactyl.snap
        var s = Settings()
        if d.object(forKey: "reach") != nil { s.reach = CGFloat(max(0, min(200, d.double(forKey: "reach")))) }
        if d.object(forKey: "linger") != nil { s.linger = max(0, min(10, d.double(forKey: "linger"))) }
        if d.object(forKey: "hold") != nil { s.holdMs = max(5, min(200, d.integer(forKey: "hold"))) }
        if d.object(forKey: "enabled") != nil { s.enabled = d.bool(forKey: "enabled") }
        if d.object(forKey: "log") != nil { s.log = d.bool(forKey: "log") }
        if d.object(forKey: "probe") != nil { s.probe = d.bool(forKey: "probe") }
        return s
    }
}

var settings = Settings.read()

/// The outline's colour: the setting "color" (hex, e.g. FF9F0A), bright orange by default.
var outlineColor: NSColor {
    let hex = (UserDefaults.standard.string(forKey: "color") ?? "FF9F0A").trimmingCharacters(in: CharacterSet(charactersIn: "# "))
    guard hex.count == 6, let v = UInt32(hex, radix: 16) else { return .systemOrange }
    return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                   blue: CGFloat(v & 0xFF) / 255, alpha: 1)
}

func say(_ text: String) {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    FileHandle.standardOutput.write("\(f.string(from: Date())) \(text)\n".data(using: .utf8)!)
}

// MARK: - Finding targets (Accessibility)
//
// Like the hint apps (Vimac, Scoot, Neru), gather every candidate at and around the pointer, filter, drop nested
// duplicates, then choose; do not stop at the first "clickable" thing under the pointer, which in Chromium-based apps is
// usually a whole pane.

/// Real controls: always targets.
let controlRoles: Set<String> = [
    "AXButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXMenuItem",
    "AXMenuBarItem", "AXDockItem", "AXTab", "AXDisclosureTriangle", "AXIncrementor", "AXColorWell", "AXSegment",
]
/// Rows and cards: targets when not huge; a real control inside one wins only when the pointer is on or next to it.
let rowRoles: Set<String> = ["AXRow", "AXCell", "AXOutlineRow"]
/// Generic elements: targets only when pressable and small.
let genericRoles: Set<String> = ["AXGroup", "AXStaticText", "AXImage", "AXGenericElement", "AXListItem"]
/// Never targets, and the climb stops at them.
let stopRoles: Set<String> = [
    "AXWindow", "AXApplication", "AXWebArea", "AXScrollArea", "AXSplitGroup", "AXList", "AXOutline", "AXTable",
    "AXMenuBar", "AXBrowser", "AXLayoutArea",
]
/// Roles under the pointer where a click must land exactly: text, documents, images.
let exactRoles: Set<String> = [
    "AXTextArea", "AXTextField", "AXSearchField", "AXComboBox", "AXStaticText", "AXImage", "AXSlider",
]
let innerControlReach: CGFloat = 6   // a control inside a row wins within this many points of the pointer

enum Kind { case control, row, generic }

struct Target {
    var frame: CGRect      // global display coordinates, origin top left
    var role: String
    var label: String
    var kind: Kind
}

func sameTarget(_ a: Target?, _ b: Target?) -> Bool {
    guard let a = a, let b = b else { return false }
    return a.role == b.role && abs(a.frame.minX - b.frame.minX) < 2 && abs(a.frame.minY - b.frame.minY) < 2 &&
        abs(a.frame.width - b.frame.width) < 2 && abs(a.frame.height - b.frame.height) < 2
}

func attr(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
}

func frameOf(_ e: AXUIElement) -> CGRect? {
    guard let p = attr(e, kAXPositionAttribute), let s = attr(e, kAXSizeAttribute),
          CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
    var origin = CGPoint.zero, size = CGSize.zero
    AXValueGetValue(p as! AXValue, .cgPoint, &origin)
    AXValueGetValue(s as! AXValue, .cgSize, &size)
    guard size.width > 1, size.height > 1 else { return nil }
    return CGRect(origin: origin, size: size)
}

func pressable(_ e: AXUIElement) -> Bool {
    var names: CFArray?
    guard AXUIElementCopyActionNames(e, &names) == .success, let a = names as? [String] else { return false }
    return a.contains("AXPress") || a.contains("AXConfirm") || a.contains("AXPick")
}

func labelOf(_ e: AXUIElement) -> String {
    for name in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
        if let v = attr(e, name) as? String, !v.isEmpty { return String(v.prefix(60)) }
    }
    return ""
}

/// e as a candidate target, or nil.
var whyNot = ""   // the last candidate() verdict, for the probe

func candidate(_ e: AXUIElement, role: String) -> Target? {
    let t = candidateCore(e, role: role)
    return t
}

func candidateCore(_ e: AXUIElement, role: String) -> Target? {
    let kind: Kind
    if controlRoles.contains(role) {
        kind = .control
    } else if rowRoles.contains(role) {
        kind = .row
    } else if genericRoles.contains(role), pressable(e) {
        kind = .generic
    } else {
        whyNot = genericRoles.contains(role) ? "not pressable" : "role not a target"
        return nil
    }
    if let enabled = attr(e, kAXEnabledAttribute) as? Bool, !enabled { whyNot = "not enabled"; return nil }
    guard let f = frameOf(e) else { whyNot = "no frame"; return nil }
    switch kind {
    case .control: if f.width > 900 || f.height > 300 { whyNot = "too big"; return nil }
    case .row: if f.width > 1400 || f.height > 160 { whyNot = "too big"; return nil }
    case .generic: if f.width > 600 || f.height > 120 { whyNot = "too big"; return nil }
    }
    whyNot = "ok"
    return Target(frame: f, role: role, label: labelOf(e), kind: kind)
}

/// What should be hit-tested at a point: the system-wide element over the menu bar and the Dock (their items are not
/// reachable through the window owner), otherwise the app owning the topmost ordinary window there.
func hitRoot(at p: CGPoint) -> AXUIElement? {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return nil }
    let me = ProcessInfo.processInfo.processIdentifier
    for w in list {
        guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me,
              let layer = w[kCGWindowLayer as String] as? Int, layer < 1000,
              let alpha = w[kCGWindowAlpha as String] as? Double, alpha > 0.05,
              let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
        let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
        guard r.contains(p) else { continue }
        if layer >= 20 {   // the Dock (20), the menu bar (24) and its status items (25)
            let sys = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(sys, 0.08)
            return sys
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        return app
    }
    return nil
}

func distance(_ p: CGPoint, _ r: CGRect) -> CGFloat {
    let dx = max(r.minX - p.x, 0, p.x - r.maxX)
    let dy = max(r.minY - p.y, 0, p.y - r.maxY)
    return (dx * dx + dy * dy).squareRoot()
}

/// Lower is better: distance, a penalty for size, a bonus for real controls.
func score(_ t: Target, _ p: CGPoint) -> CGFloat {
    var s = distance(p, t.frame) + 0.02 * (t.frame.width * t.frame.height).squareRoot()
    if t.kind == .control { s -= 4 }
    return s
}

enum ScanResult { case targets([(Target, CGFloat)]), exact, none }

/// Every target within reach of p, best first (rules above), or an exact click.
var probeLines = [String]()
var probeLast = CGPoint(x: -1, y: -1)

func scan(at p: CGPoint, reach: CGFloat) -> ScanResult {
    var found = [Target]()
    probeLines.removeAll()
    var leafAtPointer: String?

    func gather(_ q: CGPoint, isPointer: Bool) {
        guard let root = hitRoot(at: q) else { return }
        var e: AXUIElement?
        guard AXUIElementCopyElementAtPosition(root, Float(q.x), Float(q.y), &e) == .success, var cur = e else { return }
        if isPointer { leafAtPointer = attr(cur, kAXRoleAttribute) as? String }
        for level in 0...4 {
            let roleNow = attr(cur, kAXRoleAttribute) as? String ?? "?"
            if isPointer && settings.probe {
                let f = frameOf(cur).map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? "no frame"
                let sub = attr(cur, kAXSubroleAttribute) as? String ?? "-"
                var names: CFArray?
                AXUIElementCopyActionNames(cur, &names)
                let acts = (names as? [String] ?? []).map { $0.replacingOccurrences(of: "AX", with: "") }.joined(separator: ",")
                let en = (attr(cur, kAXEnabledAttribute) as? Bool).map { $0 ? "en" : "DISABLED" } ?? "en?"
                var verdict = "stop"
                if !stopRoles.contains(roleNow) { _ = candidate(cur, role: roleNow); verdict = whyNot }
                probeLines.append("  \(level) \(roleNow)/\(sub) \(f) [\(acts)] \(en) \"\(labelOf(cur))\": \(verdict)")
            }
            guard roleNow != "?", !stopRoles.contains(roleNow) else { return }
            let role = roleNow
            if let t = candidate(cur, role: role), !found.contains(where: { sameTarget($0, t) }) { found.append(t) }
            guard let parent = attr(cur, kAXParentAttribute) else { return }
            cur = parent as! AXUIElement
        }
    }

    gather(p, isPointer: true)
    if reach > 0 {
        let rings: [CGFloat] = [reach * 0.35, reach * 0.7, reach]
        for (i, radius) in rings.enumerated() {
            let n = 8 + 4 * i
            for k in 0..<n {
                let a = Double(k) / Double(n) * 2 * Double.pi + (i % 2 == 0 ? 0 : Double.pi / Double(n))
                gather(CGPoint(x: p.x + radius * CGFloat(cos(a)), y: p.y + radius * CGFloat(sin(a))), isPointer: false)
            }
        }
    }

    // Nested duplicates: the row wins unless the pointer is on or next to a control inside it; title text
    // is never a target on its own). Remove: a generic inside any other target; a control inside a control; a control
    // inside a row, unless within innerControlReach of the pointer, in which case the row goes instead.
    func inside(_ a: Target, _ b: Target) -> Bool { !sameTarget(a, b) && b.frame.insetBy(dx: -1, dy: -1).contains(a.frame) }
    var drop = [Int]()
    for (i, t) in found.enumerated() {
        for (j, o) in found.enumerated() where i != j && inside(t, o) {
            switch (t.kind, o.kind) {
            case (.generic, _), (.row, .row): drop.append(i)
            case (.control, .control): drop.append(i)
            case (.control, _): if distance(p, t.frame) > innerControlReach { drop.append(i) } else { drop.append(j) }
            default: break
            }
        }
    }
    var kept = [(Target, CGFloat)]()
    for (i, t) in found.enumerated() where !drop.contains(i) {
        if distance(p, t.frame) <= reach { kept.append((t, score(t, p))) }
    }
    kept.sort { $0.1 < $1.1 }
    if settings.probe, abs(p.x - probeLast.x) + abs(p.y - probeLast.y) > 3 {
        probeLast = p
        say("probe at \(Int(p.x)),\(Int(p.y)): chain under the pointer")
        for l in probeLines { say(l) }
        say("  found \(found.count): " + found.map { "\($0.role)@\(Int($0.frame.minX)),\(Int($0.frame.minY))" }.joined(separator: " "))
        say("  kept \(kept.count): " + kept.prefix(5).map { "\($0.0.role) \"\($0.0.label)\" s=\(Int($0.1))" }.joined(separator: " | "))
    }

    // Over text, documents and images not inside a target: an exact click.
    if let leaf = leafAtPointer, exactRoles.contains(leaf), !kept.contains(where: { $0.0.frame.contains(p) }) {
        return .exact
    }
    return kept.isEmpty ? .none : .targets(kept)
}

// MARK: - The outline

final class Outline {
    let panel: NSPanel
    let view = OutlineView()

    init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
                        defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.overlayWindow)))
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.contentView = view
        panel.alphaValue = 0
    }

    /// Show the outline round r (global, top-left origin).
    func show(_ r: CGRect) {
        guard let primary = NSScreen.screens.first else { return }
        let pad: CGFloat = 4
        let cocoa = NSRect(x: r.minX - pad, y: primary.frame.height - r.maxY - pad,
                           width: r.width + 2 * pad, height: r.height + 2 * pad)
        panel.setFrame(cocoa, display: true)
        view.needsDisplay = true
        if panel.alphaValue < 1 {
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { $0.duration = 0.08; panel.animator().alphaValue = 1 }
        }
    }

    func hide(fade: TimeInterval = 0.25) {
        guard panel.alphaValue > 0 else { return }
        NSAnimationContext.runAnimationGroup({ $0.duration = fade; panel.animator().alphaValue = 0 },
                                             completionHandler: { [weak self] in
            if self?.panel.alphaValue == 0 { self?.panel.orderOut(nil) }
        })
    }
}

final class OutlineView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        // Two-tone, never the system accent colour (selected menu items and buttons are drawn in it): a dark halo
        // under a bright stroke reads on light, dark and accent-coloured backgrounds alike.
        let r = bounds.insetBy(dx: 2.5, dy: 2.5)
        let path = NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5)
        let d = UserDefaults.standard
        let width = d.object(forKey: "width") != nil ? CGFloat(max(1, min(6, d.double(forKey: "width")))) : 2
        let halo = d.object(forKey: "halo") != nil ? CGFloat(max(0, min(1, d.double(forKey: "halo")))) : 0.55
        path.lineWidth = width + 2.5
        NSColor.black.withAlphaComponent(halo).setStroke()
        path.stroke()
        path.lineWidth = width
        outlineColor.setStroke()
        path.stroke()
    }
}

// MARK: - State

final class Snap {
    let outline = Outline()
    var touching = false
    var activeUntil = Date.distantPast
    var target: Target?
    var scanning = false
    let queue = DispatchQueue(label: "org.syndactyl.snap.scan", qos: .userInteractive)
    var scans = 0, scanMsTotal = 0.0, scanMsWorst = 0.0

    var active: Bool { settings.enabled && trustedNow && (touching || Date() < activeUntil) }

    /// The pointer, global top-left origin.
    func pointer() -> CGPoint { CGEvent(source: nil)?.location ?? .zero }

    func padDown() {
        touching = true
        snap.queue.async { indexDirty = true; Recognizer.shared.results.removeAll() }
        tick()
    }

    func padUp() {
        touching = false
        activeUntil = Date().addingTimeInterval(settings.linger)
    }

    /// Ten times a second while active: rescan and redraw.
    func tick() {
        guard active else {
            if target != nil { target = nil }
            outline.hide()
            return
        }
        guard !scanning else { return }
        scanning = true
        let p = pointer(), reach = settings.reach
        queue.async {
            let t0 = DispatchTime.now()
            let r = indexScan(at: p, reach: reach)
            let ms = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6
            DispatchQueue.main.async {
                self.scanning = false
                self.scans += 1
                self.scanMsTotal += ms
                self.scanMsWorst = max(self.scanMsWorst, ms)
                switch r {
                case .targets(let list):
                    self.choose(from: list, at: p)
                    if let t = self.target, self.touching { self.outline.show(t.frame) }
                case .exact, .none:
                    self.target = nil
                    self.challenger = nil
                    self.outline.hide(fade: 0.1)
                }
                if settings.log {
                    let what: String
                    switch r {
                    case .targets(let list):
                        let t = self.target!
                        what = "\(t.role) \"\(t.label)\" \(Int(t.frame.minX)),\(Int(t.frame.minY)) " +
                            "\(Int(t.frame.width))x\(Int(t.frame.height)) of \(list.count)"
                    case .exact: what = "exact"
                    case .none: what = "none"
                    }
                    say(String(format: "scan %.1f ms at %d,%d: %@", ms, Int(p.x), Int(p.y), what))
                }
                if !self.touching, Date() >= self.activeUntil { self.outline.hide() }
            }
        }
    }

    /// Steadiness (no hint app has this; a tracking pointer needs it): keep the current target while the pointer is on
    /// or near it and it is still a candidate; switch to a better one only when it wins by a margin on two scans in a
    /// row; switch at once when the current one is gone.
    var challenger: Target?
    let keepNear: CGFloat = 6, margin: CGFloat = 8

    func choose(from list: [(Target, CGFloat)], at p: CGPoint) {
        let best = list[0]
        // The pointer inside a target wins outright (the smallest such, after the nesting rules).
        if let inside = list.filter({ $0.0.frame.contains(p) }).min(by: { $0.0.frame.width * $0.0.frame.height < $1.0.frame.width * $1.0.frame.height }) {
            target = inside.0
            challenger = nil
            return
        }
        guard let cur = target, let mine = list.first(where: { sameTarget($0.0, cur) }) else {
            target = best.0
            challenger = nil
            return
        }
        // Steadiness scaled to the current target's size: a small icon yields at once, a big row holds a little.
        let size = min(cur.frame.width, cur.frame.height)
        let hold = min(keepNear, size * 0.25), win = max(2, size * 0.2)
        if sameTarget(best.0, cur) || distance(p, cur.frame) <= hold || best.1 > mine.1 - win {
            challenger = nil
            return
        }
        if sameTarget(challenger, best.0) {
            target = best.0
            challenger = nil
        } else {
            challenger = best.0
        }
    }

    func report() {
        guard scans > 0 else { return }
        say(String(format: "scans %d, mean %.1f ms, worst %.1f ms", scans, scanMsTotal / Double(scans), scanMsWorst))
        scans = 0; scanMsTotal = 0; scanMsWorst = 0
    }
}

var trustedNow = false
let snap = Snap()

// MARK: - Moving the click (event tap)

let myTag: Int64 = 0x5359_4E44   // "SYND": events this program posts carry it, so the tap lets them pass
var held: (down: CGEvent, type: CGEventType, at: CGPoint, timer: DispatchWorkItem)?
var tapPort: CFMachPort?

func post(_ e: CGEvent) {
    e.setIntegerValueField(.eventSourceUserData, value: myTag)
    e.post(tap: .cgSessionEventTap)
}

func releaseHeld(redirect: Bool) {
    guard let h = held else { return }
    h.timer.cancel()
    held = nil
    if redirect { h.down.location = h.at }
    post(h.down)
}

func moveCursor(to p: CGPoint) {
    let src = CGEventSource(stateID: .combinedSessionState)
    src?.localEventsSuppressionInterval = 0.0
    if let m = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left) {
        post(m)
    }
}

func onTap(_ type: CGEventType, _ e: CGEvent) -> CGEvent? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let port = tapPort { CGEvent.tapEnable(tap: port, enable: true) }
        return e
    }
    if e.getIntegerValueField(.eventSourceUserData) == myTag { return e }
    switch type {
    case .leftMouseDown, .rightMouseDown:
        // A click while the remote is in use, with a target the pointer is not already on: hold the button-down
        // briefly. The remote's click sends its button-up straight after; a drag does not (it moves first).
        guard snap.active, held == nil, let t = snap.target, !t.frame.contains(e.location) else { return e }
        let at = CGPoint(x: t.frame.midX, y: t.frame.midY)
        let item = DispatchWorkItem { releaseHeld(redirect: false) }
        held = (e.copy()!, type, at, item)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(settings.holdMs), execute: item)
        return nil
    case .leftMouseUp, .rightMouseUp:
        guard let h = held, (type == .leftMouseUp) == (h.type == .leftMouseDown) else { return e }
        let at = h.at
        releaseHeld(redirect: true)
        e.location = at
        if settings.log { say("click moved to \(Int(at.x)),\(Int(at.y))") }
        snap.queue.async { indexDirty = true; Recognizer.shared.results.removeAll() }
        DispatchQueue.main.async { moveCursor(to: at) }
        return e
    case .leftMouseDragged, .rightMouseDragged, .mouseMoved:
        if held != nil { releaseHeld(redirect: false) }
        return e
    default:
        return e
    }
}

func startTap() -> Bool {
    let mask: CGEventMask = [CGEventType.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                             .leftMouseDragged, .rightMouseDragged]
        .reduce(0) { $0 | (1 << CGEventMask($1.rawValue)) }
    guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                       eventsOfInterest: mask,
                                       callback: { _, type, event, _ in
                                           onTap(type, event).map { Unmanaged.passUnretained($0) }
                                       }, userInfo: nil) else { return false }
    tapPort = port
    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: port, enable: true)
    return true
}

// MARK: - Main

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let trusted = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
say("syndactyl-snap starting; Accessibility \(trusted ? "granted" : "not yet granted (waiting)")")

func begin() {
    trustedNow = true
    Recognizer.shared.warm()
    guard startTap() else {
        say("cannot create the event tap; retrying in 5 s")
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { begin() }
        return
    }
    say("snapping on (reach \(Int(settings.reach)) pt, linger \(settings.linger) s)")
}

func waitForTrust() {
    if AXIsProcessTrusted() { begin(); return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { waitForTrust() }
}
waitForTrust()

DistributedNotificationCenter.default().addObserver(forName: Notification.Name("org.syndactyl.pad"), object: nil,
                                                    queue: .main) { n in
    switch n.object as? String {
    case "down": snap.padDown()
    case "up": snap.padUp()
    default: break
    }
}

Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in snap.tick() }
Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
    settings = Settings.read()
    Inventory.check(UserDefaults.standard.string(forKey: "inventory"))
}
Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { _ in snap.report() }
let iconQueue = DispatchQueue(label: "org.syndactyl.snap.icons", qos: .utility)
Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { _ in
    if trustedNow { iconQueue.async { refreshMenuIcons() } }
}

app.run()
