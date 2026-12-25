"""The document of demo/assets/fluid_gallery/fluid_gallery.scene: a hall of vessels (a tank, a wine glass and its
bottle, a tall cylinder, a beaker, crucibles) and a glass tank SF6 is poured into, each holding a medium of
fluid_medium.records at a temperature, with probes of known density and a label its properties live on; and
behind them two pits a heavy gas fills to the floor, as CO2 pools in a cellar, each with a ramp down into it
and a speaker of pink noise (gallery_noise.py) at its bottom, so a visitor hears the gas take the highs once
the head is under; at either end two rooms a visitor walks into, one of concrete and one of carpet, curtains
and rockwool, whose reverb the acoustics plugin measures by rays (Measured_Reverb) while a speaker claps in them;
and by the way in a table that slides and holds (Gallery_Shaker) with three beakers alike on it, of water,
glycerol and mercury, whose liquids slosh at one frequency and settle each at the rate of its viscosity; and a
panel over the game (gallery_panel.py, G) that sets a station's temperature, the motion of the shaken beakers and
the sound, and shows what the vessels cost; and between the tables a cart on ice carrying a beaker of water, whose
liquid pulls it back and forth (Gallery_Cart); and past the tiers' table a beaker of water poured into from a spout,
in pulses (Gallery_Pour); and by the shaking table two tanks of OpenFOAM's tutorials, a dam that breaks and a
tank that rolls (Gallery_Roller), which the panel switches.

    (from demo/) mirai records read plugins/fluid_media/fluid_medium --out rows.json
    (from demo/) mirai scene read fluid_gallery/fluid_gallery.scene > now.json
    python plugins/fluid_media/fits/gallery_scene.py rows.json now.json > gallery.json
    (from demo/) mirai scene write fluid_gallery/fluid_gallery.scene gallery.json

scene write replaces the whole scene with the document, and takes only the ids the scene has. Given the scene as
it is (now.json), each entity keeps the id it has there, found by the path of its names, and what refers to it
follows (keep_ids); one the scene does not have yet goes in without an id (the scene gives it one), and anything
that refers to it is named on stderr, to set after from a scene read. Without now.json the ids are the
generator's own, as they were when the scene was first written.
"""

import json
import math
import sys

LABEL_UI = "physics_gallery/physics_gallery_label.ui"
PANEL_UI = "fluid_gallery/gallery_panel.ui"  # gallery_panel.py writes it; G opens it (demo/game/gallery_panel.odin)
GLASS = "surfaces/glass/Glass.mat"
SWIMMER = "6d69726169646d6f7261667400000001"  # the raft's player prefab: walks and swims

CAST = "surfaces/metal/Cast metal.mat"

# The inside of each vessel, (radius, height) m bottom up, its wall and the level its liquid is filled to.
TANK = [(0.38, 0.0), (0.38, 0.6)]
WINE_GLASS = [(0.0, 0.0), (0.06, 0.012), (0.12, 0.06), (0.15, 0.15), (0.145, 0.27), (0.125, 0.36)]
BOTTLE = [(0.06, 0.0), (0.06, 0.42), (0.022, 0.52), (0.02, 0.66)]
CYLINDER = [(0.12, 0.0), (0.12, 0.75)]
BEAKER = [(0.2, 0.0), (0.2, 0.3)]
CRUCIBLE = [(0.16, 0.0), (0.22, 0.32)]

# The tank SF6 is poured into: a glass cylinder whose gas moves as a sheet of shallow water under the air
# (Fluid_Motion.Shallow, Fluid_Vessel.ambient), filled from a thin layer by POUR m3/s at its middle until it spills
# over the rim, the foil boat rising on it.
GAS_TANK = [(0.4, 0.0), (0.4, 0.7)]
POUR = 0.02
GAS_STATIONS = {"sulfur_hexafluoride"}

# kg/m3 of each medium at the temperature of its station, as fluid_media gives it, for the mass that fills a
# vessel to about its level: the level itself is the physics' (mass over density).
# cos of the contact angle of a medium with glass, for a Capillary volume of fluid (Fluid_Vessel.wetting): water
# wets clean glass at a small angle, mercury stands off it at 128-148 degrees (Adamson & Gast, Physical Chemistry of
# Surfaces, 6th ed., table X-2); the others meet it at 90 degrees (0).
WETTING = {"water": 1.0, "mercury": -0.74}
DENSITY = {"water": 998.2, "ethanol_water_12_vol": 993.4, "glycerol": 1261.0, "mercury": 13546.0,
           "tin_lead_eutectic": 8066.0, "aluminium": 2356.5, "iron": 6999.0}

