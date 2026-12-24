"""The sounds the speakers of demo/assets/fluid_gallery play:
- pink noise, an equal power in each octave from 20 Hz to 20 kHz, so what a medium takes of each band of the mixer
  (125 Hz to 20 kHz) is heard and can be measured;
- a clap, a burst of that noise 10 ms long that dies in 3 ms, every 2 s: the tail a room gives it is heard alone.

    python plugins/fluid_media/fits/gallery_noise.py demo/assets/fluid_gallery/pink_noise.wav demo/assets/fluid_gallery/clap.wav
    (from the root) mirai import demo/assets/fluid_gallery/pink_noise.wav demo/assets/fluid_gallery/clap.wav --project demo --folder fluid_gallery

The noise is made in its spectrum (each bin of power 1/f and a phase drawn from a fixed seed) and taken back by
one inverse FFT, so it repeats exactly over its length and loops without a seam. 48 kHz, as the mixer runs,
16 bits, mono; the noise at -18 dBFS RMS, the clap at -3 dBFS at its peak.
"""

import sys
import wave

import numpy as np

RATE = 48000
SECONDS = 4
LOW, HIGH = 20.0, 20000.0
RMS_DBFS = -18.0
SEED = 1979  # any fixed one: the files are the same on every run
CLAP_SECONDS = 2
CLAP_LENGTH = 0.010   # s of the burst
CLAP_DECAY = 0.003    # s in which it falls by e
CLAP_PEAK_DBFS = -3.0


def pink(frames, rate, seed):
    rng = np.random.default_rng(seed)
    f = np.fft.rfftfreq(frames, 1 / rate)
    amplitude = np.zeros_like(f)
    inside = (f >= LOW) & (f <= HIGH)
    amplitude[inside] = 1 / np.sqrt(f[inside])
    phase = rng.uniform(0, 2 * np.pi, len(f))
    x = np.fft.irfft(amplitude * np.exp(1j * phase), frames)
    return x * (10 ** (RMS_DBFS / 20) / np.sqrt(np.mean(x * x)))


def write(path, x):
    peak = np.max(np.abs(x))
    assert peak < 1, f"peak {peak}"
    with wave.open(path, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes(np.round(x * 32767).astype("<i2").tobytes())
    return peak


def main():
    x = pink(RATE * SECONDS, RATE, SEED)
    peak = write(sys.argv[1], x)
    # Its power per octave, which pink noise holds equal.
    spectrum = np.abs(np.fft.rfft(x)) ** 2
    f = np.fft.rfftfreq(len(x), 1 / RATE)
    for lo in (125, 250, 500, 1000, 2000, 4000, 8000):
        band = spectrum[(f >= lo) & (f < 2 * lo)].sum()
        print(f"{lo:>5}-{2 * lo:<5} Hz {10 * np.log10(band / spectrum.sum()):6.2f} dB of the whole")
    print(f"noise peak {20 * np.log10(peak):.1f} dBFS")
    if len(sys.argv) > 2:
        clap = np.zeros(RATE * CLAP_SECONDS)
        n = int(CLAP_LENGTH * RATE)
        t = np.arange(n) / RATE
        burst = x[:n] * np.exp(-t / CLAP_DECAY)
        clap[:n] = burst * (10 ** (CLAP_PEAK_DBFS / 20) / np.max(np.abs(burst)))
        write(sys.argv[2], clap)
        print(f"clap: {n} samples every {CLAP_SECONDS} s")


if __name__ == "__main__":
    main()
