#!/usr/bin/env python3
# Copyright (c) 2026 The syndactyl authors
# SPDX-License-Identifier: Apache-2.0
"""Compare the remote's microphone with the Sense board's, from the benchmark's WAV pairs (16 kHz mono 16-bit).

For each file: speech level (95th percentile of 32 ms frame levels), background level (10th percentile), the gap
between them, clipping, DC offset, and how the speech's energy splits across bands (below 1 kHz, 1-4 kHz, 4-8 kHz),
averaged over frames well above the background. Both are high-passed at 100 Hz first (the board's raw signal wanders
slowly, which would swamp the rest), and the first 100 ms is skipped (the board's microphone starting).

    mic_bench.py FOLDER [PRESS=label ...]   (FOLDER holds the helper's bench/*-remote.wav and *-board.wav pairs)

Standard library only.
"""
import cmath
import math
import struct
import sys
import wave
from pathlib import Path

FRAME = 512
HOP = 256


def read(path):
    with wave.open(str(path)) as w:
        assert w.getframerate() == 16000 and w.getsampwidth() == 2 and w.getnchannels() == 1, path
        data = w.readframes(w.getnframes())
    return list(struct.unpack(f"<{len(data) // 2}h", data))


def fft(x):
    n = len(x)
    if n == 1:
        return x
    even, odd = fft(x[0::2]), fft(x[1::2])
    out = [0j] * n
    for k in range(n // 2):
        t = cmath.exp(-2j * math.pi * k / n) * odd[k]
        out[k] = even[k] + t
        out[k + n // 2] = even[k] - t
    return out


def db(v):
    return 20 * math.log10(max(v, 1e-9) / 32768)


def highpass(x, hz=100.0, rate=16000.0):
    """A second-order Butterworth high-pass: removes the slow wander and rumble below speech."""
    w = 2 * math.pi * hz / rate
    alpha = math.sin(w) / (2 * 0.7071)
    c = math.cos(w)
    b0, b1, b2 = (1 + c) / 2, -(1 + c), (1 + c) / 2
    a0, a1, a2 = 1 + alpha, -2 * c, 1 - alpha
    y, x1, x2, y1, y2 = [], 0.0, 0.0, 0.0, 0.0
    for v in x:
        out = (b0 * v + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2) / a0
        x2, x1, y2, y1 = x1, v, y1, out
        y.append(out)
    return y


SKIP = 1600  # the first 100 ms: the microphone starting up


def analyse(path):
    s = read(path)
    mean = sum(s) / len(s)
    x = highpass([v - mean for v in s])[SKIP:]
    window = [0.5 - 0.5 * math.cos(2 * math.pi * i / FRAME) for i in range(FRAME)]
    levels, frames = [], []
    for start in range(0, len(x) - FRAME, HOP):
        f = x[start:start + FRAME]
        levels.append(db(math.sqrt(sum(v * v for v in f) / FRAME)))
        frames.append(start)
    order = sorted(levels)
    speech, noise = order[int(0.95 * (len(order) - 1))], order[int(0.10 * (len(order) - 1))]
    bands = [0.0, 0.0, 0.0]  # 100 Hz-1k, 1-4k, 4-8k (below 100 Hz filtered out)
    used = 0
    for lvl, start in zip(levels, frames):
        if lvl < noise + 15:
            continue
        spec = fft([v * w for v, w in zip(x[start:start + FRAME], window)])
        for k in range(1, FRAME // 2):
            hz = k * 16000 / FRAME
            p = abs(spec[k]) ** 2
            if hz >= 100:
                bands[0 if hz < 1000 else 1 if hz < 4000 else 2] += p
        used += 1
    total = sum(bands) or 1
    clipped = sum(1 for v in s[SKIP:] if abs(v) >= 32700) / max(len(s) - SKIP, 1) * 100
    return {
        "speech": speech, "noise": noise, "snr": speech - noise, "clip": clipped, "dc": mean,
        "low": bands[0] / total * 100, "mid": bands[1] / total * 100, "high": bands[2] / total * 100,
        "hi_vs_mid": 10 * math.log10(max(bands[2], 1e-9) / max(bands[1], 1e-9)), "frames": used,
        "secs": len(s) / 16000,
    }


def main():
    folder = Path(sys.argv[1])
    labels = dict(arg.split("=", 1) for arg in sys.argv[2:])
    print(f"{'press':<7}{'mic':<8}{'speech':>8}{'backgr':>8}{'gap':>6}{'clip%':>7}{'.1-1k%':>7}{'1-4k%':>7}{'4-8k%':>7}"
          f"{'4-8k vs 1-4k':>14}  condition")
    for remote in sorted(folder.glob("*-remote.wav")):
        press = remote.name.split("-press")[1].split("-")[0]
        for mic, path in (("remote", remote), ("board", Path(str(remote).replace("-remote.wav", "-board.wav")))):
            a = analyse(path)
            print(f"{press:<7}{mic:<8}{a['speech']:>7.1f} {a['noise']:>7.1f} {a['snr']:>5.1f} {a['clip']:>6.2f} "
                  f"{a['low']:>6.0f} {a['mid']:>6.0f} {a['high']:>6.1f} {a['hi_vs_mid']:>12.1f} dB  "
                  f"{labels.get(press, '') if mic == 'remote' else ''}")
        print()


if __name__ == "__main__":
    main()