# name, medium row, temperature (K), vessel (profile, wall, material or None for clear glass, level),
# probes: (name, density kg/m3, half size m), stem: m of glass under the vessel
STATIONS = [
    ("Water", "water", 293.15, (TANK, 0.012, None, 0.42), [("Oak", 650, 0.07), ("Steel", 7800, 0.05)], 0),
    ("Wine base", "ethanol_water_12_vol", 293.15, (WINE_GLASS, 0.004, None, 0.2), [("Oak", 650, 0.04)], 0.3),
    ("Glycerol", "glycerol", 293.15, (CYLINDER, 0.006, None, 0.6), [("Steel", 7800, 0.04)], 0),
    ("Mercury", "mercury", 293.15, (BEAKER, 0.006, None, 0.18), [("Steel", 7800, 0.06), ("Oak", 650, 0.06)], 0),
    ("Sulfur hexafluoride", "sulfur_hexafluoride", 293.15, (GAS_TANK, 0.012, None, 0.02), [("Foil boat", 3, 0.08)], 0),
    ("Solder", "tin_lead_eutectic", 500, (CRUCIBLE, 0.03, CAST, 0.22), [("Steel", 7800, 0.06)], 0),
    ("Aluminium", "aluminium", 1000, (CRUCIBLE, 0.03, CAST, 0.22), [], 0),
    ("Iron", "iron", 1850, (CRUCIBLE, 0.03, CAST, 0.22), [], 0),
]
SPACING = 3.2
NOISE = "fluid_gallery/pink_noise.sound"
VOWELS = "fluid_gallery/vowels.sound"  # gallery_voice.py
MOUTH = 1.6  # m over the ground a singer sings from
SINGER_REACH = 8  # m: the singers sing in step, so each is out of the reach of the others' listeners
# name, medium row, temperature (K), x of the middle of its pit
PITS = [
    ("Carbon dioxide", "carbon_dioxide", 293.15, -6.0),
    ("Sulfur hexafluoride pit", "sulfur_hexafluoride", 293.15, 6.0),
]
PIT_HALF_WIDTH = 1.5        # m, across x
PIT_FRONT, PIT_BACK = -2.5, -9.5  # z of its front edge, where the ramp starts, and of its back wall
PIT_DEPTH = 2.4             # m under the floor: the ear of a visitor at the bottom (1.6 m) is 0.8 m under the gas
RAMP_DEGREES = 30
HALL_BACK = -11.0           # z of the back of the floor
HALL_HALF = (18.0, 7.0)     # half sizes of the floor before the pits, x and z
SLAB = 0.2                  # m, of the floor and the walls of a pit
GAS_ABOVE = 1.6             # m of the hall's air over a pit's gas that its Gas_Column holds
# The candle of the CO2 pit (fluid_media Gas_Candle): on a lift by its front, at the top 0.5 m over the floor, at the
# bottom 0.7 m into the gas; it moves in 8 s and holds 6 s at each end.
CANDLE_LIFT = (-5.0, 0.5, -3.3)
CANDLE_REACH, CANDLE_MOVE, CANDLE_HOLD = 1.2, 8.0, 6.0
CANDLE_HEIGHT = 0.15        # m of wax under the flame
CLAP = "fluid_gallery/clap.sound"
# name, x of its middle, the acoustics.Surface_Material of its floor, walls and ceiling, the colour of its walls
ROOMS = [
    ("Concrete room", -14.5, "Smooth_Concrete", "Smooth_Concrete", "Smooth_Concrete", [0.55, 0.55, 0.53, 1]),
    ("Soft room", 14.5, "Carpet", "Cotton_Curtains", "Rockwool", [0.48, 0.16, 0.18, 1]),
]
ROOM_HALF = (3.0, 1.75, 3.5)  # of its inside: 6 m wide, 3.5 m high, 7 m deep
ROOM_FRONT = -3.5             # z of the inside of its front wall, where its doorway is
DOOR = (1.2, 2.2)             # m wide and high
ROOM_WALL = 0.2
# The shaking table: x and z of its middle, the beakers on it (name, medium row, temperature), the inside of each
# and the level it is filled to, how far the table slides along x, in how many seconds, and how long it holds.
SHAKER = (-4.5, 4.0)
SHAKEN = [("Water", "water", 293.15), ("Glycerol", "glycerol", 293.15), ("Mercury", "mercury", 293.15)]
SHAKEN_BEAKER = ([(0.08, 0.0), (0.08, 0.2)], 0.004, None, 0.12)
SHAKE_REACH, SHAKE_MOVE, SHAKE_HOLD = 0.02, 0.3, 6.0
SHAKER_TOP = 0.8
# The table of the tiers, across the way in from the first: two trays of water alike, one sloshing in its first
# mode (Mechanical), one as a sheet of shallow water (Shallow).
TIERS = (4.5, 4.0)
TRAY = ([(0.15, 0.0), (0.15, 0.05)], 0.004, None, 0.015)
TIER_MOTIONS = [("Mechanical", "first mode"), ("Shallow", "shallow water")]
# And a beaker of water as a volume of fluid (Vof) of VOF_BEAKER_CELLS across: deep where the trays are shallow,
# few cells: 1 to 8 ms a step on 4 cores, calm to splashing.
VOF_BEAKER = ([(0.08, 0.0), (0.08, 0.2)], 0.004, None, 0.12)
VOF_BEAKER_CELLS = 16
# Their form: Complete solves the pressure, where Minimal's passes leave it unsolved and a beaker shaken hard loses
# 10 % of its water in 4 s (bench_vof_forces: Complete +0.8 % at 21 ms a step against 18). The panel switches it.
VOF_FORM = "Complete"
# The cart on ice between the tables: x and z of its track's middle, the track's length, the cart's half sizes and
# density (3 kg), its beaker (8 cm across the inside, 8 cm of water: 1.6 kg, 43 % of it sloshing), and the speed
# it is sent at every CART_EVERY s by turns: a reversal of 0.1 m/s raises a wave of about 1 cm at the wall, the
# linear model's range (Dodge p. 28: under 0.1 R).
CART = (0.0, 4.8)
CART_TRACK = 2.4
CART_HALF = (0.2, 0.05, 0.15)
CART_DENSITY = 250
CART_BEAKER = ([(0.08, 0.0), (0.08, 0.2)], 0.004, None, 0.08)
CART_SPEED, CART_EVERY = 0.05, 5.0
# A beaker of water as a volume of fluid poured into from a spout over it (Gallery_Pour), by the tiers' table: 5 cL/s
# (a jug pours a few) out of a spout of 1 cm, POUR_FALL over its rim, raised by half for half a second every 3 s.
# It meets the water at about 2.4 m/s, past the onset of steady air (1 m/s), and each rise disturbs it; it fills to
# its rim in about half a minute and spills from then on.
POURED = (9.0, 4.0)
POURED_BEAKER = ([(0.08, 0.0), (0.08, 0.2)], 0.004, None, 0.12)
POURED_FLOW, POURED_RISE, POURED_EVERY, POURED_LASTS = 5e-5, 0.5, 3.0, 0.5
POURED_FALL = 0.25
POURED_SPOUT = 0.01
# Two tanks of OpenFOAM's tutorials (interFoam/laminar; studied for their geometry only, being GPL), boxes of glass
# 10 cm deep. damBreak's: 0.584 m square, a column of water 0.1461 m wide and 0.292 m high against its -x wall held
# by a gate (n^2 = 2, Martin & Moyce 1952, part IV, table 2), and a block 0.024 m wide and 0.048 m high on its floor
# from its middle; as shallow water, the panel switches it to a volume of fluid and lifts its gate.
# sloshingTank2D's at a hundredth: 0.4 m wide and 0.3 m high, chamfers of 45 degrees 5 cm high at its floor and
# 10 cm at its top, a third full (its fill is under its centre of gravity, 10 m over its floor); rolled by
# rollAmin, 0.10472 rad, over its peak period Tp of 13.93 s at full scale, by Froude's scaling 13.93 / sqrt(100)
# = 1.393 s at a hundredth, when the panel sets it rolling; it moves in its first modes (Dodge's rectangular tank).
TANKS = (-9.0, 4.0)
TANK_DEPTH = 0.05      # m: half of its depth along z
DAM = ([(0.292, 0.0), (0.292, 0.584)], 0.006, None, 0.292)
DAM_COLUMN = 0.1461
DAM_OBSTACLE = [0.0, 0.024, 0.048]
ROLLING = ([(0.15, 0.0), (0.2, 0.05), (0.2, 0.2), (0.1, 0.3)], 0.006, None, 0.1)
ROLL_AMPLITUDE, ROLL_PERIOD = 0.10472, 1.393
PEDESTAL_TOP = 0.9
VESSEL_POINTS = 16


