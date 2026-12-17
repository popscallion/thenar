// Copyright (c) 2026 The syndactyl authors
// SPDX-License-Identifier: Apache-2.0
//
// syndactyl-c6-bridge: the Mac's helper for the receiver (the XIAO nRF52840 Sense, USB product "syndactyl receiver").
// The receiver is a USB microphone and keyboard itself, so no audio passes through here; the helper reads what the board
// prints on its serial ports and keeps it: the console in ~/Library/Logs/syndactyl/sense.log, the remote's usage lines
// in usage.log (usage-report.py reads it), its battery level in battery.log. It tells syndactyl-snap (mac/snap) when the
// thumb lands on and lifts from the remote's touchpad, and sounds the cue before the remote's 60 s limit. Commands
// reach the board by writing to its console port; the replies land in sense.log.
//
//   syndactyl-c6-bridge        (no arguments; the name dates from the ESP32-C6 stand-in it was first written for)

import AVFoundation
import Foundation
import IOKit
import IOKit.serial

setvbuf(stdout, nil, _IOLBF, 0) // a line at a time, even when the output is a pipe

/// Every line the tool prints starts with the time of day, to the millisecond, so a log can be read against events.
let clock: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss.SSS"
    return f
}()
func print(_ text: String) {
    Swift.print("\(clock.string(from: Date())) \(text)")
}

/// Opens a serial port raw (no echo, no line editing, no translation), or returns -1 (errno set).
func tryOpenPort(_ path: String) -> Int32 {
    let fd = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
    guard fd >= 0 else { return -1 }
    var tio = termios()
    tcgetattr(fd, &tio)
    cfmakeraw(&tio)
    cfsetspeed(&tio, speed_t(B115200))
    tio.c_cflag |= tcflag_t(CLOCAL | CREAD)
    tcsetattr(fd, TCSANOW, &tio)
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
    return fd
}

/// Every serial port whose USB device is "syndactyl receiver" is read (its console and its data port), whatever USB
/// port it is plugged into, and each line goes by its content: console lines to sense.log; the usage lines ("remote:
/// USE ...", "audio_out: press N: X ms") to the usage log; the remote's battery level to battery.log.
enum Sense {
    static let product = "syndactyl receiver"
    static var reading = Set<String>()
    static let lock = NSLock()

    /// The callout paths of the serial ports whose USB device has this product name.
    static func ports() -> [String] {
        var found = [String]()
        var iterator: io_iterator_t = 0
        guard let matching = IOServiceMatching(kIOSerialBSDServiceValue),
              IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(iterator) }
        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 { break }
            defer { IOObjectRelease(service) }
            guard let path = IORegistryEntryCreateCFProperty(
                service, kIOCalloutDeviceKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
            else { continue }
            let name = IORegistryEntrySearchCFProperty(
                service, kIOServicePlane, "USB Product Name" as CFString, kCFAllocatorDefault,
                IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)) as? String
            if name == product { found.append(path) }
        }
        return found.sorted()
    }

    /// Looks for the board's ports every 2 s, so a replug (under another name, on another USB port) is picked up.
    static func start() {
        Thread {
            while true {
                for path in ports() {
                    lock.lock()
                    let fresh = reading.insert(path).inserted
                    lock.unlock()
                    if fresh { Thread { read(path) }.start() }
                }
                sleep(2)
            }
        }.start()
    }

    static func read(_ path: String) {
        defer {
            lock.lock()
            reading.remove(path)
            lock.unlock()
        }
        let fd = tryOpenPort(path)
        guard fd >= 0 else { return }
        defer { close(fd) }
        LineFile.sense.add("(helper) reading \(path)")
        var pending = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                LineFile.sense.add("(helper) \(path) gone (\(String(cString: strerror(errno))))")
                return
            }
            if n == 0 {
                usleep(10_000)
                continue
            }
            pending.append(contentsOf: chunk[0..<n])
            while let newline = pending.firstIndex(of: 0x0A) {
                let bytes = pending[..<newline].filter { $0 != 0x0D }
                pending.removeSubrange(...newline)
                handle(String(decoding: bytes, as: UTF8.self))
            }
            if pending.count > 65_536 { pending.removeAll() }
        }
    }

    static func handle(_ raw: String) {
        var line = raw.replacingOccurrences(of: "\u{1B}\\[[0-9;]*[A-Za-z]", with: "", options: .regularExpression)
        line = line.replacingOccurrences(of: "uart:~$ ", with: "").trimmingCharacters(in: .whitespaces)
        if line.isEmpty || line == "uart:~$" { return }
        // The data port's "SYN ..." lines (the microphone benchmark's audio, gone from current firmware) are not log
        // lines: a board still running older firmware would fill sense.log with base64.
        if line.hasPrefix("SYN ") { return }
        LineFile.sense.add(line)
        // The thumb on the remote's touchpad, for syndactyl-snap (mac/snap): "pad down" when it lands, the usage
        // line "USE touch ..." when it lifts; under the pocket lock "pad down locked" and "pad up locked", which snap
        // answers with a note, never a touch.
        if line.contains("remote: pad down locked") {
            padNotify("locked-down")
        } else if line.contains("remote: pad up locked") {
            padNotify("locked-up")
        } else if line.contains("remote: pad down") {
            padNotify("down")
        } else if line.contains("remote: USE touch ") {
            padNotify("up")
        } else if line.contains("remote: layer down") {
            padNotify("layer-down")   // Play/Pause held: the touchpad points freely, snapping stands aside
        } else if line.contains("remote: layer up") {
            padNotify("layer-up")
        }
        if line.contains("remote: Siri down: clip") {
            CapCue.pressed()
        } else if line.contains("remote: Siri up: clip") {
            CapCue.released()
        }
        if let r = line.range(of: #"remote battery (\d+)%"#, options: .regularExpression) {
            LineFile.battery.add(String(line[r].dropFirst("remote battery ".count).dropLast()))
        }
        if let r = line.range(of: "remote: USE ") {
            LineFile.usage.add(String(line[r.upperBound...]))
        } else if let r = line.range(of: #"audio_out: press \d+: (\d+) ms"#, options: .regularExpression),
                  let ms = Double(line[r].split(separator: " ")[3]) {
            LineFile.usage.add(String(format: "dictation %.2f s", ms / 1000))
        }
    }
}

