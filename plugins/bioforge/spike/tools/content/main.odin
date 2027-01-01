package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "mirai:asset"
import "mirai:cook/content"
import "mirai:std/base"
import "plugins:bioforge/editor/eval"
import "plugins:bioforge/editor/eval/creatures"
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

build_creatures :: proc(w: ^content.Writer) {
    scene := strings.builder_make(allocator = context.temp_allocator)
    strings.write_string(&scene, `{"entities":[{"name":"Sky","components":{"Sky":{}}},{"name":"Sun","preset":"sun","rotation_deg":[-32,215,0]}`)

    Spec :: struct {label, species, graft: string, x: f32}
    specs := [3]Spec{
        {"Shepherd", "dog", "", -1.35},
        {"Raptor", "raptor", "", 0.0},
        {"Hybrid6Leg", "dog", "alien", 1.35},
    }
    for sp in specs {
        rec := creatures.Creature_Recipe{species = sp.species, seed = 7, detail = 1, activation = 0.65}
        if sp.graft != "" {
            rec.grafts = make(map[string]string)
            rec.grafts["limbs"] = sp.graft
        }
        defer delete(rec.grafts)
        actor, err := creatures.evaluate_creature(&rec, context.allocator)
        if err != .None {content.check(w, sp.label, .Invalid); continue}
        defer eval.evaluated_actor_destroy(&actor)

        mats := make([]base.Asset_Id, max(1, len(actor.materials)), context.temp_allocator)
        for &m, mi in actor.materials {
            info := asset.MATERIAL_DEFAULTS
            info.base_color = m.base_color
            info.roughness = m.roughness
            info.metallic = m.metallic
            info.two_sided = m.two_sided
            if m.alpha_mode == .Mask {
                info.alpha_mode = .Mask
                info.alpha_cutoff = m.alpha_cutoff
            }
            if m.albedo.width > 0 {
                info.maps.base_color.texture = write_tex(w, fmt.tprintf("assets/%s_%d_alb.tex", sp.label, mi), &m.albedo, {.Srgb})
            }
            if m.orm.width > 0 {
                orm := write_tex(w, fmt.tprintf("assets/%s_%d_orm.tex", sp.label, mi), &m.orm, {})
                info.maps.metallic_roughness.texture = orm
                info.maps.occlusion.texture = orm
            }
            if m.normal.width > 0 {
                info.maps.normal.texture = write_tex(w, fmt.tprintf("assets/%s_%d_nrm.tex", sp.label, mi), &m.normal, {.Normal_Map})
                info.normal_scale = m.normal_scale
            }
            mats[mi] = content.material_write(w, fmt.tprintf("%s_%d.mat", sp.label, mi), info)
        }
        if len(actor.materials) == 0 {
            mats[0] = content.material_write(w, fmt.tprintf("%s.mat", sp.label), asset.MATERIAL_DEFAULTS)
        }
        content.mesh(w, fmt.tprintf("assets/%s.mesh", sp.label), &actor.body_mesh, ..mats)
        fmt.sbprintf(&scene, `,{{ "name":"%s","position":[%.3f,0,0],"components":{{"Mesh_Renderer":{{"mesh":"%s.mesh"}}}} }}`, sp.label, sp.x, sp.label)
    }
    strings.write_string(&scene, "]}")
    content.scene_write(w, "creatures.scene", strings.to_string(scene))
}

main :: proc() {
    w: content.Writer
    if !content.open(&w, world.info()) {os.exit(1)}
    build_creatures(&w)
    os.exit(content.close(&w))
}
