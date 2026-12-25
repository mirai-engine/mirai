"""The voice the singers of demo/assets/fluid_gallery sing: the vowels [a] [e] [i] [o] [u] held on one pitch and
gliding into each other, made as Fant (1970, Acoustic Theory of Speech Production) models a vowel: a voice source
whose spectrum falls 12 dB an octave above 100 Hz (p. 51, fig. 1.3-2), through a cascade of the resonances of the
tract, each 100 Hz wide (p. 57, fig. 1.3-6), and the +6 dB an octave of the radiation from the lips (fig. 1.3-2).
The formants are those Fant measured on his subject (F1 to F3) and calculated (F4, F5, BESK) for the Russian
vowels, table 2.31-1, p. 109. A tract filled with another gas moves these formants and not the pitch: what
Vocal_Tract has the mixer do to the voice of a singer in a pit of gas.

    python plugins/fluid_media/fits/gallery_voice.py demo/assets/fluid_gallery/vowels.wav
    (from the root) mirai import demo/assets/fluid_gallery/vowels.wav --project demo --folder fluid_gallery

120 Hz; each vowel held 0.45 s and 0.15 s from one to the next, the last gliding back into the first, a whole number
of periods long, so it loops without a seam. 48 kHz, 16 bits, mono, -18 dBFS RMS.
"""

import sys
import wave

import numpy as np

RATE = 48000
F0 = 120
HOLD, GLIDE = 0.45, 0.15  # s
BANDWIDTH = 100.0         # Hz, of each formant
SOURCE_CORNER = 100.0     # Hz, above which the source falls 12 dB an octave
RMS_DBFS = -18.0
# Table 2.31-1: F1, F2, F3 of the subject; F4, F5 of BESK.
VOWELS = {
    "a": (700, 1080, 2600, 3410, 3820),
    "e": (440, 1800, 2550, 3500, 4400),
    "i": (240, 2250, 3200, 3700, 4655),
    "o": (535, 780, 2500, 3220, 3920),
    "u": (300, 625, 2500, 3320, 4000),
}
ORDER = "aeiou"


def formant_tracks():
    """The five formants at each sample: held, then gliding to the next vowel; the last glides back to the first."""
    hold, glide = int(HOLD * RATE), int(GLIDE * RATE)
    tracks = []
    for k, name in enumerate(ORDER):
        here = np.array(VOWELS[name], float)
        there = np.array(VOWELS[ORDER[(k + 1) % len(ORDER)]], float)
        tracks.append(np.repeat(here[None, :], hold, axis=0))
        t = (np.arange(glide) / glide)[:, None]
        tracks.append(here + (there - here) * (0.5 - 0.5 * np.cos(np.pi * t)))
    f = np.concatenate(tracks)
    period = RATE // F0
    frames = len(f) // period * period
    return f[:frames]


def sing():
    """Twice round the loop, keeping the second: the filters have settled into it, so it ends where it starts."""
    f = formant_tracks()
    loop = len(f)
    f = np.concatenate([f, f])
    n = len(f)
    period = RATE // F0
    x = np.zeros(n)
    x[::period] = 1.0
    # The source: two poles at SOURCE_CORNER, -12 dB an octave above it.
    a = np.exp(-2 * np.pi * SOURCE_CORNER / RATE)
    for _ in range(2):
        y = np.zeros(n)
        prev = 0.0
        for i in range(n):
            prev = (1 - a) * x[i] + a * prev
            y[i] = prev
        x = y
    # The tract: each formant a pair of poles of unity gain at 0 Hz, their frequencies following the tracks.
    r = np.exp(-np.pi * BANDWIDTH / RATE)
    for k in range(5):
        c = 2 * r * np.cos(2 * np.pi * f[:, k] / RATE)
        g = 1 - c + r * r
        y = np.zeros(n)
        y1 = y2 = 0.0
        for i in range(n):
            v = g[i] * x[i] + c[i] * y1 - r * r * y2
            y2, y1 = y1, v
            y[i] = v
        x = y
    # The radiation from the lips: a difference, +6 dB an octave.
    x = x[loop:] - x[loop - 1:-1]
    return x * (10 ** (RMS_DBFS / 20) / np.sqrt(np.mean(x * x)))


def main():
    x = sing()
    peak = np.max(np.abs(x))
    assert peak < 1, f"peak {peak}"
    with wave.open(sys.argv[1], "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes(np.round(x * 32767).astype("<i2").tobytes())
    print(f"{len(x) / RATE:.3f} s, peak {20 * np.log10(peak):.1f} dBFS")


if __name__ == "__main__":
    main()
