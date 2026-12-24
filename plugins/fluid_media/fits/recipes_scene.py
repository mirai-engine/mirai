"""The documents of the recipes of fluid_media (recipes/, Create > Fluids): one entity each, a vessel of glass
(phys.Fluid_Vessel with a Vessel_Glass) holding a substance of fluid_medium.records at real sizes, whose liquid
sloshes as the vessel is moved (phys.Fluid_Motion.Mechanical).

    python plugins/fluid_media/fits/recipes_scene.py <rows.json from mirai records read> <out folder>
    (from demo/) mirai scene write plugins/fluid_media/recipes/<name>.prefab <out folder>/<name>.json
    then move it from demo/assets/plugins/fluid_media/recipes/ into recipes/
"""

import json
import math
import os
import sys

from gallery_scene import DENSITY, VESSEL_POINTS, volume_to

# name, label, medium, temperature (K), inside (radius, height) m bottom up, glass m, level m
RECIPES = [
    ("fluid_media_glass_of_water", "Glass of water", "water", 293.15,
     [(0.032, 0.0), (0.036, 0.1)], 0.002, 0.08),
    ("fluid_media_wine_glass", "Wine glass", "ethanol_water_12_vol", 293.15,
     [(0.025, 0.0), (0.04, 0.02), (0.045, 0.06), (0.04, 0.11)], 0.0015, 0.06),
    ("fluid_media_wine_bottle", "Wine bottle", "ethanol_water_12_vol", 293.15,
     [(0.037, 0.0), (0.037, 0.2), (0.014, 0.26), (0.0095, 0.3)], 0.004, 0.27),
    ("fluid_media_beaker_of_mercury", "Beaker of mercury", "mercury", 293.15,
     [(0.04, 0.0), (0.04, 0.1)], 0.002, 0.04),
    # Fused silica, clear, as the crucibles that hold molten metals in a lab.
    ("fluid_media_crucible_of_iron", "Crucible of molten iron", "iron", 1850.0,
     [(0.05, 0.0), (0.07, 0.12)], 0.006, 0.08),
]


def main():
    rows = json.load(open(sys.argv[1]))
    table = rows["records"]
    ids = {r["name"]: r["id"] for r in rows["rows"]}
    out = sys.argv[2]
    for name, label, medium, kelvin, profile, wall, level in RECIPES:
        padded = [list(p) for p in profile] + [[0, 0]] * (VESSEL_POINTS - len(profile))
        mass = DENSITY[medium] * volume_to(profile, level)
        entity = {"name": label, "components": {
            "Fluid": {"density": 1000},
            "Fluid_Vessel": {"mass": round(mass, 6), "count": len(profile), "profile": padded, "motion": "Mechanical"},
            "Vessel_Glass": {"thickness": wall},
            "Fluid_Substance": {"medium": {"table": table, "row": ids[medium]}, "temperature": kelvin},
            "Water": {}}}
        with open(os.path.join(out, name + ".json"), "w") as f:
            json.dump({"kind": "Prefab", "entities": [entity]}, f, indent=1)


if __name__ == "__main__":
    main()
