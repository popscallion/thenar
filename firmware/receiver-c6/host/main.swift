// Copyright (c) 2026 The syndactyl authors
// SPDX-License-Identifier: Apache-2.0
//
// syndactyl-c6-bridge: the computer's half of the ESP32-C6 receiver stand-in. It reads the board's USB serial port,
// decodes each clip's audio and plays it into an output device, "BlackHole 2ch" by default, which the dictation app uses
// as its microphone. Two codecs: IMA ADPCM from the watch ("SYN AUD" lines; watch/Shared/IMAADPCM.swift) and Opus from
// a Siri Remote ("SYN OPUS" lines, decoded by macOS). Lines typed on standard input go to the board (e.g. "key tap",
// "stats", "remote pair"). One line is printed per clip.
//
//   syndactyl-c6-bridge [PORT] [--device NAME] [--verbose]
//   syndactyl-c6-bridge --list        (the audio devices it can play into)
//   syndactyl-c6-bridge --ports       (the Espressif boards it sees, and the port it would read)
//   syndactyl-c6-bridge --input FILE [--wav OUT.wav]   (read board lines from a file or FIFO instead of a port; with
//                                                       --wav, write the audio to a file instead of playing it)
//   syndactyl-c6-bridge [PORT] --inject AUDIO   (a test of the whole receiver with no handheld: the recording goes to the
//                                                board as watch packets, which the board handles as if the watch had
//                                                sent them, pressing its key; the audio comes back and plays as usual,
//                                                and the tool exits once that clip has played)
//
// PORT defaults to the board found by its USB identity (Espressif's USB serial unit), whatever port it is plugged into;
// another kind of serial port is never taken. Name PORT only to choose between two boards: a named port is waited for
// by that name, and the name changes with the USB port the board is plugged into.

import AVFoundation
import CoreAudio
import Foundation
import CoreGraphics
import IOKit
import IOKit.serial

let sampleRate = 16_000.0

struct Options {
    var port: String?
    var device = "BlackHole 2ch"
    var verbose = false
    var input: String?
    var wav: String?
    var inject: String?
}

func parseOptions() -> Options {
    var options = Options()
    var args = CommandLine.arguments.dropFirst()
    while let arg = args.popFirst() {
        switch arg {
        case "--device":
            guard let name = args.popFirst() else { fail("--device needs a name") }
            options.device = name
        case "--verbose":
            options.verbose = true
        case "--input":
            guard let path = args.popFirst() else { fail("--input needs a file") }
            options.input = path
        case "--wav":
            guard let path = args.popFirst() else { fail("--wav needs a file") }
            options.wav = path
        case "--inject":
            guard let path = args.popFirst() else { fail("--inject needs an audio file") }
            options.inject = path
        case "--list":
            for (_, name) in audioDevices() { print(name) }
            exit(0)
        case "--ports":
            // How the board is found: by its USB identity.
            print("Espressif boards: \((serialPorts(vendor: USBVendor.espressif)).joined(separator: ", "))")
            print("chosen: \(currentPort(named: nil) ?? "none")")
            exit(0)
        case "-h", "--help":
            print("usage: syndactyl-c6-bridge [PORT] [--device NAME] [--verbose] [--inject AUDIO] | --list | --ports | --input FILE [--wav OUT.wav]")
            exit(0)
        default:
            if arg.hasPrefix("-") { fail("unknown option: \(arg)") }
            options.port = arg
        }
    }
    return options
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("syndactyl-c6-bridge: \(message)\n".utf8))
    exit(2)
}

/// The callout paths (/dev/cu.*) of the serial ports whose USB device has this vendor ID, sorted.
func serialPorts(vendor: Int) -> [String] {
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
        let vid = IORegistryEntrySearchCFProperty(
            service, kIOServicePlane, "idVendor" as CFString, kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)) as? Int
        if vid == vendor { found.append(path) }
    }
    return found.sorted()
}

/// The ESP32-C6's built-in USB serial unit (product 0x1001). A static, not a top-level constant: main.swift sets its
/// top-level constants in order, and the options are read before this line.
enum USBVendor { static let espressif = 0x303A }