def volume_to(profile, level):
    """m3 of a profile of frusta from its floor up to a level: pi (r0^2 t + r0 s t^2 + s^2 t^3 / 3)."""
    total = 0.0
    for (r0, y0), (r1, y1) in zip(profile, profile[1:]):
        if level <= y0:
            break
        t = min(level, y1) - y0
        s = (r1 - r0) / (y1 - y0)
        total += math.pi * (r0 * r0 * t + r0 * s * t * t + s * s * t ** 3 / 3)
    return total


def vessel_walls(ident, title, x, z, floor, profile, wall):
    """Colliders of a vessel's inside: its floor, and an octagon of walls as high as it, around its widest."""
    widest = max(r for r, _ in profile)
    height = profile[-1][1]
    side = 2 * (widest + wall) * math.tan(math.pi / 8) * 1.08
    parts = [{"id": ident(), "name": f"{title} vessel floor", "position": [x, floor - wall / 2, z],
              "scale": [2 * (profile[0][0] + wall) + 0.01, wall, 2 * (profile[0][0] + wall) + 0.01],
              "components": {"Collider": {}}}]
    for k in range(8):
        angle = 2 * math.pi * k / 8
        reach = widest + wall / 2
        parts.append({"id": ident(), "name": f"{title} vessel wall {k}",
                      "position": [x + reach * math.cos(angle), floor + height / 2, z + reach * math.sin(angle)],
                      "rotation_deg": [0, -math.degrees(angle) - 90, 0], "scale": [side, height, wall],
                      "components": {"Collider": {}}})
    return parts


def vessel_fluid(own, title, medium, kelvin, table, ids, x, z, floor, vessel, motion="Still", ambient=0.0, pour=0.0):
    profile, wall, material, level = vessel
    padded = [list(p) for p in profile] + [[0, 0]] * (VESSEL_POINTS - len(profile))
    mass = DENSITY[medium] * volume_to(profile, level)
    return {"id": own, "name": f"{title} fluid", "position": [x, floor, z],
            "components": {"Fluid": {"density": 1000},
                           "Fluid_Vessel": {"mass": round(mass, 6), "count": len(profile), "profile": padded, "motion": motion,
                                            "ambient": round(ambient, 4), "pour": pour, "wetting": WETTING.get(medium, 0.0)},
                           "Vessel_Glass": {"thickness": wall, **({"material": material} if material else {})},
                           "Fluid_Substance": {"medium": {"table": table, "row": ids[medium]}, "temperature": kelvin},
                           "Water": {}}}


def shaking_table(ident, table, ids):
    """The table that slides and holds, its beakers on it (children of its top, which the game moves), and its label."""
    x, z = SHAKER
    profile, wall, _, _ = SHAKEN_BEAKER
    slab = 0.04
    beakers, fluids = [], []
    for k, (title, medium, kelvin) in enumerate(SHAKEN):
        own = ident()
        fluids.append(own)
        beakers.append(vessel_fluid(own, f"Shaken {title.lower()}", medium, kelvin, table, ids, (k - 1) * 0.45, 0,
                                    slab + wall, SHAKEN_BEAKER, "Mechanical"))
    return [
        {"id": ident(), "name": "Shaking table base", "position": [x, (SHAKER_TOP - 0.01) / 2, z], "scale": [1.5, SHAKER_TOP - 0.01, 0.7],
         "components": {"Mesh_Renderer": {}, "Material_Values": {"color": [0.25, 0.26, 0.28, 1]}, "Collider": {}}},
        {"id": ident(), "name": "Shaking table", "position": [x, SHAKER_TOP, z],
         "components": {"Gallery_Shaker": {"origin": [x, SHAKER_TOP, z], "reach": SHAKE_REACH, "move": SHAKE_MOVE, "hold": SHAKE_HOLD}},
         "children": [{"id": ident(), "name": "Shaking table top", "position": [0, slab / 2, 0], "scale": [1.4, slab, 0.6],
                       "components": {"Mesh_Renderer": {}, "Material_Values": {"color": [0.55, 0.45, 0.32, 1]}}}] + beakers},
        {"id": ident(), "name": "Shaking table label", "position": [x, 0.45, z + 0.6],
         "components": {"World_Widget": {"asset": LABEL_UI, "size": [380, 88], "scale": 0.006, "passive": True},
                        "Gallery_Label": {"title": "Sloshing", "detail": ""},
                        "Slosh_Station": {"fluids": fluids}}},
    ]


