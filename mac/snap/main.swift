// Copyright (c) 2026 The thenar authors
// SPDX-License-Identifier: MIT-0
//
// thenar-snap: focus for the remote's pointer. While the thumb is on the remote's touchpad (and for a moment after it
// lifts), a target is outlined and the pointer is placed on it; a press lands where the pointer is, never anywhere else.
//
// Inputs: distributed notifications "org.thenar.pad" with object "down" (the thumb landed), "up" (it lifted),
// "layer-down" and "layer-up" (Play/Pause held: precision), "locked-down" and "locked-up" (a touch under the pocket
// lock: a note, never a touch), posted by the receiver's helper; and the receiver's own
// movement, read as a HID device (hid.swift). Needs Accessibility permission (reading what is on screen, and the event
// tap that takes the remote's movement), and Input Monitoring for the raw movement.
//
// While the thumb is on the touchpad the remote's movement does not move the pointer. Its travel goes into one running
// total per axis, draining in 250 ms, and a total that reaches the cost of the next target that way steps the outline
// there and starts again from nothing (walk 2: along a row, or to the next row); the pointer is placed on the outlined
// target. A first touch with nothing outlined outlines the nearest target. Over editable text the pointer moves freely,
// and the totals drain in textleak, so only a quick deliberate move steps out of the text. With Play/Pause held
// (precision) the pointer moves freely, nothing is outlined, and a beam shows where it is heading. After a lift the
// outlined target stays for a second, unchanged.
//
// Settings (defaults write org.thenar.snap NAME VALUE; read every second): enabled (1), log (1: each change of
// target), probe, textleak (ms, 10), cursorlag (ms, 35). The color, width and halo of
// the outline: color, width, halo.

import AppKit
import ApplicationServices
import CoreGraphics

// MARK: - Settings

/// Fixed: none of these was changed in use. Walk 2's step costs `step` plus the gap over `gain`; `far` is how far ahead
/// a target may lie; `gridLeak` (ms) is how fast each axis's total drains, so jitter never adds up to a step.
let linger: TimeInterval = 1.0   // seconds the outline stays after a lift (the target is kept, not chosen again)
let gridLeak = 250
let step: CGFloat = 30
let gain: CGFloat = 6
let far: CGFloat = 800
let rest: CGFloat = 80           // points: with nothing interactive this near, focus rests where it is (no outline)
let gapStop: CGFloat = 150       // points: an empty stretch this long ahead inside a window is a stop

struct Settings {
    var enabled = true
    var log = false
    var probe = false
    var textLeak: Int = 10        // ms: the drain in editable text, so only a quick deliberate move steps out of it
    var cursorLag: Int = 35       // ms the pointer waits after the outline moves, so the two arrive on screen together

    static func read() -> Settings {
        let d = UserDefaults.standard   // the app's own domain, org.thenar.snap
        var s = Settings()
        if d.object(forKey: "enabled") != nil { s.enabled = d.bool(forKey: "enabled") }
        if d.object(forKey: "log") != nil { s.log = d.bool(forKey: "log") }
        if d.object(forKey: "probe") != nil { s.probe = d.bool(forKey: "probe") }
        if d.object(forKey: "textleak") != nil { s.textLeak = max(5, min(5000, d.integer(forKey: "textleak"))) }
        if d.object(forKey: "cursorlag") != nil { s.cursorLag = max(0, min(200, d.integer(forKey: "cursorlag"))) }
        return s
    }
}

var settings = Settings.read()

/// The outline's color: the setting "color" (hex, e.g. FF9F0A), bright orange by default.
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
/// Editable text: the pointer moves freely in it.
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
        // outlined and the pointer moves freely (chooseGrid).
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

// MARK: - The overlay: the outline, the faint outline on the next target, and the beam in precision

/// One transparent panel over every screen, set up once; what it shows is drawn in its view. (A panel of its own for the
/// outline, moved and resized to each target, stalled the main thread for up to a second: the window server's
/// synchronised resize of a pane-sized panel timed out, 0.6 s at a time.)
final class Overlay {
    let panel: NSPanel
    let view = OverlayView()
    private(set) var outline: (CGRect, CGFloat)?   // what is outlined now (global top-left) and its opacity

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

