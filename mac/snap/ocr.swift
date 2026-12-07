// Copyright (c) 2026 The syndactyl authors
// SPDX-License-Identifier: Apache-2.0
//
// Text recognition: the second source of targets. The visible part of the window under the pointer is captured (this
// app's own windows left out) and read with Apple's Vision text recognizer, kept loaded (its first run takes seconds).
// Its text names targets that have no name, and, where accessibility finds little (an iPad-style app, a web list),
// becomes targets of its own. Runs in the background, never on the pointer's path; one request at a time.

import AppKit
import ScreenCaptureKit
import Vision

struct TextLine { let frame: CGRect; let text: String }

final class Recognizer: @unchecked Sendable {   // its state is touched on the scan queue only
    static let shared = Recognizer()
    let queue = DispatchQueue(label: "org.syndactyl.snap.ocr", qos: .utility)
    var busy = false
    var results = [String: (lines: [TextLine], at: Date)]()   // by index key; read and written on the scan queue
    var lastMs = 0.0

    /// Recognise the visible part of `frame` (global, top-left) for index `key`, unless fresh results exist.
    func request(key: String, frame: CGRect) {
        if let r = results[key], Date().timeIntervalSince(r.at) < 4 { return }
        guard !busy else { return }
        busy = true
        Task {
            let lines = await self.recognise(frame)
            snap.queue.async {
                if let l = lines { self.results[key] = (l, Date()) }
                if self.results.count > 30 { self.results = self.results.filter { Date().timeIntervalSince($0.value.at) < 30 } }
                self.busy = false
            }
        }
    }

    func recognise(_ frame: CGRect) async -> [TextLine]? {
        do {
            let t0 = Date()
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let me = ProcessInfo.processInfo.processIdentifier
            let mine = content.windows.filter { $0.owningApplication?.processID == me }
            guard let display = content.displays.first(where: { $0.frame.intersects(frame) }) ?? content.displays.first
            else { return nil }
            let area = frame.intersection(display.frame)
            guard !area.isNull, area.width > 4, area.height > 4 else { return nil }
            let filter = SCContentFilter(display: display, excludingWindows: mine)
            let cfg = SCStreamConfiguration()
            cfg.sourceRect = CGRect(x: area.minX - display.frame.minX, y: area.minY - display.frame.minY,
                                    width: area.width, height: area.height)
            cfg.width = Int(area.width * 2)
            cfg.height = Int(area.height * 2)
            cfg.showsCursor = false
            let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            req.usesLanguageCorrection = false
            try VNImageRequestHandler(cgImage: img).perform([req])
            var out = [TextLine]()
            for obs in req.results ?? [] {
                guard let c = obs.topCandidates(1).first else { continue }
                let b = obs.boundingBox   // normalised, bottom-left origin
                out.append(TextLine(frame: CGRect(x: area.minX + b.minX * area.width,
                                                  y: area.minY + (1 - b.maxY) * area.height,
                                                  width: b.width * area.width, height: b.height * area.height),
                                    text: c.string))
            }
            lastMs = Date().timeIntervalSince(t0) * 1000
            if settings.log { say(String(format: "text: %d lines in %.0f ms", out.count, lastMs)) }
            return out
        } catch {
            if settings.log { say("text: no capture (\(error.localizedDescription))") }
            return nil
        }
    }

    /// Load the recognizer once at start (the first run takes seconds), on a tiny image.
    func warm() {
        queue.async {
            let ctx = CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(.white); ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 32))
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            try? VNImageRequestHandler(cgImage: ctx.makeImage()!).perform([req])
            say("text recognizer loaded")
        }
    }
}

/// Merge recognised text into an index's targets: text names an unnamed target it lies in; where accessibility finds
/// little (few targets for the window's size), each line not inside a target becomes a target of its own.
func mergeText(_ targets: [Target], lines: [TextLine], window: CGRect) -> [Target] {
    var out = targets
    for (i, t) in out.enumerated() where t.label.isEmpty {
        let inside = lines.filter { t.frame.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
        if !inside.isEmpty { out[i].label = inside.map { $0.text }.joined(separator: " ") }
    }
    let areaK = max(1, window.width * window.height / 100_000)
    let thin = Double(targets.count) / Double(areaK) < 4   // fewer than 4 targets per 100,000 square points
    guard thin else { return out }
    for l in lines where !targets.contains(where: { $0.frame.contains(CGPoint(x: l.frame.midX, y: l.frame.midY)) }) {
        out.append(Target(frame: l.frame.insetBy(dx: -2, dy: -2), role: "text", label: l.text, kind: .generic))
    }
    return out
}
