"""The fits of fluid_medium.records, from the NIST Chemistry WebBook (SRD 69).

    python plugins/fluid_media/fits/fit_media.py <cache folder>

Downloads (once, into the cache folder) the NIST tables each medium is fitted to, fits the models
of plugins/fluid_media/runtime/properties.odin, prints the largest error of each against its points,
and writes:

- <cache>/rows.json: the rows for `mirai records write plugins/fluid_media/fluid_medium rows.json`
  (run from demo/), with the columns in fluid_medium.columns.json (`mirai records create`);
- plugins/fluid_media/runtime/media_data_test.odin: the same rows and the NIST points the tests
  hold them to.

Needs numpy and scipy. The NIST tables stay in the cache, not in git.
"""

import json
import os
import sys
import time
import urllib.request

import numpy as np
from scipy.optimize import least_squares

R = 8.314462618  # J/(mol K), CODATA 2018
ATM = 101325.0
HERE = os.path.dirname(os.path.abspath(__file__))
TEST_OUT = os.path.join(HERE, "..", "runtime", "media_data_test.odin")
NIST = ("https://webbook.nist.gov/cgi/fluid.cgi?Action=Data&Wide=on&Digits=6&RefState=DEF&TUnit=K"
        "&PUnit=MPa&DUnit=kg%2Fm3&HUnit=kJ%2Fkg&WUnit=m%2Fs&VisUnit=Pa*s&STUnit=N%2Fm&")
SOURCE_NIST = "NIST Chemistry WebBook SRD 69 (Lemmon, McLinden, Friend), fitted 2026-12-03"

TABLES = {
    "water_isobar": "ID=C7732185&Type=IsoBar&P=0.101325&THigh=370&TLow=275&TInc=5",
    "water_satp": "ID=C7732185&Type=SatP&PLow=0.001&PHigh=0.1&PInc=0.005",
    "co2_isobar": "ID=C124389&Type=IsoBar&P=0.101325&THigh=400&TLow=220&TInc=10",
    "co2_iso300": "ID=C124389&Type=IsoTherm&T=300&PLow=0.101325&PHigh=0.5&PInc=0.101325",
    "sf6_isobar": "ID=C2551624&Type=IsoBar&P=0.101325&THigh=400&TLow=230&TInc=10",
    "sf6_iso300": "ID=C2551624&Type=IsoTherm&T=300&PLow=0.101325&PHigh=0.5&PInc=0.101325",
    "argon_isobar": "ID=C7440371&Type=IsoBar&P=0.101325&THigh=400&TLow=100&TInc=10",
    "n2_isobar": "ID=C7727379&Type=IsoBar&P=0.101325&THigh=400&TLow=200&TInc=10",
    "o2_isobar": "ID=C7782447&Type=IsoBar&P=0.101325&THigh=400&TLow=200&TInc=10",
}

# The refractive index of a gas at 589.3 nm (the sodium D line), 0 C and 101.325 kPa: the CRC Handbook's table
# "Index of refraction of gases" (97th ed.), which has no SF6. SF6's is He et al. 2021 (Atmos. Chem. Phys.
# 21:14927) eq. 8, (n - 1) 1e8 = 18997.7 + 8.27663e14 / (1.56833e10 - nu^2), nu in 1/cm, for 288.15 K, taken
# to 273.15 K as an ideal gas. One value is taken for the three channels (declared): between 450 and 650 nm n - 1
# changes 1.25 % in SF6 (eq. 8), about 1.3 % in air and 2 % in CO2 (the CRC table's 436 to 671 nm rows).
CRC_GASES = "n at 589.3 nm, 0 C, 101.325 kPa: CRC Handbook 97th ed., Index of refraction of gases"


def sf6_index(nanometres=589.3, kelvin=273.15):
    nu = 1e7 / nanometres
    return 1 + (18997.7 + 8.27663e14 / (1.56833e10 - nu * nu)) * 1e-8 * 288.15 / kelvin


# The sound a gas takes (attenuation_model Relaxing). The classical part takes its Prandtl number and heat
# capacity Cv/R from the NIST tables at 300 K, times the ratio of the absorption measured at low frequency to
# the classical one (Herzfeld & Litovitz 1959, table 49-2: N2 1.3, 1.4 and 1.24, their mean; O2 1.19), which is
# their rotational relaxation; a monatomic gas has none (O2's other value in that table, Thaler's 3.6 at 30 C, is
# left out as the odd one). The heat capacity Cv/R of NIST at 300 K also gives the low-frequency gamma_0 = 1 + 1/cv
# of the relaxation, while the speed of sound takes the gamma fitted to NIST's speeds (CO2: Cv/R 3.490 against the
# 3.60 its fitted 1.2778 implies): the relaxing heat capacity differs by about 10 % between the two, the peak
# absorption by about 7 to 10 % (declared). CO2's rotation relaxes in Z_R = 2.5 collisions at 300 K
# (Lambert 1977, Vibrational and Rotational Relaxation in Gases, table 5.3, p. 123, read from the page), its
# collisions 6.91 a ns at 273 K and 1 atm (table 1.1, p. 2), going as p / sqrt(T): tau_rot = 0.38 ns at 300 K, so
# far above the audio bands that what it takes goes as w^2, as the classical part does; the ratio of the two at
# 300 K (co2_rotation_ratio, by the same Kneser model with its rotational heat capacity R relaxing) is its
# classical ratio. SF6's rotation is Wu, Li, Liu & Ubachs 2020 (J. Fluid Mech. 901:A23, from Rayleigh-Brillouin
# scattering at 298 K): a bulk viscosity of 0.62 times the shear one, added to the 4/3 mu of the classical part.
# The vibrational relaxation (Kneser) of the heat capacity above that of
# translation and rotation, C_inf = 5/2 R (linear molecules) or 3 R (SF6, H&L table 54-3):
# - CO2: tau = 6.61 us at 23 C and 1 atm (Angona 1954, dried 48 h over P2O5; H&L table 52-1), going with
#   temperature as ln tau = 82.8 T^(-1/3) + const, the line of the shock-tube and impact-tube measurements
#   (H&L p. 247);
# - SF6: the frequency per atmosphere at which its absorption per wavelength peaks, as heard by Beste 1970
#   (Acustica 23:121, table IV, -20 to 20 C) and by Haebel 1968 refitted in Beste's table V (11 to 215 C); each
#   turned into the tau whose peak, by the model here, falls there, and fitted to ln tau = a T^(-1/3) + b. The
#   tau of dispersion (Hodkinson & North 1968, O'Connor 1954: 0.64 and 0.59 us near 20 C) puts the peak about
#   11 % too high; Holmes & Stott's 0.744 us at 20 C (J. Phys. D 1:1331, table 5) is checked against it,
#   though theirs falls more slowly with temperature (0.561 us at 145 C).
#   Water vapor relaxes SF6 10.8 times faster than SF6 itself: Steinfeld, Burak, Sutton & Nowak 1970 (J. Chem.
#   Phys. 52:5421, table V, infrared double resonance at 300 K) give p tau 11.3 us torr for SF6 infinitely dilute
#   in H2O against 122 in pure SF6, and 1/tau = (1 - x)/tau_SF6 + x/tau_H2O. Their absolute times are 3-4 times
#   below the ultrasonic ones (Breshears & Blair 1973), so their ratio is taken on the tau here, at the dry
#   gas's Landau-Teller slope: c7 = (122/11.3 - 1)/tau.
# N2 and O2 relax their vibration only with water vapor about (ISO 9613-1): dry and pure, far below the audio
# bands. N2's collisions with the vapor relax it at k30 = 5.406e6 exp(-25.3 T^(-1/3)) per atm and second and unit
# mole fraction (Zuckerwar & Meredith 1982, J. Acoust. Soc. Am. 71:67, eq. 11, the slope at high humidity, which
# their eq. 10 holds for the ranges of the ANSI standard; the low-humidity slope, 1.16e5, overlaps it at room
# temperature); what relaxes is its vibrational heat capacity, Einstein's at the 3352 K of ISO 9613-1, 0.00175 R
# at 300 K (NIST's Cv/R less 5/2 is 0.0039, its real gas). O2's is Henderson, Clark & Lintz 1965 (J. Acoust.
# Soc. Am. 37:457, p. 460 and table I, read from the images; Monk 1969 eq. 11 quotes it): its peak at
# (f/p)m = 1/(2 pi tau p) = 7 + 183 h + 132 h^2 Hz/atm, h the vapor's mole fraction times 1e3, their weighted
# least squares over their data and Harris's and the Knoetzels', all at about 25 C (unweighted: 18 + 177 h +
# 132 h^2; Tuesday & Boudart's own: 34.4 h + 112 h^2). Their points reach h of about 6.5 (fig. 4): held past
# it and at every temperature; what relaxes is Einstein's Cv at ISO 9613-1's 2239.1 K, 0.0320 R at 300 K.
# The classical part (c0) is the ratio times 4/3 + 1/(Cv Pr), multiplying the viscosity.
# Water vapor speeds CO2's relaxation: Pielemeier, Saxton & Telfair 1940 (J. Chem. Phys. 8:106, abstract, read from
# the page) found its absorption per wavelength peaking at fm = 60 + 8e4 h kc/s, h the fraction of water vapor, at
# about 28 C and one atmosphere. The vapor adds to the rate of the collisions that relax it, so 1/tau grows by the
# same 8e7 h Hz over the peak of the dry gas here: tau = tau_dry / (1 + v h), v = 8e7 Hz / fm_dry, so the
# vapor's rate (attenuation[7]) is v / tau_dry, with the dry gas's Landau-Teller slope. Their 60 kc/s is their own extrapolation to dry CO2 (H&L p. 247); the dry peak here is the row's
# own, 33.8 kHz at 28 C from Angona's tau and the Landau-Teller line, which disagrees with it (declared). So the
# slope of 1/tau in the mole fraction of vapor is H&L's 3.8e8 /s (p. 249, from Pielemeier) but the dry rate is
# lower than their 2.7e5 /s: 0.1 % of vapor shortens tau 3.4 times here, where Pielemeier (p. 110) found it halves.
# The other gases have no such measurement: humidity leaves them as they are.
PIELEMEIER_T = 28 + 273.15
PIELEMEIER_SLOPE = 8e7  # Hz of the peak per unit fraction of water vapor
HL_TABLE_49_2 = "Herzfeld & Litovitz 1959 table 49-2"
ZUCKERWAR_A, ZUCKERWAR_B = 5.406e6, 25.3  # k30 = A exp(-B T^(-1/3)), 1/(atm s) per unit mole fraction
ISO_THETA_N2, ISO_THETA_O2 = 3352.0, 2239.1  # K, the vibrations of N2 and O2 in ISO 9613-1
RELAXING_KELVIN = 293.15  # the rates of a Relaxing row are given at it (properties.odin)
HENDERSON_O2 = (7, 183, 132)  # (f/p)m Hz/atm = 7 + 183 h + 132 h^2, h = 1e3 x (Henderson et al. 1965 table I)