    /// Global top-left points to the view's.
    func local(_ r: CGRect) -> CGRect {
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: r.minX - panel.frame.minX, y: primaryH - r.maxY - panel.frame.minY, width: r.width, height: r.height)
    }

    /// Show exactly this (global top-left); nothing given, nothing shown. Redrawn only when it changes.
    func set(outline: (CGRect, CGFloat)? = nil, line: (CGPoint, CGPoint)? = nil, lineAlpha: CGFloat = 1,
             trail: [(CGRect, CGFloat)] = []) {
        let union = NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
        if panel.frame != union { panel.setFrame(union, display: false) }
        if !panel.isVisible { panel.orderFrontRegardless() }
        self.outline = outline
        let newOutline = outline.map { (local($0.0), $0.1) }
        let newLine = line.map { (local(CGRect(origin: $0.0, size: .zero)).origin, local(CGRect(origin: $0.1, size: .zero)).origin) }
        let newTrail = trail.map { (local($0.0), $0.1) }
        func same(_ a: (CGRect, CGFloat)?, _ b: (CGRect, CGFloat)?) -> Bool {
            guard let a = a, let b = b else { return (a == nil) == (b == nil) }
            return a.0 == b.0 && abs(a.1 - b.1) < 0.03
        }
        func near(_ a: CGPoint?, _ b: CGPoint?) -> Bool {
            guard let a = a, let b = b else { return (a == nil) == (b == nil) }
            return abs(a.x - b.x) <= 0.5 && abs(a.y - b.y) <= 0.5
        }
        let unchanged = same(view.outline, newOutline) && near(view.line?.0, newLine?.0) && near(view.line?.1, newLine?.1)
            && abs(view.lineAlpha - lineAlpha) < 0.03 && newTrail.count == view.trail.count
            && zip(newTrail, view.trail).allSatisfy { same($0, $1) }
        guard !unchanged else { return }
        view.outline = newOutline
        view.line = newLine
        view.lineAlpha = lineAlpha
        view.trail = newTrail
        view.needsDisplay = true
    }
}

/// The pocket lock's note: a small frosted pill below and right of the pointer, "Remote locked" behind a lock symbol,
/// in macOS's own HUD material, label color and type (dark mode and Increase Contrast follow). A window of its own, so
/// the outline's drawing never touches it; it takes no clicks and never becomes the active window. Its height, corners,
/// type and fades come from the house style (Tokens.swift), shorter with Reduce Motion on, and VoiceOver hears it when
/// it appears.
final class LockNote {
    static let padding: CGFloat = 14   // its own, not the style's 16: a short text in a pill that follows the pointer
    static let offset = CGSize(width: 16, height: 24)   // from the pointer's tip: clear of the arrow
    private let panel: NSPanel
    private var shown = false
    private var generation = 0   // each show or hide moves it on; a finished fade acts only if it is still current

    init() {
        let icon = NSImageView(image: NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        icon.contentTintColor = .secondaryLabelColor
        let label = NSTextField(labelWithString: "Remote locked")
        label.font = NSFont.systemFont(ofSize: Tokens.typeSize, weight: Tokens.typeWeight)
        label.textColor = .labelColor
        let row = NSStackView(views: [icon, label])
        row.orientation = .horizontal
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        let size = NSSize(width: ceil(row.fittingSize.width) + 2 * LockNote.padding, height: Tokens.sizeBannerHeight)

        panel = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.overlayWindow)))
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]

        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.wantsLayer = true
        root.layer?.cornerRadius = Tokens.sizeCornerRadius
        root.layer?.masksToBounds = true
        let frost = NSVisualEffectView(frame: root.bounds)
        frost.material = .hudWindow
        frost.blendingMode = .behindWindow
        frost.state = .active
        frost.autoresizingMask = [.width, .height]
        root.addSubview(frost)
        root.addSubview(row)
        NSLayoutConstraint.activate([row.centerXAnchor.constraint(equalTo: root.centerXAnchor),
                                     row.centerYAnchor.constraint(equalTo: root.centerYAnchor)])
        panel.contentView = root
    }

    private func fade(_ seconds: Double, to alpha: CGFloat, done: (() -> Void)? = nil) {
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = reduce ? seconds * Tokens.motionReduceMotionFactor : seconds
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().alphaValue = alpha
        }, completionHandler: done)
    }

    /// Shows it beside the pointer `p` (global top-left), kept on the pointer's screen.
    func show(at p: CGPoint) {
        generation += 1
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        let tip = NSPoint(x: p.x, y: primaryH - p.y)
        let size = panel.frame.size
        var origin = NSPoint(x: tip.x + LockNote.offset.width, y: tip.y - LockNote.offset.height - size.height)
        if let f = NSScreen.screens.first(where: { NSMouseInRect(tip, $0.frame, false) })?.visibleFrame {
            if origin.x + size.width > f.maxX - 8 { origin.x = tip.x - LockNote.offset.width - size.width }   // to its left
            if origin.y < f.minY + 8 { origin.y = tip.y + LockNote.offset.height }   // above it
        }
        panel.setFrameOrigin(origin)
        if !shown {
            shown = true
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: "Remote locked",
                                            .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
        fade(Tokens.motionFadeIn, to: 1)
    }

    func hide() {
        guard shown else { return }
        generation += 1
        let g = generation
        fade(Tokens.motionFadeOut, to: 0) { [weak self] in
            guard let self, self.generation == g else { return }
            self.panel.orderOut(nil)
            self.shown = false
        }
    }
}

