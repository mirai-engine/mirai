"""Writes the sounds of single air bubbles in water, the bank that liquid sounds are made of.

    python -I plugins/water/sounds/bubbles.py <folder>

A bubble rings as a damped sine (van den Doel 2005, ACM TAP 2:534, eq. 1, p. 537):
    i(t) = a sin(2 pi f t) exp(-d t)
at the resonance of Minnaert 1933 (Phil. Mag. 16:235, eq. 3, p. 240), the pulsation of a sphere of gas whose
water around it is the mass and whose gas is the spring:
    f = 1/(2 pi r) sqrt(3 k p / rho)
with k the adiabatic exponent of the gas, p the pressure around it and rho the density of the liquid; and the
damping of van den Doel eq. 3 (p. 537), for water and bubbles over 0.15 mm:
    d = 0.13/r + 0.0072 r^(-3/2)
A bubble formed near the surface rises in pitch as it rises (p. 539): f(t) = f0 (1 + xi d t), xi about 0.1 for
the bubbles of a drop. Each file is one radius at k = 1.4029 (dry air at STP, Cramer 1993, JASA 93:2510, p. 3),
p = 101325 Pa and rho = 998.2 kg/m3 (water at 20 C): the water plugin plays them at the pitch of the liquid
and depth they ring in, sqrt(p/p0 * rho0/rho), which keeps f r = 3.29 m/s of water at 1 atm where it holds.

Two banks, as van den Doel's population (p. 542): radii spread logarithmically between rmin and rmax,
r_k = rmin (rmax/rmin)^((k-1)/(N-1)), each with an amplitude a = r^1.5 (his eq. 6 with alpha = 1.5, the
inward speed of the water taken the same for every size, his eq. 4) and a rate 1/r^gamma (eq. 8):
- splash: what a body that falls in gives, 0.4 to 8 mm, xi = 0.1 (his figure 4, a drop), gamma = 1;
- bubbling: what a body moving under the surface drags along, 1 to 15 mm, xi = 0 (deep), gamma = 1.
Each bank is written twice: for water, and for a viscous liquid (glycerol at 20 C), whose bubbles die faster.
The damping constant (1/Q) of a bubble at resonance is the sum of a thermal, a radiation and a viscous part
(Devin 1959, JASA 31:1654, eq. 84); the viscous one (eq. 83, p. 1663) is
    delta_vis = 8 pi mu f / (3 k p)      (Devin's (alpha/g)^1/2, 1.03 to 1.05 at 1 mm, left out)
negligible in water (0.0002 at 1 mm against a total near 0.04) and the largest in glycerol (0.24). A damping
constant is kept when a sound is played at another pitch (its decay rate goes with its frequency), so the viscous
bank keeps the radii and pitches of water's, with van den Doel's damping in water plus pi f delta_vis of the
viscous liquid at the frequency the bubble rings at there: d = d_water + pi f_water delta_vis(f_liquid). Its
thermal and radiation parts stay water's (by Devin's eqs. 54 and 78 within 10 % in glycerol).
A third time, hot: water's radii and pitches dying twice as fast as water's (a Q of 14.5 at 1 mm against the bank's
29), for the bubbles of air at a melt's own temperature, whose thermal damping grows with the hot air's diffusivity
(Devin eq. 54): by it a bubble of 1 mm has a Q of 16.6 in solder at 473 K, 15.7 in Al-Si at 900 K and 11 in iron
at 1811 K. The water plugin rings the bank nearest in Q (sounds.odin: bubble_sound).

It prints the entries of each .sound_set (sound, weight, gain) as JSON for sound_set.set.
"""

import json
import math
import os
import struct
import sys

RATE = 48000
GAMMA_AIR = 1.4029   # Cramer 1993, p. 3: dry air at STP
PRESSURE = 101325.0  # Pa
DENSITY = 998.2      # kg/m3, water at 20 C (water.WATER_SOUND)
RADII = 16           # entries of a .sound_set (asset.SOUND_SET_CAPACITY)
QUIET = 1e-3         # a bubble ends 60 dB down
PEAK = 0.9

