package eval

import "core:encoding/json"
import "core:mem"
import "core:mem/virtual"
import "core:strings"

// Sculpted variants are part assets under the Sculpted_Short material kind.
Sculpted_Cut :: enum {Short, Messy, Bob, Layered}
SCULPTED_ASSETS :: [Sculpted_Cut]string{
    .Short="Sculpted_Short", .Messy="Sculpted_Messy",
    .Bob="Sculpted_Bob", .Layered="Sculpted_Layered",
}

Trait_Info :: struct {name: string, min,max,default: f32}
Catalog :: struct {
    species: [1]string,
    archetypes: []string,
    hair_styles: [3]string,
    traits: []Trait_Info,
    facs: []string,
    fit_targets: [4]string,
}

HUMAN_TRAIT_NAMES :: [?]string{
    "gender", "muscle", "weight", "shoulder_width", "waist_width", "hip_width",
    "head_scale", "eye_size", "eye_spacing", "jaw_width", "chest_size", "arm_thickness",
    "leg_thickness", "age", "brow_height", "nose_width", "mouth_width", "cheek_fullness",
}

stature_valid :: proc(stature_mm: f32) -> bool {
    return stature_mm == 0 || (stature_mm >= 1450 && stature_mm <= 2050)
}

is_valid_human_trait :: proc(name: string) -> bool {
    for t in HUMAN_TRAIT_NAMES {if t == name {return true}}
    return false
}

describe_catalog :: proc(allocator := context.temp_allocator) -> Catalog {
    c := Catalog{species={"Human"},hair_styles={"None","Sculpted_Short","Cards_Swept"},
        fit_targets={"stature_mm","shoulder_breadth_mm","waist_width","hip_width"}}
    archetypes := [2]string{"Grounded", "Fortnite_Heroic"}
    c.archetypes = make([]string, len(archetypes), allocator)
    c.traits = make([]Trait_Info, len(HUMAN_TRAIT_NAMES), allocator)
    if len(c.archetypes) != len(archetypes) || len(c.traits) != len(HUMAN_TRAIT_NAMES) {
        delete(c.archetypes, allocator); delete(c.traits, allocator)
        return {}
    }
    copy(c.archetypes, archetypes[:])
    for name, i in HUMAN_TRAIT_NAMES {c.traits[i] = {name, -1, 1, 0}}
    return c
}

recipe_default :: proc(archetype: Archetype_Kind, seed: u32, allocator := context.allocator) -> Recipe {
    sockets := [5]Socket_Def{
        {"hat","head",{0,0.13,0}}, {"cape","spine_03",{0,0,0.09}},
        {"Backpack_BR","spine_03",{0,0,0.14}}, {"hand_r_grip","hand_r",{}},
        {"hand_l_grip","hand_l",{}},
    }
    src := Recipe{version=1,name="Human",archetype=archetype,seed=seed,stature_mm=1740,
        hair=archetype == .Grounded ? .Cards_Swept : .Sculpted_Short,
        skin={melanin=0.33,redness=0.45,roughness_base=0.5,stylize_ao_opacity=0.16,
              lip_tint={0.76,0.35,0.34},hair_color={0.18,0.105,0.065},eye_color={0.21,0.34,0.31}}}
    src.sockets = make([dynamic]Socket_Def,len(sockets),allocator)
    if len(src.sockets) != len(sockets) {return {}}
    defer delete(src.sockets)
    copy(src.sockets[:],sockets[:])
    r := recipe_clone(&src,allocator)
    if seed != 0 && r.version != 0 {
        x := seed
        for name in ([]string{"shoulder_width","weight","hip_width","waist_width","head_scale","eye_spacing"}) {
            x = x*1664525 + 1013904223
            if !recipe_set_trait(&r,name,(f32(x>>8)/16777216-0.5)*0.36) {
                recipe_destroy(&r)
                return {}
            }
        }
    }
    return r
}

// Recipes own their strings, including names of custom traits and part slots.
recipe_destroy :: proc(r: ^Recipe) {
    if r == nil {return}
    a := r.traits.allocator
    if a.procedure != nil {
        delete(r.name,a); delete(r.reuse_outfit_prefab,a)
        for t in r.traits {delete(t.name,a)}
        for p in r.parts {delete(p.slot,a); delete(p.asset,a); delete(p.mode,a)}
        for s in r.sockets {delete(s.name,a); delete(s.bone,a)}
    }
    delete(r.traits); delete(r.parts); delete(r.sockets)
    r^ = {}
}

recipe_set_trait :: proc(r: ^Recipe, name: string, value: f32) -> bool {
    if r == nil || name == "" || !(abs(value) <= 10000) {return false}
    for &t in r.traits {if t.name == name {t.value = value; return true}}
    a := r.traits.allocator
    if a.procedure == nil || reserve(&r.traits,len(r.traits)+1) != nil {return false}
    key,err := strings.clone(name,a)
    if err != nil {return false}
    append(&r.traits,Trait_Entry{key,value})
    return true
}

recipe_get_trait :: proc(r: ^Recipe, name: string, fallback: f32 = 0) -> f32 {
    if r != nil {for t in r.traits {if t.name == name {return t.value}}}
    return fallback
}