def tiers_table(ident, table, ids):
    """Two trays alike on a table that slides and holds as the shaking table does, one per motion, and its label. The
    top is dark, so the clear water shows its waves by what its surface reflects."""
    x, z = TIERS
    _, wall, _, _ = TRAY
    slab = 0.04
    trays, fluids = [], []
    for k, (motion, title) in enumerate(TIER_MOTIONS):
        own = ident()
        fluids.append(own)
        trays.append(vessel_fluid(own, f"Tray of {title}", "water", 293.15, table, ids, (k - 1) * 0.42, 0,
                                  slab + wall, TRAY, motion))
    own = ident()
    fluids.append(own)
    beaker = vessel_fluid(own, "Beaker of a volume of fluid", "water", 293.15, table, ids, 0.42, 0, slab + wall, VOF_BEAKER, "Vof")
    beaker["components"]["Fluid_Vessel"].update({"cells": VOF_BEAKER_CELLS, "form": VOF_FORM})
    trays.append(beaker)
    return [
        {"id": ident(), "name": "Tiers table base", "position": [x, (SHAKER_TOP - 0.01) / 2, z], "scale": [1.4, SHAKER_TOP - 0.01, 0.6],
         "components": {"Mesh_Renderer": {}, "Material_Values": {"color": [0.25, 0.26, 0.28, 1]}, "Collider": {}}},
        {"id": ident(), "name": "Tiers table", "position": [x, SHAKER_TOP, z],
         "components": {"Gallery_Shaker": {"origin": [x, SHAKER_TOP, z], "reach": SHAKE_REACH, "move": SHAKE_MOVE, "hold": SHAKE_HOLD}},
         "children": [{"id": ident(), "name": "Tiers table top", "position": [0, slab / 2, 0], "scale": [1.3, slab, 0.5],
                       "components": {"Mesh_Renderer": {}, "Material_Values": {"color": [0.06, 0.06, 0.07, 1]}}}] + trays},
        {"id": ident(), "name": "Tiers table label", "position": [x, 0.45, z + 0.55],
         "components": {"World_Widget": {"asset": LABEL_UI, "size": [380, 88], "scale": 0.006, "passive": True},
                        "Gallery_Label": {"title": "Sloshing", "detail": ""},
                        "Slosh_Station": {"fluids": fluids}}},
    ]


def cart(ident, table, ids):
    """A cart on ice carrying a beaker of water as a child (its liquid acts back on it: Dodge eq. 3.4b), between
    the two tables, on a track with stops at its ends; Gallery_Cart sends it the other way every CART_EVERY s, and
    between, the water sloshing pulls it back and forth. Its label tells the slosh as the tables' do."""
    x, z = CART
    half = CART_HALF
    profile, wall, _, _ = CART_BEAKER
    beaker = ident()
    walls = vessel_walls(ident, "Cart beaker", 0, 0, half[1] + wall, profile, wall)
    for w in walls:
        w["components"]["Collider"] = {"density": 100, "friction": 0}
    track_top = 0.02
    stops = [{"id": ident(), "name": f"Cart track stop {k}", "position": [x + s * (CART_TRACK / 2 + 0.05), track_top + 0.1, z],
              "scale": [0.1, 0.2, 0.5], "components": {"Mesh_Renderer": {}, "Material_Values": {"color": [0.25, 0.26, 0.28, 1]},
                                                     "Collider": {}}}
             for k, s in enumerate((-1, 1))]
    return [
        {"id": ident(), "name": "Cart track", "position": [x, track_top / 2, z], "scale": [CART_TRACK + 0.2, track_top, 0.5],
         "components": {"Mesh_Renderer": {}, "Material_Values": {"color": [0.78, 0.86, 0.92, 1]}, "Collider": {"friction": 0}}},
        *stops,
        {"id": ident(), "name": "Cart", "position": [x, track_top + half[1], z],
         "components": {"Rigid_Body": {}, "Collider": {"kind": "Box", "size": list(half), "density": CART_DENSITY, "friction": 0},
                        "Gallery_Cart": {"speed": CART_SPEED, "every": CART_EVERY}},
         "children": [{"id": ident(), "name": "Cart body", "scale": [2 * half[0], 2 * half[1], 2 * half[2]],
                       "components": {"Mesh_Renderer": {}, "Material_Values": {"color": [0.55, 0.2, 0.18, 1]}}},
                      *walls,
                      vessel_fluid(beaker, "Cart beaker", "water", 293.15, table, ids, 0, 0, half[1] + wall, CART_BEAKER, "Mechanical")]},
        {"id": ident(), "name": "Cart label", "position": [x, 0.45, z + 0.6],
         "components": {"World_Widget": {"asset": LABEL_UI, "size": [380, 88], "scale": 0.006, "passive": True},
                        "Gallery_Label": {"title": "Water on a cart", "detail": ""},
                        "Slosh_Station": {"fluids": [beaker]}}},
    ]


def poured(ident, table, ids):
    """A beaker of water as a volume of fluid on a pedestal, poured into from a spout over its middle; a thin column
    of water from the spout to the rim shows the stream (the stream itself is not simulated: only what it pours and
    the air it takes in). Its label tells the water as the stations' do."""
    x, z = POURED
    profile, wall, _, _ = POURED_BEAKER
    floor = PEDESTAL_TOP + wall
    rim = profile[-1][1]
    beaker = ident()
    # Under the air, whose density breaks a Stream's drops (Pilch & Erdman) where they fall fast enough.
    fluid = vessel_fluid(beaker, "Poured beaker", "water", 293.15, table, ids, x, z, floor, POURED_BEAKER, "Vof", DENSITY["air"])
    fluid["components"]["Fluid_Vessel"].update({"cells": VOF_BEAKER_CELLS, "form": VOF_FORM, "pour_height": rim + POURED_FALL,
                                                "pour_spout": POURED_SPOUT, "pour": POURED_FLOW})
    fluid["components"]["Gallery_Pour"] = {"flow": POURED_FLOW, "rise": POURED_RISE, "every": POURED_EVERY, "lasts": POURED_LASTS}
    spout = floor + rim + POURED_FALL
    return [
        {"id": ident(), "name": "Poured beaker pedestal", "position": [x, PEDESTAL_TOP / 2, z], "scale": [0.8, PEDESTAL_TOP, 0.8],
         "components": {"Mesh_Renderer": {}, "Material_Values": {"color": [0.25, 0.26, 0.28, 1]}, "Collider": {}}},
        *vessel_walls(ident, "Poured beaker", x, z, floor, profile, wall),
        fluid,
        {"id": ident(), "name": "Poured beaker spout", "position": [x, spout + 0.15, z], "scale": [0.03, 0.3, 0.03],
         "components": {"Mesh_Renderer": {"shape": "Cylinder"}, "Material_Values": {"color": [0.6, 0.62, 0.65, 1]}}},
        {"id": ident(), "name": "Poured beaker stream", "position": [x, floor + rim + POURED_FALL / 2, z],
         "scale": [0.006, POURED_FALL, 0.006],
         "components": {"Mesh_Renderer": {"shape": "Cylinder", "material": GLASS}}},
        {"id": ident(), "name": "Poured beaker label", "position": [x, 0.45, z + 0.55],
         "components": {"World_Widget": {"asset": LABEL_UI, "size": [380, 88], "scale": 0.006, "passive": True},
                        "Gallery_Label": {"title": "Poured water", "detail": ""},
                        "Fluid_Station": {"fluid": beaker, "name": "Water poured, pulsing"}}},
    ]