/// The board's port now, or nil: the named one if it exists; else the Espressif board on any USB port (the first, if
/// there are several). Never another kind of serial port: with the C6 unplugged, the only one there may be another
/// board (2026-12-05: the helper opened the XIAO nRF52840 Sense's port, and would have kept it when the C6 came back
/// on another).
func currentPort(named: String?) -> String? {
    if let named { return FileManager.default.fileExists(atPath: named) ? named : nil }
    let boards = serialPorts(vendor: USBVendor.espressif)
    if boards.count > 1 { print("several Espressif boards (\(boards.joined(separator: ", "))): using the first") }
    return boards.first
}

/// Waits for the board's port; says once what it is waiting for, and which serial ports there are meanwhile. (Started
/// at login with the board unplugged, the helper waits rather than quits: launchd would only start it again.)
func waitForPort(named: String?) -> String {
    var said = false
    while true {
        if let port = currentPort(named: named) { return port }
        if !said {
            let others = ((try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? [])
                .filter { $0.hasPrefix("cu.usbmodem") }.sorted().joined(separator: ", ")
            print("waiting for \(named ?? "the board") to be plugged in (serial ports now: \(others.isEmpty ? "none" : others))")
            said = true
        }
        sleep(1)
    }
}


/// Opens the serial port raw: no echo, no line editing, no translation.
func openPort(_ path: String) -> Int32 {
    let fd = tryOpenPort(path)
    guard fd >= 0 else { fail("cannot open \(path): \(String(cString: strerror(errno)))") }
    return fd
}

/// Opens the serial port raw, or returns -1 (errno set).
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

/// Every audio device Core Audio knows, with its name.
func audioDevices() -> [(AudioDeviceID, String)] {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr
    else { return [] }
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr
    else { return [] }
    return ids.compactMap { id in
        var nameAddress = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var cfName: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &nameAddress, 0, nil, &nameSize, &cfName) == noErr,
            let name = cfName?.takeRetainedValue() as String?
        else { return nil }
        return (id, name)
    }
}

/// The audio device with this name.
func outputDevice(named name: String) -> AudioDeviceID? {
    audioDevices().first { $0.1 == name }?.0
}

/// Where decoded audio goes.
protocol AudioSink: AnyObject {
    func play(_ samples: [Int16])
    func finish()
}

/// The persistent unique ID macOS keeps for a device, which an audio queue takes to pick its output.
func deviceUID(_ id: AudioDeviceID) -> String? {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var uid: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &uid) == noErr, let uid else { return nil }
    return uid.takeRetainedValue() as String
}

/// Plays decoded clips into one output device through an audio queue bound to that device's unique ID. (An
/// AVAudioEngine told to use BlackHole kept playing through the Mac's speakers.) Silence fills any gap.
final class Player: AudioSink {
    static let framesPerBuffer = 320 // 20 ms at 16 kHz
    private var queue: AudioQueueRef?
    private var fifo = [Int16]()
    private var readIndex = 0
    private let lock = NSLock()
    private let deviceName: String
    private let uid: String
    /// When the queue last asked for audio. It asks every 20 ms while it runs; macOS can stop it silently (seen after
    /// the Mac slept: clips were decoded and queued, and nothing reached the device until the helper restarted).
    private var lastFill = Date()
    private var watchdog: DispatchSourceTimer?