def einstein(theta, T):
    """The heat capacity / R of one vibration of characteristic temperature theta at T."""
    x = theta / T
    return x * x * np.exp(x) / (np.exp(x) - 1) ** 2
BESTE = [(-20, 5.87e5), (0, 6.24e5), (20, 6.84e5),  # table IV: C, Hz/atm of the peak
         (11, 6.48e5), (52, 7.86e5), (93, 9.31e5), (131, 10.9e5), (170, 12.5e5), (215, 14.5e5)]  # table V
HOLMES_20C = 0.744e-6
STEINFELD_SF6, STEINFELD_H2O = 122.0, 11.3  # p tau, us torr, of SF6 among SF6 and infinitely dilute in H2O
WU_SF6_BULK = 0.62  # bulk over shear viscosity, rotation only, 298 K


def relaxing_peak(gamma, cv_r, c_inf, tau, M, T):
    """The frequency (Hz) at which a Relaxing gas's relaxation takes most per wavelength, by the model of
    properties.odin (Kneser, exactly), dry, at T and one atmosphere."""
    c = np.sqrt(gamma * R * T / M)
    f = np.logspace(2, 8, 60001)
    w = 2 * np.pi * f
    x = w * tau
    relaxing = cv_r - c_inf
    a = c_inf + relaxing / (1 + x * x)
    b = -relaxing * x / (1 + x * x)
    n = a * a + b * b
    g, h = 1 + a / n, -b / n
    gamma0 = 1 + 1 / cv_r
    d = g * g + h * h
    qr, qi = gamma0 * g / d, -gamma0 * h / d
    alpha = w / c * np.abs(qi) / (2 * np.sqrt((np.sqrt(qr * qr + qi * qi) + qr) / 2))
    return float(f[np.argmax(alpha * c / f)])


LAMBERT_CO2_ZR = 2.5            # table 5.3, 300 K
LAMBERT_CO2_COLLISIONS = 6.91e9  # 1/s at 273 K and 1 atm, table 1.1


def kneser_alpha(cv_r, c_inf, tau, w, c):
    """Np/m a relaxing heat capacity (cv_r at low frequency, c_inf above the relaxation, both / R) takes at w,
    exactly as properties.odin's Relaxing model."""
    x = w * tau
    relaxing = cv_r - c_inf
    a = c_inf + relaxing / (1 + x * x)
    b = -relaxing * x / (1 + x * x)
    n = a * a + b * b
    g, h = 1 + a / n, -b / n
    gamma0 = 1 + 1 / cv_r
    d = g * g + h * h
    qr, qi = gamma0 * g / d, -gamma0 * h / d
    return w / c * abs(qi) / (2 * np.sqrt((np.sqrt(qr * qr + qi * qi) + qr) / 2))


def co2_rotation_ratio(g, M):
    """CO2's absorption at audio frequencies over its classical part, its rotational relaxation added (Lambert)."""
    T, w = 300.0, 2 * np.pi * 1000
    tau = LAMBERT_CO2_ZR / (LAMBERT_CO2_COLLISIONS * np.sqrt(273.15 / T))
    rho, c = ATM * M / (R * T), np.sqrt(g["gamma"] * R * T / M)
    mu = sutherland(g["sutherland"], T)
    classical = w * w / (2 * rho * c ** 3) * (4 / 3 * mu + mu / (g["cv_r"] * g["prandtl"]))
    rotation = kneser_alpha(g["cv_r"], g["cv_r"] - 1, tau, w, c)
    print("  CO2 rotation: tau %.3f ns at 300 K, takes %.3f of the classical part" % (tau * 1e9, rotation / classical))
    return round(float(1 + rotation / classical), 4)


def sf6_relaxation(g, M, c_inf):
    T = np.array([t + 273.15 for t, _ in BESTE])
    tau = np.full(len(T), 1e-6)
    for _ in range(3):  # the peak goes as 1/tau
        tau *= [relaxing_peak(g["gamma"], g["cv_r"], c_inf, x, M, t) / f for x, t, (_, f) in zip(tau, T, BESTE)]
    a, b = np.polyfit(T ** (-1 / 3), np.log(tau), 1)
    tref = 20 + 273.15
    worst("SF6 relaxation time, Landau-Teller vs Beste's peaks", T, np.exp(a * T ** (-1 / 3) + b), tau)
    worst("SF6 relaxation time at 20 C, vs Holmes & Stott", [tref], np.exp(a * np.array([tref]) ** (-1 / 3) + b), HOLMES_20C)
    return float(np.exp(a * tref ** (-1 / 3) + b)), tref, float(a)


def sf6_rotation_ratio(g):
    """SF6's absorption at audio frequencies over its classical part, Wu's rotational bulk viscosity added."""
    return round(1 + WU_SF6_BULK / (4 / 3 + 1 / (g["cv_r"] * g["prandtl"])), 4)


# name, cache key, molar mass (kg/mol), isotherm, refractive index, its source, (classical ratio, C_inf/R,
# relaxation (tau s at 1 atm, its K, Landau-Teller slope) or None, the source of the sound it takes)
GASES = [
    ("carbon_dioxide", "co2", 0.0440095, "co2_iso300", 1.0004493, CRC_GASES,
     (1.0, 2.5, (6.61e-6, 296.15, 82.8), "Kneser relaxation: Angona 1954 and Landau-Teller of H&L 1959 p. 247-248")),
    ("sulfur_hexafluoride", "sf6", 0.1460554, "sf6_iso300", round(sf6_index(), 7),
     "n at 589.3 nm, 0 C, 101.325 kPa: He et al. 2021 eq. 8 (288.15 K) as an ideal gas",
     (1.0, 3.0, "beste", "Kneser relaxation: peaks of Beste 1970 tables IV and V, C_inf of H&L table 54-3")),
    ("argon", "argon", 0.039948, None, 1.000281, CRC_GASES, (1.0, 1.5, None, "monatomic: classical")),
    ("nitrogen", "n2", 0.0280134, None, 1.0002990, CRC_GASES, (1.313, 2.5, None, HL_TABLE_49_2)),  # + vapor
    ("oxygen", "o2", 0.0319988, None, 1.0002709, CRC_GASES, (1.19, 2.5, None, HL_TABLE_49_2)),
]


def fetch(cache):
    os.makedirs(cache, exist_ok=True)
    for name, query in TABLES.items():
        path = os.path.join(cache, name + ".tsv")
        if os.path.exists(path):
            continue
        request = urllib.request.Request(NIST + query, headers={"User-Agent": "mirai-fluid-media-fit"})
        with urllib.request.urlopen(request) as response, open(path, "wb") as out:
            out.write(response.read())
        time.sleep(1)


def load(cache, name, columns):
    lines = [l.rstrip("\n").split("\t") for l in open(os.path.join(cache, name + ".tsv")) if l.strip()]
    header = lines[0]
    rows = []
    for line in lines[1:]:
        try:
            rows.append([float(line[header.index(c)]) for c in columns])
        except ValueError:
            pass  # "undefined" at the critical point
    return np.array(rows)


def worst(label, at, got, want, unit="K"):
    e = (got - want) / want
    i = np.argmax(abs(e))
    print(f"  {label}: max {100 * abs(e[i]):.4f} % at {at[i]:.1f} {unit}")


def polynomial(T, c):
    x = (T - c[0]) / c[1]
    return sum(c[2 + i] * x ** i for i in range(6))


def leiden(b, T, p, M):
    B = b[0] + b[1] / T + b[2] / T ** 2
    return M * (2 * p / (R * T)) / (1 + np.sqrt(1 + 4 * B * p / (R * T)))


def sutherland(c, T):
    return c[0] * (T / c[1]) ** 1.5 * (c[1] + c[2]) / (T + c[2])


def pad(values, n):
    return (list(map(float, values)) + [0.0] * n)[:n]


def fit_water(cache):
    w = load(cache, "water_isobar", ["Temperature (K)", "Density (kg/m3)", "Viscosity (Pa*s)", "Sound Spd. (m/s)"])
    s = load(cache, "water_satp", ["Temperature (K)", "Density (l, kg/m3)", "Viscosity (l, Pa*s)",
                                   "Sound Spd. (l, m/s)", "Surf. Tension (l, N/m)"])
    T = np.concatenate([s[:1, 0], w[:, 0]])
    rho, mu, c = (np.concatenate([s[:1, i], w[:, i]]) for i in (1, 2, 3))
    print("water", T.min(), T.max())
    rho_c = [293.15, 100.0] + list(np.polyfit((T - 293.15) / 100, rho, 5)[::-1])
    worst("density, Polynomial", T, polynomial(T, rho_c), rho)
    vogel = least_squares(lambda p: (np.exp(p[0] + p[1] / (T - p[2])) - mu) / mu, [-10, 500, 150]).x
    worst("viscosity, Vogel", T, np.exp(vogel[0] + vogel[1] / (T - vogel[2])), mu)
    sound_c = [293.15, 100.0] + list(np.polyfit((T - 293.15) / 100, c, 5)[::-1])
    worst("sound, Polynomial", T, polynomial(T, sound_c), c)
    # Molar mass 18.015268 g/mol, that of IAPWS-95. IAPWS R1-76(2014): B = 235.8 mN/m, mu = 1.256, b = -0.625,
    # Tc = 647.096 K; checked, not fitted.
    sat = s[s[:, 0] <= 370]
    t = 1 - sat[:, 0] / 647.096
    worst("surface tension, IAPWS R1-76", sat[:, 0], 0.2358 * t ** 1.256 * (1 - 0.625 * t), sat[:, 4])
    row = dict(phase="Liquid", molar_mass=0.018015268, critical_temperature=647.096, valid=[273.16, 370],
               density_model="Polynomial", density=pad(rho_c, 8), viscosity_model="Vogel", viscosity=pad(vogel, 5),
               surface_tension_model="Critical_Power", surface_tension=[0.2358, 1.256, -0.625, 0],
               sound_model="Polynomial", sound=pad(sound_c, 8), attenuation_model="Francois_Garrison",
               attenuation=pad([0, 8, 0], 8), refractive_index=[1.331, 1.333, 1.337],
               absorption=[0.340, 0.0565, 0.00922], emissivity=[0, 0, 0],
               source="rho, mu, c: fits to IAPWS-95 (Wagner & Pruss 2002) and IAPWS 2008 viscosity at 1 atm via "
                      + SOURCE_NIST + "; sigma: IAPWS R1-76(2014); n (Hale & Querry 1973, table I, 25 C) and absorption (Pope & Fry "
                      "1997, table 3, 22 C): read from the papers; sound taken: Francois & Garrison 1982, fresh")
    checks = [(T_, ATM, r_, m_, c_, 0) for T_, r_, m_, c_ in w[::4]]
    checks += [(T_, ATM, 0, 0, 0, st) for T_, st in sat[::25, [0, 4]]]
    return row, checks