def box_volume_to(profile, level, depth):
    """m3 of a box of that profile (x half its width) and half depth to a level: 4 depth (r0 t + s t^2 / 2)."""
    total = 0.0
    for (r0, y0), (r1, y1) in zip(profile, profile[1:]):
        if level <= y0:
            break
        t = min(level, y1) - y0
        s = (r1 - r0) / (y1 - y0)
        total += 4 * depth * (r0 * t + s * t * t / 2)
    return total


def tanks(ident, table, ids):
    """OpenFOAM's damBreak tank, a box with a gate and a block, and sloshingTank2D's at a hundredth, which a parent
    rolls (Gallery_Roller); each on a pedestal, with a label that tells its water."""
    x, z = TANKS
    entities = []
    profile, wall, _, _ = DAM
    floor = PEDESTAL_TOP + wall
    dam = ident()
    fluid = vessel_fluid(dam, "Dam break tank", "water", 293.15, table, ids, x, z, floor, DAM, "Shallow")
    mass = DENSITY["water"] * DAM_COLUMN * DAM[3] * 2 * TANK_DEPTH  # the column behind the gate
    fluid["components"]["Fluid_Vessel"].update({"mass": round(mass, 6), "box": TANK_DEPTH, "obstacle": DAM_OBSTACLE,
                                                "gate": round(DAM_COLUMN - profile[0][0], 6), "cells": VOF_BEAKER_CELLS})
    entities += [
        {"id": ident(), "name": "Dam break tank pedestal", "position": [x, PEDESTAL_TOP / 2, z], "scale": [1.0, PEDESTAL_TOP, 0.5],
         "components": {"Mesh_Renderer": {}, "Material_Values": {"color": [0.25, 0.26, 0.28, 1]}, "Collider": {}}},
        fluid,
        {"id": ident(), "name": "Dam break tank block", "position": [x + (DAM_OBSTACLE[0] + DAM_OBSTACLE[1]) / 2, floor + DAM_OBSTACLE[2] / 2, z],
         "scale": [DAM_OBSTACLE[1] - DAM_OBSTACLE[0], DAM_OBSTACLE[2], 2 * TANK_DEPTH],
         "components": {"Mesh_Renderer": {}, "Material_Values": {"color": [0.6, 0.62, 0.65, 1]}}},
        {"id": ident(), "name": "Dam break tank label", "position": [x, 0.45, z + 0.4],
         "components": {"World_Widget": {"asset": LABEL_UI, "size": [380, 88], "scale": 0.006, "passive": True},
                        "Gallery_Label": {"title": "Dam break", "detail": ""},
                        "Fluid_Station": {"fluid": dam, "name": "Water, a dam break"}}},
    ]
    zr = z + 1.6
    profile, wall, _, level = ROLLING
    lift = 0.03  # m of air under its floor, for its corners as it rolls
    tank = ident()
    rolling = vessel_fluid(tank, "Rolling tank", "water", 293.15, table, ids, 0, 0, 0, ROLLING, "Mechanical")
    rolling["components"]["Fluid_Vessel"].update({"mass": round(DENSITY["water"] * box_volume_to(profile, level, TANK_DEPTH), 6),
                                                  "box": TANK_DEPTH, "cells": VOF_BEAKER_CELLS})
    entities += [
        {"id": ident(), "name": "Rolling tank pedestal", "position": [x, PEDESTAL_TOP / 2, zr], "scale": [0.8, PEDESTAL_TOP, 0.4],
         "components": {"Mesh_Renderer": {}, "Material_Values": {"color": [0.25, 0.26, 0.28, 1]}, "Collider": {}}},
        {"id": ident(), "name": "Rolling tank", "position": [x, PEDESTAL_TOP + lift + wall, zr],
         "components": {"Gallery_Roller": {"amplitude": ROLL_AMPLITUDE, "period": ROLL_PERIOD, "on": False}},
         "children": [rolling]},
        {"id": ident(), "name": "Rolling tank label", "position": [x, 0.45, zr + 0.35],
         "components": {"World_Widget": {"asset": LABEL_UI, "size": [380, 88], "scale": 0.006, "passive": True},
                        "Gallery_Label": {"title": "Rolling tank", "detail": ""},
                        "Slosh_Station": {"fluids": [tank]}}},
    ]
    return entities


def floor_slab(own, name, x0, x1, z0, z1):
    """A piece of the floor of the hall, its top at 0, from x0 to x1 and z0 to z1."""
    return {"id": own, "name": name, "position": [(x0 + x1) / 2, -SLAB / 2, (z0 + z1) / 2], "scale": [x1 - x0, SLAB, z1 - z0],
            "components": {"Mesh_Renderer": {}, "Material_Values": {"color": [0.42, 0.42, 0.40, 1]}, "Collider": {}}}


