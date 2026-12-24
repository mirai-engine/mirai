"""The document of demo/assets/fluid_gallery/gallery_panel.ui, in the looks of the water lab: the panel of the gallery
of fluids (demo/game/gallery_panel.odin). Its controls are named as the game reads them; the bound ones write
their fields themselves.

    python plugins/fluid_media/fits/gallery_panel.py > panel.json
    (from demo/) mirai ui write fluid_gallery/gallery_panel.ui panel.json --project .
"""
import json, sys

ID = "c97211e2195faf2ee2e3dd51c3160f4f"  # the scene's UI_Screen names the panel by it

CONTROL = {"fill": "#1e2434", "stroke": "#5a6e96", "track": "#343a4c", "knob": "#ebf0fa", "mark": "#78a0ff",
           "radius": 6, "border": 1, "size": 15, "color": "#ffffff", "hover": {"stroke": "#8ca5d7"}}
LABEL = {"size": 15, "color": "#c8d2e6", "text_y": "center"}
VALUE = {"size": 15, "color": "#ffffff", "text_y": "center"}
HEAD = {"font": "semibold", "size": 17, "color": "#9fd3e6"}


def text(key, words, look=LABEL, width=None, fields=None, name=""):
    """A text of the table under key; each {name} or {name:format} of fields shows the path it names."""
    for a, b in fields or []:
        words = words.replace("{" + a + "}", "{" + b + "}").replace("{" + a + ":", "{" + b + ":")
    n = {"name": name, "kind": "Text", "text": words, "key": key, "look": look}
    if width:
        n["width"], n["height"] = width, 26
    return n


def row(name, key, label, control, fields=None):
    return {"name": name + "_row", "kind": "Box", "gap": 10, "align_y": "center",
            "children": [text(key, label, width=170, fields=fields), control]}


def control(name, kind, bind=None, options=None, rng=None, width=200, height=26):
    n = {"name": name, "kind": kind, "look": CONTROL, "width": width, "height": height}
    if options:
        n["text"] = options
    if bind:
        n["bind_value"] = bind
    if rng:
        n["range"] = rng
    return n


def column(name, key, title, children):
    return {"name": name + "_column", "kind": "Box", "direction": "column", "gap": 8,
            "children": [text(key, title, HEAD, name=name + "_title")] + children}


stations = "|".join(f"{n}={i}" for i, n in enumerate(
    ["Water", "Wine base", "Glycerol", "Mercury", "Solder", "Aluminium", "Iron", "SF6 tank", "CO2 pit", "SF6 pit"]))

station = column("station", "gallery_panel.station", "Station", [
    row("station", "gallery_panel.fluid", "Fluid", control("station", "Dropdown", options=stations)),
    row("temperature", "gallery_panel.temperature", "Temperature (K)",
        control("temperature", "Slider", bind="Fluid_Substance.temperature", rng=[100, 2500, 5])),
    text("gallery_panel.kelvin", "{t:1} K", VALUE, fields=[("t", "Fluid_Substance.temperature")], name="kelvin"),
    row("humidity", "gallery_panel.humidity", "Humidity (%), a gas: {h:0}",
        control("humidity", "Slider", bind="Fluid_Substance.humidity", rng=[0, 100, 5]), [("h", "Fluid_Substance.humidity")]),
    text("gallery_panel.density", "Density {rho:1} kg/m3, viscosity {mu:5} Pa s", VALUE,
         fields=[("rho", "Fluid_Properties.density"), ("mu", "Fluid_Properties.viscosity")], name="density"),
    text("gallery_panel.speed", "Sound {c:0} m/s, surface tension {sigma:4} N/m", VALUE,
         fields=[("c", "Fluid_Properties.sound_speed"), ("sigma", "Fluid_Properties.surface_tension")], name="sound"),
    text("gallery_panel.taken", "Sound taken at 0.4, 2.5, 16 kHz: {a:5}, {b:4}, {c:3} Np/m", VALUE,
         fields=[("a", "Fluid_Properties.sound_absorption.0"), ("b", "Fluid_Properties.sound_absorption.1"),
                 ("c", "Fluid_Properties.sound_absorption.2")], name="taken"),
])