def fit_gas(cache, key, M, isotherm):
    d = load(cache, key + "_isobar", ["Temperature (K)", "Density (kg/m3)", "Viscosity (Pa*s)", "Sound Spd. (m/s)"])
    T, rho, mu, c = d.T
    print(key, T.min(), T.max())
    virial = least_squares(lambda b: (leiden(b, T, ATM, M) - rho) / rho, [0, 0, 0], x_scale=[1e-4, 1e-2, 1]).x
    worst("density, Virial (Leiden)", T, leiden(virial, T, ATM, M), rho)
    print("    B(300 K) = %.1f cm3/mol" % (1e6 * (virial[0] + virial[1] / 300 + virial[2] / 9e4)))
    suth = least_squares(lambda p: (sutherland([p[0], 273.15, p[1]], T) - mu) / mu, [1.5e-5, 200]).x
    suth = [suth[0], 273.15, suth[1]]
    worst("viscosity, Sutherland", T, sutherland(suth, T), mu)
    gamma = least_squares(lambda g: (np.sqrt(g[0] * R * T / M) - c) / c, [1.3]).x[0]
    worst("sound, Ideal_Gas (gamma %.4f)" % gamma, T, np.sqrt(gamma * R * T / M), c)
    heat = load(cache, key + "_isobar", ["Temperature (K)", "Cv (J/g*K)", "Cp (J/g*K)", "Viscosity (Pa*s)",
                                         "Therm. Cond. (W/m*K)"])
    at300 = heat[np.argmin(abs(heat[:, 0] - 300))]
    assert at300[0] == 300, at300
    prandtl = at300[2] * 1e3 * at300[3] / at300[4]
    cv_r = at300[1] * 1e3 * M / R
    print("    at 300 K: Prandtl %.4f, Cv/R %.4f" % (prandtl, cv_r))
    checks = [(T_, ATM, r_, m_, c_, 0) for T_, r_, m_, c_ in d[::4]]
    if isotherm:
        iso = load(cache, isotherm, ["Temperature (K)", "Pressure (MPa)", "Density (kg/m3)"])
        worst("density at 300 K, 1-5 atm", iso[:, 1] * 1e6, leiden(virial, iso[:, 0], iso[:, 1] * 1e6, M), iso[:, 2], "Pa")
        checks += [(T_, p * 1e6, r_, 0, 0, 0) for T_, p, r_ in iso]
    return dict(valid=[float(T.min()), float(T.max())], virial=virial, sutherland=suth, gamma=gamma,
                prandtl=float(prandtl), cv_r=float(cv_r)), checks


# Melts: the reference correlations of Assael et al., published coefficients, not fitted here. Density
# rho = c1 - c2 (T - Tref) (2006) or c1 - c2 T (2012); viscosity log10(eta / 1 mPa s) = -a1 + a2/T, which is
# DIPPR 101 with ln(eta / Pa s) = ln10 (-a1 - 3) + ln10 a2 / T. The checks are each paper's tables of
# recommended values (density to 4 digits, viscosity to 4: 2006 tables 3 and 6, 2012 table 3). Molar masses from
# IUPAC standard atomic weights and the eutectic mass fractions of the 2012 paper.
ASSAEL_2006 = "Assael et al. 2006, J. Phys. Chem. Ref. Data 35:285, eq. 1-2 and 19-20, tables 3 and 6"
ASSAEL_2012 = "Assael et al. 2012, J. Phys. Chem. Ref. Data 41:033103, eq. 1-2, tables 2, 3, 5"
MILLS_2006 = "sigma: Mills & Su 2006, Int. Mater. Rev. 51:329"
BLAIRS_2007 = "c: Blairs 2007, Int. Mater. Rev. 52:321"
# Surface tension, Mills & Su's adopted relation c = c_m - slope (T - T_m), mN/m (Al O-saturated, as in a crucible in
# air: 1050 - 0.25 dT for pure Al); sound, Blairs's c = A - B T, m/s, checked against his table 1 at the melting point.
MELT_SURFACE = {"aluminium": (875, 0.18, 933, MILLS_2006 + " table 2"), "iron": (1880, 0.41, 1811, MILLS_2006 + " table 9")}
MELT_SOUND = {"aluminium": (5122, 0.474, BLAIRS_2007 + " table 10", 933.47, 4690),
              "iron": (4876, 0.499, BLAIRS_2007 + " table 25", 1811, 3973)}
# The eutectics, from their own sources: (c_m, slope, T_m, source) and (A, B, source, T, c at T).
# - Pb-Bi: the NEA's LBE Handbook (No. 7268, 2015; pages as printed), eq. 2.27 (p. 69, Plevachuk 2008: within 3 %)
#   and eq. 2.41 (p. 86, Sobolev 2011: within 1 % of the three data sets).
# - Al-Si: Goicoechea, Garcia-Cordovilla, Louis & Pamies 1992 (J. Mater. Sci. 27:5247) eq. 5, sigma = 869 - 1.6 x
#   mJ/m2 at 973 K with x wt % Si: 849.8 at 12 %; their pure Al, 869, is Mills & Su's 875 - 0.18 (973 - 933) = 868,
#   so the alloy takes that slope (declared). Sound by Vegard's law in atomic fractions (which the NEA's handbook
#   calls a reasonable prediction for LBE, p. 86): Al of Blairs and Si of Hayashi, Yamada, Nabeshima & Nagata 2007
#   (Int. J. Thermophys. 28:83) at its melting point, 3900 m/s, held there (they measured 1723-1888 K, far over the alloy's
#   range: its quadratic is not extrapolated).
# - Sn-Pb: Pandey & Pandey 1985 (Phys. Chem. Liq. 14:253) table I (p. 256), the experimental surface tension and
#   sound they compare with (from the literature), at 673, 873 and 973 K, linear in X2 (lead: both fall as it grows)
#   between its rows at 0.2 and 0.3 to the eutectic's atomic fraction of lead, 0.261 (38.1 % by mass); fitted to a
#   line in T. X2 is read as an atomic fraction: the text calls X1 and X2 atomic concentrations (p. 255) and fig. 1's
#   axis is the mole fraction, though the table's footnote says the compositions are in wt % (the paper contradicts
#   itself; declared). Vegard's law in atomic fractions on Hayashi et al. 2007's lines (Pb 1990 - 0.286 T, Sn 2630 -
#   0.269 T) agrees with the atomic reading: at X2 0.60 and 673, 873, 973 K it gives 2058, 2002, 1974 m/s against
#   the table's 2080, 2030, 2005; read as wt % (an atomic fraction of 0.462) it would give 2148, 2093, 2065.
X_SI = (12 / 28.085) / (12 / 28.085 + 88 / 26.9815385)
X_PB_SOLDER = (38.1 / 207.2) / (38.1 / 207.2 + 61.9 / 118.710)
PANDEY_SN_PB = {673: ((501, 2315), (482, 2235)), 873: ((497, 2270), (478, 2190)), 973: ((495, 2250), (476, 2170))}
PANDEY = "Pandey & Pandey 1985, Phys. Chem. Liq. 14:253, table I (experimental), atomic fraction of Pb 0.261"


def pandey_solder():
    """sigma (mN/m) and c (m/s) of the eutectic at Pandey's temperatures, and the lines through them."""
    f = (X_PB_SOLDER - 0.2) / (0.3 - 0.2)
    T = np.array(sorted(PANDEY_SN_PB), float)
    sigma = np.array([PANDEY_SN_PB[t][0][0] + f * (PANDEY_SN_PB[t][1][0] - PANDEY_SN_PB[t][0][0]) for t in sorted(PANDEY_SN_PB)])
    c = np.array([PANDEY_SN_PB[t][0][1] + f * (PANDEY_SN_PB[t][1][1] - PANDEY_SN_PB[t][0][1]) for t in sorted(PANDEY_SN_PB)])
    return T, sigma, np.polyfit(T, sigma, 1), c, np.polyfit(T, c, 1)


def eutectic_properties():
    T, sigma, (s1, s0), c, (c1, c0) = pandey_solder()
    worst("tin_lead_eutectic surface tension, line vs Pandey", T, s0 + s1 * T, sigma)
    worst("tin_lead_eutectic sound, line vs Pandey", T, c0 + c1 * T, c)
    al_a, al_b = MELT_SOUND["aluminium"][:2]
    a = (1 - X_SI) * al_a + X_SI * 3900
    b = (1 - X_SI) * al_b
    surface = {"lead_bismuth_eutectic": (448.5 - 0.0799 * 400, 0.0799, 400, "sigma: NEA LBE Handbook 2015 eq. 2.27"),
               "aluminium_silicon_eutectic": (849.8, 0.18, 973, "sigma: Goicoechea et al. 1992 eq. 5 at 12 % Si, "
                                              "Mills & Su's slope of Al"),
               "tin_lead_eutectic": (s0 + s1 * 673, -s1, 673, "sigma: " + PANDEY)}
    sound = {"lead_bismuth_eutectic": (1855, 0.212, "c: NEA LBE Handbook 2015 eq. 2.41", 600, 1855 - 0.212 * 600),
             "aluminium_silicon_eutectic": (a, b, "c: Vegard (atomic fraction %.4f Si) of Blairs's Al and Hayashi et al. "
                                            "2007's Si at its melting point" % X_SI, 1000, a - b * 1000),
             "tin_lead_eutectic": (c0, -c1, "c: the same table", 873, float(c0 + c1 * 873))}
    # The sound checks of Pb-Bi (600 K) and Al-Si (1000 K) are each row's own formula: they check the row holds it,
    # not the source's data (the NEA's eq. 2.41 is its own fit; Al-Si has no measurement).
    return surface, sound