# The viscous liquid of the second banks: glycerol at 20 C, Cheng 2008 (Ind. Eng. Chem. Res. 47:3285) eq. 22
# and eq. 24 as plugins/fluid_media fits them (fluid_medium.records).
VISCOUS = {"name": "viscous", "mu": 1.419, "rho": 1263.9}
# The hot banks: water's damping times this (sounds.odin BUBBLES_HOT_DAMPING).
HOT = {"name": "hot", "times": 2.0}

BANKS = {
    "splash": {"rmin": 0.4e-3, "rmax": 8e-3, "xi": 0.1, "gamma": 1.0},
    "bubbling": {"rmin": 1e-3, "rmax": 15e-3, "xi": 0.0, "gamma": 1.0},
}


def minnaert(r, k=GAMMA_AIR, p=PRESSURE, rho=DENSITY):
    """Hz: Minnaert eq. 3."""
    return math.sqrt(3 * k * p / rho) / (2 * math.pi * r)


def damping(r):
    """1/s: van den Doel eq. 3."""
    return 0.13 / r + 0.0072 * r ** -1.5


def viscous_damping(r, liquid):
    """1/s: what a liquid's viscosity adds to the decay of a bubble written in water (Devin eq. 83), or of the hot
    banks what their gas adds: water's damping again times their factor less one."""
    if liquid is None:
        return 0.0
    if "times" in liquid:
        return (liquid["times"] - 1) * damping(r)
    delta = 8 * math.pi * liquid["mu"] * minnaert(r, rho=liquid["rho"]) / (3 * GAMMA_AIR * PRESSURE)
    return math.pi * minnaert(r) * delta


def bubble(r, xi, liquid=None):
    """The samples of one bubble of radius r, its peak PEAK."""
    f0, d = minnaert(r), damping(r) + viscous_damping(r, liquid)
    sigma = xi * d
    frames = int(math.ceil(-math.log(QUIET) / d * RATE))
    out = []
    for n in range(frames):
        t = n / RATE
        phase = 2 * math.pi * f0 * (t + 0.5 * sigma * t * t)  # the integral of f0 (1 + sigma t)
        out.append(math.sin(phase) * math.exp(-d * t))
    peak = max(abs(s) for s in out) or 1
    return [PEAK * s / peak for s in out]


def write_wav(path, samples):
    data = b"".join(struct.pack("<h", max(-32767, min(32767, round(s * 32767)))) for s in samples)
    with open(path, "wb") as f:
        f.write(b"RIFF" + struct.pack("<I", 36 + len(data)) + b"WAVE")
        f.write(b"fmt " + struct.pack("<IHHIIHH", 16, 1, 1, RATE, RATE * 2, 2, 16))
        f.write(b"data" + struct.pack("<I", len(data)) + data)


def radii(bank):
    return [bank["rmin"] * (bank["rmax"] / bank["rmin"]) ** (k / (RADII - 1)) for k in range(RADII)]


def main():
    folder = sys.argv[1]
    os.makedirs(folder, exist_ok=True)
    sets = {}
    for liquid in (None, VISCOUS, HOT):
        for bank_name, bank in BANKS.items():
            name = bank_name if liquid is None else f"{bank_name}_{liquid['name']}"
            rs = radii(bank)
            entries = []
            for k, r in enumerate(rs):
                file = f"{name}_{k:02d}.wav"
                write_wav(os.path.join(folder, file), bubble(r, bank["xi"], liquid))
                entries.append({
                    "file": file, "radius_mm": round(r * 1e3, 4), "hz": round(minnaert(r), 1),
                    "damping": round(damping(r) + viscous_damping(r, liquid), 2),
                    "weight": round((rs[0] / r) ** bank["gamma"], 6), "gain": round((r / rs[-1]) ** 1.5, 6),
                })
            sets[name] = entries
    json.dump(sets, sys.stdout, indent=1)


if __name__ == "__main__":
    main()