final class OverlayView: NSView {
    var outline: (CGRect, CGFloat)?   // the outlined target, and its opacity (fainter for a pane)
    var line: (CGPoint, CGPoint)?     // the beam: from the pointer along the motion
    var lineAlpha: CGFloat = 0
    var trail = [(CGRect, CGFloat)]()   // the next target along the walk, stronger as its total nears its cost

    override func draw(_ dirtyRect: NSRect) {
        if let (r, a) = outline {
            // Two-tone, never the system accent color (selected menu items and buttons are drawn in it): a dark halo
            // under a bright stroke reads on light, dark and accent-colored backgrounds alike. 1.5 points outside.
            let path = NSBezierPath(roundedRect: r.insetBy(dx: -1.5, dy: -1.5), xRadius: 5, yRadius: 5)
            let d = UserDefaults.standard
            let width = d.object(forKey: "width") != nil ? CGFloat(max(1, min(6, d.double(forKey: "width")))) : 2
            let halo = d.object(forKey: "halo") != nil ? CGFloat(max(0, min(1, d.double(forKey: "halo")))) : 0.55
            path.lineWidth = width + 2.5
            NSColor.black.withAlphaComponent(halo * a).setStroke()
            path.stroke()
            path.lineWidth = width
            outlineColor.withAlphaComponent(a).setStroke()
            path.stroke()
        }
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
    let overlay = Overlay()
    let lockNote = LockNote()
    var touching = false
    var activeUntil = Date.distantPast
    var target: Target?
    var motion = Motion()
    var pool: Pool?
    var fetching = false
    var gen = 0                 // bumped when what is on screen changes (an app forward, a click, a scroll): a fetch
                                // begun before then is dropped when it lands
    var lastFrameAt: TimeInterval = 0
    var lastDir: CGVector?      // the direction of the latest step: the pointer keeps its place across it
    var cursorGen = 0
    var gridAcc = CGVector.zero       // walk 2: travel not yet spent on a step, per axis
    var gridT: TimeInterval = 0       // when gridAcc last drained
    var leakMs = gridLeak             // its drain: textleak in editable text
    var wasInText = false             // for the log: when the pointer goes into editable text or out of it
    var gridCands: (when: TimeInterval, list: [Target])?   // walk 2's candidates, for the pool fetched at `when`
    // While the thumb is on the touchpad the remote's movement moves a point of its own (vp), not the pointer; the
    // pointer is placed on the outlined target (on vp where nothing is outlined). Over editable text, and with
    // Play/Pause held (precision), the pointer moves freely and vp follows it. While a target is outlined vp is kept on
    // the pointer's resting point (placed), so it is the free position only while nothing is.
    var vp: CGPoint?
    var precision = false
    var fedTotal: CGFloat = 0     // movement received this touch (|dx| + |dy|), for comparing with the receiver's count
    var placed: CGPoint?
    var lastScroll: TimeInterval = 0
    var scrollQuietUntil: TimeInterval = 0
    var mode = "slow"
    let queue = DispatchQueue(label: "org.thenar.snap.scan", qos: .userInteractive)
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
        gen += 1
        pool = nil
        set(nil)
        overlay.set()
        queue.async { indexDirty = true }
    }

