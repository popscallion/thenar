// Copyright (c) 2026 The syndactyl authors
// SPDX-License-Identifier: Apache-2.0
//
// The inventory: on request, everything macOS's accessibility data says is on screen, with a picture of each display,
// so what can be clicked can be compared with what the accessibility data exposes. Requested by changing the setting
// "inventory" (defaults write org.syndactyl.snap inventory <any new value>); written to
// ~/Library/Logs/syndactyl/inventory/<time>/: elements.jsonl (one element a line) and display-<n>.png (needs the Screen
// Recording permission; without it the elements are still written). A value starting "all" walks every window of every
// ordinary app, covered ones too (not only those with a window on screen), asking Electron apps for their whole tree
// first: a survey of what each app exposes, with nothing arranged on screen.

import AppKit
import ApplicationServices
import ScreenCaptureKit

enum Inventory {
    static var lastRequest: String?

    /// Called every second with the setting's value; runs once per new value.
    static func check(_ value: String?) {
        if lastRequest == nil { lastRequest = value ?? ""; return }   // the value present at start is not a request
        guard let v = value, !v.isEmpty, v != lastRequest else { return }
        lastRequest = v
        run(all: v.hasPrefix("all"))
    }

    static func run(all: Bool = false) {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/syndactyl/inventory/\(f.string(from: Date()))")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        say("inventory: writing \(dir.path)")
        capture(into: dir)
        writeWindows(to: dir.appendingPathComponent("windows.jsonl"))
        DispatchQueue.global(qos: .utility).async {
            let n = dump(into: dir.appendingPathComponent("elements.jsonl"), all: all)
            say("inventory: \(n) elements written")
        }
    }

    // MARK: Pictures