motion = column("motion", "gallery_panel.motion", "Motion", [
    row("motion", "gallery_panel.shaken", "Shaking table",
        control("motion", "Dropdown", bind="Gallery_Panel_State.motion", options="Still=Still|First mode=Mechanical|Shallow water=Shallow|Volume of fluid=Vof")),
    row("form", "gallery_panel.form", "Volume of fluid",
        control("form", "Selector", bind="Gallery_Panel_State.form", options="Minimal|Complete|Bounded")),
    row("forces", "gallery_panel.forces", "Its forces",
        control("forces", "Selector", bind="Gallery_Panel_State.forces", options="None|Viscous|Capillary")),
    row("mode", "gallery_panel.mode", "It runs on",
        control("mode", "Dropdown", bind="Gallery_Panel_State.mode", options="CPU=Cpu|GPU, drawn=Gpu_View|GPU, synced=Gpu_Synced")),
    row("passes", "gallery_panel.passes", "Pressure passes",
        control("passes", "Selector", bind="Gallery_Panel_State.passes", options="By mode=By_Mode|Until solved=Until_Solved|All 30=All")),
    row("pour_form", "gallery_panel.pour_form", "A pour",
        control("pour_form", "Selector", bind="Gallery_Panel_State.pour_form", options="Source|Stream")),
    row("dam_motion", "gallery_panel.dam_motion", "Dam break",
        control("dam_motion", "Dropdown", bind="Gallery_Panel_State.dam_motion", options="Still=Still|First mode=Mechanical|Shallow water=Shallow|Volume of fluid=Vof")),
    row("gate", "gallery_panel.gate", "Its gate",
        control("gate", "Selector", bind="Gallery_Panel_State.gate", options="Held|Lifted")),
    row("tank_motion", "gallery_panel.tank_motion", "Rolling tank",
        control("tank_motion", "Dropdown", bind="Gallery_Panel_State.tank_motion", options="Still=Still|First mode=Mechanical|Shallow water=Shallow|Volume of fluid=Vof")),
    row("roll", "gallery_panel.roll", "Its roll",
        control("roll", "Selector", bind="Gallery_Panel_State.roll", options="Still|Rolling")),
    row("cells", "gallery_panel.cells", "Cells across: {n}",
        control("cells", "Slider", bind="Gallery_Panel_State.cells", rng=[8, 32, 8]), [("n", "Gallery_Panel_State.cells")]),
    text("gallery_panel.cost", "Vessels {ms:2} ms a step", VALUE, fields=[("ms", "Gallery_Panel_State.ms")], name="cost"),
    text("gallery_panel.substeps", "{n:1} substeps a step, all told; {k:1} solver steps each", VALUE,
         fields=[("n", "Gallery_Panel_State.substeps"), ("k", "Gallery_Panel_State.solver")], name="substeps"),
    text("gallery_panel.dropped", "Steps left unfinished in the last second: {d}", LABEL,
         fields=[("d", "Gallery_Panel_State.dropped")], name="dropped"),
    text("gallery_panel.device", "Synced steps on the GPU: {d:0} %", LABEL,
         fields=[("d", "Gallery_Panel_State.device")], name="device"),
])

sound = column("sound", "gallery_panel.sound", "Sound", [
    row("output", "gallery_panel.output", "Heard on",
        control("output", "Selector", bind="Audio_Output.kind", options="Speakers|Headphones")),
    row("eq_depth", "gallery_panel.eq_depth", "Highs lost",
        control("eq_depth", "Selector", bind="Audio_Output.eq_depth", options="Steam Audio=Steam_Audio|Deep=Deep")),
    row("bubble_gas", "gallery_panel.bubble_gas", "Bubble air at",
        control("bubble_gas", "Selector", bind="Water_Settings.bubble_gas", options="Liquid|Room")),
    row("bubble_ring", "gallery_panel.bubble_ring", "Bubbles ring",
        control("bubble_ring", "Selector", bind="Water_Settings.bubble_ring", options="By liquid=Own|Nearest bank=Nearest")),
    row("pour", "gallery_panel.pour", "A pour's air",
        control("pour", "Selector", bind="Water_Settings.pour", options="Sized|Bank|Silent")),
    row("wall", "gallery_panel.wall", "A wave against the wall",
        control("wall", "Selector", bind="Water_Settings.wall", options="Topliss|Hemisphere=Pocket|Impact|Silent")),
    row("reverb_model", "gallery_panel.reverb_model", "Room reverb",
        control("reverb_model", "Selector", bind="Audio_Output.reverb_model", options="Plate|Network|Scattering")),
    row("network_filter", "gallery_panel.network_filter", "Its delay lines",
        control("network_filter", "Selector", bind="Audio_Output.network_filter", options="Two stages=Two_Stage|EQ=Equalizer")),
    row("reflection_width", "gallery_panel.reflection_width", "Stereo reflections",
        control("reflection_width", "Selector", bind="Audio_Output.reflection_width", options="Mid|Stereo")),
    row("gas_absorption", "gallery_panel.gas_absorption", "A gas takes sound",
        control("gas_absorption", "Selector", bind="Fluid_Media_Settings.gas_absorption", options="Relaxing|Classical")),
    row("formants", "gallery_panel.formants", "Voices in a gas",
        control("formants", "Selector", bind="Audio_Output.formants", options="Fant=Wall|By k=Scaled|Off")),
    row("reflection_head", "gallery_panel.reflection_head", "Head, headphones",
        control("reflection_head", "Selector", bind="Audio_Output.reflection_head", options="Sphere|Pinna|Torso")),
    row("diffraction", "gallery_panel.diffraction", "Around edges",
        control("diffraction", "Selector", bind="Audio_Output.diffraction", options="UTD=Utd|BTM=Btm|Off")),
    row("crossing", "gallery_panel.crossing", "Across a surface",
        control("crossing", "Selector", bind="Audio_Output.crossing", options="Plane wave=Plane_Wave|Evanescent")),
    row("order", "gallery_panel.order", "Reflections: order {o}",
        control("order", "Slider", bind="Acoustics_Settings.order", rng=[0, 2, 1]), [("o", "Acoustics_Settings.order")]),
    row("rays", "gallery_panel.rays", "Rays a frame: {r}",
        control("rays", "Slider", bind="Acoustics_Settings.rays", rng=[0, 64, 4]), [("r", "Acoustics_Settings.rays")]),
])