# The sound a liquid metal takes is mostly by its heat conduction (Herzfeld & Litovitz 1959, table 72-1: in mercury
# four times the viscous part). Its thermal conductivity kappa at the melting point, W/(m K) (Mills, Monaghan &
# Keene 1996, Int. Mater. Rev. 41:209: Al 91, Fe 33 tentatively), its heat capacity cp, J/(mol K) (NIST-JANAF 4th
# ed., Chase 1998: Al(l) 31.751, Fe(l) 46.024), and gamma - 1 = T a^2 c^2 / cp from the row's own density
# (expansion a) and sound speed, all at the melting point. No absorption of theirs was measured: the classical.
# Lead-bismuth eutectic: the NEA LBE Handbook 2015 (NEA No. 7268), eq. 2.91 (kappa = 3.284 + 1.617e-2 T
# - 2.305e-6 T^2 W/(m K), Sobolev 2011, printed p. 126) and eq. 2.51 (cp = 164.8 - 3.94e-2 T + 1.25e-5 T^2 - 4.56e5
# T^-2 J/(kg K), printed p. 98), both at its 400 K.
# Solder: Iida & Guthrie 2015 (The Thermophysical Properties of Metallic Liquids, vol. 2), tables 17.11 and 17.6,
# read from the pages, each element at its lowest liquid row: Sn kappa 30.0 W/(m K) at 232 C, cp 29.7 J/(mol K) at
# 232 C; Pb 15.4 at 327 C, 31.5 at 327 C; the eutectic their mean by atomic fraction (Neumann-Kopp for cp; for
# kappa an upper bound, as an alloy scatters its electrons more than either metal).
# Al-Si eutectic: Mills 2002 (Recommended Values of Thermophysical Properties for Selected Commercial Alloys), LM13
# (4032: Al with 12 Si, 0.9 Cu, 1.2 Mg, 0.8 Ni, 0.8 Fe), table 1 at 573 C, its liquidus: cp 1.19 J/(g K) by DSC,
# taken per mole of the row's Al-12Si; kappa 64 W/(m K) estimated from its laser-flash diffusivity as the liquid's
# (bracketed there).
SOLDER_X_SN = (61.9 / 118.710) / (61.9 / 118.710 + 38.1 / 207.2)
SOLDER_KAPPA = SOLDER_X_SN * 30.0 + (1 - SOLDER_X_SN) * 15.4
SOLDER_CP = SOLDER_X_SN * 29.7 + (1 - SOLDER_X_SN) * 31.5
ALSI_M = 1e-3 / (0.88 / 26.9815385 + 0.12 / 28.085)  # kg/mol, 12.0 % Si by mass, as the row (Assael 2012)
ALSI_KAPPA = 64.0
ALSI_CP = 1.19e3 * ALSI_M  # J/(mol K)
IIDA = "Iida & Guthrie 2015 vol. 2 t. 17.11/17.6"
JANAF = "NIST-JANAF 4th ed. (Chase 1998)"
LBE_M = 1e-3 / (0.445 / 207.2 + 0.555 / 208.98040)  # kg/mol, by mass fraction
LBE_KAPPA = 3.284 + 1.617e-2 * 400 - 2.305e-6 * 400 ** 2
LBE_CP = 164.8 - 3.94e-2 * 400 + 1.25e-5 * 400 ** 2 - 4.56e5 / 400 ** 2
MELT_HEAT = {"aluminium": (91, 31.751, "Mills et al. 1996 (Al 91 W/m K)", JANAF),
             "iron": (33, 46.024, "Mills et al. 1996 (Fe 33 W/m K)", JANAF),
             "lead_bismuth_eutectic": (LBE_KAPPA, LBE_CP * LBE_M, "kappa: NEA LBE Handbook 2015 eq. 2.91",
                                       "NEA LBE Handbook 2015 eq. 2.51"),
             "tin_lead_eutectic": (SOLDER_KAPPA, SOLDER_CP, "kappa, cp: " + IIDA + " (Sn, Pb by atoms)", ""),
             "aluminium_silicon_eutectic": (ALSI_KAPPA, ALSI_CP, "kappa, cp: Mills 2002 LM13 table 1", "")}

# What a melt radiates of a black body at 650, 550 and 450 nm, its normal spectral emissivity; being opaque it
# reflects the rest (Kirchhoff). From a measured emissivity, or as 1 - R at normal incidence from the optical
# constants by Fresnel's equations, R = ((n - 1)^2 + k^2) / ((n + 1)^2 + k^2) (Krishnan & Nordine eq. 1).
HC = 1239.84198  # eV nm: h c / e, exact in the SI of 2019
WAVELENGTHS = (650, 550, 450)
# Liquid mercury: Inagaki, Arakawa & Williams 1981 (Phys. Rev. B 23:5246), table II, (e1, e2) by photon energy in eV,
# read from the page; linear between its rows.
INAGAKI_HG = {1.6: (-29.11, 33.25), 1.8: (-25.94, 25.50), 2.0: (-22.87, 19.67), 2.2: (-19.94, 15.40),
              2.4: (-17.50, 12.19), 2.6: (-15.32, 9.701), 2.8: (-13.40, 7.809), 3.0: (-11.71, 6.354)}
# Liquid iron at its melting point: Watanabe, Susa, Fukuyama & Nagata 2003 (Int. J. Thermophys. 24:473), eq. 1
# with table I, visible region, liquid: e(l) = sum M_i l^i, l in nm, measured from 650 to 800 nm.
WATANABE_FE = (-3.045, 1.2973e-2, -1.62e-5, 6.6667e-9)
# Below 650 nm, which Watanabe does not reach: liquid iron at its melting point, Miller 1969 (Phil. Mag. 20:1115),
# fig. 5, read from the page (its points, error bars up to 1.3 in eps1 - 1): photon energy (eV) to eps1 - 1 and to
# sigma(w) = w eps2 / 4 pi (1e15 s^-1, esu); linear between them. His points start at 2.09 eV, so 650 nm (1.91 eV)
# stays Watanabe's. The solid's slope (TPRC vol. 7 table 97, ref. 52) agrees at 550 nm (0.401) but gives 0.440 at
# 450 nm, 7 % above the liquid's.
MILLER_FE_EPS1 = {2.09: -6.93, 2.25: -7.12, 2.61: -6.72, 2.99: -7.06, 3.31: -6.12}
MILLER_FE_SIGMA = {2.25: 5.48, 2.61: 5.83, 2.97: 5.39, 3.28: 5.00}
EV_RAD = 1.519267447e15  # rad/s of a photon of 1 eV: e / hbar


def iron_emissivity():
    """Liquid iron at 650, 550 and 450 nm: Watanabe at 650 nm, Miller's dielectric function below."""
    def at(points, E):
        k = sorted(points)
        return float(np.interp(E, k, [points[x] for x in k]))
    out = [round(sum(c * 650.0 ** i for i, c in enumerate(WATANABE_FE)), 4)]
    for l in WAVELENGTHS[1:]:
        E = HC / l
        e1, e2 = 1 + at(MILLER_FE_EPS1, E), 4 * np.pi * at(MILLER_FE_SIGMA, E) * 1e15 / (E * EV_RAD)
        m = np.hypot(e1, e2)
        out.append(round(1 - reflectance(np.sqrt((m + e1) / 2), np.sqrt((m - e1) / 2)), 4))
    return out
# Liquid aluminium at 1550 K: Krishnan & Nordine 1993 (Phys. Rev. B 47:11780), fig. 5, the mean of their points
# within 25 nm of each wavelength, read from the page (they scatter by 0.01). Above the solid's 1 - R (Palik's
# Handbook vol. I, Smith, Shiles & Inokuti: 0.088, 0.079, 0.076), as a melt conducts worse.
KRISHNAN_AL = (0.10, 0.10, 0.09)
# Liquid tin at 261 C: Petrakian et al. 1980 (Phys. Rev. B 21:3043) table II, n and k by photon energy (eV), read
# from the page; linear between its rows (their n and k are of their Drude best fit; the rows at 2.48 and 2.58 eV are
# left out, as no wavelength here falls between 2.30 and 2.70 eV).
PETRAKIAN_SN = {1.84: (2.30, 6.24), 1.98: (1.97, 6.14), 2.14: (1.76, 5.79), 2.30: (1.59, 5.47),
                2.70: (1.20, 4.68), 2.82: (1.09, 4.54)}
# Liquid lead at 567 C: Hodgson 1961 (Phil. Mag. 6:509), the Drude (free-electron) model of his eqs. 2-4 (p. 510)
# with the parameters of his table (p. 515: N0 4.68, tau 2.30e-16 s, sigma0/c 26.8e4 cm-1 optical); his text says
# the 567 C points agree with it as the 786 C ones of fig. 4 (p. 514) do with theirs:
# eps = 1 - 4 pi sigma0 tau / (1 + w^2 tau^2) + i 4 pi sigma0 / (w (1 + w^2 tau^2)), Gaussian units.
HODGSON_PB = (26.8e4, 2.30e-16)
# Liquid bismuth at 505 C: Hodgson 1962 (Phil. Mag. 7:229) fig. 4, his points of -eps and sigma/c (1e4 cm-1) by
# log10 of the wave number (cm-1), read from the page (the -eps axis by his Drude curve, N0 5.30, tau
# 1.63e-16 s, sigma0/c 20.6e4); his points fall under the curve toward the ultraviolet, so the points are used.
HODGSON_BI = {4.12: (10.16, 17.7), 4.24: (9.27, 16.25), 4.36: (7.01, 14.26), 4.43: (5.38, 12.84)}
# Liquid silicon: Kawamura, Fukuyama, Hibiya et al. 2005 (Meas. Sci. Technol. 16:386), fig. 10, the mean over 1553 to
# 1797 K: 0.229 at 650 nm and 0.230 at 550 (0.228 at 633 in fig. 9); measured from 550 nm only. At 450 nm, Kawamura's
# 550 nm level times the spectral shape of Jellison & Lowndes 1987 (Appl. Phys. Lett. 51:352): 1 - R at normal
# incidence of their third-order polynomials in photon energy (eV) for n and k (table II, p. 353), fitted to their
# time-resolved ellipsometry of table I (457.9 to 632.8 nm): 0.289 at 450 nm, 0.302 at 550, 0.298 at 650.
JELLISON_SI_N = (2.53, 3.46, -1.957, 0.2607)
JELLISON_SI_K = (11.54, -6.78, 2.427, -0.3082)
EV_NM = 1239.84198  # h c / e, eV nm (CODATA 2018)


def jellison_si(nm):
    """Normal spectral emissivity of liquid silicon at nm by Jellison & Lowndes 1987 table II."""
    e = EV_NM / nm
    n = sum(c * e ** i for i, c in enumerate(JELLISON_SI_N))
    k = sum(c * e ** i for i, c in enumerate(JELLISON_SI_K))
    return 1 - reflectance(n, k)