def pits(ident, table, ids):
    """The floor behind the vessels with a pit of gas in it for each of PITS: its walls, its bottom, a ramp down
    from its front edge, the gas up to the floor, a speaker at the bottom against its back wall and a label."""
    entities = []
    edges = sorted(x for _, _, _, x in PITS)
    # The floor around the pits: a strip behind them and pieces between them, across their length.
    entities.append(floor_slab(ident(), "Floor behind the pits", -HALL_HALF[0], HALL_HALF[0], HALL_BACK, PIT_BACK))
    x = -HALL_HALF[0]
    for k, middle in enumerate(edges + [None]):
        right = HALL_HALF[0] if middle is None else middle - PIT_HALF_WIDTH
        entities.append(floor_slab(ident(), f"Floor beside the pits {k}", x, right, PIT_BACK, PIT_FRONT))
        if middle is not None:
            x = middle + PIT_HALF_WIDTH
    concrete = {"Mesh_Renderer": {}, "Material_Values": {"color": [0.36, 0.36, 0.35, 1]}, "Collider": {}}
    length = PIT_FRONT - PIT_BACK
    middle_z = (PIT_FRONT + PIT_BACK) / 2
    slope = math.radians(RAMP_DEGREES)
    run = PIT_DEPTH / math.tan(slope)
    along = PIT_DEPTH / math.sin(slope)
    for title, medium, kelvin, px in PITS:
        # The walls end under the floor, whose edge is the top of each, so no two faces lie in one plane.
        wall_y, wall_height = -(PIT_DEPTH + SLAB) / 2, PIT_DEPTH - SLAB
        walls = [
            ("bottom", [px, -PIT_DEPTH - SLAB / 2, middle_z], [2 * PIT_HALF_WIDTH, SLAB, length]),
            ("west", [px - PIT_HALF_WIDTH - SLAB / 2, wall_y, middle_z], [SLAB, wall_height, length + 2 * SLAB]),
            ("east", [px + PIT_HALF_WIDTH + SLAB / 2, wall_y, middle_z], [SLAB, wall_height, length + 2 * SLAB]),
            ("back", [px, wall_y, PIT_BACK - SLAB / 2], [2 * PIT_HALF_WIDTH, wall_height, SLAB]),
        ]
        for side, position, scale in walls:
            entities.append({"id": ident(), "name": f"{title} {side}", "position": position, "scale": scale, "components": concrete})
        # The ramp: a slab whose top runs from the front edge at the floor down to the bottom, turned about x so
        # that it rises toward +z; its middle is that of its top, moved down by half the slab along its up.
        up = (math.cos(slope), -math.sin(slope))  # (y, z) of the up of the slab
        top = (-PIT_DEPTH / 2, PIT_FRONT - run / 2)
        entities.append({"id": ident(), "name": f"{title} ramp",
                         "position": [px, top[0] - SLAB / 2 * up[0], top[1] - SLAB / 2 * up[1]],
                         "rotation_deg": [-RAMP_DEGREES, 0, 0], "scale": [2 * PIT_HALF_WIDTH, SLAB, along], "components": concrete})
        fluid = ident()
        entities.append({"id": fluid, "name": f"{title} gas", "position": [px, -PIT_DEPTH / 2, middle_z],
                         "components": {"Volume": {"extents": [PIT_HALF_WIDTH - 0.005, PIT_DEPTH / 2, length / 2 - 0.005]},
                                        "Fluid": {"density": 1000},
                                        "Fluid_Substance": {"medium": {"table": table, "row": ids[medium]}, "temperature": kelvin},
                                        "Water": {}, "Gas_Column": {"above": GAS_ABOVE}}})
        entities.append({"id": ident(), "name": f"{title} speaker", "position": [px, -PIT_DEPTH + 0.5, PIT_BACK + 0.3],
                         "scale": [0.4, 0.6, 0.3],
                         "components": {"Mesh_Renderer": {}, "Material_Values": {"color": [0.08, 0.08, 0.09, 1]}, "Collider": {},
                                        "Audio_Source": {"sound": NOISE, "volume": 0.5, "loop": True, "playing": True, "spatial": True,
                                                         "min_distance": 1, "max_distance": 9}}})
        entities += singer(ident, f"{title} singer", px - 0.8, -PIT_DEPTH, PIT_BACK + 1.4)
        entities.append({"id": ident(), "name": f"{title} label", "position": [px + PIT_HALF_WIDTH + 0.9, 0.45, PIT_FRONT + 0.3],
                         "components": {"World_Widget": {"asset": LABEL_UI, "size": [380, 88], "scale": 0.006, "passive": True},
                                        "Gallery_Label": {"title": title, "detail": ""},
                                        "Fluid_Station": {"fluid": fluid, "name": title.removesuffix(" pit")}}})
    return entities


def candle(ident):
    """The candle of the CO2 pit: its wax and its flame, both on the lift, the flame a Gas_Candle that lights."""
    x, y, z = CANDLE_LIFT
    lift = {"reach": CANDLE_REACH, "move": CANDLE_MOVE, "hold": CANDLE_HOLD}
    wax = [x, y - CANDLE_HEIGHT / 2, z]
    return [
        {"id": ident(), "name": "Candle", "position": wax, "scale": [0.022, CANDLE_HEIGHT, 0.022],
         "components": {"Mesh_Renderer": {"shape": "Cylinder"}, "Material_Values": {"color": [0.93, 0.91, 0.85, 1]},
                        "Gallery_Lift": {"origin": wax, **lift}}},
        {"id": ident(), "name": "Candle flame", "position": [x, y + 0.012, z], "scale": [0.012, 0.025, 0.012],
         "components": {"Mesh_Renderer": {"shape": "Sphere"}, "Material_Values": {"color": [1, 0.8, 0.5, 1]},
                        "Point_Light": {"color": [1, 0.72, 0.38], "intensity": 1, "range": 4, "radius": 0.006,
                                        "shadows": False, "indirect": 1, "scattering": 1},
                        "Gas_Candle": {"burn": 6.75}, "Gallery_Lift": {"origin": [x, y + 0.012, z], **lift}}},
    ]