    static func capture(into dir: URL) {
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                for (i, d) in content.displays.enumerated() {
                    let filter = SCContentFilter(display: d, excludingWindows: [])
                    let cfg = SCStreamConfiguration()
                    cfg.width = d.width * 2
                    cfg.height = d.height * 2
                    cfg.showsCursor = true
                    let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
                    let rep = NSBitmapImageRep(cgImage: img)
                    if let png = rep.representation(using: .png, properties: [:]) {
                        try png.write(to: dir.appendingPathComponent("display-\(i).png"))
                    }
                    let fr = d.frame
                    let meta = "{\"display\":\(i),\"x\":\(fr.minX),\"y\":\(fr.minY),\"w\":\(fr.width),\"h\":\(fr.height),\"scale\":2}\n"
                    try meta.write(to: dir.appendingPathComponent("display-\(i).json"), atomically: true, encoding: .utf8)
                }
                say("inventory: \(content.displays.count) display picture(s) written")
            } catch {
                say("inventory: no pictures (\(error.localizedDescription)); grant Screen Recording to get them")
            }
        }
    }

    /// The on-screen windows, front to back (z-order), so a reader can tell which elements are covered.
    static func writeWindows(to file: URL) {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return }
        var out = ""
        for (z, w) in list.enumerated() {
            let b = w[kCGWindowBounds as String] as? [String: CGFloat] ?? [:]
            let owner = w[kCGWindowOwnerName as String] as? String ?? ""
            let pid = w[kCGWindowOwnerPID as String] as? Int ?? 0
            let layer = w[kCGWindowLayer as String] as? Int ?? 0
            let alpha = w[kCGWindowAlpha as String] as? Double ?? 1
            out += "{\"z\":\(z),\"pid\":\(pid),\"owner\":\(json(owner)),\"layer\":\(layer),\"alpha\":\(alpha),"
            out += "\"x\":\(Int(b["X"] ?? 0)),\"y\":\(Int(b["Y"] ?? 0)),\"w\":\(Int(b["Width"] ?? 0)),\"h\":\(Int(b["Height"] ?? 0))}\n"
        }
        try? out.write(to: file, atomically: true, encoding: .utf8)
    }

    // MARK: Elements

    static func json(_ s: String) -> String {
        var o = "\""
        for c in s.unicodeScalars {
            switch c {
            case "\"": o += "\\\""
            case "\\": o += "\\\\"
            case "\n": o += "\\n"
            case "\r", "\t": o += " "
            default: if c.value < 0x20 { o += " " } else { o.unicodeScalars.append(c) }
            }
        }
        return o + "\""
    }

    static func children(_ e: AXUIElement) -> [AXUIElement] {
        childrenOf(e, role: attr(e, kAXRoleAttribute) as? String ?? "")   // big tables: their visible rows, as the index reads them
    }

    /// Walk from root, writing one line per element. Returns the count written.
    static func walk(_ root: AXUIElement, source: String, app: String, pid: pid_t, out: FileHandle,
                     budget: inout Int) -> Int {
        var written = 0
        var stack: [(AXUIElement, String, Int)] = [(root, "0", 0)]
        while let (e, path, depth) = stack.popLast(), budget > 0 {
            budget -= 1
            let role = attr(e, kAXRoleAttribute) as? String ?? "?"
            let sub = attr(e, kAXSubroleAttribute) as? String ?? ""
            let desc = attr(e, kAXRoleDescriptionAttribute) as? String ?? ""
            var names: CFArray?
            AXUIElementCopyActionNames(e, &names)
            let acts = (names as? [String]) ?? []
            let enabled = (attr(e, kAXEnabledAttribute) as? Bool).map { $0 ? "true" : "false" } ?? "null"
            let hidden = (attr(e, "AXHidden") as? Bool).map { $0 ? "true" : "false" } ?? "null"
            let fr = frameOf(e)
            let kids = children(e)
            var line = "{\"source\":\(json(source)),\"app\":\(json(app)),\"pid\":\(pid),\"path\":\(json(path)),"
            line += "\"depth\":\(depth),\"role\":\(json(role)),\"subrole\":\(json(sub)),\"roledesc\":\(json(desc)),"
            line += "\"label\":\(json(labelOf(e))),\"actions\":[\(acts.map { json($0) }.joined(separator: ","))],"
            line += "\"enabled\":\(enabled),\"hidden\":\(hidden),\"children\":\(kids.count),"
            if let r = fr {
                line += "\"x\":\(Int(r.minX)),\"y\":\(Int(r.minY)),\"w\":\(Int(r.width)),\"h\":\(Int(r.height))}"
            } else {
                line += "\"x\":null}"
            }
            out.write((line + "\n").data(using: .utf8)!)
            written += 1
            if depth < 40 {
                for (i, k) in kids.enumerated().reversed() { stack.append((k, "\(path)/\(i)", depth + 1)) }
            }
        }
        return written
    }

    static func dump(into file: URL, all: Bool = false) -> Int {
        FileManager.default.createFile(atPath: file.path, contents: nil)
        guard let out = try? FileHandle(forWritingTo: file) else { return 0 }
        defer { try? out.close() }
        var total = 0
        var budget = 0
        let perPart = 4000   // elements per window, menu bar or app part: one huge tree must not starve the rest
        let me = ProcessInfo.processInfo.processIdentifier

        // Apps with on-screen windows: their windows.
        var onScreen = Set<pid_t>()
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] {
            for w in list { if let p = w[kCGWindowOwnerPID as String] as? pid_t, p != me { onScreen.insert(p) } }
        }
        for appRef in NSWorkspace.shared.runningApplications {
            let pid = appRef.processIdentifier
            guard pid != me else { continue }
            let name = appRef.bundleIdentifier ?? appRef.localizedName ?? "pid \(pid)"
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.1)
            if all, appRef.activationPolicy == .regular { askForAccessibility(pid, app); Thread.sleep(forTimeInterval: 0.3) }
            if onScreen.contains(pid) || (all && appRef.activationPolicy == .regular) {
                for (i, w) in ((attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []).enumerated() {
                    budget = perPart; total += walk(w, source: "window \(i)", app: name, pid: pid, out: out, budget: &budget)
                }
            }
            // Menu bar extras (the right-side icons) of every running app.
            if let extras = attr(app, "AXExtrasMenuBar") {
                budget = perPart; total += walk(extras as! AXUIElement, source: "menu extras", app: name, pid: pid, out: out,
                              budget: &budget)
            }
            // The frontmost app's menu bar (File, Edit, ...).
            if appRef.isActive, let bar = attr(app, kAXMenuBarAttribute) {
                budget = perPart; total += walk(bar as! AXUIElement, source: "app menu bar", app: name, pid: pid, out: out,
                              budget: &budget)
            }
            // The Dock and other system UI with no ordinary windows.
            // EVOLUTION POINT: system UI processes walked whole, whether or not they have ordinary windows
            // (Mission Control and App Expose live in the Dock; picture-in-picture in PIPAgent).
            if ["com.apple.dock", "com.apple.controlcenter", "com.apple.systemuiserver",
                "com.apple.notificationcenterui", "com.apple.Spotlight", "com.apple.PIPAgent",
                "com.apple.CharacterPaletteIM", "com.apple.WindowManager"].contains(name) {
                budget = perPart; total += walk(app, source: "system ui", app: name, pid: pid, out: out, budget: &budget)
            }
        }
        return total
    }
}