    init(deviceName: String) {
        guard let device = outputDevice(named: deviceName), let uid = deviceUID(device) else {
            fail("no audio device named \"\(deviceName)\": is it installed? (--list shows them; --device picks one)")
        }
        self.deviceName = deviceName
        self.uid = uid
        start(firstTime: true)
        // Every 2 s: if the queue has stopped asking for audio, build a new one.
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in self?.checkAlive() }
        timer.resume()
        watchdog = timer
    }

    private func start(firstTime: Bool) {
        var format = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16,
            mReserved: 0)
        var created: AudioQueueRef?
        var status = AudioQueueNewOutput(
            &format,
            { user, queue, buffer in
                Unmanaged<Player>.fromOpaque(user!).takeUnretainedValue().fill(buffer)
                AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
            },
            Unmanaged.passUnretained(self).toOpaque(), nil, nil, 0, &created)
        guard status == noErr, let created else {
            if firstTime { fail("cannot create an audio queue (\(status))") }
            print("cannot create an audio queue (\(status)); trying again in 2 s")
            return
        }
        let uidString = uid as CFString
        var target = Unmanaged.passUnretained(uidString) // the API takes a CFStringRef by address
        status = AudioQueueSetProperty(
            created, kAudioQueueProperty_CurrentDevice, &target, UInt32(MemoryLayout<Unmanaged<CFString>>.size))
        withExtendedLifetime(uidString) {}
        guard status == noErr else {
            AudioQueueDispose(created, true)
            if firstTime { fail("cannot send audio to \"\(deviceName)\" (\(status))") }
            print("cannot send audio to \"\(deviceName)\" (\(status)); trying again in 2 s")
            return
        }
        for _ in 0..<3 {
            var buffer: AudioQueueBufferRef?
            AudioQueueAllocateBuffer(created, UInt32(Self.framesPerBuffer * 2), &buffer)
            if let buffer {
                fill(buffer)
                AudioQueueEnqueueBuffer(created, buffer, 0, nil)
            }
        }
        lock.lock()
        lastFill = Date()
        lock.unlock()
        status = AudioQueueStart(created, nil)
        guard status == noErr else {
            AudioQueueDispose(created, true)
            if firstTime { fail("cannot start the audio queue (\(status))") }
            print("cannot start the audio queue (\(status)); trying again in 2 s")
            return
        }
        queue = created
        // Read back where the queue plays, so the start-up line reports the device in use, not the one asked for.
        var current: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        if AudioQueueGetProperty(created, kAudioQueueProperty_CurrentDevice, &current, &size) == noErr, let current {
            let inUse = current.takeRetainedValue() as String
            print("audio queue plays into device \(inUse)" + (inUse == uid ? "" : " (asked for \(uid))"))
        }
    }

    /// The watchdog: a queue that has not asked for audio for over a second has stopped; replace it, dropping any
    /// audio it never played (stale by now).
    private func checkAlive() {
        lock.lock()
        let silentFor = Date().timeIntervalSince(lastFill)
        lock.unlock()
        guard silentFor > 1 else { return }
        print(String(format: "the audio queue stopped asking for audio %.1f s ago: replacing it", silentFor))
        if let old = queue {
            AudioQueueDispose(old, true)
            queue = nil
        }
        lock.lock()
        fifo.removeAll()
        readIndex = 0
        lock.unlock()
        start(firstTime: false)
    }

    /// The queue's callback: the next 20 ms of samples, or silence for whatever is missing.
    func fill(_ buffer: AudioQueueBufferRef) {
        let out = buffer.pointee.mAudioData.assumingMemoryBound(to: Int16.self)
        lock.lock()
        lastFill = Date()
        let take = min(fifo.count - readIndex, Self.framesPerBuffer)
        for i in 0..<take { out[i] = fifo[readIndex + i] }
        readIndex += take
        if readIndex > 16_000 {
            fifo.removeFirst(readIndex)
            readIndex = 0
        }
        lock.unlock()
        for i in take..<Self.framesPerBuffer { out[i] = 0 }
        buffer.pointee.mAudioDataByteSize = UInt32(Self.framesPerBuffer * 2)
    }

    func play(_ samples: [Int16]) {
        lock.lock()
        fifo.append(contentsOf: samples)
        lock.unlock()
    }

    func finish() {}
}

/// Writes every clip's audio, one after another, to a 16-bit mono WAV file (for tests: nothing is played).
final class WAVSink: AudioSink {
    let path: String
    var samples = [Int16]()

    init(path: String) { self.path = path }

    func play(_ s: [Int16]) { samples.append(contentsOf: s) }

    func finish() {
        var data = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 2)
        data.append(contentsOf: Array("RIFF".utf8)); u32(36 + bytes); data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(UInt32(sampleRate))
        u32(UInt32(sampleRate) * 2); u16(2); u16(16)
        data.append(contentsOf: Array("data".utf8)); u32(bytes)
        for s in samples { withUnsafeBytes(of: s.littleEndian) { data.append(contentsOf: $0) } }
        FileManager.default.createFile(atPath: path, contents: data)
    }
}