def singer(ident, name, x, ground, z):
    """A figure standing on the ground at (x, z) that sings the vowels from its mouth, MOUTH over the ground: its
    Vocal_Tract fills with what is there (in a pit, its gas, 0.8 m under its top), so its formants move."""
    colour = [0.62, 0.5, 0.36, 1]
    return [
        {"id": ident(), "name": f"{name} body", "position": [x, ground + 0.72, z], "scale": [0.36, 1.44, 0.36],
         "components": {"Mesh_Renderer": {"shape": "Cylinder"}, "Material_Values": {"color": colour}, "Collider": {}}},
        {"id": ident(), "name": name, "position": [x, ground + MOUTH, z], "scale": [0.24, 0.26, 0.24],
         "components": {"Mesh_Renderer": {"shape": "Sphere"}, "Material_Values": {"color": colour},
                        "Audio_Source": {"sound": VOWELS, "volume": 1, "loop": True, "playing": True, "spatial": True,
                                         "min_distance": 1, "max_distance": SINGER_REACH},
                        "Vocal_Tract": {}}},
    ]


def rooms(ident):
    """Each of ROOMS: its floor, walls, ceiling and the wall of its doorway, each with the Acoustic_Surface of its
    material; a zone of its inside whose Audio_Reverb rings as rays measure it (Measured_Reverb); a speaker that
    claps against its back wall, sent to the reverb whole; and a label outside its door."""
    entities = []
    hx, hy, hz = ROOM_HALF
    z = ROOM_FRONT - hz
    w = ROOM_WALL
    for title, x, floor, walls, ceiling, colour in ROOMS:
        def part(name, position, scale, material, rgba=colour):
            return {"id": ident(), "name": f"{title} {name}", "position": position, "scale": scale,
                    "components": {"Mesh_Renderer": {}, "Material_Values": {"color": rgba}, "Collider": {},
                                   "Acoustic_Surface": {"material": material}}}
        side = (2 * hx - DOOR[0]) / 2
        entities += [
            part("floor", [x, 0.01, z], [2 * hx, 0.02, 2 * hz], floor, [c * 0.8 for c in colour[:3]] + [1]),
            part("ceiling", [x, 2 * hy + w / 2, z], [2 * hx + 2 * w, w, 2 * hz + 2 * w], ceiling, [0.85, 0.85, 0.82, 1]),
            part("west wall", [x - hx - w / 2, hy, z], [w, 2 * hy, 2 * hz + 2 * w], walls),
            part("east wall", [x + hx + w / 2, hy, z], [w, 2 * hy, 2 * hz + 2 * w], walls),
            part("back wall", [x, hy, z - hz - w / 2], [2 * hx, 2 * hy, w], walls),
            part("front wall west", [x - hx + side / 2, hy, ROOM_FRONT + w / 2], [side, 2 * hy, w], walls),
            part("front wall east", [x + hx - side / 2, hy, ROOM_FRONT + w / 2], [side, 2 * hy, w], walls),
            part("lintel", [x, (2 * hy + DOOR[1]) / 2, ROOM_FRONT + w / 2], [DOOR[0], 2 * hy - DOOR[1], w], walls),
        ]
        room = ident()
        entities.append({"id": room, "name": f"{title} reverb", "position": [x, hy, z],
                         "components": {"Volume": {"extents": [hx, hy, hz]},
                                        "Audio_Reverb": {"room_size": 0.5, "damping": 0.5, "wet": 1, "width": 1},
                                        "Measured_Reverb": {}}})
        entities.append({"id": ident(), "name": f"{title} speaker", "position": [x, 1.2, z - hz + 0.3], "scale": [0.4, 0.6, 0.3],
                         "components": {"Mesh_Renderer": {}, "Material_Values": {"color": [0.08, 0.08, 0.09, 1]}, "Collider": {},
                                        "Audio_Source": {"sound": CLAP, "volume": 0.6, "loop": True, "playing": True, "spatial": True,
                                                         "reverb": 1, "min_distance": 1, "max_distance": 20}}})
        entities.append({"id": ident(), "name": f"{title} label", "position": [x + DOOR[0] / 2 + 1.4, 1.4, ROOM_FRONT + w + 0.02],
                         "components": {"World_Widget": {"asset": LABEL_UI, "size": [380, 88], "scale": 0.006, "passive": True},
                                        "Gallery_Label": {"title": title, "detail": ""},
                                        "Room_Station": {"room": room, "name": title}}})
    return entities


def keep_ids(entities, scene):
    """Gives each entity the id it has in scene (a scene read), found by the path of its names, and what refers to
    it the same; one scene lacks loses its id. Returns the names of those, and of what still refers to them."""
    have = {}

    def index(es, prefix):
        for e in es:
            path = prefix + e.get("name", "")
            have[path] = e["id"]
            index(e.get("children", []), path + "/")

    index(scene["entities"], "")
    moved, new = {}, {}

    def match(es, prefix):
        for e in es:
            path = prefix + e.get("name", "")
            if path in have:
                moved[e["id"]] = have[path]
            else:
                new[e["id"]] = path
            match(e.get("children", []), path + "/")

    match(entities, "")
    dangling = []

    def swap(value, where):
        if isinstance(value, dict):
            for key in list(value):
                if key == "id":
                    if value[key] in new:
                        del value[key]
                    else:
                        value[key] = moved.get(value[key], value[key])
                else:
                    value[key] = swap(value[key], where + "." + key)
            return value
        if isinstance(value, list):
            return [swap(v, where) for v in value]
        if isinstance(value, str):
            if value in new:
                dangling.append("%s refers to %s" % (where, new[value]))
            return moved.get(value, value)
        return value

    for e in entities:
        swap(e, e.get("name", ""))
    return sorted(new.values()), dangling


def ideal_gas(rows, name, kelvin, pascal=101325.0):
    """kg/m3 of a gas row of fluid_medium.records by the ideal gas, p M / (R T), R of CODATA 2018."""
    molar = next(r for r in rows["rows"] if r["name"] == name)["values"]["molar_mass"]
    return pascal * molar / (8.314462618 * kelvin)