def kawamura_si():
    return (0.229, 0.230, round(0.230 * jellison_si(450) / jellison_si(550), 4))
# A eutectic radiates the mean of its elements by atomic fraction (declared, an analogy: Comins 1972, Phil. Mag.
# 25:817, found the effective valency of liquid Cu-Sn linear in the atomic fraction, which by Drude does not make the
# emissivity linear in it; each element is measured at its own temperature).
EUTECTIC_ATOMS = {"tin_lead_eutectic": (("tin", (61.9 / 118.710) / (61.9 / 118.710 + 38.1 / 207.2)), ("lead", None)),
                  "lead_bismuth_eutectic": (("bismuth", (55.5 / 208.98040) / (55.5 / 208.98040 + 44.5 / 207.2)), ("lead", None)),
                  "aluminium_silicon_eutectic": (("silicon", X_SI), ("aluminium", None))}


def reflectance(n, k):
    return ((n - 1) ** 2 + k * k) / ((n + 1) ** 2 + k * k)


def emissivity_of(e1, e2):
    m = np.hypot(e1, e2)
    return 1 - reflectance(np.sqrt((m + e1) / 2), np.sqrt((m - e1) / 2))


def between(table, x):
    lo = max(e for e in table if e <= x)
    hi = min(e for e in table if e > x)
    f = (x - lo) / (hi - lo)
    return [a + f * (b - a) for a, b in zip(table[lo], table[hi])]


def element_emissivity():
    """The emissivity of the liquid elements the eutectics are made of, at 650, 550 and 450 nm."""
    c = 2.99792458e10
    out = {"aluminium": list(KRISHNAN_AL), "silicon": list(kawamura_si()), "tin": [], "lead": [], "bismuth": []}
    for nm in WAVELENGTHS:
        out["tin"].append(1 - reflectance(*between(PETRAKIAN_SN, HC / nm)))
        s0, tau = HODGSON_PB
        w = 2 * np.pi * c * 1e7 / nm
        d = 1 + (w * tau) ** 2
        out["lead"].append(emissivity_of(1 - 4 * np.pi * s0 * c * tau / d, 4 * np.pi * s0 * c / (w * d)))
        neg, sigma = between(HODGSON_BI, np.log10(1e7 / nm))
        out["bismuth"].append(emissivity_of(-neg, 2 * sigma * 1e4 / (1e7 / nm)))
    for name, e in out.items():
        print("  liquid %s emissivity at 650, 550, 450 nm: %s" % (name, ", ".join("%.4f" % v for v in e)))
    return out


def mercury_emissivity():
    out = []
    for nm in WAVELENGTHS:
        E = HC / nm
        lo = max(e for e in INAGAKI_HG if e <= E)
        hi = min(e for e in INAGAKI_HG if e > E)
        f = (E - lo) / (hi - lo)
        e1, e2 = (INAGAKI_HG[lo][i] + f * (INAGAKI_HG[hi][i] - INAGAKI_HG[lo][i]) for i in (0, 1))
        m = np.hypot(e1, e2)
        out.append(round(1 - reflectance(np.sqrt((m + e1) / 2), np.sqrt((m - e1) / 2)), 4))
    return out


def melt_emissivity():
    """The emissivity of each melt with a source and the text that cites it."""
    return {
        "mercury": (mercury_emissivity(), "emissivity: 1 - R at normal incidence from the dielectric function of "
                    "Inagaki, Arakawa & Williams 1981, Phys. Rev. B 23:5246, table II (R 0.78)"),
        "iron": (iron_emissivity(), "emissivity: Watanabe et al. 2003, Int. J. Thermophys. 24:473, eq. 1, table I, "
                 "liquid at melting, 650 nm; 550 and 450 nm: eps of the liquid, Miller 1969, Phil. Mag. "
                 "20:1115, fig. 5"),
        "aluminium": (list(KRISHNAN_AL), "emissivity: Krishnan & Nordine 1993, Phys. Rev. B 47:11780, fig. 5, liquid "
                      "at 1550 K"),
        **eutectic_emissivity(),
    }


def eutectic_emissivity():
    elements = element_emissivity()
    cited = {"tin": "Petrakian et al. 1980 table II", "lead": "Hodgson 1961 (Drude, table p. 515)",
             "bismuth": "Hodgson 1962 fig. 4",
             "silicon": "Kawamura 2005 fig. 10 and Jellison 1987",
             "aluminium": "Krishnan 1993 fig. 5"}
    out = {}
    for name, ((first, x), (second, _)) in EUTECTIC_ATOMS.items():
        e = [round(x * a + (1 - x) * b, 4) for a, b in zip(elements[first], elements[second])]
        out[name] = (e, "emissivity: mean by atoms (%.3f %s) of liquid %s (%s) and %s (%s), declared"
                     % (x, first, first, cited[first], second, cited[second]))
    return out


def thermal_term(T, rho, drho_dT, c, cp_mol, M, kappa):
    """gamma - 1 and kappa/cp (kg/(m s)) at T, from the density, its slope, the sound speed and cp."""
    cp = cp_mol / M
    a = -drho_dT / rho
    return T * a * a * c * c / cp, kappa / cp


def molar_mass(fractions):
    return 1e-3 / sum(w / M for w, M in fractions)


MELTS = [
    # name, M (kg/mol), valid (K), density (c0, slope, Tref), viscosity (a1, a2), source, checks (T, rho, eta mPa s)
    ("aluminium", 0.0269815385, [933.47, 1190], (2377.23, -0.311, 933.47), (0.7324, 803.49),
     ASSAEL_2006 + ": density 0.65 %, viscosity 13.7 % (2 sigma)",
     [(950, 2372, 1.298), (1000, 2357, 1.178), (1100, 2325, 0.996), (1175, 2302, 0.894)]),
    ("iron", 0.055845, [1811, 2480], (7034.96, -0.926, 1811.0), (0.7209, 2694.95),
     ASSAEL_2006 + ": density 0.77 %, viscosity 5.7 % (2 sigma)",
     [(1850, 6999, 5.443), (2000, 6860, 4.232), (2200, 6675, 3.192), (2450, 6443, 2.394)]),
    ("aluminium_silicon_eutectic", molar_mass([(0.88, 26.9815385), (0.12, 28.085)]), [860, 1275],
     (2603, -0.241, 0), (0.8022, 658.34), ASSAEL_2012 + ", 12.0 % Si by mass: density 2.0 %, viscosity 7.7 %",
     [(1000, 2362, 0.718), (1100, 2338, 0.626), (1200, 2314, 0.558)]),
    ("lead_bismuth_eutectic", molar_mass([(0.445, 207.2), (0.555, 208.98040)]), [400, 1185],
     (10922, -1.096, 0), (0.3173, 346.95), ASSAEL_2012 + ", 55.5 % Bi by mass: density 2.9 %, viscosity 14.2 %",
     [(400, 10484, 3.549), (600, 10264, 1.824), (900, 9936, 1.170)]),
    ("tin_lead_eutectic", molar_mass([(0.381, 207.2), (0.619, 118.710)]), [450, 975],
     (8472, -0.810, 0), (0.2266, 280.69), ASSAEL_2012 + ", 61.9 % Sn by mass (solder): density 0.4 %, viscosity 12.4 %",
     [(500, 8067, 2.162), (700, 7905, 1.494), (900, 7743, 1.217)]),
]


def melt_rows():
    rows, checks = [], {}
    ln10 = np.log(10)
    emitting = melt_emissivity()
    eutectic_surface, eutectic_sound = eutectic_properties()
    for name, M, valid, (c0, slope, tref), (a1, a2), source, table in MELTS:
        surface = MELT_SURFACE.get(name) or eutectic_surface.get(name)
        sound = MELT_SOUND.get(name) or eutectic_sound.get(name)
        cited = source
        sigma_model, sigma = "None", [0, 0, 0, 0]
        if surface:
            sigma_model, sigma = "Linear", [surface[0] * 1e-3, -surface[1] * 1e-3, surface[2], 0]
            cited += "; " + surface[3]
        sound_model, sound_c = "Constant", [0.0] * 8
        attenuation = [1.0] + [0.0] * 7
        if sound:
            sound_model, sound_c = "Polynomial", pad([0, 1, sound[0], -sound[1]], 8)
            cited += "; " + sound[2]
        if name in MELT_HEAT:
            kappa, cp_mol, kappa_source, cp_source = MELT_HEAT[name]
            Tm = valid[0]
            gamma1, kcp = thermal_term(Tm, c0 + slope * (Tm - tref), slope, sound[0] - sound[1] * Tm, cp_mol, M, kappa)
            print(f"  {name} at its melting point: gamma - 1 = {gamma1:.4f}, kappa/cp = {kcp:.5f} kg/(m s)")
            attenuation = pad([1.0, gamma1, kcp], 8)
            cited += "; sound: classical, " + kappa_source + (", cp " + cp_source if cp_source else "")
        rows.append(dict(name=name, values=dict(
            phase="Melt", molar_mass=M, critical_temperature=0, valid=valid, density_model="Linear",
            density=pad([c0, slope, tref], 8), viscosity_model="Exponential",
            viscosity=pad([ln10 * (-a1 - 3), ln10 * a2], 5), surface_tension_model=sigma_model,
            surface_tension=sigma, sound_model=sound_model, sound=sound_c, attenuation_model="Classical",
            attenuation=attenuation, refractive_index=[1, 1, 1],
            absorption=[0, 0, 0], emissivity=emitting.get(name, ([0, 0, 0],))[0],
            source=cited + "; " + emitting[name][1])))
        checks[name] = [(T, ATM, rho, eta * 1e-3, 0, 0) for T, rho, eta in table]
        if sound:
            checks[name].append((sound[3], ATM, 0, 0, sound[4], 0))
            print(f"  {name} sound at {sound[3]} K: {sound[0] - sound[1] * sound[3]:.0f} m/s, its source {sound[4]:.0f}")
        if name == "tin_lead_eutectic":
            Tp, sp, _, cp_, _ = pandey_solder()
            checks[name] += [(T_, ATM, 0, 0, c_, s_ * 1e-3) for T_, s_, c_ in zip(Tp, sp, cp_)]
        T = np.array([t[0] for t in table], float)
        worst(name + " density vs its table", T, c0 + slope * (T - tref), np.array([t[1] for t in table], float))
        worst(name + " viscosity vs its table", T, 10 ** (-a1 + a2 / T), np.array([t[2] for t in table], float))
    return rows, checks