/// Decodes the Siri Remote's Opus frames (CELT-only wideband, 16 kHz mono, 20 ms each) with macOS's own decoder.
final class OpusDecoder {
    static let frameSamples = 320
    let inFormat: AVAudioFormat
    let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true)!
    let converter: AVAudioConverter

    init() {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(OpusDecoder.frameSamples), mBytesPerFrame: 0, mChannelsPerFrame: 1,
            mBitsPerChannel: 0, mReserved: 0)
        guard let format = AVAudioFormat(streamDescription: &asbd),
            let converter = AVAudioConverter(from: format, to: outFormat)
        else { fail("this Mac cannot decode Opus") }
        inFormat = format
        self.converter = converter
    }

    /// Forget the previous clip's state.
    func reset() { converter.reset() }

    /// One Opus packet in, its PCM out (empty if it does not decode).
    func decode(_ packet: Data) -> [Int16] {
        let input = AVAudioCompressedBuffer(format: inFormat, packetCapacity: 1, maximumPacketSize: packet.count)
        packet.copyBytes(to: input.data.assumingMemoryBound(to: UInt8.self), count: packet.count)
        input.byteLength = UInt32(packet.count)
        input.packetCount = 1
        input.packetDescriptions![0] = AudioStreamPacketDescription(
            mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
        guard let output = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: 2880) else { return [] }
        var given = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if given {
                inputStatus.pointee = .noDataNow
                return nil
            }
            given = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, let channel = output.int16ChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: channel[0], count: Int(output.frameLength)))
    }
}

/// One clip's counters, for its line when it ends.
struct Clip {
    let id: String
    let opus: Bool
    let started = Date()
    var packets = 0
    var samples = 0
    var gaps = 0
    var gapSamples = 0
    var bad = 0
    var nextSeq: UInt16?
}

/// Lost Opus frames up to this many become silence of their length; a longer gap is left out.
let maxLostFrames = 8

setvbuf(stdout, nil, _IOLBF, 0) // a line per clip, even when the output is a pipe

/// Every line the tool prints starts with the time of day, to the millisecond, so a log can be read against events.
let clock: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss.SSS"
    return f
}()
func print(_ text: String) {
    Swift.print("\(clock.string(from: Date())) \(text)")
}
let options = parseOptions()
/// The XIAO nRF52840 Sense receiver needs no audio bridge (it is a USB microphone itself), but what it prints is kept:
/// every serial port whose USB device is "syndactyl receiver" is read (its console and its data port), and each line
/// goes by its content. Console lines go to ~/Library/Logs/syndactyl/sense.log; its usage lines ("remote: USE ...",
/// "audio_out: press N: X ms") to the usage log; and the microphone benchmark's lines on the data port ("SYN START",
/// "SYN OPUS" for the remote's audio, "SYN PCM" for the board's own microphone, "SYN STOP") become two WAV files a
/// press in ~/Library/Logs/syndactyl/bench/, NAME-remote.wav and NAME-board.wav. Commands still reach the board by
/// writing to its console port; the replies land in sense.log.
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
        let bench = Bench()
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
                handle(String(decoding: bytes, as: UTF8.self), bench)
            }
            if pending.count > 65_536 { pending.removeAll() }
        }
    }

    static func handle(_ raw: String, _ bench: Bench) {
        var line = raw.replacingOccurrences(of: "\u{1B}\\[[0-9;]*[A-Za-z]", with: "", options: .regularExpression)
        line = line.replacingOccurrences(of: "uart:~$ ", with: "").trimmingCharacters(in: .whitespaces)
        if line.isEmpty || line == "uart:~$" { return }
        if line.hasPrefix("SYN ") {
            bench.handle(line)
            return
        }
        LineFile.sense.add(line)
        // The thumb on the remote's touchpad, for syndactyl-snap (mac/snap): "pad down" when it lands, the usage
        // line "USE touch ..." when it lifts.
        if line.contains("remote: pad down") {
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
            usageLog.add(String(line[r.upperBound...]))
        } else if let r = line.range(of: #"audio_out: press \d+: (\d+) ms"#, options: .regularExpression),
                  let ms = Double(line[r].split(separator: " ")[3]) {
            usageLog.add(String(format: "dictation %.2f s", ms / 1000))
        }
    }

    /// One benchmark press: the remote's audio (Opus, decoded here) and the board's microphone (16-bit samples), sent
    /// side by side by the board during the press.
    final class Bench {
        var clip: String?
        var remote = [Int16]()
        var board = [Int16]()
        var decoder: OpusDecoder?
        var nextSeq: Int?
        var gaps = 0

        func handle(_ line: String) {
            let f = line.dropFirst(4).split(separator: " ", maxSplits: 3).map(String.init)
            switch f.first {
            case "START":
                clip = f.count > 1 ? f[1] : "?"
                remote = []
                board = []
                decoder = OpusDecoder()
                nextSeq = nil
                gaps = 0
            case "OPUS":
                guard f.count == 4, f[1] == clip, let packet = Data(base64Encoded: f[3]) else { return }
                remote += decoder?.decode(packet) ?? []
            case "PCM":
                guard f.count == 4, f[1] == clip, let seq = Int(f[2]), let bytes = Data(base64Encoded: f[3]) else {
                    return
                }
                if let next = nextSeq, seq != next { gaps += 1 }
                nextSeq = seq + 1
                board += bytes.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
            case "STOP":
                guard let clip = clip else { return }
                let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/syndactyl/bench")
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let stamp = DateFormatter()
                stamp.dateFormat = "yyyyMMdd-HHmmss"
                let name = "\(stamp.string(from: Date()))-press\(clip)"
                let r = WAVSink(path: dir.appendingPathComponent(name + "-remote.wav").path)
                r.play(remote)
                r.finish()
                let b = WAVSink(path: dir.appendingPathComponent(name + "-board.wav").path)
                b.play(board)
                b.finish()
                LineFile.sense.add(String(format: "(helper) bench %@: remote %.2f s, board %.2f s, %d gaps in the board's blocks",
                                          name, Double(remote.count) / sampleRate, Double(board.count) / sampleRate, gaps))
                self.clip = nil
            default:
                break
            }
        }
    }
}