/// Tell syndactyl-snap whether the thumb is on the remote's touchpad.
func padNotify(_ state: String) {
    DistributedNotificationCenter.default().postNotificationName(Notification.Name("org.syndactyl.pad"),
                                                                 object: state, userInfo: nil,
                                                                 deliverImmediately: true)
}

/// A sound before the remote's 60 s limit, so a long dictation needs no eye on the screen: macOS's Tink once 50 s into a
/// press, three times fast at 55 s (chosen 2026-12-05), from the current output device (AirPods when they are it).
/// The board keeps the dictation going if Siri is pressed again within 2 s of letting go after a long press
/// (siri_remote.c, "stitch"), so: hear the three, let go, press again, carry on. Cancelled by the press's release.
///
/// On time: macOS lets a background program's timers run late by up to about a tenth of their length to save power, and
/// asyncAfter's 50 s cue fired at 53.3 s (MEASURED 2026-12-05). So a timer with 10 ms of leeway, and the helper
/// declares its timing latency-critical (activity, below).
enum CapCue {
    static let lock = NSLock()
    static var generation = 0
    static var players = [AVAudioPlayer]()
    static var timers = [DispatchSourceTimer]()
    static let activity = ProcessInfo.processInfo.beginActivity(
        options: [.userInitiated, .latencyCritical], reason: "timing the cue before the remote's 60 s limit")
    static let tink = URL(fileURLWithPath: "/System/Library/Sounds/Tink.aiff")

    static func pressed() {
        lock.lock()
        generation += 1
        let g = generation
        lock.unlock()
        cue(after: 50, times: 1, g)
        cue(after: 55, times: 3, g)
    }

    static func released() {
        lock.lock()
        generation += 1
        lock.unlock()
    }

    static func cue(after seconds: Double, times: Int, _ g: Int) {
        _ = activity
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInteractive))
        timer.schedule(deadline: .now() + seconds, leeway: .milliseconds(10))
        timer.setEventHandler {
            timer.cancel()
            lock.lock()
            let live = generation == g
            lock.unlock()
            guard live else { return }
            LineFile.sense.add("(helper) cue: Tink x\(times) at \(Int(seconds)) s")
            for i in 0..<times {
                if i > 0 { usleep(150_000) } /* fast: each starts before the last has faded */
                play(tink)
            }
        }
        lock.lock()
        timers.append(timer)
        if timers.count > 8 { timers.removeFirst() }
        lock.unlock()
        timer.resume()
    }

    static func play(_ sound: URL) {
        guard let p = try? AVAudioPlayer(contentsOf: sound) else { return }
        lock.lock()
        players.append(p)
        if players.count > 8 { players.removeFirst() }
        lock.unlock()
        p.play()
    }
}

/// A log file in ~/Library/Logs/syndactyl/, one timestamped line at a time, safe from any thread: the usage log (each
/// action the board reports and each dictation's length: which mapping and when, never any text; usage-report.py reads
/// it), the board's console log, and the remote's battery level.
final class LineFile {
    static let usage = LineFile(name: "usage.log")
    static let sense = LineFile(name: "sense.log")
    static let battery = LineFile(name: "battery.log") // the remote's level, one reading a line, every 10 minutes

    private var handle: FileHandle?
    private let lock = NSLock()
    private let format: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    init(name: String) {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/syndactyl")
        let url = dir.appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
    }

    func add(_ what: String) {
        lock.lock()
        defer { lock.unlock() }
        handle?.write(Data("\(format.string(from: Date())) \(what)\n".utf8))
    }
}

let args = CommandLine.arguments.dropFirst()
if args.contains("-h") || args.contains("--help") {
    print("usage: syndactyl-c6-bridge (no arguments: it finds the receiver by its USB identity)")
    exit(0)
}
// A launch agent installed before the C6 was retired may still pass a port; it is not needed, so it is not fatal.
if !args.isEmpty { print("arguments ignored: \(args.joined(separator: " "))") }
print("syndactyl-c6-bridge: reading every \"\(Sense.product)\" serial port into ~/Library/Logs/syndactyl/")
Sense.start()
dispatchMain()