    /// Another app came forward: what was highlighted may now be covered. Drop it and read the screen afresh; the
    /// thumb may still be on the pad (a click that switched apps), so snapping carries on.
    func refresh(_ why: String) {
        if settings.log { say("refresh: \(why)") }
        gen += 1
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
        overlay.set()
        gen += 1
        pool = nil
        queue.async { indexDirty = true; shownCache.removeAll(); Recognizer.shared.results.removeAll() }
    }

    func scrolled() {
        let t = now()
        // While the page moves nothing is outlined (an outline would stay where its target was); 300 ms after the last
        // scroll event the screen is read afresh.
        scrollQuietUntil = t + 0.3
        if target != nil { set(nil) }
        overlay.set()
        guard t - lastScroll > 0.2 else { return }
        lastScroll = t
        gen += 1
        pool = nil
        queue.async { indexDirty = true; Recognizer.shared.results.removeAll(); shownCache.removeAll() }
    }

    /// The thumb landed. (The receiver already joins a touch split by a short gap in its reports, so a lift here is a
    /// lift.)
    func padDown(_ source: String = "helper") {
        if touching { return }   // already down (raw input saw the thumb first)
        if settings.log { say("pad down (\(source))") }
        gridAcc = .zero
        touching = true
        // Focus starts on the target still outlined from the last touch, else where the pointer is.
        vp = target.map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) } ?? pointer()
        placed = nil
    }

    func padUp() { lift() }

    /// A touch under the receiver's pocket lock: it moves nothing and is not a touch here; a note at the pointer says
    /// why nothing answers, kept while the thumb is down and for `linger` after.
    var lockedTouch = false
    func lockedPad(_ down: Bool) {
        if settings.log { say("pad \(down ? "down" : "up"): pocket lock on") }
        lockedTouch = down
        if down { lockNote.show(at: pointer()); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + linger) { [self] in
            if !lockedTouch { lockNote.hide() }
        }
    }

    /// The lift: the outlined target stays for `linger`, unchanged (frame chooses nothing while the thumb is off).
    func lift() {
        if settings.log { say(String(format: "pad up (focus fed %.0f; raw input %@, %d movement values, %.0f; %d other)", fedTotal, RemoteHID.shared.live ? "live" : "not live", RemoteHID.shared.values, RemoteHID.shared.total, RemoteHID.shared.other)) }
        fedTotal = 0; RemoteHID.shared.total = 0; RemoteHID.shared.values = 0; RemoteHID.shared.other = 0
        touching = false
        gridAcc = .zero
        activeUntil = Date().addingTimeInterval(linger)
        overlay.set(outline: overlay.outline)   // the outline stays through the linger; the trail goes
    }

    /// Whether the remote's movement now moves focus (true) or the pointer (false).
    func focusing() -> Bool { touching && wantsHold() && RemoteHID.shared.holding }

    /// Whether the receiver should send the touchpad's movement to snap, not to the cursor: always, but in editable text
    /// and in precision (the receiver also keeps precision and drags on the cursor by itself).
    func wantsHold() -> Bool {
        guard settings.enabled, trustedNow, !precision else { return false }
        if let pl = pool, pl.inText(vp ?? pointer()) { return false }
        return true
    }

    func feed(_ dx: CGFloat, _ dy: CGFloat) {
        fedTotal += abs(dx) + abs(dy)
        var v = vp ?? pointer()
        v.x += dx
        v.y += dy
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
        drain(now())
        gridAcc.dx += dx
        gridAcc.dy += dy
    }

    /// Drain the totals for the time since they last drained, whenever input arrives and every frame: movement made while
    /// no frame chose (the screen being read afresh) drains as it would have, and is not spent all at once later.
    func drain(_ t: TimeInterval) {
        let dt = max(0, t - gridT)
        gridT = t
        let k = CGFloat(exp(-dt / (Double(leakMs) / 1000)))
        gridAcc.dx *= k; gridAcc.dy *= k
    }

    func layer(_ down: Bool) {
        if settings.log { say("layer \(down ? "down: precision" : "up")") }
        precision = down
        gridAcc = .zero
        if down {
            set(nil)
            overlay.set()
        } else {
            vp = pointer()
        }
    }

    /// Where the pointer rests on a target: its center along the latest step's direction, and across it the pointer keeps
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

    /// Move the pointer after `cursorlag` ms: the outline takes a trip through the window server before it shows in its
    /// new place, and the pointer moves at once, so without the wait the pointer is seen ahead of the outline.
    func placeCursor(_ p: CGPoint) {
        cursorGen += 1
        let gen = cursorGen
        if settings.cursorLag == 0 { moveCursor(to: p); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(settings.cursorLag)) { [weak self] in
            if self?.cursorGen == gen { moveCursor(to: p) }
        }
    }

    func set(_ t: Target?) {
        if sameTarget(t, target) || (t == nil && target == nil) { target = t; return }
        target = t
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
        RemoteHID.shared.hold(wantsHold())   // sent only when it changes (and renewed twice a second)
        if precision {   // Play/Pause held: the pointer is free, nothing outlined; the beam shows where it is heading
            let pp = pointer()
            motion.update(pp, t)
            let sp = motion.speed
            if sp > 40 {
                let d = CGVector(dx: motion.vel.dx / sp, dy: motion.vel.dy / sp)
                let len = max(24, min(sp * 0.12, 120))
                overlay.set(line: (pp, CGPoint(x: pp.x + d.dx * len, y: pp.y + d.dy * len)),
                            lineAlpha: 0.35 + 0.55 * min(1, (sp - 40) / 200))
            } else {
                overlay.set()
            }
            return
        }
        // Focus: the pool is read round the pointer's resting point while a target is outlined, round vp otherwise.
        let free = vp ?? pointer()
        let p = touching ? (focusing() && target != nil ? placed ?? free : free) : pointer()
        guard active else {
            if target != nil { set(nil) }
            overlay.set()
            return
        }
        // After a lift: the target stays as it was until the linger ends; nothing is chosen again.
        guard touching else { return }
        if t < scrollQuietUntil { return }   // scrolling: no outline, no fetch
        let radius = far + 70
        if !fetching, pool.map({ t - $0.when > 0.05 || hypot($0.at.x - p.x, $0.at.y - p.y) > 20 }) ?? true {
            fetching = true
            let g = gen
            queue.async {
                let t0 = DispatchTime.now()
                let fresh = indexPool(at: p, radius: radius)
                let ms = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6
                DispatchQueue.main.async {
                    self.fetching = false
                    // Begun before the screen changed (an app came forward mid-fetch): stale, dropped.
                    if g == self.gen { self.pool = fresh }
                    self.scans += 1
                    self.scanMsTotal += ms
                    self.scanMsWorst = max(self.scanMsWorst, ms)
                }
            }
        }
        guard let pool = pool else { return }
        let inText = pool.inText(p)
        if inText != wasInText, settings.log {
            say(inText ? "text: in a field \(pool.editableFrame.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? "") (\(pool.editableHow))" : "text: out (\(pool.editableHow))")
        }
        wasInText = inText
        let ghost = chooseGrid(pool, p, t, inText: inText)
        // Focus: the pointer sits on the outlined target, or on vp where nothing is outlined.
        var cursorTo: CGPoint?
        if focusing() {
            // A target already rested on keeps its point (restPoint depends on where the pointer was before it). A pane
            // stop rests at its own point, never at an older one that happens to lie in its (often window-sized) box.
            let want: CGPoint
            if let tg = target, tg.at == nil, let pl = placed, tg.frame.contains(pl) { want = pl }
            else { want = target.map { restPoint($0) } ?? p }
            if placed.map({ hypot($0.x - want.x, $0.y - want.y) > 1 }) ?? true {
                cursorTo = want
                placed = want
            }
            vp = want   // the thumb's movement goes to the steps; focus does not drift off the outlined target
        } else {
            // The pointer moves by itself (editable text, precision): where snap last placed it no longer holds. Kept, it
            // pulled the pointer back into the prompt box every other frame at the box's bottom edge.
            placed = nil
        }
        // The beam (an arrow from the pointer along its motion) belongs to precision; here a faint outline on the next
        // target shows where the thumb's travel is heading.
        // A pane stop with no box the app reports is a point: the pointer marks it, no outline.
        let box = target.flatMap { $0.kind == .pane && $0.frame.width < 4 ? nil : ($0.frame, CGFloat($0.kind == .pane ? 0.35 : 1)) }
        overlay.set(outline: box, trail: target != nil ? ghost : [])
        if let c = cursorTo { placeCursor(c) }   // after the outline has been told where to go
    }

    /// Walk 2. No direction is read from the thumb's path: its travel goes into one running total per axis, each draining
    /// with `gridleak`, and a total that reaches the cost of the next target that way steps focus there and starts again
    /// from nothing. Along a row the
    /// next target is the nearest one ahead that shares the row (its extent across overlaps the row's), across rows the
    /// nearest that shares the column; a staggered layout falls back to the nearest ahead. A long empty stretch is a stop
    /// of its own (a pane). Costs: `step`, plus the distance moved (along the row and off it) over `gain`. Leaving a pane
    /// or a window costs nothing extra.
    ///
    /// In editable text the pointer moves freely (slow moves place the caret) and nothing is outlined, but the thumb's
    /// travel still adds up, draining in `textleak` instead, so only a quick deliberate move steps out: from a stand-in
    /// for the field, past its own buttons.
    func chooseGrid(_ pool: Pool, _ p: CGPoint, _ t: TimeInterval, inText: Bool) -> [(CGRect, CGFloat)] {
        leakMs = inText ? settings.textLeak : gridLeak
        drain(t)
        var from: Target?   // where the next step starts, when not the outlined target: the text field's stand-in
        if inText {
            guard let f = pool.editableFrame else { gridAcc = .zero; return [] }
            // Nothing outlined, unless the pointer is on one of the field's own buttons (the slow rule outlined the field
            // itself on one frame and nothing on the next while the caret was placed).
            set(pool.targets.first { $0.kind == .control && $0.frame != f && f.contains($0.frame) && $0.frame.contains(p) })
            from = Target(frame: f, role: textStandIn, label: "", kind: .control)
        } else if target == nil {   // nothing in focus yet: the nearest target
            chooseNearest(pool, p)
            if target == nil {
                // Nothing near: focus rests where the pointer is, a stop like a pane's, and walks on from there.
                // (Off every window, on the desktop, the pointer moves freely.)
                guard let win = pool.windows.first(where: { $0.frame.contains(p) }) else { gridAcc = .zero; return [] }
                set(Target(frame: reportedPane(pool, at: p, in: win) ?? CGRect(x: p.x - 1, y: p.y - 1, width: 2, height: 2),
                           role: "pane", label: "", kind: .pane, at: p))
            }
        }
        mode = "walk"
        // A step spends the whole swipe so far: each step needs its full cost in fresh travel, so nothing runs on past
        // where a step lands (out of a list's end, into another window, through a field).
        if let cur = from ?? target {
            let order: [Int] = abs(gridAcc.dx) >= abs(gridAcc.dy) ? [0, 1] : [1, 0]
            for axis in order {
                let a = axis == 0 ? gridAcc.dx : gridAcc.dy
                guard abs(a) > 0.5 else { continue }
                let d = axis == 0 ? CGVector(dx: a > 0 ? 1 : -1, dy: 0) : CGVector(dx: 0, dy: a > 0 ? 1 : -1)
                guard let (next, cost) = gridNext(pool, from: cur, dir: d, at: from == nil ? nil : p) else {
                    if axis == 0 { gridAcc.dx = 0 } else { gridAcc.dy = 0 }   // nothing that way: no credit builds up
                    continue
                }
                guard abs(a) >= cost else { continue }
                gridAcc = .zero
                lastDir = d
                if from != nil {   // out of the text: focus moves again, from the target stepped to
                    from = nil
                    placed = nil
                    vp = restPoint(next)
                }
                set(next)
                if settings.log { say("grid: \(next.role) \"\(next.label.prefix(60))\" \(shownKey(next))") }
                return []
            }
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
            guard gap <= far else { continue }
            let (x0, x1) = across(c.frame)
            let off = x1 < bandLo ? bandLo - x1 : (x0 > bandHi ? x0 - bandHi : 0)   // 0: shares the row
            let score = gap + 3 * off
            if best == nil || score < best!.gap + 3 * best!.off { best = (c, gap, off) }
        }
        // A long empty stretch before the next target, or to the edge of the window on top, is a stop of its own: a
        // resting point in its middle with no outline (the pointer marks it), so a scroll goes there. Only from a real
        // target: from such a point the next step goes on to what lies beyond.
        if cur.kind != .pane {
            var end = best.map { curAlong.hi + $0.gap }
            if end == nil, let w = pool.windows.first(where: { $0.frame.contains(anchor) }) { end = along(w.frame).hi }
            if let e = end, e - curAlong.hi > gapStop {
                let m = (curAlong.hi + e) / 2
                let pt = horizontal ? CGPoint(x: d.dx > 0 ? m : -m, y: anchor.y) : CGPoint(x: anchor.x, y: d.dy > 0 ? m : -m)
                let blocked = pool.targets.contains { ($0.kind == .control || $0.kind == .row) && $0.frame.contains(pt) }
                if !blocked, let win = pool.windows.first(where: { $0.frame.contains(pt) }), win.layer == 0 {
                    // Costed like any step, by the distance it moves (half the stretch): a long stretch is a long move.
                    return (Target(frame: reportedPane(pool, at: pt, in: win) ?? CGRect(x: pt.x - 1, y: pt.y - 1, width: 2, height: 2),
                                   role: "pane", label: "", kind: .pane, at: pt), step + (m - curAlong.hi) / gain)
                }
            }
        }
        guard let b = best else { return nil }
        // The distance off the row counts like the distance along it: a target far above or below the row is far.
        return (b.t, step + (b.gap + b.off) / gain)
    }


    /// With nothing in focus yet (a first touch with nothing outlined): the target the pointer is in (the smallest, after
    /// the nesting rules), else the nearest within `rest`; with nothing that near, none (focus rests where it is: a chat,
    /// a document, a place to put the pointer before scrolling). Never called over editable text (chooseGrid).
    func chooseNearest(_ pool: Pool, _ p: CGPoint) {
        mode = "slow"
        // Editable text is reached by walking onto it, never chosen as nearest: a pointer just leaving a field was put back
        // into it, which turned the text mode off and on every frame.
        let kept = dedupe(pool.targets, at: p).filter { !editableRoles.contains($0.role) }
        if let inside = kept.filter({ $0.frame.contains(p) }).min(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) {
            set(inside)
            return
        }
        set(kept.filter { distance(p, $0.frame) <= rest }.min { score($0, p) < score($1, p) })
    }

    func report() {
        guard scans > 0 else { return }
        say(String(format: "fetches %d, mean %.1f ms, worst %.1f ms", scans, scanMsTotal / Double(scans), scanMsWorst))
        scans = 0; scanMsTotal = 0; scanMsWorst = 0
    }
}