/// A sound before the remote's 60 s limit, so a long dictation needs no eye on the screen: macOS's Tink once 50 s into a
/// press, three times fast at 55 s (L's choice, 2026-12-05), from the current output device (AirPods when they are it).
/// The board keeps the dictation going if Siri is pressed again within 2 s of letting go after a long press
/// (siri_remote.c, "stitch"), so: hear the three, let go, press again, carry on. Cancelled by the press's release.
///
/// On time: macOS lets a background program's timers run late by up to about a tenth of their length to save power, and
/// asyncAfter's 50 s cue fired at 53.3 s (MEASURED 2026-12-05). So a timer with 10 ms of leeway, and the helper
/// declares its timing latency-critical (activity, below).
/// Tell syndactyl-snap whether the thumb is on the remote's touchpad.
func padNotify(_ state: String) {
    DistributedNotificationCenter.default().postNotificationName(Notification.Name("org.syndactyl.pad"),
                                                                 object: state, userInfo: nil,
                                                                 deliverImmediately: true)
}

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

if options.input == nil && options.inject == nil { Sense.start() }

let portPath = options.input == nil ? waitForPort(named: options.port) : "" // a named port not there yet is waited for too

let player: AudioSink = options.wav.map { WAVSink(path: $0) } ?? Player(deviceName: options.device)
var fd: Int32
if let input = options.input {
    fd = open(input, O_RDONLY)
    guard fd >= 0 else { fail("cannot open \(input): \(String(cString: strerror(errno)))") }
    print("syndactyl-c6-bridge: reading \(input)" + (options.wav.map { ", writing \($0)" } ?? ", playing into \"\(options.device)\""))
} else {
    fd = openPort(portPath)
    print("syndactyl-c6-bridge: reading \(portPath), playing into \"\(options.device)\". Type commands for the board.")
}
let opus = OpusDecoder()

/// While the board's touch trace is on, prints "cursor X Y" each time the Mac's cursor moves (polled every 4 ms).
final class CursorLog {
    private let lock = NSLock()
    private var on = false

    init() {
        Thread {
            var last = CGPoint(x: -1, y: -1)
            while true {
                self.lock.lock()
                let active = self.on
                self.lock.unlock()
                if active, let p = CGEvent(source: nil)?.location {
                    if p != last {
                        print(String(format: "cursor %.0f %.0f", p.x, p.y))
                        last = p
                    }
                    usleep(4_000)
                } else {
                    usleep(200_000)
                }
            }
        }.start()
    }

    func set(_ value: Bool) {
        lock.lock()
        if on != value { print("cursor log \(value ? "on" : "off")") }
        on = value
        lock.unlock()
    }
}
let cursorLog = CursorLog()

