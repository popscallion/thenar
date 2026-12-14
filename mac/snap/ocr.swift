// Copyright (c) 2026 The syndactyl authors
// SPDX-License-Identifier: Apache-2.0
//
// Text recognition: the second source of targets. Each window snap reads (the one under the pointer first) is captured
// as its own image (not the screen's pixels over its frame, so a window lying over part of it is never read as its
// text) and read with Apple's Vision text recognizer, kept loaded (its first run takes seconds). Its text names targets
// that have no name, and, where accessibility finds little (an iPad-style app, a web list), becomes targets of its own.
// Runs in the background, never on the pointer's path; one request at a time. The results are kept per window (by index
// key).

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

    /// Recognise window `windowID`, keeping the lines in its on-screen part `frame` (global, top-left), for index
    /// `key`, unless fresh results exist.
    func request(key: String, frame: CGRect, windowID: CGWindowID) {
        guard windowID != 0 else { return }
        if let r = results[key], Date().timeIntervalSince(r.at) < 4 { return }
        guard !busy else { return }
        busy = true
        Task {
            let lines = await self.recognise(frame, windowID: windowID)
            snap.queue.async {
                if let l = lines { self.results[key] = (l, Date()) }
                if self.results.count > 30 { self.results = self.results.filter { Date().timeIntervalSince($0.value.at) < 30 } }
                self.busy = false
            }
        }
    }

    func recognise(_ frame: CGRect, windowID: CGWindowID) async -> [TextLine]? {
        do {
            let t0 = Date()
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let win = content.windows.first(where: { $0.windowID == windowID }) else { return nil }
            let wf = win.frame   // global points, top-left origin
            guard wf.width > 4, wf.height > 4 else { return nil }
            let filter = SCContentFilter(desktopIndependentWindow: win)
            let cfg = SCStreamConfiguration()
            let scale = CGFloat(filter.pointPixelScale)
            cfg.width = Int(wf.width * scale)
            cfg.height = Int(wf.height * scale)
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
                let f = CGRect(x: wf.minX + b.minX * wf.width, y: wf.minY + (1 - b.maxY) * wf.height,
                               width: b.width * wf.width, height: b.height * wf.height)
                // Only what lies in the window's on-screen part (the image holds all of it, off-screen parts too).
                if frame.contains(CGPoint(x: f.midX, y: f.midY)) { out.append(TextLine(frame: f, text: c.string)) }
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

/// Merge recognised text into an index's targets: text names an unnamed target it lies in; with `ownTargets`, where
/// accessibility finds little (few targets for the window's size), each line not inside a target becomes a target of
/// its own.
func mergeText(_ targets: [Target], lines: [TextLine], window: CGRect, ownTargets: Bool) -> [Target] {
    var out = targets
    for (i, t) in out.enumerated() where t.label.isEmpty {
        let inside = lines.filter { t.frame.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
        if !inside.isEmpty { out[i].label = inside.map { $0.text }.joined(separator: " ") }
    }
    let areaK = max(1, window.width * window.height / 100_000)
    let thin = Double(targets.count) / Double(areaK) < 4   // fewer than 4 targets per 100,000 square points
    guard ownTargets, thin else { return out }
    for l in lines where !targets.contains(where: { $0.frame.contains(CGPoint(x: l.frame.midX, y: l.frame.midY)) }) {
        out.append(Target(frame: l.frame.insetBy(dx: -2, dy: -2), role: "text", label: l.text, kind: .generic))
    }
    return out
}
