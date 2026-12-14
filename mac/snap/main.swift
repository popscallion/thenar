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
// 40), enabled (1). "log" (1) prints each change of target.
//
// Directional selection: when the pointer moves quickly and steadily, the highlight runs ahead of it along the direction
// of motion (further the faster it moves), so a flick selects the next target that way; the pointer itself stays free.
// When it moves slowly, the nearest target within reach is outlined, as above. Settings: ahead (points the highlight may
// run ahead of the pointer, 120; 0 turns directional selection off), settle (seconds after the last fast move that a
// run-ahead highlight stays when the pointer stops short; 0, never settling back), line (1: the beam, an arrow from the
// pointer along its motion, as long as the lookahead), ghost (1: a faint outline on the next target that way while moving).
//
// Walking (walk 1, the default): a fast, steady move instead lines up every target ahead along its direction, up to far
// (800) points, and the pointer's travel along that line steps through them in order: each target costs at least step
// (40) points of travel, and the empty space between targets is covered gain (3) times faster than the pointer moves.
// The line stays while the pointer keeps to it, at any speed, so a small move on or back steps one target on or back;
// moving off it, a lift, or a fast move another way ends it. walk 0 goes back to the lookahead above.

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
    var ahead: CGFloat = 120
    var settle: TimeInterval = 0
    var line = true
    var ghost = true
    var walk = true
    var grid = false              // walk 2: thumb travel steps along a row and between rows, one running total per axis
    var gridLeak: Int = 250       // ms: how fast each axis's total drains, so jitter never adds up to a step
    var step: CGFloat = 30
    var decay: CGFloat = 0.85
    var textFlick: CGFloat = 1600
    var gain: CGFloat = 6
    var far: CGFloat = 800
    var rest: CGFloat = 80       // points: with nothing interactive this near, focus rests where it is (no outline)
    var leave: CGFloat = 1       // steps of extra travel to leave a container (a pane, the window) on a walk
    var turnMs: Int = 80         // ms a new direction must hold before it starts a new line mid-walk
    var turnPts: CGFloat = 30    // points focus must travel the new way before a turn mid-walk starts a new line
    var keepDirMs: Int = 1500    // ms after a walk in which a new flick within 40° of its axis takes that axis (0: off)
    var gapStop: CGFloat = 150   // points: an empty stretch this long on a walk's line inside a window is a stop (0: off)
    var cursorLag: Int = 20      // ms the pointer waits after the outline moves, so the two arrive on screen together
    var always = true
    var focus = true
    var focusGain: CGFloat = 1
    var jump = true

    static func read() -> Settings {
        let d = UserDefaults.standard   // the app's own domain, org.syndactyl.snap
        var s = Settings()
        if d.object(forKey: "reach") != nil { s.reach = CGFloat(max(0, min(200, d.double(forKey: "reach")))) }
        if d.object(forKey: "linger") != nil { s.linger = max(0, min(10, d.double(forKey: "linger"))) }
        if d.object(forKey: "hold") != nil { s.holdMs = max(5, min(200, d.integer(forKey: "hold"))) }
        if d.object(forKey: "enabled") != nil { s.enabled = d.bool(forKey: "enabled") }
        if d.object(forKey: "log") != nil { s.log = d.bool(forKey: "log") }
        if d.object(forKey: "probe") != nil { s.probe = d.bool(forKey: "probe") }
        if d.object(forKey: "ahead") != nil { s.ahead = CGFloat(max(0, min(400, d.double(forKey: "ahead")))) }
        if d.object(forKey: "settle") != nil { s.settle = max(0, min(10, d.double(forKey: "settle"))) }
        if d.object(forKey: "line") != nil { s.line = d.bool(forKey: "line") }
        if d.object(forKey: "ghost") != nil { s.ghost = d.bool(forKey: "ghost") }
        if d.object(forKey: "walk") != nil { s.walk = d.bool(forKey: "walk") }
        if d.object(forKey: "grid") != nil { s.grid = d.bool(forKey: "grid") }
        if d.object(forKey: "gridleak") != nil { s.gridLeak = max(20, min(5000, d.integer(forKey: "gridleak"))) }
        if d.object(forKey: "step") != nil { s.step = CGFloat(max(4, min(200, d.double(forKey: "step")))) }
        if d.object(forKey: "decay") != nil { s.decay = CGFloat(max(0.3, min(1, d.double(forKey: "decay")))) }
        if d.object(forKey: "gain") != nil { s.gain = CGFloat(max(0.5, min(20, d.double(forKey: "gain")))) }
        if d.object(forKey: "focus") != nil { s.focus = d.bool(forKey: "focus") }
        if d.object(forKey: "focusgain") != nil { s.focusGain = CGFloat(max(0.2, min(10, d.double(forKey: "focusgain")))) }
        if d.object(forKey: "always") != nil { s.always = d.bool(forKey: "always") }
        if d.object(forKey: "jump") != nil { s.jump = d.bool(forKey: "jump") }
        if d.object(forKey: "textflick") != nil { s.textFlick = CGFloat(max(100, min(5000, d.double(forKey: "textflick")))) }
        if d.object(forKey: "rest") != nil { s.rest = CGFloat(max(10, min(1000, d.double(forKey: "rest")))) }
        if d.object(forKey: "leave") != nil { s.leave = CGFloat(max(0, min(10, d.double(forKey: "leave")))) }
        if d.object(forKey: "turnms") != nil { s.turnMs = max(0, min(500, d.integer(forKey: "turnms"))) }
        if d.object(forKey: "turnpts") != nil { s.turnPts = CGFloat(max(0, min(300, d.double(forKey: "turnpts")))) }
        if d.object(forKey: "keepdirms") != nil { s.keepDirMs = max(0, min(5000, d.integer(forKey: "keepdirms"))) }
        if d.object(forKey: "gapstop") != nil { s.gapStop = CGFloat(max(0, min(2000, d.double(forKey: "gapstop")))) }
        if d.object(forKey: "cursorlag") != nil { s.cursorLag = max(0, min(200, d.integer(forKey: "cursorlag"))) }
        if d.object(forKey: "far") != nil { s.far = CGFloat(max(100, min(3000, d.double(forKey: "far")))) }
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
/// Editable text: a click with the pointer on it is never moved.
let editableRoles: Set<String> = ["AXTextArea", "AXTextField", "AXSearchField", "AXComboBox"]
let innerControlReach: CGFloat = 6   // a control inside a row wins within this many points of the pointer

enum Kind { case control, row, generic, pane }   // pane: an empty stretch of a window a walk stops in

struct Target {
    var frame: CGRect      // global display coordinates, origin top left
    var role: String
    var label: String
    var kind: Kind
    var element: AXUIElement? = nil   // the node it was read from (none for recognised text)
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
    if editableRoles.contains(role) {
        // Editable text is a target too (a walk can reach it, a click focuses it); with the pointer inside it, nothing is
        // outlined and a click lands exactly (chooseSlow, clickTarget).
        guard let f = frameOf(e), f.width <= 1600, f.height <= 700 else { whyNot = "too big"; return nil }
        whyNot = "ok"
        return Target(frame: f, role: role, label: labelOf(e), kind: .control, element: e)
    } else if controlRoles.contains(role) {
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
    if f.width < 4 || f.height < 4 { whyNot = "too small"; return nil }   // a sliver (a spacer in the menu bar)
    switch kind {
    case .control: if f.width > 900 || f.height > 300 { whyNot = "too big"; return nil }
    case .row: if f.width > 1400 || f.height > 160 { whyNot = "too big"; return nil }
    case .generic: if f.width > 600 || f.height > 120 { whyNot = "too big"; return nil }
    case .pane: break
    }
    whyNot = "ok"
    return Target(frame: f, role: role, label: labelOf(e), kind: kind, element: e)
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

    var shown = false

    /// Show the outline round r (global, top-left origin).
    func show(_ r: CGRect, alpha: CGFloat = 1) {
        guard let primary = NSScreen.screens.first else { return }
        let pad: CGFloat = 4
        let cocoa = NSRect(x: r.minX - pad, y: primary.frame.height - r.maxY - pad,
                           width: r.width + 2 * pad, height: r.height + 2 * pad)
        if panel.frame != cocoa {
            panel.setFrame(cocoa, display: true)
            view.needsDisplay = true
        }
        if !shown {
            shown = true
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { $0.duration = 0.08; panel.animator().alphaValue = alpha }
        } else if panel.alphaValue != alpha {
            panel.alphaValue = alpha
        }
    }

    func hide(fade: TimeInterval = 0.25) {
        guard shown else { return }
        shown = false
        NSAnimationContext.runAnimationGroup({ $0.duration = fade; panel.animator().alphaValue = 0 },
                                             completionHandler: { [weak self] in
            if let o = self, !o.shown { o.panel.orderOut(nil) }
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

// MARK: - Motion

func nearestPoint(_ r: CGRect, _ q: CGPoint) -> CGPoint {
    CGPoint(x: min(max(q.x, r.minX), r.maxX), y: min(max(q.y, r.minY), r.maxY))
}

/// The pointer's smoothed velocity, sampled every frame. A reversal resets the smoothing at once; the direction counts
/// only when the pointer moves fast and steadily (below that speed, or when the direction wavers, it is jitter).
struct Motion {
    var last: CGPoint?
    var lastT: TimeInterval = 0
    var vel = CGVector.zero                 // points per second
    var dirs = [(t: TimeInterval, d: CGVector)]()
    let tau = 0.06                          // smoothing time constant, seconds
    let fastSpeed: CGFloat = 120            // points per second
    let maxSpread: CGFloat = 35             // degrees over the last 100 ms
    let axisSnap: CGFloat = 30              // degrees: within this of an axis, the move counts as straight (20 until
                                            // 2026-12-09: 81 of 398 flicks fell at 20 to 30, a cluster just past it)

    var speed: CGFloat { (vel.dx * vel.dx + vel.dy * vel.dy).squareRoot() }

    mutating func update(_ p: CGPoint, _ t: TimeInterval) {
        defer { last = p; lastT = t }
        guard let l = last else { return }
        let dt = t - lastT
        guard dt > 0.002 else { return }
        if dt > 0.25 { vel = .zero; dirs.removeAll(); return }
        let raw = CGVector(dx: (p.x - l.x) / CGFloat(dt), dy: (p.y - l.y) / CGFloat(dt))
        let rs = (raw.dx * raw.dx + raw.dy * raw.dy).squareRoot()
        if rs > 30, speed > 30, raw.dx * vel.dx + raw.dy * vel.dy < 0 {
            vel = raw                       // a reversal cancels at once
            dirs.removeAll()
        } else {
            let a = CGFloat(1 - exp(-dt / tau))
            vel = CGVector(dx: vel.dx + (raw.dx - vel.dx) * a, dy: vel.dy + (raw.dy - vel.dy) * a)
        }
        if rs > 30 { dirs.append((t, CGVector(dx: raw.dx / rs, dy: raw.dy / rs))) }
        dirs.removeAll { t - $0.t > 0.1 }
    }

    /// The direction of a fast, steady move (snapped to an axis when near one), or nil.
    var direction: CGVector? {
        let s = speed
        guard s >= fastSpeed, dirs.count >= 2 else { return nil }
        let u = CGVector(dx: vel.dx / s, dy: vel.dy / s)
        let cosMax = cos(maxSpread * .pi / 180)
        guard dirs.allSatisfy({ $0.d.dx * u.dx + $0.d.dy * u.dy >= cosMax }) else { return nil }
        let sinSnap = sin(axisSnap * .pi / 180)
        if abs(u.dy) <= sinSnap { return CGVector(dx: u.dx > 0 ? 1 : -1, dy: 0) }
        if abs(u.dx) <= sinSnap { return CGVector(dx: 0, dy: u.dy > 0 ? 1 : -1) }
        return u
    }
}

/// Walking: the line a fast move lined up, and the targets along it with the travel that reaches each.
struct Run {
    var origin: CGPoint
    var dir: CGVector
    var halfWidth: CGFloat
    var lane: [(target: Target, at: CGFloat)] = []
    var laneFrom: TimeInterval = -1   // the pool the lane was read from
    var skip: CGRect? = nil           // editable text the line leaves: its own buttons are not on it
    var shift = CGVector.zero         // where focus was when the line began, less its origin: travel counts from there
}

// MARK: - The guide (a line to a run-ahead highlight, a ghost on the next target)

final class Guide {
    let panel: NSPanel
    let view = GuideView()

    init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.overlayWindow)))
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.contentView = view
    }

    /// Global top-left points to this panel's view.
    func local(_ p: CGPoint) -> CGPoint {
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        return CGPoint(x: p.x - panel.frame.minX, y: primaryH - p.y - panel.frame.minY)
    }

    func update(line: (CGPoint, CGPoint)?, lineAlpha: CGFloat = 1, trail: [(CGRect, CGFloat)]) {
        if line == nil && trail.isEmpty {
            if panel.isVisible { panel.orderOut(nil) }
            view.line = nil; view.trail = []
            return
        }
        let union = NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
        if panel.frame != union { panel.setFrame(union, display: false) }
        if !panel.isVisible { panel.orderFrontRegardless() }
        let newLine = line.map { (local($0.0), local($0.1)) }
        let newTrail = trail.map { (r, a) -> (CGRect, CGFloat) in
            let o = local(CGPoint(x: r.minX, y: r.maxY))
            return (CGRect(x: o.x, y: o.y, width: r.width, height: r.height), a)
        }
        func moved(_ a: CGPoint?, _ b: CGPoint?) -> Bool {
            guard let a = a, let b = b else { return (a == nil) != (b == nil) }
            return abs(a.x - b.x) > 0.5 || abs(a.y - b.y) > 0.5
        }
        let trailChanged = newTrail.count != view.trail.count ||
            zip(newTrail, view.trail).contains { $0.0 != $1.0 || abs($0.1 - $1.1) > 0.03 }
        let changed = moved(view.line?.0, newLine?.0) || moved(view.line?.1, newLine?.1) || trailChanged ||
            abs(view.lineAlpha - lineAlpha) > 0.03
        guard changed else { return }
        view.line = newLine
        view.lineAlpha = lineAlpha
        view.trail = newTrail
        view.needsDisplay = true
    }
}

final class GuideView: NSView {
    var line: (CGPoint, CGPoint)?     // the beam: from the pointer along the motion
    var lineAlpha: CGFloat = 0
    var trail = [(CGRect, CGFloat)]()   // the next targets along the walk, fainter the further on

    override func draw(_ dirtyRect: NSRect) {
        if let (a, b) = line {
            let dx = b.x - a.x, dy = b.y - a.y, len = max(1, (dx * dx + dy * dy).squareRoot())
            let ux = dx / len, uy = dy / len
            let start = CGPoint(x: a.x + ux * 10, y: a.y + uy * 10)   // clear of the pointer arrow
            let path = NSBezierPath()
            path.move(to: start)
            path.line(to: b)
            // An arrowhead at the lookahead point.
            let hx = b.x - ux * 7, hy = b.y - uy * 7
            path.move(to: CGPoint(x: hx - uy * 5, y: hy + ux * 5))
            path.line(to: b)
            path.line(to: CGPoint(x: hx + uy * 5, y: hy - ux * 5))
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.lineWidth = 4
            NSColor.black.withAlphaComponent(0.45 * lineAlpha).setStroke()
            path.stroke()
            path.lineWidth = 2
            outlineColor.withAlphaComponent(lineAlpha).setStroke()
            path.stroke()
        }
        for (g, a) in trail {   // solid, like the outline, only fainter
            let path = NSBezierPath(roundedRect: g.insetBy(dx: -2, dy: -2), xRadius: 5, yRadius: 5)
            path.lineWidth = 2
            outlineColor.withAlphaComponent(a).setStroke()
            path.stroke()
        }
    }
}

// MARK: - State

final class Snap {
    let outline = Outline()
    let guide = Guide()
    var touching = false
    var touchedAt: TimeInterval = 0
    var activeUntil = Date.distantPast
    var target: Target?
    var history = [(t: TimeInterval, target: Target?)]()   // each change of target, for the click and the lift
    var motion = Motion()
    var pool: Pool?
    var fetching = false
    var aimed: Target?          // the target a fast move ran ahead to
    var run: Run?               // walking: the line of targets a fast move lined up
    var restAnchor: CGPoint?    // where a jump left the pointer: a nudge from here starts a walk
    var touchFrom: CGPoint?     // focus as the thumb landed: a nudge is measured from here, so drift before snap
                                // learned of the touch (the pointer moves freely until then) does not count as one
    var lastFrameAt: TimeInterval = 0
    var lastDir: CGVector?      // the direction of the latest walk: the pointer keeps its place across it
    var cursorGen = 0
    var turnDir: CGVector?      // a direction differing from the walk's, and since when it has held
    var turnSince: TimeInterval = 0
    var turnFrom = CGPoint.zero   // where focus was when the new direction appeared
    var walkEnded: TimeInterval = 0   // when the latest walk ended
    var gridAcc = CGVector.zero       // walk 2: travel not yet spent on a step, per axis
    var gridT: TimeInterval = 0
    var placedAt: TimeInterval = 0
    var awayLogged: TimeInterval = 0
    // Focus (focus 1): while the thumb is on the touchpad the remote's movement moves a point of its own (vp), not the
    // pointer; the pointer is placed on the outlined target (on vp where nothing is outlined). Over editable text, and
    // with Play/Pause held (precision), the pointer moves freely and vp follows it.
    var vp: CGPoint?
    var precision = false
    var fedTotal: CGFloat = 0     // movement received this touch (|dx| + |dy|), for comparing with the receiver's count
    var placed: CGPoint?
    var lastScroll: TimeInterval = 0
    var scrollQuietUntil: TimeInterval = 0
    var lastMoved: TimeInterval = 0
    var lastP = CGPoint.zero
    var lastFast: TimeInterval = 0
    var mode = "slow"
    let queue = DispatchQueue(label: "org.syndactyl.snap.scan", qos: .userInteractive)
    var scans = 0, scanMsTotal = 0.0, scanMsWorst = 0.0

    var active: Bool { settings.enabled && trustedNow && (touching || Date() < activeUntil) }
    func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// The pointer, global top-left origin.
    func pointer() -> CGPoint { CGEvent(source: nil)?.location ?? .zero }

    /// The Mac's own trackpad or another app taking over: stop at once (no linger), and read the screen afresh.
    func stop(_ why: String) {
        guard touching || Date() < activeUntil || target != nil else { return }
        if settings.log { say("stop: \(why)") }
        touching = false
        activeUntil = .distantPast
        pendingUp?.cancel()
        pendingUp = nil
        aimed = nil
        run = nil
        restAnchor = nil
        pool = nil
        set(nil)
        outline.hide(fade: 0.1)
        guide.update(line: nil, trail: [])
        queue.async { indexDirty = true }
    }

    /// Another app came forward: what was highlighted may now be covered. Drop it and read the screen afresh; the
    /// thumb may still be on the pad (a click that switched apps), so snapping carries on.
    func refresh(_ why: String) {
        if settings.log { say("refresh: \(why)") }
        aimed = nil
        run = nil
        restAnchor = nil
        pool = nil
        set(nil)
        queue.async { indexDirty = true; shownCache.removeAll() }
    }

    /// The page scrolled under the pointer: every frame read before is stale (the text read off the screen too).
    /// After a click: what was clicked may close or move (a dialog's button, a menu item), so nothing is outlined for
    /// 250 ms and the screen is read afresh.
    func clicked() {
        scrollQuietUntil = max(scrollQuietUntil, now() + 0.25)
        if target != nil { set(nil) }
        aimed = nil
        run = nil
        restAnchor = nil
        outline.hide(fade: 0.05)
        guide.update(line: nil, trail: [])
        pool = nil
        queue.async { indexDirty = true; shownCache.removeAll() }
    }

    func scrolled() {
        let t = now()
        // While the page moves nothing is outlined (an outline would stay where its target was); 300 ms after the last
        // scroll event the screen is read afresh.
        scrollQuietUntil = t + 0.3
        if target != nil { set(nil) }
        aimed = nil
        run = nil
        restAnchor = nil
        outline.hide(fade: 0.05)
        guide.update(line: nil, trail: [])
        guard t - lastScroll > 0.2 else { return }
        lastScroll = t
        pool = nil
        queue.async { indexDirty = true; Recognizer.shared.results.removeAll(); shownCache.removeAll() }
    }

    /// A lift followed by a touch within 150 ms is a blip in the touch reports, not a lift: it ends nothing.
    var pendingUp: DispatchWorkItem?

    func padDown(_ source: String = "helper") {
        if touching, pendingUp == nil { return }   // already down (raw input saw the thumb first)
        if let p = pendingUp {
            p.cancel()
            pendingUp = nil
            if settings.log { say("pad blip") }
            return
        }
        if settings.log { say("pad down (\(source))") }
        gridAcc = .zero
        gridT = 0
        touching = true
        // Focus is where the last jump left it; if the pointer drifted before this touch reached snap, put it back.
        vp = restAnchor ?? target.map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) } ?? pointer()
        touchFrom = vp
        placed = nil
        touchedAt = now()
        snap.queue.async { indexDirty = true; Recognizer.shared.results.removeAll() }
    }

    func padUp() {
        let at = now()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.pendingUp = nil
            self.lift(at: at)
        }
        pendingUp?.cancel()
        pendingUp = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: item)
    }

    func lift(at: TimeInterval) {
        if settings.log { say(String(format: "pad up (focus fed %.0f; raw input %@, %d movement values, %.0f; %d other)", fedTotal, RemoteHID.shared.live ? "live" : "not live", RemoteHID.shared.values, RemoteHID.shared.total, RemoteHID.shared.other)) }
        fedTotal = 0; RemoteHID.shared.total = 0; RemoteHID.shared.values = 0; RemoteHID.shared.other = 0
        touching = false
        touchFrom = nil
        let walking = run != nil
        run = nil
        if walking { walkEnded = now() }
        gridAcc = .zero
        restAnchor = nil
        activeUntil = Date().addingTimeInterval(settings.linger)
        // A lift moves the thumb: keep the target from just before it.
        let before = targetAt(at - 0.05)
        if !sameTarget(before, target) {
            if aimed != nil { aimed = before }
            set(before)
        }
        if walking, settings.jump, let b = before, !b.frame.contains(pointer()) { jump(to: b, "lift") }
    }

    /// Whether the remote's movement now moves focus (true) or the pointer (false).
    func focusing() -> Bool {
        guard settings.focus, settings.enabled, trustedNow, touching, !precision else { return false }
        if run == nil, let pl = pool, pl.editableAtPointer, let f = pl.editableFrame, f.contains(vp ?? pointer()) { return false }
        return true
    }

    func feed(_ dx: CGFloat, _ dy: CGFloat) {
        fedTotal += abs(dx) + abs(dy)
        var v = vp ?? pointer()
        v.x += dx * settings.focusGain
        v.y += dy * settings.focusGain
        gridAcc.dx += dx * settings.focusGain
        gridAcc.dy += dy * settings.focusGain
        let screens = NSScreen.screens.reduce(CGRect.null) { r, s in
            let h = NSScreen.screens.first?.frame.height ?? s.frame.height
            return r.union(CGRect(x: s.frame.minX, y: h - s.frame.maxY, width: s.frame.width, height: s.frame.height))
        }
        v.x = min(max(v.x, screens.minX), screens.maxX - 1)
        v.y = min(max(v.y, screens.minY), screens.maxY - 1)
        vp = v
    }

    func layer(_ down: Bool) {
        if settings.log { say("layer \(down ? "down: precision" : "up")") }
        precision = down
        run = nil
        restAnchor = nil
        if down {
            set(nil)
            outline.hide(fade: 0.05)
            guide.update(line: nil, trail: [])
        } else {
            vp = pointer()
        }
    }

    /// Where the pointer rests on a target: its centre along the walk's direction, and across it the pointer keeps the
    /// place it had, as far as that lies inside the target (so walking down a column of rows of different widths, or
    /// along a row of buttons of different heights, it does not jump from side to side).
    func restPoint(_ tg: Target) -> CGPoint {
        let f = tg.frame
        let c = CGPoint(x: f.midX, y: f.midY)
        guard let d = run?.dir ?? lastDir else { return c }
        let prev = placed ?? pointer()
        let inner = f.insetBy(dx: min(10, f.width / 4), dy: min(10, f.height / 4))
        if abs(d.dy) >= abs(d.dx) {
            return CGPoint(x: min(max(prev.x, inner.minX), inner.maxX), y: c.y)
        }
        return CGPoint(x: c.x, y: min(max(prev.y, inner.minY), inner.maxY))
    }

    /// Move the pointer after `cursorlag` ms: the outline's window takes a trip through the window server before it shows
    /// in its new place, and the pointer moves at once, so without the wait the pointer is seen ahead of the outline.
    func placeCursor(_ p: CGPoint) {
        cursorGen += 1
        let gen = cursorGen
        if settings.cursorLag == 0 { moveCursor(to: p); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(settings.cursorLag)) { [weak self] in
            if self?.cursorGen == gen { moveCursor(to: p) }
        }
    }

    /// Move the pointer onto a target; the walk that led there ends, and the target stays outlined.
    func jump(to tg: Target, _ why: String) {
        let c = restPoint(tg)
        placeCursor(c)
        placed = c
        placedAt = now()
        if vp != nil { vp = c }
        run = nil
        aimed = tg
        lastP = c
        restAnchor = c
        touchFrom = nil   // a nudge from here is measured from the target the pointer now rests on
        if settings.log { say("jump (\(why)) to \(Int(c.x)),\(Int(c.y))") }
    }

    func targetAt(_ t: TimeInterval) -> Target? {
        history.last(where: { $0.t <= t })?.target ?? nil
    }

    /// What a click now should hit: a press moves the thumb, so the target from 100 ms before.
    func clickTarget() -> Target? {
        let t = now()
        if precision { return nil }
        if let pl = pool, pl.editableAtPointer, t - pl.when < 0.3 {
            let p = pointer()
            if hypot(pl.at.x - p.x, pl.at.y - p.y) < 30 { return nil }
        }
        // A pane is a place, not a control: a click there goes where the pointer is.
        guard t - touchedAt > 0.1 || !touching else { return target?.kind == .pane ? nil : target }
        let c = history.contains(where: { $0.t <= t - 0.1 }) ? targetAt(t - 0.1) : target
        return c?.kind == .pane ? nil : c
    }

    func set(_ t: Target?) {
        if sameTarget(t, target) || (t == nil && target == nil) { target = t; return }
        target = t
        challenger = nil
        history.append((now(), t))
        let cut = now() - 2
        // Drop changes older than 2 s, keeping the last of them (it is the target as of any later moment).
        if let i = history.lastIndex(where: { $0.t < cut }), i > 0 { history.removeFirst(i) }
        if settings.log {
            if let t = t {
                say("\(mode): \(t.role) \"\(t.label)\" \(Int(t.frame.minX)),\(Int(t.frame.minY)) " +
                    "\(Int(t.frame.width))x\(Int(t.frame.height))")
            } else {
                say("\(mode): none")
            }
        }
    }

    /// Sixty times a second: sample the pointer, choose, draw; fetch fresh targets in the background.
    func frame() {
        let t = now()
        // A gap between frames is time the main thread could not run: touches and movement wait behind it.
        if lastFrameAt > 0, t - lastFrameAt > 0.05, settings.log {
            say(String(format: "stall: %.0f ms without a frame", (t - lastFrameAt) * 1000))
        }
        lastFrameAt = t
        if precision {   // Play/Pause held: the pointer is free, nothing outlined; the beam shows where it is heading
            let pp = pointer()
            motion.update(pp, t)
            let sp = motion.speed
            if settings.line, sp > 40 {
                let d = CGVector(dx: motion.vel.dx / sp, dy: motion.vel.dy / sp)
                let len = max(24, min(sp * 0.12, 120))
                guide.update(line: (pp, CGPoint(x: pp.x + d.dx * len, y: pp.y + d.dy * len)),
                             lineAlpha: 0.35 + 0.55 * min(1, (sp - 40) / 200), trail: [])
            } else {
                guide.update(line: nil, trail: [])
            }
            return
        }
        let p = settings.focus && touching ? (vp ?? pointer()) : pointer()
        motion.update(p, t)
        guard active else {
            if target != nil { set(nil) }
            aimed = nil
            outline.hide()
            guide.update(line: nil, trail: [])
            return
        }
        if t < scrollQuietUntil { return }   // scrolling: no outline, no fetch
        let walking = settings.walk && settings.ahead > 0
        let radius = max(settings.reach, (walking ? settings.far : settings.ahead) + 60) + 10
        if !fetching, pool.map({ t - $0.when > 0.05 || hypot($0.at.x - p.x, $0.at.y - p.y) > 20 }) ?? true {
            fetching = true
            queue.async {
                let t0 = DispatchTime.now()
                let fresh = indexPool(at: p, radius: radius)
                let ms = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6
                DispatchQueue.main.async {
                    self.fetching = false
                    self.pool = fresh
                    self.scans += 1
                    self.scanMsTotal += ms
                    self.scanMsWorst = max(self.scanMsWorst, ms)
                }
            }
        }
        guard let pool = pool else { return }
        var ghost = [(CGRect, CGFloat)]()
        if walking {
            let inText = pool.editableAtPointer && (pool.editableFrame.map { $0.contains(p) } ?? true)
            if settings.grid, touching, !inText {
                ghost = chooseGrid(pool, p, t)
            } else {
                let w = chooseWalk(pool, p, t)
                if w.walking { ghost = w.ghost } else { chooseSlow(pool, p, t) }
            }
        } else if settings.ahead > 0, let d = motion.direction, let g = chooseFast(pool.targets, p, d) {
            ghost = g.ghost.map { [$0] } ?? []
            lastFast = t
        } else {
            chooseSlow(pool, p, t)
        }
        // Focus: vp is tethered to the outlined target while no walk runs (24 points round it), so it cannot drift off
        // and pull focus somewhere far; going further is a nudge or a flick, from the target's centre.
        if focusing(), run == nil, let tg = target, var v = vp {
            let leash = tg.frame.insetBy(dx: -24, dy: -24)
            v.x = min(max(v.x, leash.minX), leash.maxX)
            v.y = min(max(v.y, leash.minY), leash.maxY)
            vp = v
            if restAnchor == nil { restAnchor = CGPoint(x: tg.frame.midX, y: tg.frame.midY) }
        }
        // Focus: the pointer sits on the outlined target, or on vp where nothing is outlined.
        var cursorTo: CGPoint?
        // The pointer should be where snap last put it; log when it is found elsewhere while focus is held (a flash
        // of the pointer away from focus, and back, has been seen: this says when, how far, and with what pending).
        if focusing(), let pl = placed, t - placedAt > Double(settings.cursorLag) / 1000 + 0.03 {
            let now = pointer()
            let off = hypot(now.x - pl.x, now.y - pl.y)
            if off > 15, settings.log, t - awayLogged > 0.1 {
                awayLogged = t
                say(String(format: "pointer away from focus: %.0f,%.0f (%.0f pt off; run %@)", now.x - pl.x, now.y - pl.y,
                           off, run == nil ? "none" : "on"))
            }
        }
        if focusing() {
            // A target already rested on keeps its point (restPoint depends on where the pointer was before it).
            let want: CGPoint
            if let tg = target, let pl = placed, tg.frame.contains(pl) { want = pl }
            else { want = target.map { restPoint($0) } ?? p }
            if placed.map({ hypot($0.x - want.x, $0.y - want.y) > 1 }) ?? true {
                cursorTo = want
                placed = want
                placedAt = t
            }
        }
        // At rest after a walk: the pointer jumps onto the target, so what is under it is what is outlined.
        if hypot(p.x - lastP.x, p.y - lastP.y) > 0.5 { lastMoved = t }
        lastP = p
        if settings.jump, run != nil, touching, let tg = target, !tg.frame.contains(p), t - lastMoved > 0.15 {
            jump(to: tg, "rest")
        }
        // The beam (an arrow from the pointer along its motion) belongs to precision now; in focus mode the trail of
        // fading outlines along the walk shows the direction. With focus off, the beam is drawn as before.
        var beam: ((CGPoint, CGPoint), CGFloat)?
        let sp = motion.speed
        if settings.line, !settings.focus, touching, sp > 40, settings.ahead > 0 {
            let d = motion.direction ?? CGVector(dx: motion.vel.dx / sp, dy: motion.vel.dy / sp)
            let len = max(24, min(sp * 0.12, settings.ahead))
            beam = ((p, CGPoint(x: p.x + d.dx * len, y: p.y + d.dy * len)),
                    motion.direction != nil ? 0.9 : 0.35 * min(1, (sp - 40) / 80))
        }
        if let tg = target, touching {
            outline.show(tg.frame, alpha: tg.kind == .pane ? 0.35 : 1)
        } else if target == nil || !touching {
            if target == nil { outline.hide(fade: 0.1) }
        }
        let trail = settings.ghost && touching && target != nil ? ghost : []
        guide.update(line: beam?.0, lineAlpha: beam?.1 ?? 0, trail: trail)
        if let c = cursorTo { placeCursor(c) }   // after the outline has been told where to go
        if !touching, Date() >= activeUntil { outline.hide() }
    }

    /// Walking: a fast, steady move lines up the targets ahead; the pointer's travel along the line steps through them.
    /// After a jump, a small straight nudge starts one too, from the target the pointer rests on. Over editable text
    /// only a deliberate flick starts one (slow moves there place the caret), and it leaves the text for what is beyond.
    /// Returns walking false when there is no line (the slow rule then runs).
    /// Walk 2. No direction is read from the thumb's path: its travel goes into one running total per axis, each draining
    /// with `gridleak`, and a total that reaches the cost of the next target that way steps focus there. Along a row the
    /// next target is the nearest one ahead that shares the row (its extent across overlaps the row's), across rows the
    /// nearest that shares the column; a staggered layout falls back to the nearest ahead. A long empty stretch is a stop
    /// of its own (a pane). Costs as for a walk: `step`, plus the gap over `gain`, plus `leave` steps to leave a container.
    func chooseGrid(_ pool: Pool, _ p: CGPoint, _ t: TimeInterval) -> [(CGRect, CGFloat)] {
        let dt = gridT > 0 ? min(0.5, t - gridT) : 0
        gridT = t
        let k = CGFloat(exp(-dt / (Double(settings.gridLeak) / 1000)))
        gridAcc.dx *= k; gridAcc.dy *= k
        if target == nil {   // nothing in focus yet: the nearest target, as at rest
            chooseSlow(pool, p, t)
            if target == nil { gridAcc = .zero; return [] }
        }
        mode = "walk"
        for _ in 0..<4 {   // a fast swipe may cross several targets in one frame
            guard let cur = target else { break }
            let order: [Int] = abs(gridAcc.dx) >= abs(gridAcc.dy) ? [0, 1] : [1, 0]
            var stepped = false
            for axis in order {
                let a = axis == 0 ? gridAcc.dx : gridAcc.dy
                guard abs(a) > 0.5 else { continue }
                let d = axis == 0 ? CGVector(dx: a > 0 ? 1 : -1, dy: 0) : CGVector(dx: 0, dy: a > 0 ? 1 : -1)
                guard let (next, cost) = gridNext(pool, from: cur, dir: d) else {
                    if axis == 0 { gridAcc.dx = 0 } else { gridAcc.dy = 0 }   // nothing that way: no credit builds up
                    continue
                }
                guard abs(a) >= cost else { continue }
                if axis == 0 { gridAcc.dx -= d.dx * cost } else { gridAcc.dy -= d.dy * cost }
                lastDir = d
                lastFast = t
                set(next)
                aimed = next
                if settings.log { say("grid: \(next.role) \"\(next.label.prefix(60))\" \(shownKey(next))") }
                stepped = true
                break
            }
            if !stepped { break }
        }
        // The trail: the next target along the leading axis, stronger as its total nears the cost.
        guard let cur = target else { return [] }
        let lead = abs(gridAcc.dx) >= abs(gridAcc.dy)
        let a = lead ? gridAcc.dx : gridAcc.dy
        guard abs(a) > 0.5 else { return [] }
        let d = lead ? CGVector(dx: a > 0 ? 1 : -1, dy: 0) : CGVector(dx: 0, dy: a > 0 ? 1 : -1)
        guard let (next, cost) = gridNext(pool, from: cur, dir: d) else { return [] }
        return [(next.frame, 0.2 + 0.5 * min(1, abs(a) / cost))]
    }

    /// The next target from `cur` one way along an axis, and the travel that reaches it.
    func gridNext(_ pool: Pool, from cur: Target, dir d: CGVector) -> (Target, CGFloat)? {
        let horizontal = d.dx != 0
        let anchor = placed.flatMap { cur.frame.insetBy(dx: -2, dy: -2).contains($0) ? $0 : nil } ?? restPoint(cur)
        // The row (or column) is the current target's own extent across, narrowed round the pointer in a tall or wide one
        // (a pane, a long row): a row of buttons beside a tall pane is not on every line through it.
        let half = horizontal ? min(cur.frame.height, 40) / 2 : min(cur.frame.width, 120) / 2
        let bandLo = (horizontal ? anchor.y : anchor.x) - half, bandHi = (horizontal ? anchor.y : anchor.x) + half
        func along(_ r: CGRect) -> (lo: CGFloat, hi: CGFloat) {
            let (a, b) = horizontal ? (r.minX, r.maxX) : (r.minY, r.maxY)
            return d.dx + d.dy > 0 ? (a, b) : (-b, -a)
        }
        func across(_ r: CGRect) -> (CGFloat, CGFloat) { horizontal ? (r.minY, r.maxY) : (r.minX, r.maxX) }
        let curAlong = along(cur.frame)
        let anchorAlong = along(CGRect(origin: anchor, size: .zero)).lo
        // Every control and row is a candidate, the ones nested in a row too (its "…"): only text inside something else
        // stands aside for the thing it is in.
        let cands = pool.targets.filter { t in
            t.kind != .generic || !pool.targets.contains { o in !sameTarget(o, t) && o.frame.insetBy(dx: -1, dy: -1).contains(t.frame) }
        }
        var best: (t: Target, gap: CGFloat, off: CGFloat)?
        for c in cands where !sameTarget(c, cur) && !c.frame.contains(anchor) {
            let ca = along(c.frame)
            let mid = (ca.lo + ca.hi) / 2
            // Ahead: past the current target's far side, or, for one inside it (a row's own buttons), past the pointer.
            let inside = cur.frame.insetBy(dx: -1, dy: -1).contains(c.frame)
            let from = inside ? anchorAlong : curAlong.hi
            guard mid > (inside ? anchorAlong : (curAlong.lo + curAlong.hi) / 2) + 2, ca.hi > from - 1 else { continue }
            let gap = max(0, ca.lo - from)
            guard gap <= settings.far else { continue }
            let (x0, x1) = across(c.frame)
            let off = x1 < bandLo ? bandLo - x1 : (x0 > bandHi ? x0 - bandHi : 0)   // 0: shares the row
            let score = gap + 3 * off
            if best == nil || score < best!.gap + 3 * best!.off { best = (c, gap, off) }
        }
        // A long empty stretch before the next target, or to the window's edge, is a pane stop.
        let gapAhead = best?.gap ?? .infinity
        if settings.gapStop > 0, gapAhead > settings.gapStop {
            let start = curAlong.hi + 30
            let pt = horizontal ? CGPoint(x: d.dx > 0 ? start : -start, y: anchor.y) : CGPoint(x: anchor.x, y: d.dy > 0 ? start : -start)
            if let r = paneRect(pool, around: pt, horizontal: horizontal), !r.contains(anchor), !sameTarget(cur, Target(frame: r, role: "pane", label: "", kind: .pane)) {
                let ra = along(r)
                if ra.hi - max(ra.lo, curAlong.hi) > settings.gapStop {
                    return (Target(frame: r, role: "pane", label: "", kind: .pane), settings.step + max(0, ra.lo - curAlong.hi) / settings.gain)
                }
            }
        }
        guard let b = best else { return nil }
        // Leaving the smallest container the current target is in costs `leave` steps more.
        let box = pool.containers.filter { $0.contains(anchor) }.min(by: { $0.width * $0.height < $1.width * $1.height })
        let climb: CGFloat = box.map { $0.contains(CGPoint(x: b.t.frame.midX, y: b.t.frame.midY)) ? 0 : settings.leave * settings.step } ?? 0
        return (b.t, settings.step + b.gap / settings.gain + climb)
    }

    func chooseWalk(_ pool: Pool, _ p: CGPoint, _ t: TimeInterval) -> (walking: Bool, ghost: [(CGRect, CGFloat)]) {
        let inText = pool.editableAtPointer && pool.editableFrame.map { $0.contains(p) } ?? pool.editableAtPointer
        if let d = motion.direction, !inText || motion.speed >= settings.textFlick {
            lastFast = t
            if let r = run, r.dir.dx * d.dx + r.dir.dy * d.dy >= cos(50 * .pi / 180) {   // a wobble is not a new line
                turnDir = nil   // the same line: carry on along it
            } else if run != nil {
                // Another direction mid-walk starts a new line only once it has held for `turnms`: a brief wobble
                // while walking along a row does not turn the walk up into the menu bar.
                // ... and once focus has travelled `turnpts` the new way: a sideways slip along a row is short, a turn is not.
                if let td = turnDir, td.dx * d.dx + td.dy * d.dy >= cos(30 * .pi / 180) {
                    let went = (p.x - turnFrom.x) * td.dx + (p.y - turnFrom.y) * td.dy
                    if t - turnSince >= Double(settings.turnMs) / 1000 && went >= settings.turnPts {
                        turnDir = nil; startRun(from: p, dir: d, pool: pool, "flick")
                    }
                } else {
                    turnDir = d
                    turnSince = t
                    turnFrom = p
                }
            } else {
                startRun(from: p, dir: d, pool: pool, "flick")
            }
        } else if run == nil, let a = restAnchor, !inText {
            let from = touchFrom ?? a
            let vx = p.x - from.x, vy = p.y - from.y, len = hypot(vx, vy)
            if len >= 16 {
                var d = CGVector(dx: vx / len, dy: vy / len)
                let sinSnap = sin(35 * CGFloat.pi / 180)   // a nudge's first points wobble: snap to an axis generously
                if abs(d.dy) <= sinSnap { d = CGVector(dx: d.dx > 0 ? 1 : -1, dy: 0) }
                else if abs(d.dx) <= sinSnap { d = CGVector(dx: 0, dy: d.dy > 0 ? 1 : -1) }
                lastFast = t
                startRun(from: a, dir: d, pool: pool, "nudge")
            }
        }
        guard var r = run else { return (false, []) }
        let vx = p.x - r.shift.dx - r.origin.x, vy = p.y - r.shift.dy - r.origin.y
        let s = vx * r.dir.dx + vy * r.dir.dy            // travel along the line
        let off = abs(vx * r.dir.dy - vy * r.dir.dx)     // drift off it
        if off > max(40, r.halfWidth * 2) || s < -settings.step || (settings.settle > 0 && t - lastFast > settings.settle) {
            if settings.log { say(off > max(40, r.halfWidth * 2) ? "walk: off the line" : "walk: ended") }
            run = nil
            walkEnded = t
            return (false, [])
        }
        if r.laneFrom != pool.when {
            r.lane = lane(pool, origin: r.origin, dir: r.dir, halfWidth: r.halfWidth, skip: r.skip)
            r.laneFrom = pool.when
        }
        mode = "walk"
        // The last target whose travel has been reached; going back, a target is kept until 4 points short of it.
        var k = -1
        for (i, e) in r.lane.enumerated() where e.at <= s { k = i }
        if let cur = r.lane.firstIndex(where: { sameTarget($0.target, target) }), k == cur - 1, s > r.lane[cur].at - 4 { k = cur }
        if k >= 0 {
            if !sameTarget(r.lane[k].target, target) { lastFast = t }   // a step counts as motion for `settle`
            set(r.lane[k].target)
            aimed = target
        }
        run = r
        guard !r.lane.isEmpty else { return (false, []) }   // nothing that way (yet): the slow rule; the line stays
        // The trail: the next three targets on, each fainter; the first grows stronger as the travel nears it.
        var trail = [(CGRect, CGFloat)]()
        for j in 1...3 where k + j < r.lane.count {
            var a: CGFloat = [0.45, 0.25, 0.12][j - 1]
            if j == 1 {
                let from = k >= 0 ? r.lane[k].at : 0, to = r.lane[k + 1].at
                a += 0.25 * (to > from ? max(0, min(1, (s - from) / (to - from))) : 1)
            }
            trail.append((r.lane[k + j].target.frame, a))
        }
        return (true, trail)
    }

    func startRun(from p: CGPoint, dir d0: CGVector, pool: Pool, _ why: String) {
        // A fresh flick soon after a walk, within 40° of that walk's axis, keeps the axis: going on along a row a slightly
        // tilted flick does not leave it. Mid-walk turns are not affected (they go through `turnpts`).
        var d = d0
        if why == "flick", run == nil, settings.keepDirMs > 0, let ld = lastDir, now() - walkEnded < Double(settings.keepDirMs) / 1000 {
            let ax = abs(ld.dx) >= abs(ld.dy) ? CGVector(dx: 1, dy: 0) : CGVector(dx: 0, dy: 1)
            let c = d0.dx * ax.dx + d0.dy * ax.dy
            if abs(c) >= cos(40 * .pi / 180) { d = c > 0 ? ax : CGVector(dx: -ax.dx, dy: -ax.dy) }
        }
        // The line starts from the target the outline is on, not from where focus wandered while the direction was
        // still being read: on a top row 8 points below the menu bar, that wander alone put a sideways line in the
        // menu bar. Focus's own place inside the target is kept (clamped inside it), and travel counts from where it is.
        var o = p
        if let tg = target {
            let f = tg.frame, inner = f.insetBy(dx: min(10, f.width / 4), dy: min(10, f.height / 4))
            o = CGPoint(x: min(max(p.x, inner.minX), inner.maxX), y: min(max(p.y, inner.minY), inner.maxY))
        }
        var r = Run(origin: o, dir: d, halfWidth: 24)   // the line: 24 points either side (a row's width does not widen it)
        r.shift = CGVector(dx: p.x - o.x, dy: p.y - o.y)
        // Leaving editable text: what lies inside it (its own buttons) is skipped.
        if pool.editableAtPointer, let f = pool.editableFrame, f.contains(o) { r.skip = f }
        run = r
        lastDir = d
        restAnchor = nil
        if settings.log {
            say(String(format: "walk (%@): from %d,%d toward %.2f,%.2f", why, Int(o.x), Int(o.y), d.dx, d.dy)
                + (r.shift.dx != 0 || r.shift.dy != 0 ? String(format: " (focus at %d,%d)", Int(p.x), Int(p.y)) : ""))
        }
    }

    /// The targets ahead of origin along dir, within halfWidth of the line and `far` of origin, in order, each with the
    /// pointer travel that reaches it: at least `step` more than the one before, or the gap between them over `gain`.
    /// The order climbs out through containers: first what lies ahead inside the smallest container round the origin
    /// (a row's own buttons), then inside the next (the pane it scrolls in), then the window, then the rest of the screen.
    /// The empty area round a point, as seen: bounded by the controls and rows on each side (text inside it does not
    /// bound it), by the window on top there, and by windows in front of that one. Nil when it is under 60 pt either way
    /// or covered.
    func paneRect(_ pool: Pool, around mid: CGPoint, horizontal: Bool) -> CGRect? {
        let blocking = pool.targets.filter { $0.kind == .control || $0.kind == .row }
        guard let top = pool.windows.first(where: { $0.frame.contains(mid) }) else { return nil }
        let boxes = zip(pool.containers, pool.containerPids).filter { $0.1 == top.pid && $0.0.contains(mid) }.map { $0.0 }
        guard let box0 = boxes.min(by: { $0.width * $0.height < $1.width * $1.height }) else { return nil }
        let box = box0.intersection(top.frame)
        guard !blocking.contains(where: { $0.frame.contains(mid) }) else { return nil }
        var lo = box.minX, hi = box.maxX, top0 = box.minY, bot = box.maxY
        // Across the line first (the stretch's own extent), then the other way within it.
        if horizontal {
            for t in blocking where t.frame.minY <= mid.y && t.frame.maxY >= mid.y {
                if t.frame.maxX <= mid.x { lo = max(lo, t.frame.maxX) } else if t.frame.minX >= mid.x { hi = min(hi, t.frame.minX) }
            }
            for t in blocking where t.frame.maxX > lo && t.frame.minX < hi {
                if t.frame.maxY <= mid.y { top0 = max(top0, t.frame.maxY) } else if t.frame.minY >= mid.y { bot = min(bot, t.frame.minY) }
            }
        } else {
            for t in blocking where t.frame.minX <= mid.x && t.frame.maxX >= mid.x {
                if t.frame.maxY <= mid.y { top0 = max(top0, t.frame.maxY) } else if t.frame.minY >= mid.y { bot = min(bot, t.frame.minY) }
            }
            for t in blocking where t.frame.maxY > top0 && t.frame.minY < bot {
                if t.frame.maxX <= mid.x { lo = max(lo, t.frame.maxX) } else if t.frame.minX >= mid.x { hi = min(hi, t.frame.minX) }
            }
        }
        // Windows in front of this one (the menu bar among them) trim the side they come in from.
        for w in pool.windows.prefix(while: { $0.pid != top.pid || $0.frame != top.frame }) {
            let r = CGRect(x: lo, y: top0, width: hi - lo, height: bot - top0)
            guard w.frame.intersects(r) else { continue }
            if w.frame.contains(mid) { return nil }
            if w.frame.minX > mid.x { hi = min(hi, w.frame.minX) } else if w.frame.maxX < mid.x { lo = max(lo, w.frame.maxX) }
            else if w.frame.minY > mid.y { bot = min(bot, w.frame.minY) } else { top0 = max(top0, w.frame.maxY) }
        }
        let r = CGRect(x: lo, y: top0, width: hi - lo, height: bot - top0)
        return r.width >= 60 && r.height >= 60 ? r : nil
    }

    /// An empty stretch of a window longer than `gapstop` along an axis-aligned line becomes a stop of its own (a pane:
    /// a chat, a message, a document with nothing to snap to on the line), between the targets either side of it or after
    /// the last one up to the window's edge, so a walk can land in it instead of jumping over it. Its frame is the empty
    /// area round the stretch as seen: bounded by the controls and rows on each side (text inside it does not bound
    /// it), by its window, and by any window lying over it.
    func withGapStops(_ row: [(t: Target, f: CGFloat, lat: CGFloat, band: Int, fMax: CGFloat)], pool: Pool, origin o: CGPoint,
                      dir d: CGVector) -> [(t: Target, f: CGFloat, lat: CGFloat, band: Int, fMax: CGFloat)] {
        let minGap = settings.gapStop
        let horizontal = abs(d.dx) > 0.999, vertical = abs(d.dy) > 0.999
        guard minGap > 0, horizontal || vertical else { return row }
        func at(_ f: CGFloat) -> CGPoint { CGPoint(x: o.x + d.dx * f, y: o.y + d.dy * f) }
        func along(_ p: CGPoint) -> CGFloat { (p.x - o.x) * d.dx + (p.y - o.y) * d.dy }
        func paneFrame(around mid: CGPoint) -> CGRect? { paneRect(pool, around: mid, horizontal: horizontal) }
        func stop(from a: CGFloat, to b: CGFloat, band: Int) -> (t: Target, f: CGFloat, lat: CGFloat, band: Int, fMax: CGFloat)? {
            guard let r = paneFrame(around: at((a + b) / 2)), !r.contains(o) else { return nil }
            let near = min(along(CGPoint(x: r.minX, y: r.minY)), along(CGPoint(x: r.maxX, y: r.maxY)))
            let far = max(along(CGPoint(x: r.minX, y: r.minY)), along(CGPoint(x: r.maxX, y: r.maxY)))
            guard far - max(0, near) > minGap else { return nil }
            let t = Target(frame: r, role: "pane", label: "", kind: .pane)
            return (t, max(0, near) + min(40, (far - max(0, near)) / 4), 0, band, far)
        }
        // Where the line leaves what it starts on: the outlined target's far side.
        var edge: CGFloat = 0
        if let tg = target, tg.frame.contains(o) {
            for x in [tg.frame.minX, tg.frame.maxX] { for y in [tg.frame.minY, tg.frame.maxY] {
                edge = max(edge, (x - o.x) * d.dx + (y - o.y) * d.dy)
            } }
        }
        var out = [(t: Target, f: CGFloat, lat: CGFloat, band: Int, fMax: CGFloat)]()
        for e in row {
            if e.f - edge > minGap, let s = stop(from: edge, to: e.f, band: e.band) { out.append(s) }
            out.append(e)
            edge = max(edge, e.fMax)
        }
        // After the last target: the rest of the window the line starts in.
        if let win = pool.containers.filter({ $0.contains(o) }).max(by: { $0.width * $0.height < $1.width * $1.height }) {
            var end: CGFloat = 0
            for x in [win.minX, win.maxX] { for y in [win.minY, win.maxY] { end = max(end, (x - o.x) * d.dx + (y - o.y) * d.dy) } }
            if end - edge > minGap, let s = stop(from: edge, to: end, band: out.last?.band ?? 0) { out.append(s) }
        }
        return out
    }

    func lane(_ pool: Pool, origin o: CGPoint, dir d: CGVector, halfWidth: CGFloat, skip: CGRect?) -> [(target: Target, at: CGFloat)] {
        let targets = pool.targets
        // The levels round the origin, smallest first: targets containing it (a row), then scroll areas, sheets, windows.
        var levels = targets.filter { $0.frame.contains(o) }.map { $0.frame }
        levels += pool.containers.filter { $0.contains(o) }
        levels.sort { $0.width * $0.height < $1.width * $1.height }
        // Candidates: the usual nesting rules, plus whatever lies inside the smallest target round the origin (a row's
        // own buttons, which those rules drop unless the pointer is beside them).
        var cands = dedupe(targets, at: o)
        if let inner = targets.filter({ $0.frame.contains(o) }).min(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) {
            for t in targets where !sameTarget(t, inner) && inner.frame.insetBy(dx: -1, dy: -1).contains(t.frame)
                && !cands.contains(where: { sameTarget($0, t) }) {
                cands.append(t)
            }
        }
        var row = [(t: Target, f: CGFloat, lat: CGFloat, band: Int, fMax: CGFloat)]()
        for tg in cands where !tg.frame.contains(o) {
            let c = CGPoint(x: tg.frame.midX, y: tg.frame.midY)
            if let sk = skip, sk.contains(c) { continue }
            var fMin = CGFloat.infinity, fMax = -CGFloat.infinity, aMin = CGFloat.infinity, aMax = -CGFloat.infinity
            for x in [tg.frame.minX, tg.frame.maxX] {
                for y in [tg.frame.minY, tg.frame.maxY] {
                    let f = (x - o.x) * d.dx + (y - o.y) * d.dy
                    let a = (x - o.x) * d.dy - (y - o.y) * d.dx
                    fMin = min(fMin, f); fMax = max(fMax, f); aMin = min(aMin, a); aMax = max(aMax, a)
                }
            }
            let lat = aMin > 0 ? aMin : (aMax < 0 ? -aMax : 0)   // 0 when the line passes through the target
            // Ahead means its centre is ahead: a button beside the origin in the same row is not on a line going down.
            let fc = (c.x - o.x) * d.dx + (c.y - o.y) * d.dy
            guard fc > 2, fMax > 0, lat <= halfWidth, fMin <= settings.far else { continue }
            let band = levels.firstIndex(where: { $0.contains(c) }) ?? levels.count
            row.append((tg, max(0, fMin), lat, band, fMax))
        }
        row.sort { ($0.band, $0.f, $0.lat) < ($1.band, $1.f, $1.lat) }
        row = withGapStops(row, pool: pool, origin: o, dir: d)
        var out = [(target: Target, at: CGFloat)]()
        var prevF: CGFloat = 0, prevAt: CGFloat = 0
        var prevBand = row.first?.band ?? 0
        // The cost of each step falls along the walk, continuously: the next target costs a full `step`, each one after
        // `decay` times the one before, plus the empty space crossed over `gain`. Near targets take a deliberate nudge;
        // twenty rows down a busy list cost about step / (1 - decay) in all; a sparse line is mostly its gaps.
        for (i, e) in row.enumerated() {
            let gap = max(0, e.f - prevF) / settings.gain
            let stepCost = settings.step * pow(settings.decay, CGFloat(i))
            // Leaving a container (the pane for the window, the window for the menu bar or another window) costs
            // `leave` steps more for each level climbed, so going on past an edge is a deliberate push.
            let climb = CGFloat(max(0, e.band - prevBand)) * settings.leave * settings.step
            let at = max(prevAt, i == 0 ? 0.5 * stepCost + gap + climb : prevAt + stepCost + gap + climb)
            out.append((e.t, at))
            prevF = e.f; prevAt = at; prevBand = max(prevBand, e.band)
        }
        return out
    }

    /// A fast, steady move: the highlight runs ahead along the direction, further the faster it goes, up to `ahead`.
    /// Returns nil when nothing lies that way (the slow rule then runs), else the ghost on the next target and its
    /// strength.
    func chooseFast(_ targets: [Target], _ p: CGPoint, _ d: CGVector) -> (ghost: (CGRect, CGFloat)?, Void)? {
        let aheadMax = settings.ahead
        let ahead = min(motion.speed * 0.12, aheadMax)
        let q = CGPoint(x: p.x + d.dx * ahead, y: p.y + d.dy * ahead)
        let cands = dedupe(targets, at: q)
        // How far off the line of motion a target may be: 24 pt, or half the current target's size across the motion.
        let across = target.map { abs(d.dx) >= abs(d.dy) ? $0.frame.height / 2 : $0.frame.width / 2 } ?? 0
        let lateralMax = max(24, across)
        func measure(_ t: Target, limit: CGFloat) -> (score: CGFloat, fwd: CGFloat)? {
            guard distance(p, t.frame) <= limit else { return nil }
            if t.frame.contains(p) && !t.frame.contains(q) { return nil }   // the one being left behind
            let np = nearestPoint(t.frame, q)
            let vx = np.x - p.x, vy = np.y - p.y
            let fwd = vx * d.dx + vy * d.dy
            let lat = abs(vx * d.dy - vy * d.dx)
            guard fwd > 0 || t.frame.contains(q), lat <= lateralMax else { return nil }
            return (hypot(q.x - np.x, q.y - np.y) + 3 * lat, fwd)
        }
        var best: (Target, CGFloat, CGFloat)?
        var current: CGFloat?
        for t in cands {
            guard let m = measure(t, limit: aheadMax) else { continue }
            if sameTarget(t, target) { current = m.score }
            if best == nil || m.score < best!.1 { best = (t, m.score, m.fwd) }
        }
        guard let b = best else { return nil }
        mode = "fast"
        // Steadiness: switch only to a target scoring 20% better than the current one.
        if let c = current, !sameTarget(b.0, target), b.1 > 0.8 * c {
            // keep the current target
        } else {
            set(b.0)
        }
        aimed = target
        // The ghost: the best target beyond the chosen one, stronger as the lookahead nears it.
        var next: (Target, CGFloat)?
        let chosenFwd = target.flatMap { t in cands.first { sameTarget($0, t) } }.flatMap { measure($0, limit: aheadMax) }?.fwd ?? b.2
        for t in cands where !sameTarget(t, target) {
            guard let m = measure(t, limit: aheadMax + 80), m.fwd > chosenFwd + 4 else { continue }
            if next == nil || m.score < next!.1 { next = (t, m.score) }
        }
        let ghost = next.map { n -> (CGRect, CGFloat) in
            let gap = distance(q, n.0.frame)
            return (n.0.frame, 0.15 + 0.45 * max(0, min(1, 1 - gap / 80)))
        }
        return (ghost, ())
    }

    /// A slow move or none: keep a run-ahead highlight (until `settle`, or until the pointer moves into another
    /// target), else the nearest target within reach, as before.
    func chooseSlow(_ pool: Pool, _ p: CGPoint, _ t: TimeInterval) {
        mode = "slow"
        let kept = dedupe(pool.targets, at: p)
        let keepFor = settings.always ? max(settings.reach, settings.rest) : max(settings.ahead, settings.reach)
        if let a = aimed, !pool.editableAtPointer, kept.contains(where: { sameTarget($0, a) }), distance(p, a.frame) <= keepFor,
           settings.settle == 0 || t - lastFast < settings.settle,
           !kept.contains(where: { $0.frame.contains(p) && !sameTarget($0, a) }) {
            if !sameTarget(target, a) { set(a) }
            return
        }
        aimed = nil
        if pool.editableAtPointer, !kept.contains(where: { $0.frame.contains(p) && !editableRoles.contains($0.role) }) {
            set(nil)
            return
        }
        // Always: the nearest target within 400 points, over text, documents and images too (only editable text is
        // exact); otherwise within reach, and exact over text, documents and images.
        // With nothing interactive within `rest`, focus rests where it is, unoutlined (a chat, a document: a place to
        // put the pointer before scrolling).
        let limit = settings.always ? max(settings.reach, settings.rest) : settings.reach
        let near = kept.filter { distance(p, $0.frame) <= limit }.map { ($0, score($0, p)) }.sorted { $0.1 < $1.1 }
        if near.isEmpty || (!settings.always && pool.exactAtPointer && !near.contains(where: { $0.0.frame.contains(p) })) {
            set(nil)
            return
        }
        choose(from: near, at: p)
    }

    /// Steadiness (no hint app has this; a tracking pointer needs it): keep the current target while the pointer is on
    /// or near it and it is still a candidate; switch to a better one only when it wins by a margin on two scans in a
    /// row; switch at once when the current one is gone.
    var challenger: Target?
    let keepNear: CGFloat = 6

    func choose(from list: [(Target, CGFloat)], at p: CGPoint) {
        let best = list[0]
        // The pointer inside a target wins outright (the smallest such, after the nesting rules).
        if let inside = list.filter({ $0.0.frame.contains(p) }).min(by: { $0.0.frame.width * $0.0.frame.height < $1.0.frame.width * $1.0.frame.height }) {
            set(inside.0)
            return
        }
        guard let cur = target, let mine = list.first(where: { sameTarget($0.0, cur) }) else {
            set(best.0)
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
            set(best.0)
        } else {
            challenger = best.0
        }
    }

    func report() {
        guard scans > 0 else { return }
        say(String(format: "fetches %d, mean %.1f ms, worst %.1f ms", scans, scanMsTotal / Double(scans), scanMsWorst))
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
    if type.rawValue == 29 {   // a gesture: the Mac's own trackpad is in use
        DispatchQueue.main.async { snap.stop("trackpad") }
        return e
    }
    switch type {
    case .leftMouseDown, .rightMouseDown:
        // A click while the remote is in use, with a target the pointer is not already on: hold the button-down
        // briefly. The remote's click sends its button-up straight after; a drag does not (it moves first).
        guard snap.active, held == nil, let t = snap.clickTarget(), !t.frame.contains(e.location) else { return e }
        let at = CGPoint(x: t.frame.midX, y: t.frame.midY)
        let item = DispatchWorkItem { releaseHeld(redirect: false) }
        held = (e.copy()!, type, at, item)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(settings.holdMs), execute: item)
        return nil
    case .leftMouseUp, .rightMouseUp:
        guard let h = held, (type == .leftMouseUp) == (h.type == .leftMouseDown) else {
            if snap.active { DispatchQueue.main.async { snap.clicked() } }
            return e
        }
        let at = h.at
        releaseHeld(redirect: true)
        e.location = at
        if settings.log { say("click moved to \(Int(at.x)),\(Int(at.y))") }
        DispatchQueue.main.async { snap.clicked() }
        snap.queue.async { indexDirty = true; Recognizer.shared.results.removeAll() }
        DispatchQueue.main.async { moveCursor(to: at) }
        return e
    case .mouseMoved:
        if held != nil { releaseHeld(redirect: false) }
        // Focus: the remote's movement moves focus, not the pointer (snap places the pointer itself).
        if snap.focusing() {
            // The receiver's own movement (raw input) moves focus when it is read; else these events' deltas do.
            if !RemoteHID.shared.live {
                snap.feed(CGFloat(e.getDoubleValueField(.mouseEventDeltaX)), CGFloat(e.getDoubleValueField(.mouseEventDeltaY)))
            }
            return nil
        }
        if snap.touching { snap.vp = e.location }
        return e
    case .leftMouseDragged, .rightMouseDragged:
        if held != nil { releaseHeld(redirect: false) }
        if snap.touching { snap.vp = e.location }
        return e
    case .scrollWheel:
        guard snap.active else { return e }
        // The scroll goes to the pane of the outlined target: mid-walk the pointer may still be elsewhere.
        if snap.run != nil, let tg = snap.target, !tg.frame.contains(e.location) {   // only mid-walk: else content moving under
            // a resting pointer would make it chase targets
            let c = CGPoint(x: tg.frame.midX, y: tg.frame.midY)
            e.location = c
            DispatchQueue.main.async { snap.jump(to: tg, "scroll") }
        }
        DispatchQueue.main.async { snap.scrolled() }
        return e
    default:
        return e
    }
}

func startTap() -> Bool {
    let mask: CGEventMask = [CGEventType.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                             .leftMouseDragged, .rightMouseDragged, .mouseMoved, .scrollWheel]
        .reduce(0) { $0 | (1 << CGEventMask($1.rawValue)) } | (1 << 29)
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
    RemoteHID.shared.start()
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
    case "layer-down": snap.layer(true)
    case "layer-up": snap.layer(false)
    default: break
    }
}

Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { _ in snap.frame() }
NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil,
                                                  queue: .main) { _ in snap.refresh("another app came forward") }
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