/// A log file in ~/Library/Logs/syndactyl/, one timestamped line at a time, safe from any thread. Two of them: the usage
/// log (each action a board reports, "SYN USE ..." from the C6 or "remote: USE ..." from the Sense, and each
/// dictation's length: which mapping and when, never any text; usage-report.py reads it), and the Sense's console log.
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

var usageLog: LineFile { LineFile.usage } // a lazily made static: safe to use from threads started before this line

/// Reads an audio file as 16 kHz mono 16-bit samples, whatever its own format.
func loadSamples(_ path: String) -> [Int16] {
    guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)),
        let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true),
        let converter = AVAudioConverter(from: file.processingFormat, to: target),
        let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
    else { fail("cannot read \(path) as audio") }
    do { try file.read(into: input) } catch { fail("cannot read \(path): \(error.localizedDescription)") }
    let capacity = AVAudioFrameCount(Double(input.frameLength) * sampleRate / file.processingFormat.sampleRate) + 1024
    guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { fail("out of memory") }
    var given = false
    var error: NSError?
    _ = converter.convert(to: output, error: &error) { _, status in
        if given { status.pointee = .endOfStream; return nil }
        given = true
        status.pointee = .haveData
        return input
    }
    guard error == nil, let channel = output.int16ChannelData else { fail("cannot convert \(path) to 16 kHz mono") }
    return Array(UnsafeBufferPointer(start: channel[0], count: Int(output.frameLength)))
}

/// Sends a recording to the board as watch packets (watch/Shared/LinkProtocol.swift): START, AUDIO every 20 ms in real
/// time, STOP. The board answers as it would to the watch.
func inject(_ samples: [Int16], to fd: Int32) {
    var sequence: UInt16 = 0
    func send(_ type: UInt8, _ payload: [UInt8]) {
        var packet: [UInt8] = [type, UInt8(sequence & 0xFF), UInt8(sequence >> 8)]
        packet += payload
        sequence &+= 1
        let line = Array(("inject " + Data(packet).base64EncodedString() + "\n").utf8)
        _ = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }
    func le32(_ v: UInt32) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 24)] }
    let clipID = UInt32.random(in: 1...999_999)
    let perPacket = 320 // 20 ms at 16 kHz: 160 bytes of codes
    send(0x01, le32(clipID) + le32(UInt32(sampleRate)) + [1])
    var encoder = IMAADPCM.Encoder()
    var index = 0
    var next = DispatchTime.now()
    while index < samples.count {
        let end = min(index + perPacket, samples.count)
        let state = encoder.state
        let predictor = UInt16(bitPattern: Int16(clamping: state.predictor))
        let codes = encoder.encode(samples[index..<end])
        send(0x02, [UInt8(predictor & 0xFF), UInt8(predictor >> 8), UInt8(state.index), 0] + codes)
        index = end
        next = next + .milliseconds(20)
        let wait = Int64(next.uptimeNanoseconds) - Int64(DispatchTime.now().uptimeNanoseconds)
        if wait > 0 { usleep(UInt32(wait / 1000)) }
    }
    send(0x03, le32(clipID) + le32(UInt32(samples.count)) + [0])
}

var clip: Clip?