var trustedNow = false
let snap = Snap()

// MARK: - The event tap: the remote's movement, clicks and scrolls

let myTag: Int64 = 0x5359_4E44   // "SYND": events this program posts carry it, so the tap lets them pass
var tapPort: CFMachPort?

func post(_ e: CGEvent) {
    e.setIntegerValueField(.eventSourceUserData, value: myTag)
    e.post(tap: .cgSessionEventTap)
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
        // A press lands where the pointer is (the receiver keeps the remote's movement off the cursor while snap places
        // it, so the two never part). Logged with what was outlined.
        if snap.active, settings.log {
            let p = e.location, t = snap.target
            DispatchQueue.main.async {
                say("press at \(Int(p.x)),\(Int(p.y)); outlined " + (t.map { "\($0.role) \"\($0.label.prefix(40))\" \(shownKey($0))" + ($0.frame.insetBy(dx: -1, dy: -1).contains(p) ? "" : " (pointer off it)") } ?? "none"))
            }
        }
        return e
    case .leftMouseUp, .rightMouseUp:
        if snap.active { DispatchQueue.main.async { snap.clicked() } }
        return e
    case .mouseMoved, .leftMouseDragged, .rightMouseDragged:
        // The pointer moving by itself (editable text, precision, a drag): focus follows it.
        if snap.touching, !snap.focusing() { snap.vp = e.location }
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
say("thenar-snap starting; Accessibility \(trusted ? "granted" : "not yet granted (waiting)")")

func begin() {
    trustedNow = true
    Recognizer.shared.warm()
    RemoteHID.shared.start()
    guard startTap() else {
        say("cannot create the event tap; retrying in 5 s")
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { begin() }
        return
    }
    say("snapping on")
}

func waitForTrust() {
    if AXIsProcessTrusted() { begin(); return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { waitForTrust() }
}
waitForTrust()

DistributedNotificationCenter.default().addObserver(forName: Notification.Name("org.thenar.pad"), object: nil,
                                                    queue: .main) { n in
    switch n.object as? String {
    case "down": snap.padDown()
    case "up": snap.padUp()
    case "locked-down": snap.lockedPad(true)
    case "locked-up": snap.lockedPad(false)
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
let iconQueue = DispatchQueue(label: "org.thenar.snap.icons", qos: .utility)
Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { _ in
    if trustedNow { iconQueue.async { refreshMenuIcons() } }
}

app.run()
