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

    static func read() -> Settings {
        let d = UserDefaults.standard   // the app's own domain, org.syndactyl.snap
        var s = Settings()
        if d.object(forKey: "reach") != nil { s.reach = CGFloat(max(0, min(200, d.double(forKey: "reach")))) }
        if d.object(forKey: "linger") != nil { s.linger = max(0, min(10, d.double(forKey: "linger"))) }
        if d.object(forKey: "hold") != nil { s.holdMs = max(5, min(200, d.integer(forKey: "hold"))) }
        if d.object(forKey: "enabled") != nil { s.enabled = d.bool(forKey: "enabled") }
        if d.object(forKey: "log") != nil { s.log = d.bool(forKey: "log") }
        return s
    }
}

var settings = Settings.read()

func say(_ text: String) {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    FileHandle.standardOutput.write("\(f.string(from: Date())) \(text)\n".data(using: .utf8)!)
}

// MARK: - Finding targets (Accessibility)

/// Roles a click snaps to when nothing better is said by the element's actions.
let clickableRoles: Set<String> = [
    "AXButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXMenuItem",
    "AXMenuBarItem", "AXDisclosureTriangle", "AXTab", "AXSegment", "AXIncrementor", "AXColorWell", "AXDockItem",
]
/// Roles under the pointer where a click must land exactly: text, documents, images.
let exactRoles: Set<String> = [
    "AXTextArea", "AXTextField", "AXSearchField", "AXComboBox", "AXStaticText", "AXImage", "AXSlider",
]

struct Target: Equatable {
    var frame: CGRect      // global display coordinates, origin top left
    var role: String
    var label: String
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
    guard size.width > 1, size.height > 1, size.width < 2000, size.height < 1200 else { return nil }
    return CGRect(origin: origin, size: size)
}

func isClickable(_ e: AXUIElement, role: String) -> Bool {
    if clickableRoles.contains(role) { return true }
    if role == "AXRow" || role == "AXCell" || role == "AXGroup" || role == "AXImage" || role == "AXStaticText" {
        var names: CFArray?
        if AXUIElementCopyActionNames(e, &names) == .success, let a = names as? [String], a.contains("AXPress") {
            return true
        }
    }
    return false
}

func labelOf(_ e: AXUIElement) -> String {
    for name in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
        if let v = attr(e, name) as? String, !v.isEmpty { return String(v.prefix(60)) }
    }
    return ""
}

/// The clickable element at or above e (up to `up` levels), or nil.
func clickableAncestor(_ start: AXUIElement, up: Int) -> (AXUIElement, String)? {
    var e: AXUIElement? = start
    for _ in 0...up {
        guard let cur = e, let role = attr(cur, kAXRoleAttribute) as? String else { return nil }
        if isClickable(cur, role: role) { return (cur, role) }
        if role == "AXWindow" || role == "AXWebArea" || role == "AXApplication" { return nil }
        e = attr(cur, kAXParentAttribute).map { $0 as! AXUIElement }
    }
    return nil
}

/// The process owning the topmost ordinary window under point p (global, top-left origin), other than this one.
func ownerOfWindow(at p: CGPoint) -> pid_t? {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return nil }
    let me = ProcessInfo.processInfo.processIdentifier
    for w in list {
        guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me,
              let layer = w[kCGWindowLayer as String] as? Int, layer < 1000,
              let alpha = w[kCGWindowAlpha as String] as? Double, alpha > 0.05,
              let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
        let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
        if r.contains(p) { return pid }
    }
    return nil
}

func distance(_ p: CGPoint, _ r: CGRect) -> CGFloat {
    let dx = max(r.minX - p.x, 0, p.x - r.maxX)
    let dy = max(r.minY - p.y, 0, p.y - r.maxY)
    return (dx * dx + dy * dy).squareRoot()
}

enum ScanResult { case target(Target), exact, none }

/// Find what a click at p should hit.
func scan(at p: CGPoint, reach: CGFloat) -> ScanResult {
    guard let pid = ownerOfWindow(at: p) else { return .none }
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.08)

    func hit(_ q: CGPoint) -> AXUIElement? {
        var e: AXUIElement?
        return AXUIElementCopyElementAtPosition(app, Float(q.x), Float(q.y), &e) == .success ? e : nil
    }

    // Under the pointer: a clickable thing is the target; text and images mean an exact click.
    if let e = hit(p) {
        if let (c, role) = clickableAncestor(e, up: 4), let f = frameOf(c) {
            return .target(Target(frame: f, role: role, label: labelOf(c)))
        }
        if let role = attr(e, kAXRoleAttribute) as? String, exactRoles.contains(role) { return .exact }
    }
    guard reach > 0 else { return .none }

    // Around it: rings of sample points out to the reach; the nearest clickable thing wins.
    var best: (Target, CGFloat)?
    var seen = [CGRect]()
    let rings: [CGFloat] = [reach * 0.35, reach * 0.7, reach]
    for (i, radius) in rings.enumerated() {
        let n = 8 + 4 * i
        for k in 0..<n {
            let a = Double(k) / Double(n) * 2 * Double.pi + (i % 2 == 0 ? 0 : Double.pi / Double(n))
            let q = CGPoint(x: p.x + radius * CGFloat(cos(a)), y: p.y + radius * CGFloat(sin(a)))
            guard let e = hit(q), let (c, role) = clickableAncestor(e, up: 4), let f = frameOf(c) else { continue }
            if seen.contains(f) { continue }
            seen.append(f)
            let d = distance(p, f)
            if d <= reach, best == nil || d < best!.1 {
                best = (Target(frame: f, role: role, label: labelOf(c)), d)
            }
        }
        if best != nil { break }   // an inner ring found something: farther rings cannot be nearer by much
    }
    if let b = best { return .target(b.0) }
    return .none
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
        let pad: CGFloat = 3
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
        let r = bounds.insetBy(dx: 1.5, dy: 1.5)
        let path = NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5)
        path.lineWidth = 2
        NSColor.controlAccentColor.withAlphaComponent(0.9).setStroke()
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

    var active: Bool { settings.enabled && (touching || Date() < activeUntil) }

    /// The pointer, global top-left origin.
    func pointer() -> CGPoint { CGEvent(source: nil)?.location ?? .zero }

    func padDown() {
        touching = true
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
            let r = scan(at: p, reach: reach)
            let ms = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6
            DispatchQueue.main.async {
                self.scanning = false
                self.scans += 1
                self.scanMsTotal += ms
                self.scanMsWorst = max(self.scanMsWorst, ms)
                switch r {
                case .target(let t):
                    self.target = t
                    if self.touching { self.outline.show(t.frame) }
                case .exact, .none:
                    self.target = nil
                    self.outline.hide(fade: 0.1)
                }
                if settings.log {
                    let what: String
                    switch r {
                    case .target(let t): what = "\(t.role) \"\(t.label)\" \(Int(t.frame.minX)),\(Int(t.frame.minY))"
                    case .exact: what = "exact"
                    case .none: what = "none"
                    }
                    say(String(format: "scan %.1f ms at %d,%d: %@", ms, Int(p.x), Int(p.y), what))
                }
                if !self.touching, Date() >= self.activeUntil { self.outline.hide() }
            }
        }
    }

    func report() {
        guard scans > 0 else { return }
        say(String(format: "scans %d, mean %.1f ms, worst %.1f ms", scans, scanMsTotal / Double(scans), scanMsWorst))
        scans = 0; scanMsTotal = 0; scanMsWorst = 0
    }
}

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
Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in settings = Settings.read() }
Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { _ in snap.report() }

app.run()