func handle(_ line: String) {
    guard line.hasPrefix("SYN ") else {
        if options.verbose, !line.isEmpty { print("  (board) \(line)") }
        return
    }
    let fields = line.dropFirst(4).split(separator: " ", maxSplits: line.hasPrefix("SYN OPUS ") ? 3 : 2)
        .map(String.init)
    switch fields.first {
    case "START":
        let isOpus = fields.count > 2 && fields[2].hasSuffix("opus")
        clip = Clip(id: fields.count > 1 ? fields[1] : "?", opus: isOpus)
        if isOpus { opus.reset() }
    case "OPUS":
        guard fields.count == 4, clip?.id == fields[1], let seq = UInt16(fields[2]),
            let packet = Data(base64Encoded: fields[3]), !packet.isEmpty
        else {
            clip?.bad += 1
            return
        }
        if let expected = clip?.nextSeq, seq != expected {
            let lost = Int(seq &- expected)
            let filled = min(lost, maxLostFrames) * OpusDecoder.frameSamples
            player.play([Int16](repeating: 0, count: filled))
            clip?.gaps += 1
            clip?.gapSamples += filled
        }
        clip?.nextSeq = seq &+ 1
        let samples = opus.decode(packet)
        if samples.isEmpty { clip?.bad += 1 }
        player.play(samples)
        clip?.packets += 1
        clip?.samples += samples.count
    case "AUD":
        guard fields.count == 3, clip?.id == fields[1], let payload = Data(base64Encoded: fields[2]),
            payload.count >= 4
        else {
            clip?.bad += 1
            return
        }
        let predictor = Int32(Int16(bitPattern: UInt16(payload[0]) | UInt16(payload[1]) << 8))
        let state = IMAADPCM.State(predictor: predictor, index: min(Int(payload[2]), 88))
        let samples = IMAADPCM.decode(payload.dropFirst(4), from: state)
        player.play(samples)
        clip?.packets += 1
        clip?.samples += samples.count
    case "GAP":
        let n = fields.count == 3 ? Int(fields[2]) ?? 0 : 0
        player.play([Int16](repeating: 0, count: n))
        clip?.gaps += 1
        clip?.gapSamples += n
    case "STOP":
        if let c = clip {
            let seconds = Double(c.samples + c.gapSamples) / sampleRate
            print(String(format: "clip %@ (%@): %.2f s, %d packets, %d gaps (%.2f s of silence), %d bad lines",
                c.id, c.opus ? "Opus" : "ADPCM", seconds, c.packets, c.gaps, Double(c.gapSamples) / sampleRate, c.bad))
            if options.inject == nil, options.input == nil { usageLog.add(String(format: "dictation %.2f s", seconds)) }
        }
        clip = nil
        // An injected clip has come back: exit once its audio has had time to play (reads may block, so not in the loop).
        if options.inject != nil { DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { exit(0) } }
    case "USE":
        if options.input == nil { usageLog.add(fields.dropFirst().joined(separator: " ")) } // not a replayed file
    case "SAY":
        let text = fields.dropFirst().joined(separator: " ")
        print("board: \(text)")
        // The board's touch trace on: log where the Mac's cursor goes too, on the same clock, to set beside what the
        // board sent (tiny moves missed, a lag before the cursor wakes).
        if text.hasPrefix("touch:") { cursorLog.set(text.hasSuffix("trace 1")) }
    default:
        if options.verbose { print("  (board) \(line)") }
    }
}

if let path = options.inject {
    guard options.input == nil else { fail("--inject needs the board's port, not --input") }
    let samples = loadSamples(path)
    print(String(format: "injecting %.2f s of %@ as watch packets", Double(samples.count) / sampleRate, path))
    Thread {
        usleep(500_000)
        inject(samples, to: fd)
    }.start()
}

// Standard input goes to the board, a line at a time.
if options.input == nil && options.inject == nil {
    Thread {
        while let line = readLine() {
            let bytes = Array((line + "\n").utf8)
            _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        }
    }.start()
}

var pending = [UInt8]()
var chunk = [UInt8](repeating: 0, count: 4096)
while true {
    let n = read(fd, &chunk, chunk.count)
    if n < 0 {
        if errno == EINTR || errno == EAGAIN { continue }
        guard options.input == nil, options.inject == nil else {
            fail("reading \(portPath): \(String(cString: strerror(errno)))")
        }
        // The board was unplugged or restarted: wait for it rather than quit, so the helper can stay running.
        print("the board has gone (\(String(cString: strerror(errno)))): waiting for it to come back")
        close(fd)
        pending.removeAll()
        if clip != nil {
            print("clip \(clip!.id) cut off by the board going")
            clip = nil
        }
        var next: Int32 = -1
        var path = ""
        while next < 0 {
            sleep(1)
            path = waitForPort(named: options.port) // a replug may come back under another name (another USB port)
            next = tryOpenPort(path)
        }
        fd = next
        print("the board is back, on \(path)")
        continue
    }
    if n == 0 {
        if options.input != nil { break } // the end of the file, or the FIFO's writer has gone
        usleep(10_000)
        continue
    }
    pending.append(contentsOf: chunk[0..<n])
    while let newline = pending.firstIndex(of: 0x0A) {
        let lineBytes = pending[..<newline].filter { $0 != 0x0D }
        pending.removeSubrange(...newline)
        handle(String(decoding: lineBytes, as: UTF8.self))
    }
    if pending.count > 65_536 { pending.removeAll() }
}
player.finish()