clone_socket :: proc(s: Socket_Def, a: mem.Allocator) -> (Socket_Def,bool) {
    name,e := strings.clone(s.name,a)
    if e != nil {return {},false}
    bone,err := strings.clone(s.bone,a)
    if err != nil {delete(name,a); return {},false}
    return {name,bone,s.offset},true
}

recipe_clone :: proc(src: ^Recipe, allocator := context.allocator) -> (result: Recipe) {
    if src == nil || src.version != 1 {return {}}
    r := src^
    r.name = ""; r.reuse_outfit_prefab = ""
    r.traits = make([dynamic]Trait_Entry,allocator)
    r.parts = make([dynamic]Part_Slot,len(src.parts),allocator)
    r.sockets = make([dynamic]Socket_Def,len(src.sockets),allocator)
    defer if result.version == 0 {recipe_destroy(&r)}
    if len(r.parts) != len(src.parts) || len(r.sockets) != len(src.sockets) {return {}}
    r.name = strings.clone(src.name,allocator)
    r.reuse_outfit_prefab = strings.clone(src.reuse_outfit_prefab,allocator)
    if r.name != src.name || r.reuse_outfit_prefab != src.reuse_outfit_prefab {return {}}
    for t in src.traits {if !recipe_set_trait(&r,t.name,t.value) {return {}}}
    for &p,i in r.parts {
        s := src.parts[i]
        p = {strings.clone(s.slot,allocator),strings.clone(s.asset,allocator),strings.clone(s.mode,allocator)}
        if p != s {return {}}
    }
    for &s,i in r.sockets {
        ok: bool
        s,ok = clone_socket(src.sockets[i],allocator)
        if !ok {return {}}
    }
    return r
}

recipe_blend :: proc(a,b: ^Recipe, mix: f32, allocator := context.allocator) -> Recipe {
    if a == nil || b == nil || a.species != b.species || mix != mix {return {}}
    t := clamp(mix,0,1)
    r := recipe_clone(t < 0.5 ? a : b,allocator)
    if r.version == 0 {return {}}
    r.stature_mm = a.stature_mm*(1-t)+b.stature_mm*t
    x,y := a.skin,b.skin
    r.skin = {
        melanin=x.melanin*(1-t)+y.melanin*t,
        redness=x.redness*(1-t)+y.redness*t,
        freckles=x.freckles*(1-t)+y.freckles*t,
        age_tint=x.age_tint*(1-t)+y.age_tint*t,
        roughness_base=x.roughness_base*(1-t)+y.roughness_base*t,
        stylize_ao_opacity=x.stylize_ao_opacity*(1-t)+y.stylize_ao_opacity*t,
        lip_tint=x.lip_tint*(1-t)+y.lip_tint*t,
        hair_color=x.hair_color*(1-t)+y.hair_color*t,
        eye_color=x.eye_color*(1-t)+y.eye_color*t,
    }
    for src in ([2]^Recipe{a,b}) {
        for trait in src.traits {
            v := recipe_get_trait(a,trait.name)*(1-t)+recipe_get_trait(b,trait.name)*t
            if !recipe_set_trait(&r,trait.name,v) {recipe_destroy(&r); return {}}
        }
    }
    return r
}

valid_recipe :: proc(r: ^Recipe) -> bool {
    if r == nil || r.version != 1 || r.species > .Humanoid_Hybrid ||
       r.hair > .Cards_Swept || r.archetype > .Fortnite_Heroic ||
       !(r.stature_mm >= 0 && r.stature_mm <= 10000) {return false}
    s := r.skin
    for v in ([5]f32{s.melanin,s.redness,s.freckles,s.age_tint,s.roughness_base}) {
        if !(v >= 0 && v <= 1) {return false}
    }
    for rgb in ([3]V3{s.lip_tint,s.hair_color,s.eye_color}) {
        for v in rgb {if !(v >= 0 && v <= 1) {return false}}
    }
    for socket in r.sockets {if !bounded(socket.offset) {return false}}
    for t in r.traits {if t.name == "" || !(abs(t.value) <= 10000) {return false}}
    return s.stylize_ao_opacity >= 0 && s.stylize_ao_opacity <= 0.35
}

recipe_to_json :: proc(r: ^Recipe, allocator := context.allocator) -> ([]u8,Eval_Error) {
    if !valid_recipe(r) {return nil,.Invalid_Recipe}
    data,err := json.marshal(r^,{use_enum_names=true},allocator)
    if err != nil {return nil,.Out_Of_Memory}
    return data,.None
}

recipe_from_json :: proc(data: []u8, allocator := context.allocator) -> (Recipe,Eval_Error) {
    // Unmarshal can leave partially populated arrays and field diagnostics on malformed input.
    arena: virtual.Arena
    if virtual.arena_init_growing(&arena) != nil {return {},.Out_Of_Memory}
    defer virtual.arena_destroy(&arena)
    src: Recipe
    if json.unmarshal(data,&src,allocator=virtual.arena_allocator(&arena)) != nil ||
       !valid_recipe(&src) {return {},.Invalid_Recipe}
    r := recipe_clone(&src,allocator)
    if r.version == 0 {return {},.Out_Of_Memory}
    return r,.None
}
