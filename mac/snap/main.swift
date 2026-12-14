// Copyright (c) 2026 The syndactyl authors
// SPDX-License-Identifier: Apache-2.0
//
// syndactyl-snap: selection snapping for the remote's pointer. While the thumb is on the remote's touchpad (and for a
// moment after it lifts), a target is outlined and a click lands on it. Over editable text the click goes exactly where
// the pointer is.
//
// Inputs: distributed notifications "org.syndactyl.pad" with object "down" (the thumb landed), "up" (it lifted),
// "layer-down" and "layer-up" (Play/Pause held: precision), posted by the receiver's helper; and the receiver's own
// movement, read as a HID device (hid.swift). Needs Accessibility permission (reading what is on screen, and the event
// tap that moves a click and takes the remote's movement), and Input Monitoring for the raw movement.
//
// Focus (focus 1): while the thumb is on the touchpad the remote's movement does not move the pointer. Its travel goes
// into one running total per axis, draining with gridleak (250 ms), and a total that reaches the cost of the next target
// that way steps the outline there (walk 2: along a row, or to the next row); the pointer is placed on the outlined
// target. A first touch with nothing outlined outlines the nearest target. Over editable text the pointer moves freely,
// and the totals drain in textleak (30 ms), so only a quick deliberate move steps out of the text. With Play/Pause held
// (precision) the pointer moves freely, nothing is outlined, and a beam shows where it is heading. focus 0: the pointer
// moves as always and the nearest target within reach is outlined.
//
// Settings (defaults write org.syndactyl.snap NAME VALUE; read every second): reach (points, 40), linger (seconds the
// outline and the snapping stay after a lift, 1.0), hold (milliseconds a click is held while its button-up is awaited,
// 40), enabled (1), log (1: each change of target). Walk 2: step (30), gain (6), far (800), leave (1), gapstop (150),
// gridleak, textleak, focusgain (1); always (1) and rest (80) for the nearest target; cursorlag (20); line (the beam
// in precision); ghost (the faint outline on the next target).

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
    var line = true
    var ghost = true
    var gridLeak: Int = 250       // ms: how fast each axis's total drains, so jitter never adds up to a step
    var textLeak: Int = 30        // ms: the same in editable text, so only a quick deliberate move steps out of it
    var step: CGFloat = 30
    var gain: CGFloat = 6
    var far: CGFloat = 800
    var rest: CGFloat = 80       // points: with nothing interactive this near, focus rests where it is (no outline)
    var leave: CGFloat = 1       // steps of extra travel to leave a container (a pane) within a window
    var leaveApp: CGFloat = 1    // steps of extra travel to step into another window (another app, the menu bar)
    var gapStop: CGFloat = 150   // points: an empty stretch this long ahead inside a window is a stop (0: off)
    var cursorLag: Int = 20      // ms the pointer waits after the outline moves, so the two arrive on screen together
    var always = true
    var focus = true
    var focusGain: CGFloat = 1

    static func read() -> Settings {
        let d = UserDefaults.standard   // the app's own domain, org.syndactyl.snap
        var s = Settings()
        if d.object(forKey: "reach") != nil { s.reach = CGFloat(max(0, min(200, d.double(forKey: "reach")))) }
        if d.object(forKey: "linger") != nil { s.linger = max(0, min(10, d.double(forKey: "linger"))) }
        if d.object(forKey: "hold") != nil { s.holdMs = max(5, min(200, d.integer(forKey: "hold"))) }
        if d.object(forKey: "enabled") != nil { s.enabled = d.bool(forKey: "enabled") }
        if d.object(forKey: "log") != nil { s.log = d.bool(forKey: "log") }
        if d.object(forKey: "probe") != nil { s.probe = d.bool(forKey: "probe") }
        if d.object(forKey: "line") != nil { s.line = d.bool(forKey: "line") }
        if d.object(forKey: "ghost") != nil { s.ghost = d.bool(forKey: "ghost") }
        if d.object(forKey: "gridleak") != nil { s.gridLeak = max(20, min(5000, d.integer(forKey: "gridleak"))) }
        if d.object(forKey: "textleak") != nil { s.textLeak = max(5, min(5000, d.integer(forKey: "textleak"))) }
        if d.object(forKey: "step") != nil { s.step = CGFloat(max(4, min(200, d.double(forKey: "step")))) }
        if d.object(forKey: "gain") != nil { s.gain = CGFloat(max(0.5, min(20, d.double(forKey: "gain")))) }
        if d.object(forKey: "focus") != nil { s.focus = d.bool(forKey: "focus") }
        if d.object(forKey: "focusgain") != nil { s.focusGain = CGFloat(max(0.2, min(10, d.double(forKey: "focusgain")))) }
        if d.object(forKey: "always") != nil { s.always = d.bool(forKey: "always") }
        if d.object(forKey: "rest") != nil { s.rest = CGFloat(max(10, min(1000, d.double(forKey: "rest")))) }
        if d.object(forKey: "leave") != nil { s.leave = CGFloat(max(0, min(10, d.double(forKey: "leave")))) }
        if d.object(forKey: "leaveapp") != nil { s.leaveApp = CGFloat(max(0, min(10, d.double(forKey: "leaveapp")))) }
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
let textStandIn = "editable text"    // the role of walk 2's stand-in for the text field the pointer is in

enum Kind { case control, row, generic, pane }   // pane: an empty stretch of a window a walk stops in

struct Target {
    var frame: CGRect      // global display coordinates, origin top left
    var role: String
    var label: String
    var kind: Kind
    var element: AXUIElement? = nil   // the node it was read from (none for recognised text)
    var at: CGPoint? = nil            // a pane: where in it focus rests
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
func candidate(_ e: AXUIElement, role: String) -> Target? {
    let kind: Kind
    if editableRoles.contains(role) {
        // Editable text is a target too (a walk can reach it, a click focuses it); with the pointer inside it, nothing is
        // outlined and a click lands exactly (chooseSlow, clickTarget).
        guard let f = frameOf(e), f.width <= 1600, f.height <= 700 else { return nil }
        return Target(frame: f, role: role, label: labelOf(e), kind: .control, element: e)
    } else if controlRoles.contains(role) {
        kind = .control
    } else if rowRoles.contains(role) {
        kind = .row
    } else if genericRoles.contains(role), pressable(e) {
        kind = .generic
    } else {
        return nil
    }
    if let enabled = attr(e, kAXEnabledAttribute) as? Bool, !enabled { return nil }
    guard let f = frameOf(e) else { return nil }
    if f.width < 4 || f.height < 4 { return nil }   // a sliver (a spacer in the menu bar)
    switch kind {
    case .control: if f.width > 900 || f.height > 300 { return nil }
    case .row: if f.width > 1400 || f.height > 160 { return nil }
    case .generic: if f.width > 600 || f.height > 120 { return nil }
    case .pane: break
    }
    return Target(frame: f, role: role, label: labelOf(e), kind: kind, element: e)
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

/// The pointer's smoothed velocity, sampled every frame in precision (for the beam). A reversal resets the smoothing at
/// once.
struct Motion {
    var last: CGPoint?
    var lastT: TimeInterval = 0
    var vel = CGVector.zero                 // points per second
    let tau = 0.06                          // smoothing time constant, seconds

    var speed: CGFloat { (vel.dx * vel.dx + vel.dy * vel.dy).squareRoot() }

    mutating func update(_ p: CGPoint, _ t: TimeInterval) {
        defer { last = p; lastT = t }
        guard let l = last else { return }
        let dt = t - lastT
        guard dt > 0.002 else { return }
        if dt > 0.25 { vel = .zero; return }
        let raw = CGVector(dx: (p.x - l.x) / CGFloat(dt), dy: (p.y - l.y) / CGFloat(dt))
        let rs = (raw.dx * raw.dx + raw.dy * raw.dy).squareRoot()
        if rs > 30, speed > 30, raw.dx * vel.dx + raw.dy * vel.dy < 0 {
            vel = raw                       // a reversal cancels at once
        } else {
            let a = CGFloat(1 - exp(-dt / tau))
            vel = CGVector(dx: vel.dx + (raw.dx - vel.dx) * a, dy: vel.dy + (raw.dy - vel.dy) * a)
        }
    }
}

// MARK: - The guide (the beam in precision, the trail of the next target)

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
    var aimed: Target?          // the target a step went to: kept while the pointer rests near it (chooseSlow)
    var lastFrameAt: TimeInterval = 0
    var lastDir: CGVector?      // the direction of the latest step: the pointer keeps its place across it
    var cursorGen = 0
    var gridAcc = CGVector.zero       // walk 2: travel not yet spent on a step, per axis
    var gridT: TimeInterval = 0
    var gridCands: (when: TimeInterval, list: [Target])?   // walk 2's candidates, for the pool fetched at `when`
    // Focus (focus 1): while the thumb is on the touchpad the remote's movement moves a point of its own (vp), not the
    // pointer; the pointer is placed on the outlined target (on vp where nothing is outlined). Over editable text, and
    // with Play/Pause held (precision), the pointer moves freely and vp follows it. While a target is outlined vp is
    // kept on the pointer's resting point (placed), so it is the free position only while nothing is.
    var vp: CGPoint?
    var precision = false
    var fedTotal: CGFloat = 0     // movement received this touch (|dx| + |dy|), for comparing with the receiver's count
    var placed: CGPoint?
    var lastScroll: TimeInterval = 0
    var scrollQuietUntil: TimeInterval = 0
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
        // Focus starts on the target still outlined from the last touch, else where the pointer is.
        vp = target.map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) } ?? pointer()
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
        gridAcc = .zero
        activeUntil = Date().addingTimeInterval(settings.linger)
        // A lift moves the thumb: keep the target from just before it.
        let before = targetAt(at - 0.05)
        if !sameTarget(before, target) {
            if aimed != nil { aimed = before }
            set(before)
        }
    }

    /// Whether the remote's movement now moves focus (true) or the pointer (false).
    func focusing() -> Bool {
        guard settings.focus, settings.enabled, trustedNow, touching, !precision else { return false }
        if let pl = pool, pl.editableAtPointer, let f = pl.editableFrame, f.contains(vp ?? pointer()) { return false }
        return true
    }

    func feed(_ dx: CGFloat, _ dy: CGFloat) {
        fedTotal += abs(dx) + abs(dy)
        var v = vp ?? pointer()
        v.x += dx * settings.focusGain
        v.y += dy * settings.focusGain
        travel(dx, dy)
        let screens = NSScreen.screens.reduce(CGRect.null) { r, s in
            let h = NSScreen.screens.first?.frame.height ?? s.frame.height
            return r.union(CGRect(x: s.frame.minX, y: h - s.frame.maxY, width: s.frame.width, height: s.frame.height))
        }
        v.x = min(max(v.x, screens.minX), screens.maxX - 1)
        v.y = min(max(v.y, screens.minY), screens.maxY - 1)
        vp = v
    }

    /// The thumb's travel toward walk 2's next step. Focus movement adds to it (feed), and so does the free pointer's in
    /// editable text, where it drains faster (`textleak`), so a quick deliberate move steps out of the text.
    func travel(_ dx: CGFloat, _ dy: CGFloat) {
        gridAcc.dx += dx * settings.focusGain
        gridAcc.dy += dy * settings.focusGain
    }

    func layer(_ down: Bool) {
        if settings.log { say("layer \(down ? "down: precision" : "up")") }
        precision = down
        gridAcc = .zero
        if down {
            set(nil)
            outline.hide(fade: 0.05)
            guide.update(line: nil, trail: [])
        } else {
            vp = pointer()
        }
    }

    /// Where the pointer rests on a target: its centre along the latest step's direction, and across it the pointer keeps
    /// the place it had, as far as that lies inside the target (so stepping down a column of rows of different widths, or
    /// along a row of buttons of different heights, it does not jump from side to side).
    func restPoint(_ tg: Target) -> CGPoint {
        if let a = tg.at { return a }   // a pane: where the stretch's middle is
        let f = tg.frame
        let c = CGPoint(x: f.midX, y: f.midY)
        guard let d = lastDir else { return c }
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
        // Focus: the pool is read round the pointer's resting point while a target is outlined, round vp otherwise.
        let free = vp ?? pointer()
        let p = settings.focus && touching ? (focusing() && target != nil ? placed ?? free : free) : pointer()
        guard active else {
            if target != nil { set(nil) }
            aimed = nil
            outline.hide()
            guide.update(line: nil, trail: [])
            return
        }
        if t < scrollQuietUntil { return }   // scrolling: no outline, no fetch
        let radius = max(settings.reach, settings.far + 60) + 10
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
        if settings.focus, touching {
            let inText = pool.editableAtPointer && (pool.editableFrame.map { $0.contains(p) } ?? true)
            ghost = chooseGrid(pool, p, t, inText: inText)
        } else {
            chooseSlow(pool, p, t)   // focus off, or after a lift: the nearest target
        }
        // Focus: the pointer sits on the outlined target, or on vp where nothing is outlined.
        var cursorTo: CGPoint?
        if focusing() {
            // A target already rested on keeps its point (restPoint depends on where the pointer was before it).
            let want: CGPoint
            if let tg = target, let pl = placed, tg.frame.contains(pl) { want = pl }
            else { want = target.map { restPoint($0) } ?? p }
            if placed.map({ hypot($0.x - want.x, $0.y - want.y) > 1 }) ?? true {
                cursorTo = want
                placed = want
            }
            vp = want   // the thumb's movement goes to the steps; focus does not drift off the outlined target
        }
        // The beam (an arrow from the pointer along its motion) belongs to precision; here a faint outline on the next
        // target shows where the thumb's travel is heading.
        if let tg = target, touching {
            if tg.kind == .pane && tg.frame.width < 4 { outline.hide(fade: 0.1) } else { outline.show(tg.frame, alpha: tg.kind == .pane ? 0.35 : 1) }
        } else if target == nil || !touching {
            if target == nil { outline.hide(fade: 0.1) }
        }
        let trail = settings.ghost && touching && target != nil ? ghost : []
        guide.update(line: nil, trail: trail)
        if let c = cursorTo { placeCursor(c) }   // after the outline has been told where to go
        if !touching, Date() >= activeUntil { outline.hide() }
    }

    /// Walk 2. No direction is read from the thumb's path: its travel goes into one running total per axis, each draining
    /// with `gridleak`, and a total that reaches the cost of the next target that way steps focus there. Along a row the
    /// next target is the nearest one ahead that shares the row (its extent across overlaps the row's), across rows the
    /// nearest that shares the column; a staggered layout falls back to the nearest ahead. A long empty stretch is a stop
    /// of its own (a pane). Costs: `step`, plus the gap over `gain`, plus `leave` steps to leave a container.
    ///
    /// In editable text the pointer moves freely (slow moves place the caret) and nothing is outlined, but the thumb's
    /// travel still adds up, draining in `textleak` instead, so only a quick deliberate move steps out: from a stand-in
    /// for the field, past its own buttons.
    func chooseGrid(_ pool: Pool, _ p: CGPoint, _ t: TimeInterval, inText: Bool) -> [(CGRect, CGFloat)] {
        let dt = gridT > 0 ? min(0.5, t - gridT) : 0
        gridT = t
        let k = CGFloat(exp(-dt / (Double(inText ? settings.textLeak : settings.gridLeak) / 1000)))
        gridAcc.dx *= k; gridAcc.dy *= k
        var from: Target?   // where the next step starts, when not the outlined target: the text field's stand-in
        if inText {
            guard let f = pool.editableFrame else { gridAcc = .zero; return [] }
            // Nothing outlined, unless the pointer is on one of the field's own buttons (the slow rule outlined the field
            // itself on one frame and nothing on the next while the caret was placed).
            set(pool.targets.first { $0.kind == .control && $0.frame != f && f.contains($0.frame) && $0.frame.contains(p) })
            from = Target(frame: f, role: textStandIn, label: "", kind: .control)
        } else if target == nil {   // nothing in focus yet: the nearest target, as at rest
            chooseSlow(pool, p, t)
            if target == nil { gridAcc = .zero; return [] }
        }
        mode = "walk"
        for _ in 0..<4 {   // a fast swipe may cross several targets in one frame
            guard let cur = from ?? target else { break }
            let order: [Int] = abs(gridAcc.dx) >= abs(gridAcc.dy) ? [0, 1] : [1, 0]
            var stepped = false
            for axis in order {
                let a = axis == 0 ? gridAcc.dx : gridAcc.dy
                guard abs(a) > 0.5 else { continue }
                let d = axis == 0 ? CGVector(dx: a > 0 ? 1 : -1, dy: 0) : CGVector(dx: 0, dy: a > 0 ? 1 : -1)
                guard let (next, cost) = gridNext(pool, from: cur, dir: d, at: from == nil ? nil : p) else {
                    if axis == 0 { gridAcc.dx = 0 } else { gridAcc.dy = 0 }   // nothing that way: no credit builds up
                    continue
                }
                guard abs(a) >= cost else { continue }
                if axis == 0 { gridAcc.dx -= d.dx * cost } else { gridAcc.dy -= d.dy * cost }
                lastDir = d
                let leftText = from != nil
                if leftText {   // out of the text: focus moves again, from the target stepped to
                    from = nil
                    placed = nil
                    vp = restPoint(next)
                }
                set(next)
                aimed = next
                if settings.log { say("grid: \(next.role) \"\(next.label.prefix(60))\" \(shownKey(next))") }
                // The quick move that left the text is spent on that one step: what is left of it would go on stepping
                // under the slower drain outside the text (one flick ran out of the prompt box to the side panel).
                if leftText { gridAcc = .zero; return [] }
                stepped = true
                break
            }
            if !stepped { break }
        }
        // The trail: the next target along the leading axis, stronger as its total nears the cost.
        guard let cur = from ?? target else { return [] }
        let lead = abs(gridAcc.dx) >= abs(gridAcc.dy)
        let a = lead ? gridAcc.dx : gridAcc.dy
        guard abs(a) > 0.5 else { return [] }
        let d = lead ? CGVector(dx: a > 0 ? 1 : -1, dy: 0) : CGVector(dx: 0, dy: a > 0 ? 1 : -1)
        guard let (next, cost) = gridNext(pool, from: cur, dir: d, at: from == nil ? nil : p) else { return [] }
        return [(next.frame, 0.2 + 0.5 * min(1, abs(a) / cost))]
    }

    /// The pane the app reports round a point: the smallest of its scroll areas and marked regions there that is smaller
    /// than the window, less any smaller one inside it along a side (a side panel inside a web app's main region). Nil
    /// when the app reports none: the stop is then a point, with no outline.
    func reportedPane(_ pool: Pool, at pt: CGPoint, in window: WinInfo) -> CGRect? {
        // Only the window on top's own panes: another app's pane behind it can lie inside its frame.
        let w = window.frame
        let inWin = zip(pool.containers, pool.containerPids).filter { $0.1 == window.pid }.map { $0.0 }
            .filter { w.contains($0) && $0.width * $0.height < w.width * w.height * 0.97 }
        guard var r = inWin.filter({ $0.contains(pt) }).min(by: { $0.width * $0.height < $1.width * $1.height }) else { return nil }
        for c in inWin where !c.contains(pt) && r.insetBy(dx: -1, dy: -1).contains(c) {
            if c.height >= r.height * 0.8 {
                if c.minX > pt.x { r.size.width = c.minX - r.minX } else if c.maxX < pt.x { r = CGRect(x: c.maxX, y: r.minY, width: r.maxX - c.maxX, height: r.height) }
            } else if c.width >= r.width * 0.8 {
                if c.minY > pt.y { r.size.height = c.minY - r.minY } else if c.maxY < pt.y { r = CGRect(x: r.minX, y: c.maxY, width: r.width, height: r.maxY - c.maxY) }
            }
        }
        return r.width > 60 && r.height > 60 ? r : nil
    }

    /// The next target from `cur` one way along an axis, and the travel that reaches it. `at`: where the pointer is in
    /// it, when not its resting point (in editable text).
    func gridNext(_ pool: Pool, from cur: Target, dir d: CGVector, at: CGPoint? = nil) -> (Target, CGFloat)? {
        let horizontal = d.dx != 0
        let anchor = at ?? placed.flatMap { cur.frame.insetBy(dx: -2, dy: -2).contains($0) ? $0 : nil } ?? restPoint(cur)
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
        // The filter compares every target with every other, so it runs once per pool, not once per call (a frame
        // makes up to nine calls).
        let cands: [Target]
        if let c = gridCands, c.when == pool.when { cands = c.list } else {
            cands = pool.targets.filter { t in
                t.kind != .generic || !pool.targets.contains { o in !sameTarget(o, t) && o.frame.insetBy(dx: -1, dy: -1).contains(t.frame) }
            }
            gridCands = (pool.when, cands)
        }
        var best: (t: Target, gap: CGFloat, off: CGFloat)?
        for c in cands where !sameTarget(c, cur) && !c.frame.contains(anchor) {
            let ca = along(c.frame)
            let mid = (ca.lo + ca.hi) / 2
            // Ahead: past the current target's far side, or, for one inside it (a row's own buttons), past the pointer.
            let inside = cur.frame.insetBy(dx: -1, dy: -1).contains(c.frame)
            if inside, cur.role == textStandIn { continue }   // a text field's own buttons are not a way out of it
            let from = inside ? anchorAlong : curAlong.hi
            guard mid > (inside ? anchorAlong : (curAlong.lo + curAlong.hi) / 2) + 2, ca.hi > from - 1 else { continue }
            let gap = max(0, ca.lo - from)
            guard gap <= settings.far else { continue }
            let (x0, x1) = across(c.frame)
            let off = x1 < bandLo ? bandLo - x1 : (x0 > bandHi ? x0 - bandHi : 0)   // 0: shares the row
            let score = gap + 3 * off
            if best == nil || score < best!.gap + 3 * best!.off { best = (c, gap, off) }
        }
        // A long empty stretch before the next target, or to the edge of the window on top, is a stop of its own: a
        // resting point in its middle with no outline (the pointer marks it), so a scroll goes there. Only from a real
        // target: from such a point the next step goes on to what lies beyond.
        if settings.gapStop > 0, cur.kind != .pane {
            var end = best.map { curAlong.hi + $0.gap }
            if end == nil, let w = pool.windows.first(where: { $0.frame.contains(anchor) }) { end = along(w.frame).hi }
            if let e = end, e - curAlong.hi > settings.gapStop {
                let m = (curAlong.hi + e) / 2
                let pt = horizontal ? CGPoint(x: d.dx > 0 ? m : -m, y: anchor.y) : CGPoint(x: anchor.x, y: d.dy > 0 ? m : -m)
                let blocked = pool.targets.contains { ($0.kind == .control || $0.kind == .row) && $0.frame.contains(pt) }
                if !blocked, let win = pool.windows.first(where: { $0.frame.contains(pt) }) {
                    return (Target(frame: reportedPane(pool, at: pt, in: win) ?? CGRect(x: pt.x - 1, y: pt.y - 1, width: 2, height: 2),
                                   role: "pane", label: "", kind: .pane, at: pt), settings.step)
                }
            }
        }
        guard let b = best else { return nil }
        // Stepping into another window (another app, the menu bar) costs `leaveapp` steps more; leaving the smallest
        // pane the current target is in, within its window, `leave` steps more.
        let to = CGPoint(x: b.t.frame.midX, y: b.t.frame.midY)
        let winFrom = pool.windows.first { $0.frame.contains(anchor) }, winTo = pool.windows.first { $0.frame.contains(to) }
        let climb: CGFloat
        if winFrom?.pid != winTo?.pid || winFrom?.frame != winTo?.frame {
            climb = settings.leaveApp * settings.step
        } else {
            let box = pool.containers.filter { $0.contains(anchor) }.min(by: { $0.width * $0.height < $1.width * $1.height })
            climb = box.map { $0.contains(to) ? 0 : settings.leave * settings.step } ?? 0
        }
        return (b.t, settings.step + b.gap / settings.gain + climb)
    }


    /// With nothing to step from (a first touch with nothing outlined, the linger after a lift, focus off): keep the
    /// target the last step went to (until the pointer moves into another target), else the nearest target within reach.
    func chooseSlow(_ pool: Pool, _ p: CGPoint, _ t: TimeInterval) {
        mode = "slow"
        let kept = dedupe(pool.targets, at: p)
        let keepFor = settings.always ? max(settings.reach, settings.rest) : settings.reach
        if let a = aimed, !pool.editableAtPointer, kept.contains(where: { sameTarget($0, a) }), distance(p, a.frame) <= keepFor,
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
        if snap.touching {
            snap.vp = e.location
            // In editable text the thumb's travel still counts toward a step out of it (walk 2).
            if !RemoteHID.shared.live {
                snap.travel(CGFloat(e.getDoubleValueField(.mouseEventDeltaX)), CGFloat(e.getDoubleValueField(.mouseEventDeltaY)))
            }
        }
        return e
    case .leftMouseDragged, .rightMouseDragged:
        if held != nil { releaseHeld(redirect: false) }
        if snap.touching { snap.vp = e.location }
        return e
    case .scrollWheel:
        guard snap.active else { return e }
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