# Mercury: Vargaftik's handbook (1975 English edition), density at saturation (table of p. 141) and viscosity
# (transfer coefficients, p. 152), read from the page images; surface tension Mills & Su 2006 (Keene's
# relation A); sound Blairs 2007 table 31 (whose c = 1559.1 - 0.483 T gives 1446 m/s at the melting point against
# his own table 1's 1466: the paper's inconsistency, kept).
MERCURY_DENSITY = [(0, 13595.03), (20, 13545.83), (40, 13496.89), (60, 13448.19), (80, 13399.71), (100, 13351.42),
                   (150, 13231.37), (200, 13111.97), (250, 12992.82), (300, 12873.5), (330, 12801.6)]
MERCURY_VISCOSITY = [(-38.87, 2.055), (-20, 1.847), (0, 1.687), (20, 1.556), (40, 1.457), (60, 1.372), (80, 1.301),
                     (100, 1.241), (140, 1.144), (200, 1.039), (250, 0.975), (300, 0.926)]


# Its sound taken: the classical with heat conduction at 300 K, kappa 7.9 W/(m K) at 27 C (Nakamura et al., Mills
# et al. 1996 table 14; Vargaftik's p. 152 gives about 8.5 there, 8 % more) and cp 27.963 J/(mol K) (JANAF Hg(cr,l)
# at 300 K), times 1.2, the absorption measured over the classical (H&L 1959 table 73-1, at 300 K: 6.1e-17 s2/cm and
# the ratio 1.2 printed; the classical split as 1.0 viscous and 4.1 thermal in table 72-1, which gives no
# temperature).
MERCURY_HEAT = (300.0, 7.9, 27.963, 1.2)


def mercury_row():
    d = np.array(MERCURY_DENSITY, float)
    T = d[:, 0] + 273.15
    rho_c = [273.15, 100.0] + list(np.polyfit((T - 273.15) / 100, d[:, 1], 2)[::-1])
    worst("mercury density, Polynomial vs Vargaftik", T, polynomial(T, rho_c + [0] * 3), d[:, 1])
    v = np.array(MERCURY_VISCOSITY, float)
    Tv, mu = v[:, 0] + 273.15, v[:, 1] * 1e-3
    vogel = least_squares(lambda p: (np.exp(p[0] + p[1] / (Tv - p[2])) - mu) / mu, [-8, 300, 50]).x
    worst("mercury viscosity, Vogel vs Vargaftik", Tv, np.exp(vogel[0] + vogel[1] / (Tv - vogel[2])), mu)
    Th, kappa, cp_mol, ratio = MERCURY_HEAT
    rho_at = lambda T: polynomial(np.array([T]), rho_c + [0] * 3)[0]
    gamma1, kcp = thermal_term(Th, rho_at(Th), (rho_at(Th + 0.5) - rho_at(Th - 0.5)), 1559.1 - 0.483 * Th, cp_mol,
                               0.200592, kappa)
    print(f"  mercury at {Th} K: gamma - 1 = {gamma1:.4f}, kappa/cp = {kcp:.5f} kg/(m s)")
    row = dict(phase="Melt", molar_mass=0.200592, critical_temperature=0, valid=[273.15, 573.15],
               density_model="Polynomial", density=pad(rho_c, 8), viscosity_model="Vogel", viscosity=pad(vogel, 5),
               surface_tension_model="Linear", surface_tension=[0.489, -0.23e-3, 235, 0], sound_model="Polynomial",
               sound=pad([0, 1, 1559.1, -0.483], 8), attenuation_model="Classical",
               attenuation=pad([ratio, gamma1, kcp], 8), refractive_index=[1, 1, 1], absorption=[0, 0, 0],
               emissivity=melt_emissivity()["mercury"][0],
               source="Vargaftik's handbook: density and viscosity tables (pp. 141, 152); " + MILLS_2006
                      + " (Keene's A); " + BLAIRS_2007 + " table 31; sound taken: classical x 1.2 (H&L table 73-1), kappa "
                      "Nakamura (Mills 1996), cp " + JANAF + "; " + melt_emissivity()["mercury"][1])
    checks = [(t + 273.15, ATM, r, 0, 0, 0) for t, r in MERCURY_DENSITY if 0 <= t <= 300]
    checks += [(t + 273.15, ATM, 0, m * 1e-3, 0, 0) for t, m in MERCURY_VISCOSITY if 0 <= t <= 300]
    return row, checks


# Water and ethanol at 12 % by volume, the base of a wine (its dry extract added to the density below):
# the Jouyban-Acree correlations of Khattab et al. 2012 (Korean J. Chem. Eng. 29:812, eq. 5-7) over their measured
# pure liquids (table 1), at the mole fraction of 12 % by volume of 20 C, fitted to our models over 293-323 K.
# Declared: these are the correlations (their "Cal" columns), not their mixtures' measurements ("Exp"), which they
# miss near this x2: at 0.033 the surface tension by +5 % at 293 K (56.22 against 53.43) and up to +11 % at 323 K;
# at 0.072 the viscosity by -10 % at 293 K (1.6223 against 1.8106) and +22 % at 323 K. Danner's wine re-anchors the
# viscosity at 293 K below; its temperature slope and the surface tension keep the correlation's error.
KHATTAB_T = [293, 298, 303, 308, 313, 318, 323]
KHATTAB_WATER = dict(rho=[998.7, 997.1, 994.0, 992.4, 990.5, 986.7, 983.7],
                     eta=[1.0030, 0.8914, 0.7982, 0.7202, 0.6531, 0.5964, 0.5467],
                     sigma=[72.88, 72.15, 71.41, 70.66, 69.62, 69.19, 68.45])
KHATTAB_ETHANOL = dict(rho=[791.0, 785.8, 781.3, 776.1, 771.8, 765.1, 760.5],
                       eta=[1.1890, 1.0995, 1.0606, 0.9698, 0.8661, 0.7841, 0.7126],
                       sigma=[22.85, 22.07, 21.93, 21.82, 21.58, 21.05, 20.80])
KHATTAB_J = dict(rho=(-30.808, -18.274, 13.890), eta=(724.652, 729.357, 976.050), sigma=(-488.012, -640.785, -1073.310))
# The table's calculated rows the transcription is checked against: x2 0.033 and 0.072 at 293 K.
KHATTAB_CAL = {0.033: dict(rho=987.1, eta=1.2910, sigma=56.22), 0.072: dict(rho=974.1, eta=1.6223, sigma=44.34)}


def khattab(prop, x2, i):
    x1 = 1 - x2
    J0, J1, J2 = KHATTAB_J[prop]
    T = KHATTAB_T[i]
    return np.exp(x1 * np.log(KHATTAB_WATER[prop][i]) + x2 * np.log(KHATTAB_ETHANOL[prop][i]) + J0 * x1 * x2 / T
                  + J1 * x1 * x2 * (x1 - x2) / T + J2 * x1 * x2 * (x1 - x2) ** 2 / T)


# The sound speed of ethanol in water: Vatandas, Koc & Koc 2007 (Eur. Food Res. Technol. 225:525) eq. 2, a regression
# in the volume fractions E and W (E + W = 1) and T in C over 10-50 C, here at E = 0.12: a quadratic in T. The paper
# labels E and W "volume fraction (%)", but its coefficients only make sense as fractions of 1 (declared: as
# percents water would come out at thousands of km/s); so read, it misses pure water by +2.4 % at 20 C (1518 m/s
# against 1482), which the wine inherits. The sound the wine takes is Storey's, below.
def vatandas(E, T):
    W = 1 - E
    return (1606.9 - 121.7 * E + 121.7 * W - 4.7 * T + 245.5 * E * W - 1.1 * E * T + 1.1 * W * T - 245.5 * E * E
            - 245.5 * W * W - 0.01 * T * T + 521.8 * E * W * W - 521.8 * E * E * W + 0.003 * E * T * T
            + 2.9 * E * E * T - 0.003 * W * T * T + 5.6 * W * W * T)


# A red wine's colour: Fan, Liu, Li & Zhang 2023 (Foods 12:924), table 1, the CIELAB of twelve Cabernet Sauvignon
# wines through 1 mm (D65, 10 degrees), from the transmittances at 450, 520, 570 and 630 nm by their eq. 1-8. Their
# eq. 2-4 are three equations in four transmittances: taking the absorbance at 570 nm as the mean of those at 520
# and 630 (the fall of the anthocyanins' band between them), each wine's three solve exactly. The median of the
# twelve, decadic per mm, gives the pigments' Napierian absorption by Beer-Lambert's law, added to water's: 650 nm
# takes 630's, 550 nm is linear between 520 and 570, 450 nm its own.
FAN_WINES = [(76.43, 20.37, 8.89), (84.19, 15.06, 16.06), (81.11, 15.74, 18.06), (81.99, 13.47, 17.39),
             (70.38, 22.69, 13.99), (60.09, 31.95, 15.27), (67.37, 23.92, 12.73), (62.12, 35.41, 8.19),
             (74.44, 25.24, 7.05), (55.38, 37.75, 15.63), (50.46, 41.46, 10.78), (54.89, 37.71, 16.83)]
FAN_WHITE = (94.825, 100.0, 107.381)  # D65, 10 degrees, as they give it
WATER_ABSORPTION = [0.340, 0.0565, 0.00922]  # 1/m at 650, 550, 450 nm: Pope & Fry 1997, table 3


def fan_lab(A450, A520, A630):
    T450, T520, T570, T630 = (10.0 ** -a for a in (A450, A520, (A520 + A630) / 2, A630))
    X = 19.717 * T450 + 1.884 * T520 + 42.539 * T570 + 32.474 * T630 - 1.841
    Y = 7.950 * T450 + 34.764 * T520 + 42.736 * T570 + 15.759 * T630 - 1.180
    Z = 103.518 * T450 + 4.190 * T520 + 0.251 * T570 - 1.831 * T630 + 0.818
    f = lambda I: np.cbrt(I) if I > 0.0089 else 841 / 108 * I + 4 / 29
    fx, fy, fz = f(X / FAN_WHITE[0]), f(Y / FAN_WHITE[1]), f(Z / FAN_WHITE[2])
    return np.array([116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz)])


def wine_absorption():
    """The absorption (1/m) at 650, 550 and 450 nm of the median of Fan et al.'s wines, water's included."""
    solved = []
    for lab in FAN_WINES:
        fit = least_squares(lambda A: fan_lab(*A) - np.array(lab), [0.3, 0.3, 0.1], xtol=1e-14, ftol=1e-14)
        assert np.max(np.abs(fit.fun)) < 1e-6, (lab, fit.fun)
        solved.append(fit.x)
    A450, A520, A630 = np.median(np.array(solved), axis=0)
    A550 = A520 + ((A520 + A630) / 2 - A520) * (550 - 520) / (570 - 520)
    pigments = [A * np.log(10) / 1e-3 for A in (A630, A550, A450)]
    print("  wine: median absorbance per mm A450 %.4f A520 %.4f A630 %.4f" % (A450, A520, A630))
    return [round(w + a, 1) for w, a in zip(WATER_ABSORPTION, pigments)]


