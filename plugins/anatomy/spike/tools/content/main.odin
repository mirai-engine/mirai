package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "mirai:asset"
import "mirai:cook/content"
import "mirai:std/base"
import "mirai:std/geom"
import "plugins:anatomy/editor/eval"
import world "generated:editor_world"

Tex_Input :: struct {tex: ^eval.Evaluated_Texture, flags: asset.Texture_Flags}

write_tex :: proc(w: ^content.Writer, path: string, t: ^eval.Evaluated_Texture, flags: asset.Texture_Flags) -> base.Asset_Id {
    return content.document_write(w, path, Tex_Input{t, flags},
        proc(doc: ^asset.Document, types: ^asset.Types, id: base.Asset_Id, v: Tex_Input, a: runtime.Allocator) -> asset.Error {
            return asset.texture_document(doc, types, {
                id = id, width = int(v.tex.width), height = int(v.tex.height),
                flags = v.flags, format = .RGBA8, mips = [][]u8{v.tex.rgba8[:]},
            }, a)
        })
}

Gym_Materials :: struct {
    bone, skin: base.Asset_Id,
    rig: [7]base.Asset_Id,
}

gym_studio_materials :: proc(w: ^content.Writer, shell: bool) -> (m: Gym_Materials) {
    info := asset.MATERIAL_DEFAULTS
    info.base_color = {.81, .71, .54}
    info.roughness = .4
    m.bone = content.material_write(w, "gym/Ivory.mat", info)
    for finish in eval.Gym_Finish {
        info = asset.MATERIAL_DEFAULTS
        switch finish {
        case .Leather: info.base_color = {.028, .033, .042}; info.roughness = .46
        case .Steel:   info.base_color = {.24, .28, .33}; info.roughness = .32; info.metallic = .84
        case .Chrome:  info.base_color = {.72, .78, .85}; info.roughness = .19; info.metallic = .92
        case .Rubber:  info.base_color = {.019, .021, .025}; info.roughness = .68
        case .Seam:    info.base_color = {.4, .43, .46}
        case .Pin:     info.base_color = {1, .38, .025}
        case .Floor:   info.base_color = {.021, .026, .034}; info.roughness = .93
        }
        m.rig[int(finish)] = content.material_write(w, fmt.tprintf("gym/%v.mat", finish), info)
    }
    if shell {
        info = asset.MATERIAL_DEFAULTS
        info.alpha_mode = .Blend
        info.unlit = true
        m.skin = content.material_write(w, "gym/Fresnel.mat", info, nil, "Translucent_Skin")
    }
    return
}

Gym_Props :: [?]string{"GymTower", "GymBar", "GymStack", "GymCable", "GymReturnCable"}

gym_return :: proc(r: eval.Gym_Rig) -> (eval.V3, f32) {
    bottom := r.stack.y + .45
    height := r.cable.y + r.cable_length * .5
    return {0, (bottom + height) * .5, r.stack.z}, height - bottom
}

gym_props :: proc(w: ^content.Writer, exercise: eval.Gym_Exercise, top: ^eval.Gym_Frame,
                  mats: ^Gym_Materials) {
    rest, pull: geom.Mesh_Buffer
    geom.mesh_buffer_init(&rest, context.temp_allocator)
    geom.mesh_buffer_init(&pull, context.temp_allocator)
    probe := top^
    probe.bar.y -= .04
    rig, ok := eval.gym_equipment(&rest, exercise, top, top)
    _, moved := eval.gym_equipment(&pull, exercise, &probe, top)
    if !ok || !moved || len(rest.positions) != len(pull.positions) {
        content.check(w, "gym equipment", .Invalid)
        return
    }
    parts: [5]geom.Mesh_Buffer
    for &b in parts {geom.mesh_buffer_init(&b, context.temp_allocator)}
    for mat, i in rest.materials {
        tri := rest.indices[3*i:][:3]
        lo, hi := f32(1), f32(-1)
        for v in tri {
            dy := pull.positions[v].y - rest.positions[v].y
            lo, hi = min(lo, dy), max(hi, dy)
        }
        part := 0
        if lo < -.01 {part = 1}
        if hi > .01 {part = 2}
        if hi - lo > .01 {part = lo < -.01 ? 3 : 4}
        b := &parts[part]
        append(&b.materials, mat)
        for v in tri {
            p := rest.positions[v]
            switch part {
            case 1: p -= rig.bar
            case 2: p -= rig.stack
            case 3: p -= rig.cable; p.y /= rig.cable_length
            case 4:
                center, length := gym_return(rig)
                p -= center
                p.y /= length
            }
            append(&b.indices, u32(len(b.positions)))
            append(&b.positions, p)
            append(&b.normals, rest.normals[v])
            append(&b.uvs, rest.uvs[v])
        }
    }
    names := Gym_Props
    if exercise == .Pullover {names[0], names[1] = "GymBench", "GymDumbbell"}
    for &part, i in parts {
        if exercise == .Pullover && i >= 2 {break}
        content.mesh(w, fmt.tprintf("assets/gym/%s.mesh", names[i]), &part, ..mats.rig[:])
    }
}

main :: proc() {
    w: content.Writer
    if !content.open(&w, world.info()) {os.exit(1)}
    if !w.failed {build_emil_dorsalera_demo(&w)}
    if !w.failed {build_emil_showcase(&w)}
    os.exit(content.close(&w))
}
