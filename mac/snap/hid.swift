// Copyright (c) 2026 The syndactyl authors
// SPDX-License-Identifier: Apache-2.0
//
// The receiver's own movement, read from it as a HID device: the touchpad's travel before macOS accelerates it (the
// pointer events snap sees are 2 to 6.5 times larger, more for quicker moves), and known to be the remote's (another
// mouse is not). Focus is moved by this when it is available. Needs the Input Monitoring permission (System Settings,
// Privacy & Security); without it, focus falls back to the pointer events' own deltas.

import Foundation
import IOKit.hid

final class RemoteHID {
    static let shared = RemoteHID()
    private var manager: IOHIDManager?
    private(set) var live = false      // a movement value has arrived from the receiver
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
        // Only its pointer interface (a mouse): its keyboard interfaces are held by the system and cannot be opened.
        IOHIDManagerSetDeviceMatchingMultiple(m, [
            [kIOHIDProductKey: "syndactyl receiver", kIOHIDPrimaryUsagePageKey: kHIDPage_GenericDesktop,
             kIOHIDPrimaryUsageKey: kHIDUsage_GD_Mouse],
            [kIOHIDProductKey: "syndactyl receiver", kIOHIDPrimaryUsagePageKey: kHIDPage_GenericDesktop,
             kIOHIDPrimaryUsageKey: kHIDUsage_GD_Pointer],
        ] as CFArray)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputValueCallback(m, { context, _, _, value in
            guard let context = context else { return }
            Unmanaged<RemoteHID>.fromOpaque(context).takeUnretainedValue().value(value)
        }, context)
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let r = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))   // listen only; the system still gets the events
        manager = m
        let n = (IOHIDManagerCopyDevices(m) as? Set<IOHIDDevice>)?.count ?? 0
        say(r == kIOReturnSuccess ? "raw input: reading the receiver (\(n) interface)" : "raw input: could not open the receiver (\(r), \(n) matched)")
    }

    private func value(_ v: IOHIDValue) {
        let e = IOHIDValueGetElement(v)
        guard IOHIDElementGetUsagePage(e) == UInt32(kHIDPage_GenericDesktop), IOHIDElementIsRelative(e) else { return }
        let n = CGFloat(IOHIDValueGetIntegerValue(v))
        guard n != 0 else { return }
        switch IOHIDElementGetUsage(e) {
        case UInt32(kHIDUsage_GD_X): live = true; if snap.focusing() { snap.feed(n, 0) }
        case UInt32(kHIDUsage_GD_Y): live = true; if snap.focusing() { snap.feed(0, n) }
        default: break
        }
    }
}
