// Copyright (c) 2026 The syndactyl authors
// SPDX-License-Identifier: Apache-2.0
//
// syndactyl-c6-bridge: the computer's half of the ESP32-C6 receiver stand-in. It reads the board's USB serial port,
// decodes each clip's audio (IMA ADPCM, the codec in watch/Shared/IMAADPCM.swift) and plays it into an output device,
// "BlackHole 2ch" by default, which the dictation app uses as its microphone. Lines typed on standard input go to the
// board (e.g. "key tap", "stats"). One line is printed per clip.
//
//   syndactyl-c6-bridge [PORT] [--device NAME] [--verbose]
//   syndactyl-c6-bridge --list        (the audio devices it can play into)
//
// PORT defaults to the one /dev/cu.usbmodem* there is.

import AVFoundation
import CoreAudio
import Foundation

let sampleRate = 16_000.0

struct Options {
    var port: String?
    var device = "BlackHole 2ch"
    var verbose = false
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
        case "--list":
            for (_, name) in audioDevices() { print(name) }
            exit(0)
        case "-h", "--help":
            print("usage: syndactyl-c6-bridge [PORT] [--device NAME] [--verbose] | --list")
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

func findPort() -> String {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []
    let ports = names.filter { $0.hasPrefix("cu.usbmodem") }.sorted()
    guard ports.count == 1 else {
        fail(ports.isEmpty ? "no /dev/cu.usbmodem* port: is the board plugged in?"
            : "several ports (\(ports.joined(separator: ", "))): name the board's")
    }
    return "/dev/" + ports[0]
}

/// Opens the serial port raw: no echo, no line editing, no translation.
func openPort(_ path: String) -> Int32 {
    let fd = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
    guard fd >= 0 else { fail("cannot open \(path): \(String(cString: strerror(errno)))") }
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

/// Plays decoded clips into one output device.
final class Player {
    let engine = AVAudioEngine()
    let node = AVAudioPlayerNode()
    let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!

    init(deviceName: String) {
        guard var device = outputDevice(named: deviceName) else {
            fail("no audio device named \"\(deviceName)\": is it installed? (--list shows them; --device picks one)")
        }
        let status: OSStatus = engine.outputNode.withAudioUnit { unit in
            guard let unit = copy unit else { return kAudioUnitErr_Uninitialized }
            return AudioUnitSetProperty(
                unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device,
                UInt32(MemoryLayout<AudioDeviceID>.size))
        }
        guard status == noErr else { fail("cannot send audio to \"\(deviceName)\" (\(status))") }
        engine.attach(node)
        do {
            try engine.connectNode(node, to: engine.mainMixerNode, format: format)
            try engine.start()
            try node.playAudio()
        } catch {
            fail("audio engine: \(error.localizedDescription)")
        }
    }

    func play(_ samples: [Int16]) {
        guard !samples.isEmpty,
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))
        else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let out = buffer.floatChannelData![0]
        for (i, s) in samples.enumerated() { out[i] = Float(s) / 32768 }
        node.scheduleBuffer(buffer)
    }
}

/// One clip's counters, for its line when it ends.
struct Clip {
    let id: String
    let started = Date()
    var packets = 0
    var samples = 0
    var gaps = 0
    var gapSamples = 0
    var bad = 0
}

setvbuf(stdout, nil, _IOLBF, 0) // a line per clip, even when the output is a pipe
let options = parseOptions()
let portPath = options.port ?? findPort()
let player = Player(deviceName: options.device)
let fd = openPort(portPath)
print("syndactyl-c6-bridge: reading \(portPath), playing into \"\(options.device)\". Type commands for the board.")

var clip: Clip?

func handle(_ line: String) {
    guard line.hasPrefix("SYN ") else {
        if options.verbose, !line.isEmpty { print("  (board) \(line)") }
        return
    }
    let fields = line.dropFirst(4).split(separator: " ", maxSplits: 2).map(String.init)
    switch fields.first {
    case "START":
        clip = Clip(id: fields.count > 1 ? fields[1] : "?")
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
            print(String(format: "clip %@: %.2f s, %d packets, %d gaps (%.2f s of silence), %d bad lines",
                c.id, seconds, c.packets, c.gaps, Double(c.gapSamples) / sampleRate, c.bad))
        }
        clip = nil
    case "SAY":
        print("board: \(fields.dropFirst().joined(separator: " "))")
    default:
        if options.verbose { print("  (board) \(line)") }
    }
}

// Standard input goes to the board, a line at a time.
Thread {
    while let line = readLine() {
        let bytes = Array((line + "\n").utf8)
        _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }
}.start()

var pending = [UInt8]()
var chunk = [UInt8](repeating: 0, count: 4096)
while true {
    let n = read(fd, &chunk, chunk.count)
    if n < 0 {
        if errno == EINTR || errno == EAGAIN { continue }
        fail("reading \(portPath): \(String(cString: strerror(errno)))")
    }
    if n == 0 {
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