light = column("light", "gallery_panel.light", "Light", [
    row("emissivity", "gallery_panel.emissivity", "A melt's glow",
        control("emissivity", "Selector", bind="Fluid_Media_Settings.emissivity", options="Spectral|Grey")),
    row("candle", "gallery_panel.candle", "The pit's candle",
        control("candle", "Selector", bind="Fluid_Media_Settings.candle", options="Full|Simple|Off")),
    row("view", "gallery_panel.view", "The pits' gas seen",
        control("view", "Selector", bind="Fluid_Media_Settings.view", options="Schlieren|Shadowgraph|Off")),
    row("knife_edge", "gallery_panel.knife_edge", "Its knife edge",
        control("knife_edge", "Selector", bind="Fluid_Media_Settings.knife_edge", options="Horizontal|Vertical")),
    row("knife", "gallery_panel.knife", "Light it leaves: {a:1} mm",
        control("knife", "Slider", bind="Fluid_Media_Settings.knife", rng=[0.1, 5, 0.1]), [("a", "Fluid_Media_Settings.knife")]),
    row("plume", "gallery_panel.plume", "The candle's plume",
        control("plume", "Selector", bind="Fluid_Media_Settings.plume", options="Drawn|In its layer=Layer")),
    row("gas_data", "gallery_panel.gas_data", "The gas's data",
        control("gas_data", "Selector", bind="Fluid_Media_Settings.gas_data", options="Papers|Simple")),
    row("shafts_unpatterned", "gallery_panel.shafts_unpatterned", "Even sun shafts",
        control("shafts_unpatterned", "Checkbox", bind="Water_Settings.shafts_unpatterned", width=18, height=18)),
    row("caustics_sharp", "gallery_panel.caustics_sharp", "Caustics of a point sun",
        control("caustics_sharp", "Checkbox", bind="Water_Settings.caustics_sharp", width=18, height=18)),
    row("light_unrippled", "gallery_panel.light_unrippled", "Light past still water",
        control("light_unrippled", "Checkbox", bind="Water_Settings.light_unrippled", width=18, height=18)),
])

root = {"name": "panel", "kind": "Box",
        "look": {"fill": "#0e121cf2", "stroke": "#50648c", "radius": 14, "border": 1,
                 "shadow": {"color": "#000000a0", "blur": 24, "y": 8}},
        "float": {"to": "Surface", "anchor": "Center", "pivot": "Center"},
        "flags": ["Wrap_Y"], "width": 1300, "direction": "column", "padding": 22, "gap": 12,
        "children": [
            text("gallery_panel.title", "Fluid Gallery", {"font": "semibold", "size": 26, "color": "#ffffff"}, name="title"),
            text("gallery_panel.hint", "A station's fluid, temperature and humidity, how the shaken vessels move, what the sound does, how the light is drawn, and what it costs. G opens it; Escape or Close closes it.",
                 LABEL, name="hint"),
            {"name": "columns", "kind": "Box", "gap": 28, "children": [{"name": "left", "kind": "Box", "direction": "column", "gap": 18,
                                                                 "children": [station, light]}, motion, sound]},
            {"name": "close", "kind": "Button", "look": CONTROL, "padding": 8,
             "children": [text("close", "Close")]},
        ]}

json.dump({"version": 1, "id": ID, "styles": {}, "animations": {}, "nodes": [root]}, sys.stdout, indent=1)
