// Copyright (c) 2026 The syndactyl authors
// SPDX-License-Identifier: Apache-2.0
//
// The receiver's own movement, read from it as a HID device: the touchpad's travel before macOS accelerates it, and
// known to be the remote's (another mouse is not). While snap holds the movement (an output report the receiver needs
// renewed, so it lapses if snap stops), the receiver sends it as its focus report, on a vendor page that moves no
// cursor, and snap places the pointer itself; otherwise (editable text, precision, a drag) as ordinary mouse movement,
// read here too. The first movement of a touch tells snap the thumb is down before the helper's notification does.
// Needs the Input Monitoring permission (System Settings, Privacy & Security); without it snap does not hold the
// movement, and the remote is a plain mouse.

import Foundation
import IOKit.hid

final class RemoteHID {
    static let shared = RemoteHID()
    private var manager: IOHIDManager?
    private(set) var live = false      // a movement value has arrived from the receiver
    private var focusDevice: IOHIDDevice?   // the interface with the receiver's focus report
    private(set) var holding = false   // the receiver was last told to hold the movement for focus
    var total: CGFloat = 0             // |movement| read this touch, for the log
    var values = 0
    var other = 0                      // any other value from the receiver this touch: tells "nothing arrives" apart
                                       // from "something arrives, in a form not read as movement"
    private var asked = false

    func start() {
        guard manager == nil else { return }
        if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted {
            if !asked {
                asked = true
                _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
                say("raw input: asking for Input Monitoring (System Settings, Privacy & Security); until then focus uses the pointer's own movement")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self.start() }
            return
        }
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        // Every interface of the receiver, whatever it leads with: its mouse may be a collection inside a keyboard
        // interface (one combined device) rather than an interface of its own.
        IOHIDManagerSetDeviceMatching(m, [kIOHIDVendorIDKey: 0x1209, kIOHIDProductIDKey: 0x0001] as CFDictionary)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputValueCallback(m, { context, _, _, value in
            guard let context = context else { return }
            Unmanaged<RemoteHID>.fromOpaque(context).takeUnretainedValue().value(value)
        }, context)
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let r = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))   // listen only; the system still gets the events
        manager = m
        let devs = (IOHIDManagerCopyDevices(m) as? Set<IOHIDDevice>) ?? []
        say("raw input: manager open \(String(format: "0x%08x", r)), \(devs.count) interface(s) of the receiver")
        for d in devs {
            let page = IOHIDDeviceGetProperty(d, kIOHIDPrimaryUsagePageKey as CFString) as? Int ?? -1
            let usage = IOHIDDeviceGetProperty(d, kIOHIDPrimaryUsageKey as CFString) as? Int ?? -1
            let els = (IOHIDDeviceCopyMatchingElements(d, nil, 0) as? [IOHIDElement]) ?? []
            let moves = els.filter {
                IOHIDElementGetUsagePage($0) == UInt32(kHIDPage_GenericDesktop) && IOHIDElementIsRelative($0)
                    && [UInt32(kHIDUsage_GD_X), UInt32(kHIDUsage_GD_Y)].contains(IOHIDElementGetUsage($0))
            }
            say("raw input:   interface \(page)/\(usage): \(els.count) elements, \(moves.count) relative X/Y")
            if els.contains(where: { IOHIDElementGetUsagePage($0) == 0xFF00 && IOHIDElementGetType($0) == kIOHIDElementTypeOutput }) {
                focusDevice = d
            }
        }
        if focusDevice == nil { say("raw input: the receiver has no focus report (older firmware): the remote stays a plain mouse") }
        // Renewed twice a second (the receiver lets a hold lapse after 1.5 s), and at once when it changes (hold()).
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in self.hold(snap.wantsHold(), force: true) }
    }

    /// Tell the receiver to send the touchpad's movement to snap (true) or to the cursor (false).
    func hold(_ on: Bool, force: Bool = false) {
        guard let d = focusDevice, on != holding || force else { return }
        var r: [UInt8] = [4, on ? 1 : 0]
        let ok = IOHIDDeviceSetReport(d, kIOHIDReportTypeOutput, 4, &r, r.count) == kIOReturnSuccess
        if on != holding, settings.log { say("raw input: movement \(on ? "held for focus" : "to the cursor")\(ok ? "" : " (not sent)")") }
        holding = on && ok
    }

    private func value(_ v: IOHIDValue) {
        let e = IOHIDValueGetElement(v)
        let n = CGFloat(IOHIDValueGetIntegerValue(v))
        let u = IOHIDElementGetUsage(e)
        // The cursor's movement (X, Y on the generic desktop page) or the focus report's (usages 2 and 3 on the vendor page).
        let page = IOHIDElementGetUsagePage(e)
        let isX = page == UInt32(kHIDPage_GenericDesktop) ? u == UInt32(kHIDUsage_GD_X) : page == 0xFF00 && u == 2
        let isY = page == UInt32(kHIDPage_GenericDesktop) ? u == UInt32(kHIDUsage_GD_Y) : page == 0xFF00 && u == 3
        guard IOHIDElementIsRelative(e), isX || isY else { other += 1; return }
        guard n != 0 else { return }
        total += abs(n); values += 1
        live = true
        // Movement from the receiver means the thumb is on its touchpad: this reaches snap before the helper's word.
        if !snap.touching { snap.padDown("raw input") }
        let dx = isX ? n : 0, dy = isY ? n : 0
        // In editable text (the pointer moving freely) the travel still counts toward walk 2's step out of it.
        if snap.focusing() { snap.feed(dx, dy) } else if snap.touching { snap.travel(dx, dy) }
    }
}
