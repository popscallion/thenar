// Copyright (c) 2026 The syndactyl authors
// SPDX-License-Identifier: Apache-2.0
//
// The receiver's own movement, read from it as a HID device: the touchpad's travel before macOS accelerates it (the
// pointer events snap sees are 2 to 6.5 times larger, more for quicker moves), and known to be the remote's (another
// mouse is not). Focus is moved by this when it is available, and the first movement of a touch tells snap the thumb
// is down before the helper's notification does. Needs the Input Monitoring permission (System Settings, Privacy &
// Security); without it, focus falls back to the pointer events' own deltas.

import Foundation
import IOKit.hid

final class RemoteHID {
    static let shared = RemoteHID()
    private var manager: IOHIDManager?
    private(set) var live = false      // a movement value has arrived from the receiver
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
        }
    }

    private func value(_ v: IOHIDValue) {
        let e = IOHIDValueGetElement(v)
        let n = CGFloat(IOHIDValueGetIntegerValue(v))
        let u = IOHIDElementGetUsage(e)
        guard IOHIDElementGetUsagePage(e) == UInt32(kHIDPage_GenericDesktop), IOHIDElementIsRelative(e),
              u == UInt32(kHIDUsage_GD_X) || u == UInt32(kHIDUsage_GD_Y) else { other += 1; return }
        guard n != 0 else { return }
        total += abs(n); values += 1
        live = true
        // Movement from the receiver means the thumb is on its touchpad: this reaches snap before the helper's word.
        if !snap.touching { snap.padDown("raw input") }
        let dx = u == UInt32(kHIDUsage_GD_X) ? n : 0, dy = u == UInt32(kHIDUsage_GD_Y) ? n : 0
        // In editable text (the pointer moving freely) the travel still counts toward walk 2's step out of it.
        if snap.focusing() { snap.feed(dx, dy) } else if snap.touching { snap.travel(dx, dy) }
    }
}