# What 12 % vol ethanol takes of sound: Storey 1952 (Proc. Phys. Soc. B 65:943) fig. 1, at 25 C and 22.5 MHz, alpha/f^2
# against the molar percent of alcohol, measured in pixels on the page rendered at 600 dpi against its axis ticks:
# 23.8e-17 s2/cm (23.7 to 24.0 across the line) at 3.97 mol % (a wine's x2 0.0397 to 0.0405), where his calculated
# viscous (Stokes) absorption is 9.1e-17; water reads 21.5 near 0. What is taken is his measured absorption over the
# Stokes absorption of this row's own viscosity, density and speed at 25 C (Khattab, Vatandas: 8.17e-17, 10 % under
# his calculated 9.1, worked out of 1952 data: 2.91), so the row absorbs what he measured; over his own calculated it
# would be 23.8 / 9.1 = 2.62. The ratio is taken at audio frequencies: under the relaxation it is at least this
# (Storey p. 945). It is held at every temperature (declared: Storey p. 946 and H&L p. 510 say alpha over the
# classical in alcohol and water depends on the temperature).
STOREY_MEASURED = 23.8e-17  # s2/cm

# A red wine's dry extract: Flores 1971 (Rev. Fac. Cienc. Agrar. UNCuyo 17:123, conclusions p. 131, read from the
# page): the total alcohol by weight (g/L) over the sugar-free dry extract (g/L) of 143 red wines of Mendoza averages
# 4.11 (3.31 to 4.49). A dry wine's total extract is taken as its sugar-free one (its sugars, under a few g/L, left
# out). OIV-MA-AS2-03B: the extract is the sucrose that gives water the specific gravity of the alcohol-free wine,
# dr = dv - da + 1 (sec. 3.1), read from its table I (g/L for each 0.001 of dr - 1, here up to 0.019); the wine is
# then the alcohol solution plus (dr - 1) times water.
FLORES_RED_RATIO = 4.11
OIV_TABLE_I = [0, 2.6, 5.1, 7.7, 10.3, 12.9, 15.4, 18.0, 20.6, 23.2,
               25.8, 28.4, 31.0, 33.6, 36.2, 38.8, 41.3, 43.9, 46.5, 49.1]


def wine_extract(ethanol_density):
    """The red wine's dry extract (g/L) and the specific gravity it adds, dr - 1."""
    extract = 0.12 * ethanol_density / FLORES_RED_RATIO
    return extract, float(np.interp(extract, OIV_TABLE_I, np.arange(20) * 1e-3))


# A red wine's viscosity: Danner et al. 2019 (Am. J. Enol. Vitic. 70:205, preprint) fig. 3a, read from the page: the
# viscosity (mPa s, 20 C, falling ball) of 29 dry Shiraz against their ethanol (13.4 to 15.7 % vol, p. 13) is
# y = 0.0439 x + 0.9707 (R^2 0.29), 1.498 at 12 % vol (extrapolated a little below their range, declared). What it
# has over the water and ethanol of Khattab at 293 K (its extract, tannins and glycerol) scales the whole curve, the same at every temperature.
DANNER_SHIRAZ = (0.0439, 0.9707)


def wine_viscosity_ratio(eta_solution_293):
    """A red wine's viscosity over its water and ethanol's, at 12 % vol and 20 C."""
    return (DANNER_SHIRAZ[0] * 12 + DANNER_SHIRAZ[1]) * 1e-3 / eta_solution_293


def wine_row():
    for x2, cal in KHATTAB_CAL.items():
        for prop, want in cal.items():
            got = khattab(prop, x2, 0)
            assert abs(got / want - 1) < 3e-3, (x2, prop, got, want)
    rho_w, rho_e = KHATTAB_WATER["rho"][0], KHATTAB_ETHANOL["rho"][0]
    nw, ne = 0.88 * rho_w / 18.015, 0.12 * rho_e / 46.068
    x2 = ne / (nw + ne)
    T = np.array(KHATTAB_T, float)
    rho = np.array([khattab("rho", x2, i) for i in range(7)])
    extract, gravity = wine_extract(rho_e)
    rho_solution = rho
    rho = rho + gravity * np.array(KHATTAB_WATER["rho"])
    print("  dry extract %.1f g/L (Flores 1971, red), dr - 1 = %.5f (OIV 03B table I): density +%.1f kg/m3 at 293 K"
          % (extract, gravity, rho[0] - rho_solution[0]))
    eta = np.array([khattab("eta", x2, i) for i in range(7)]) * 1e-3
    eta_ratio = wine_viscosity_ratio(eta[0])
    print("  viscosity x %.4f (Danner et al. 2019 fig. 3a, Shiraz at 12 %% vol): %.4f mPa s at 293 K"
          % (eta_ratio, eta[0] * eta_ratio * 1e3))
    eta_solution = eta
    eta = eta * eta_ratio
    sigma = np.array([khattab("sigma", x2, i) for i in range(7)]) * 1e-3
    print("ethanol_water_12_vol: x2 = %.4f" % x2)
    rho_c = [293.15, 10.0] + list(np.polyfit((T - 293.15) / 10, rho, 2)[::-1])
    worst("  density, Polynomial vs Khattab", T, polynomial(T, rho_c + [0] * 3), rho)
    vogel = least_squares(lambda p: (np.exp(p[0] + p[1] / (T - p[2])) - eta) / eta, [-10, 500, 150]).x
    worst("  viscosity, Vogel vs Khattab", T, np.exp(vogel[0] + vogel[1] / (T - vogel[2])), eta)
    a, b = np.polyfit(T, sigma, 1)
    worst("  surface tension, Linear vs Khattab", T, a * T + b, sigma)
    M = x2 * 0.046068 + (1 - x2) * 0.018015
    # c = c0 + c1 t + c2 t^2, t in C, read off eq. 2 at E = 0.12.
    c0 = vatandas(0.12, 0.0)
    c2 = (vatandas(0.12, 10.0) + vatandas(0.12, -10.0) - 2 * c0) / 200
    c1 = (vatandas(0.12, 10.0) - vatandas(0.12, -10.0)) / 20
    # Storey's alcohol and water takes storey_ratio times its own Stokes absorption at 25 C; what the extract adds to
    # the viscosity adds its classical share alone (no relaxation of its own measured).
    c25 = c0 + c1 * 25 + c2 * 625
    stokes = 2 * np.pi ** 2 * (4 / 3) * eta_solution[1] / (rho_solution[1] * c25 ** 3) * 1e-2  # s2/cm
    storey_ratio = STOREY_MEASURED / stokes
    sound_ratio = round((storey_ratio + eta_ratio - 1) / eta_ratio, 4)
    print("  Storey: %.2fe-17 s2/cm over this row's Stokes %.2fe-17 at 25 C = %.3f" % (STOREY_MEASURED * 1e17,
          stokes * 1e17, storey_ratio))
    tc = np.linspace(10, 50, 9)
    worst("  sound, Polynomial vs Vatandas eq. 2", tc + 273.15, c0 + c1 * tc + c2 * tc * tc, vatandas(0.12, tc))
    row = dict(phase="Liquid", molar_mass=M, critical_temperature=0, valid=[293, 323], density_model="Polynomial",
               density=pad(rho_c, 8), viscosity_model="Vogel", viscosity=pad(vogel, 5),
               surface_tension_model="Linear", surface_tension=[b, a, 0, 0], sound_model="Polynomial",
               sound=pad([273.15, 1, c0, c1, c2], 8), attenuation_model="Classical", attenuation=pad([sound_ratio], 8),
               refractive_index=[1.331, 1.333, 1.337], absorption=wine_absorption(), emissivity=[0, 0, 0],
               source="12 %% vol ethanol in water (x2 %.4f): Khattab et al. 2012 eq. 5-7 over their table 1; c: Vatandas "
                      "et al. 2007 eq. 2; sound taken: %.4f x classical, Storey 1952 fig. 1 at 3.97 mol %% plus the extract's; "
                      "n: water's; colour: Fan et al. 2023 table 1 median through eq. 1-8, plus water's; extract %.1f g/L: "
                      "Flores 1971 p. 131 (red) via OIV-MA-AS2-03B table I; viscosity x %.4f: Danner et al. 2019 fig. 3a "
                      "(Shiraz, 12 %% vol)" % (x2, sound_ratio, extract, eta_ratio))
    checks = [(T[i], ATM, rho[i], eta[i], 0, sigma[i]) for i in range(7)]
    checks += [(t + 273.15, ATM, 0, 0, vatandas(0.12, t), 0) for t in (20.0, 30.0, 40.0, 49.85)]
    return row, checks


# Glycerol: Cheng 2008 (Ind. Eng. Chem. Res. 47:3285): density eq. 24 (17-83 C), viscosity eq. 22 (0-100 C, from
# Segur & Oberstar, within 3 %) fitted by Vogel; surface tension from Vargaftik's table (p. 423). Vargaftik's
# viscosities at 40 and 50 C are 14-18 % over Cheng's: the two sources disagree there. Volk & Kahler 2018 (Exp.
# Fluids 59:75, eq. 7) refit Cheng's density as 1273 - 0.612 t: Cheng's eq. 24, kept, is 0.2 % heavier at 20 C.
# Glycerol's refractive index at 20 C: Jakubczyk et al. 2023's table n(T, lambda) (Mendeley Data), the 20 C column at
# the wavelengths that bracket 650, 550 and 450 nm, linear between them.
JAKUBCZYK_20C = {651: 1.4713, 635: 1.4718, 558: 1.4748, 547: 1.4754, 450: 1.4817}


def glycerol_index():
    def at(nm, lo, hi):
        return JAKUBCZYK_20C[lo] + (JAKUBCZYK_20C[hi] - JAKUBCZYK_20C[lo]) * (nm - lo) / (hi - lo)
    return [round(at(650, 651, 635), 4), round(at(550, 558, 547), 4), JAKUBCZYK_20C[450]]


GLYCEROL_SIGMA = [(20, 59.4), (30, 59.0), (40, 58.5), (50, 58.0), (60, 57.4), (70, 56.7), (80, 55.9), (90, 55.0)]