def main():
    rows = json.load(open(sys.argv[1]))
    table = rows["records"]
    ids = {r["name"]: r["id"] for r in rows["rows"]}
    DENSITY["air"] = ideal_gas(rows, "air", 293.15)
    DENSITY["sulfur_hexafluoride"] = ideal_gas(rows, "sulfur_hexafluoride", 293.15)
    serial = [0x100]

    def ident():
        serial[0] += 1
        return "0x%016x" % serial[0]

    entities = [
        {"id": ident(), "name": "Sky", "components": {"Sky": {"luminance": [4456.338, 5941.784, 8276.057], "use_background": False, "atmosphere": False}}},
        {"id": ident(), "name": "Sun", "rotation_deg": [-55, 30, 0], "components": {"Arrow": {}, "Sun": {"color": [1, 0.95, 0.86], "disc": False}}},
        floor_slab(ident(), "Floor", -HALL_HALF[0], HALL_HALF[0], PIT_FRONT, HALL_HALF[1]),
        {"id": ident(), "name": "Visitor start", "position": [0, 0.7, 6],
         "components": {"Arrow": {"color": [0.47, 0.84, 0.55]}, "Spawn_Point": {"prefab": SWIMMER, "players": True}}},
    ]
    count = len(STATIONS)
    for n, (title, medium, kelvin, vessel, probes, stem) in enumerate(STATIONS):
        x = (n - (count - 1) / 2) * SPACING
        entities.append({"id": ident(), "name": f"{title} pedestal", "position": [x, PEDESTAL_TOP / 2, 0],
                         "scale": [1.3, PEDESTAL_TOP, 1.3],
                         "components": {"Mesh_Renderer": {}, "Material_Values": {"color": [0.25, 0.26, 0.28, 1]}, "Collider": {}}})
        profile, wall, _, level = vessel
        floor = PEDESTAL_TOP + wall + stem
        if stem > 0:
            # A stem and a foot of glass under the bowl.
            entities.append({"id": ident(), "name": f"{title} stem", "position": [x, PEDESTAL_TOP + stem / 2, 0],
                             "scale": [0.03, stem, 0.03], "components": {"Mesh_Renderer": {"shape": "Cylinder", "material": GLASS}, "Collider": {}}})
            entities.append({"id": ident(), "name": f"{title} foot", "position": [x, PEDESTAL_TOP + 0.006, 0],
                             "scale": [0.3, 0.012, 0.3], "components": {"Mesh_Renderer": {"shape": "Cylinder", "material": GLASS}}})
        entities += vessel_walls(ident, title, x, 0, floor, profile, wall)
        fluid = ident()
        if medium in GAS_STATIONS:
            entities.append(vessel_fluid(fluid, title, medium, kelvin, table, ids, x, 0, floor, vessel, "Shallow",
                                         DENSITY["air"], POUR))
            # The nozzle it pours from, over the middle of the tank.
            entities.append({"id": ident(), "name": f"{title} nozzle", "position": [x, floor + profile[-1][1] + 0.25, 0],
                             "scale": [0.05, 0.3, 0.05],
                             "components": {"Mesh_Renderer": {"shape": "Cylinder"}, "Material_Values": {"color": [0.6, 0.62, 0.65, 1]}}})
        else:
            entities.append(vessel_fluid(fluid, title, medium, kelvin, table, ids, x, 0, floor, vessel))
        top = floor + level
        if medium == "ethanol_water_12_vol":
            # The rest of the bottle beside the glass.
            bottle = (BOTTLE, 0.005, None, 0.58)
            bx, bfloor = x + 0.5, PEDESTAL_TOP + 0.005
            entities += vessel_walls(ident, f"{title} bottle", bx, 0, bfloor, BOTTLE, 0.005)
            entities.append(vessel_fluid(ident(), f"{title} bottle", medium, kelvin, table, ids, bx, 0, bfloor, bottle))
        for k, (probe, density, half) in enumerate(probes):
            entities.append({"id": ident(), "name": f"{title} {probe.lower()}",
                             "position": [x + (k - (len(probes) - 1) / 2) * 2.2 * half, top + 0.2, 0.0],
                             "scale": [2 * half] * 3,
                             "components": {"Mesh_Renderer": {}, "Material_Values": {"color": [0.55, 0.38, 0.2, 1] if probe == "Oak" else [0.6, 0.62, 0.65, 1]},
                                            "Rigid_Body": {}, "Collider": {"density": density}}})
        entities.append({"id": ident(), "name": f"{title} label", "position": [x, 0.45, 0.85],
                         "components": {"World_Widget": {"asset": LABEL_UI, "size": [380, 88], "scale": 0.006, "passive": True},
                                        "Gallery_Label": {"title": title, "detail": ""},
                                        "Fluid_Station": {"fluid": fluid, "name": title}}})
    entities += pits(ident, table, ids)
    # One more singer, in the air by where a visitor comes in: the voice as it was sung.
    entities += singer(ident, "Singer in the air", 0, 0, 3.5)
    entities += rooms(ident)
    entities += shaking_table(ident, table, ids)
    entities += tiers_table(ident, table, ids)
    # The panel over the game, hidden until G, showing the water first.
    water = next(e["id"] for e in entities if e["name"] == "Water fluid")
    entities.append({"id": ident(), "name": "Gallery panel", "visible": False,
                     "components": {"UI_Screen": {"asset": PANEL_UI, "order": 10, "entity": water, "input": "Modal", "back": True}}})
    # After everything else, so the ids before it stay.
    entities += cart(ident, table, ids)
    entities += poured(ident, table, ids)
    entities += tanks(ident, table, ids)
    entities += candle(ident)
    if len(sys.argv) > 2:
        new, dangling = keep_ids(entities, json.load(open(sys.argv[2])))
        for name in new:
            print("new, without an id: " + name, file=sys.stderr)
        for line in dangling:
            print("set after the write: " + line, file=sys.stderr)
    json.dump({"entities": entities}, sys.stdout, indent=1)


if __name__ == "__main__":
    main()