# Glycerol's sound speed: Santos, Ferreira, Ratkajec & Santos 2023 (ECNDT 2023, paper 30) eq. 6 over 298-353 K, and
# their table 1 to check it (all of sample a, and sample b's three highest; its 333.06 and 338.17 K rows, which
# overlap sample a's, left out). Its sound taken: 1.78 times the classical, measured in glycerol of 0.5 % water at
# 30 MHz (H&L 1959 p. 457, from Piccirelli & Litovitz 1957; table 73-1 lists it at 50 C), held at every temperature;
# heat conduction is under 1e-4 of its viscous term.
SANTOS_C = (1963.09, 1.66486, -0.00620823)
SANTOS_TABLE = [(298.47, 1906), (303.25, 1898), (308.37, 1884), (313.18, 1877), (318.18, 1866), (323.26, 1855),
                (328.16, 1841), (333.29, 1829), (338.17, 1816), (343.16, 1802), (348.17, 1789), (353.16, 1776)]


def glycerol_row():
    t = np.linspace(18, 83, 27)
    T = t + 273.15
    mu = 12.1 * np.exp((-1233 + t) * t / (9900 + 70 * t))
    vogel = least_squares(lambda p: (np.exp(p[0] + p[1] / (T - p[2])) - mu) / mu, [-10, 800, 150]).x
    worst("glycerol viscosity, Vogel vs Cheng eq. 22", T, np.exp(vogel[0] + vogel[1] / (T - vogel[2])), mu)
    s = np.array(GLYCEROL_SIGMA, float)
    a, b = np.polyfit(s[:, 0] + 273.15, s[:, 1] * 1e-3, 1)
    worst("glycerol surface tension, Linear vs Vargaftik", s[:, 0] + 273.15, a * (s[:, 0] + 273.15) + b, s[:, 1] * 1e-3)
    row = dict(phase="Liquid", molar_mass=0.09209, critical_temperature=0, valid=[291.15, 356.15],
               density_model="Linear", density=pad([1277, -0.654, 273.15], 8), viscosity_model="Vogel",
               viscosity=pad(vogel, 5), surface_tension_model="Linear", surface_tension=[b, a, 0, 0],
               sound_model="Polynomial", sound=pad([0, 1, *SANTOS_C], 8), attenuation_model="Classical",
               attenuation=pad([1.78], 8), refractive_index=glycerol_index(), absorption=[0, 0, 0], emissivity=[0, 0, 0],
               source="Cheng 2008 eq. 24 (density) and eq. 22 fitted by Vogel (viscosity); sigma: Vargaftik's handbook "
                      "p. 423; c: Santos et al. 2023 eq. 6; sound taken: 1.78 x classical (H&L p. 457); n: "
                      "Jakubczyk et al. 2023 (Mendeley Data) at 20 C; absorption: none known, taken clear")
    Ts = np.array([t for t, _ in SANTOS_TABLE])
    cs = SANTOS_C[0] + SANTOS_C[1] * Ts + SANTOS_C[2] * Ts * Ts
    worst("glycerol sound, Santos eq. 6 vs their table 1", Ts, cs, np.array([c for _, c in SANTOS_TABLE], float))
    checks = [(T_, ATM, 1277 - 0.654 * (T_ - 273.15), m, 0, 0) for T_, m in zip(T[::5], mu[::5])]
    checks += [(t_ + 273.15, ATM, 0, 0, 0, s_ * 1e-3) for t_, s_ in GLYCEROL_SIGMA if t_ + 273.15 <= 356.15]
    checks += [(T_, ATM, 0, 0, c_, 0) for T_, c_ in SANTOS_TABLE]
    return row, checks


def literal(v):
    if isinstance(v, list):
        return "{" + ",".join(literal(x) for x in v) + "}"
    if isinstance(v, str):
        return "." + v
    return repr(float(v)) if isinstance(v, float) else str(v)


def main():
    cache = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, ".nist")
    fetch(cache)
    rows, checks = [], {}
    water, checks["water"] = fit_water(cache)
    rows.append(dict(name="water", values=water))
    for name, key, M, iso, n, n_source, (ratio, c_inf, relaxation, heard) in GASES:
        g, checks[name] = fit_gas(cache, key, M, iso)
        if relaxation == "beste":
            relaxation = sf6_relaxation(g, M, c_inf)
            ratio = sf6_rotation_ratio(g)
            heard += "; rotation: x %.4f, Wu et al. 2020 bulk viscosity 0.62" % ratio
        tau, tref, slope = relaxation or (0, 0, 0)
        vapor, vapor_slope, vapor2 = 0.0, 0.0, 0.0
        if name == "sulfur_hexafluoride":
            vapor, vapor_slope = (STEINFELD_SF6 / STEINFELD_H2O - 1) / tau, slope
            heard += "; water vapor: Steinfeld et al. 1970 table V (11.3 against 122 us torr)"
        if name == "carbon_dioxide":
            ratio = co2_rotation_ratio(g, M)
            heard += "; rotation: x %.4f, Lambert 1977 tables 5.3 and 1.1" % ratio
            tau28 = tau * np.exp(slope * (PIELEMEIER_T ** (-1 / 3) - tref ** (-1 / 3)))
            peak = relaxing_peak(g["gamma"], g["cv_r"], c_inf, tau28, M, PIELEMEIER_T)
            vapor = PIELEMEIER_SLOPE / peak
            print("  CO2 dry at 28 C: relaxation peaks per wavelength at %.1f kHz (Pielemeier extrapolated 60); "
                  "1 %% of water vapor shortens tau %.2f times" % (peak / 1e3, 1 + vapor * 0.01))
            heard += "; water vapor: Pielemeier, Saxton & Telfair 1940 (fm + 8e4 h kc/s)"
            vapor, vapor_slope = vapor / tau, slope  # 1/s per mole fraction at tref, with the dry gas's slope
        if name == "nitrogen":
            c_inf = g["cv_r"] - einstein(ISO_THETA_N2, 300.0)
            tref, vapor_slope = 293.15, ZUCKERWAR_B
            vapor = ZUCKERWAR_A * np.exp(-ZUCKERWAR_B * tref ** (-1 / 3))
            heard += "; water vapor: Zuckerwar & Meredith 1982 eq. 11, Einstein's Cv at 3352 K (ISO 9613-1)"
        if name == "oxygen":
            c_inf = g["cv_r"] - einstein(ISO_THETA_O2, 300.0)
            tref = RELAXING_KELVIN
            tau = 1 / (2 * np.pi * HENDERSON_O2[0])
            vapor, vapor2 = 2 * np.pi * HENDERSON_O2[1] * 1e3, 2 * np.pi * HENDERSON_O2[2] * 1e6
            heard += "; water vapor: Henderson, Clark & Lintz 1965 table I, Einstein's Cv at 2239.1 K (ISO 9613-1)"
        if tref:  # the rates at RELAXING_KELVIN
            d = RELAXING_KELVIN ** (-1 / 3) - tref ** (-1 / 3)
            tau, vapor, vapor2 = tau * np.exp(slope * d), vapor * np.exp(-vapor_slope * d), vapor2 * np.exp(-vapor_slope * d)
        classical = ratio * (4 / 3 + 1 / (g["cv_r"] * g["prandtl"]))
        rows.append(dict(name=name, values=dict(
            phase="Gas", molar_mass=M, critical_temperature=0, valid=g["valid"], density_model="Virial",
            density=pad(g["virial"], 8), viscosity_model="Sutherland", viscosity=pad(g["sutherland"], 5),
            surface_tension_model="None", surface_tension=[0, 0, 0, 0], sound_model="Ideal_Gas",
            sound=pad([g["gamma"]], 8), attenuation_model="Relaxing",
            attenuation=pad([classical, vapor_slope, g["cv_r"], c_inf, tau, vapor2, slope, vapor], 8),
            refractive_index=[n] * 3, absorption=[0, 0, 0], emissivity=[0, 0, 0],
            source="rho (virial, Leiden), mu (Sutherland), c (ideal gas, fitted gamma), Pr and Cv at 300 K: "
                   + SOURCE_NIST + "; " + n_source + "; sound taken: " + heard)))
    beta, S, T1 = 1.458e-6, 110.4, 273.15
    rows.append(dict(name="air", values=dict(
        phase="Gas", molar_mass=0.0289644, critical_temperature=0, valid=[200, 400], density_model="Ideal_Gas",
        density=[0.0] * 8, viscosity_model="Sutherland", viscosity=[beta * T1 ** 1.5 / (T1 + S), T1, S, 0, 0],
        surface_tension_model="None", surface_tension=[0, 0, 0, 0], sound_model="Ideal_Gas", sound=pad([1.4], 8),
        attenuation_model="Iso_9613", attenuation=[0.0] * 8,  # its humidity is the substance's
        refractive_index=[1.0002924] * 3, absorption=[0, 0, 0], emissivity=[0, 0, 0],
        source="Dry air, U.S. Standard Atmosphere 1976: M = 28.9644 g/mol, mu = beta T^1.5/(T + S) with beta "
               "1.458e-6, S 110.4 K (printed 110, corrected by the errata sheet of its NASA copy); gamma 1.4; "
               + CRC_GASES + "; sound taken: ISO 9613-1 at the substance's humidity")))
    melted, melt_checks = melt_rows()
    rows += melted
    checks.update(melt_checks)
    for name, make in (("mercury", mercury_row), ("ethanol_water_12_vol", wine_row), ("glycerol", glycerol_row)):
        row, checks[name] = make()
        rows.append(dict(name=name, values=row))
    json.dump(dict(rows=rows), open(os.path.join(cache, "rows.json"), "w"), indent=1)
    out = ["package fluid_media", "",
           "// Generated by plugins/fluid_media/fits/fit_media.py from the rows of fluid_medium.records and the",
           "// points of the NIST Chemistry WebBook (SRD 69) they were fitted to: run it, do not edit this. A 0 is a",
           "// value the point does not check.", "", "@(private)",
           "Media_Check :: struct {T,p,density,viscosity,sound,surface_tension:f64}", "",
           "TEST_MEDIA :: [?]struct{name:string,medium:Fluid_Medium,checks:[]Media_Check}{"]
    for r in rows:
        fields = ",".join(f"{k}={literal(v)}" for k, v in r["values"].items() if k != "source")
        points = checks.get(r["name"])
        listed = ("{" + ",".join("{%r,%r,%r,%r,%r,%r}" % tuple(map(float, p)) for p in points) + "}") if points else "nil"
        out.append(f'    {{"{r["name"]}",{{{fields}}},{listed}}},')
    out.append("}")
    with open(TEST_OUT, "w", newline="\n") as f:
        f.write("\n".join(out) + "\n")
    print("wrote", os.path.join(cache, "rows.json"), "and", os.path.normpath(TEST_OUT))


if __name__ == "__main__":
    main()
