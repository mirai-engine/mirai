// Build Emil's Fitness-mode human shell (sculptural head with buzzed hair, articulated fleshy
// hands from skm_Emil.fbx, matte athletic compression shorts, human feet, and inner core seal
// from Emil_body_hiRes.obj) skinned directly onto Emil's canonical 87-bone skeleton.
package main

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "mirai:asset"
import "mirai:cook/content"
import importer "mirai:cook/import"
import "mirai:cook/import/fbx"
import "mirai:std/base"
import "mirai:std/geom"
import mm "mirai:std/math"
import "plugins:anatomy/editor/eval"

// Material slots on gym/EmilFitnessShell.mesh:
//   0 = Sculptural gray skin (head, neck, hands, feet)
//   1 = Matte dark charcoal buzzed hair scalp
//   2 = Matte dark athletic compression shorts
//   3 = Inset dark neutral inner core (seals inter-muscle crevices)
FITNESS_SHELL_SLOTS :: 4

fitness_smoothstep :: proc(e0, e1, x: f32) -> f32 {
    if e0 > e1 {
        t := clamp((x - e1) / (e0 - e1), 0, 1)
        return 1 - t * t * (3 - 2 * t)
    }
    if e1 == e0 {return x >= e1 ? 1 : 0}
    t := clamp((x - e0) / (e1 - e0), 0, 1)
    return t * t * (3 - 2 * t)
}

fitness_is_hand_bone :: proc(name: string) -> bool {
    return name == "hand_l" || name == "hand_r" ||
        strings.has_prefix(name, "index_") || strings.has_prefix(name, "middle_") ||
        strings.has_prefix(name, "ring_") || strings.has_prefix(name, "pinky_") ||
        strings.has_prefix(name, "thumb_")
}

fitness_is_head_bone :: proc(name: string) -> bool {
    return name == "head" || name == "neck_02" || strings.has_prefix(name, "FACIAL_")
}

// Short buzz-cut scalp mask on skm_Emil's head in centered ENGINE_SPACE (facing -Z).
fitness_is_hair_tri :: proc(c: eval.V3) -> bool {
    if c.y < 1.590 {return false}
    // Back of skull above nape hairline
    if c.z > -0.055 && c.y > 1.598 {return true}
    // Crown & top behind forehead hairline
    if c.y > 1.682 && c.z > -0.158 {return true}
    // Upper temples/sides behind forehead and above ears
    if c.y > 1.645 && c.z > -0.125 && abs(c.x) > 0.052 {return true}
    // Mid-back sides tapering cleanly behind ears
    if c.y > 1.615 && c.z > -0.088 && abs(c.x) > 0.035 {return true}
    return false
}

Obj_Mesh :: struct {
    positions: [dynamic]eval.V3,
    triangles: [dynamic][3]u32,
}

parse_emil_hires_obj :: proc(path: string, x_shift: f32, a: runtime.Allocator) -> (o: Obj_Mesh, ok: bool) {
    bytes, err := os.read_entire_file(path, a)
    if err != nil {return {}, false}
    defer delete(bytes, a)
    o.positions = make([dynamic]eval.V3, 0, 160000, a)
    o.triangles = make([dynamic][3]u32, 0, 320000, a)

    text := string(bytes)
    for line in strings.split_lines_iterator(&text) {
        if len(line) < 4 {continue}
        if line[0] == 'v' && line[1] == ' ' {
            it := line[2:]
            vals: [3]f32
            k := 0
            for tok in strings.fields_iterator(&it) {
                if k < 3 {
                    v, _ := strconv.parse_f32(tok)
                    vals[k] = v
                }
                k += 1
            }
            if k >= 3 {
                // OBJ is cm Z-up (-Y forward) -> Mirai ENGINE_SPACE (-Z forward, +X right)
                append(&o.positions, eval.V3{-vals[0] * 0.01 + x_shift, vals[2] * 0.01, vals[1] * 0.01})
            }
        } else if line[0] == 'f' && line[1] == ' ' {
            it := line[2:]
            poly: [8]u32
            n := 0
            for tok in strings.fields_iterator(&it) {
                if n >= 8 {break}
                slash := strings.index_byte(tok, '/')
                num := slash >= 0 ? tok[:slash] : tok
                idx, _ := strconv.parse_int(num)
                if idx > 0 {
                    poly[n] = u32(idx - 1)
                    n += 1
                }
            }
            for k := 1; k + 1 < n; k += 1 {
                append(&o.triangles, [3]u32{poly[0], poly[k], poly[k+1]})
            }
        }
    }
    return o, len(o.positions) > 1000 && len(o.triangles) > 1000
}

skin_add_w :: proc(jj: ^[8]u16, ww: ^[8]f32, cnt: ^int, bone: int, w: f32) {
    if w <= 1e-5 {return}
    b := u16(bone)
    for i in 0..<cnt^ {
        if jj[i] == b {ww[i] += w; return}
    }
    if cnt^ < 8 {
        jj[cnt^] = b
        ww[cnt^] = w
        cnt^ += 1
    }
}

skin_pack_u8 :: proc(jj: [8]u16, ww: [8]f32, cnt: int) -> asset.Skin_Vertex {
    sv: asset.Skin_Vertex
    sum_f: f32
    for i in 0..<cnt {sum_f += ww[i]}
    if sum_f <= 1e-8 {
        sv.joints[0] = 1; sv.weights[0] = 255
        return sv
    }
    best, sum_u8 := 0, 0
    best_w := f32(-1)
    for i in 0..<cnt {
        wn := ww[i] / sum_f
        sv.joints[i] = jj[i]
        wu := int(clamp(wn, 0, 1) * 255 + 0.5)
        sv.weights[i] = u8(wu)
        sum_u8 += wu
        if wn > best_w {best_w = wn; best = i}
    }
    sv.weights[best] = u8(clamp(int(sv.weights[best]) + (255 - sum_u8), 0, 255))
    return sv
}

// Smooth skinning for OBJ-extracted shorts, feet, and inner core onto Emil's 87-bone skeleton.
skin_obj_point :: proc(rig: ^Emil_Rig_Info, p: eval.V3, is_shorts: bool) -> asset.Skin_Vertex {
    jj: [8]u16
    ww: [8]f32
    cnt := 0

    pelvis := rig.by_name["pelvis"]
    s1 := rig.by_name["spine_01"]
    s2 := rig.by_name["spine_02"]
    s3 := rig.by_name["spine_03"]
    s4 := rig.by_name["spine_04"]
    s5 := rig.by_name["spine_05"]

    // Side in Mirai ENGINE_SPACE: left = -X (side 0), right = +X (side 1).
    side := p.x >= 0 ? 1 : 0
    suf := "_l" if side == 0 else "_r"
    femur := rig.by_name[fmt.tprintf("femur%s", suf)]
    fem_t1 := rig.by_name[fmt.tprintf("femur_twist_01%s", suf)]
    fem_t2 := rig.by_name[fmt.tprintf("femur_twist_02%s", suf)]
    tibia := rig.by_name[fmt.tprintf("tibia%s", suf)]
    calf_t2 := rig.by_name[fmt.tprintf("calf_twist_02%s", suf)]
    calf_t1 := rig.by_name[fmt.tprintf("calf_twist_01%s", suf)]
    ankle := rig.by_name[fmt.tprintf("ankle%s", suf)]
    ball := rig.by_name[fmt.tprintf("ball%s", suf)]

    p_hip := rig.rest[femur]
    p_knee := rig.rest[tibia]
    p_ankle := rig.rest[ankle]
    p_ball := rig.rest[ball]

    if is_shorts {
        // Waistband above hip -> pelvis (+ slight spine_01 at top rim); thighs -> femur/femur_t1 cleanly split L/R.
        w_pel := fitness_smoothstep(p_hip.y - 0.11, p_hip.y + 0.03, p.y)
        w_s1 := 0.25 * fitness_smoothstep(rig.rest[s1].y - 0.03, rig.rest[s1].y + 0.04, p.y)
        w_leg := max(0, 1 - w_pel)
        w_pel = max(0, w_pel - w_s1)
        tf := clamp((p_hip.y - p.y) / max(p_hip.y - p_knee.y, 0.1), 0, 1)
        w_f1 := fitness_smoothstep(0.18, 0.55, tf)
        skin_add_w(&jj, &ww, &cnt, s1, w_s1)
        skin_add_w(&jj, &ww, &cnt, pelvis, w_pel)
        skin_add_w(&jj, &ww, &cnt, femur, w_leg * (1 - w_f1))
        skin_add_w(&jj, &ww, &cnt, fem_t1, w_leg * w_f1)
        return skin_pack_u8(jj, ww, cnt)
    }

    // Feet (y < 0.16)
    if p.y < 0.16 {
        w_shin := fitness_smoothstep(p_ankle.y, p_ankle.y + 0.07, p.y)
        w_foot := 1 - w_shin
        // In ENGINE_SPACE toes point toward -Z (ball.z < ankle.z)
        w_ball := w_foot * fitness_smoothstep(p_ankle.z - 0.045, p_ball.z - 0.01, p.z)
        skin_add_w(&jj, &ww, &cnt, calf_t1, w_shin)
        skin_add_w(&jj, &ww, &cnt, ankle, w_foot - w_ball)
        skin_add_w(&jj, &ww, &cnt, ball, w_ball)
        return skin_pack_u8(jj, ww, cnt)
    }

    // Inner core torso/legs/arms
    if p.y < p_hip.y - 0.04 {
        // Legs
        if p.y >= p_knee.y {
            w_pel := 0.65 * fitness_smoothstep(p_hip.y - 0.08, p_hip.y + 0.04, p.y)
            w_knee := fitness_smoothstep(p_knee.y + 0.05, p_knee.y - 0.03, p.y)
            rem := max(0, 1 - w_pel - w_knee)
            tf := clamp((p_hip.y - p.y) / max(p_hip.y - p_knee.y, 0.1), 0, 1)
            w_f2 := fitness_smoothstep(0.35, 0.85, tf)
            skin_add_w(&jj, &ww, &cnt, pelvis, w_pel)
            skin_add_w(&jj, &ww, &cnt, femur, rem * (1 - w_f2))
            skin_add_w(&jj, &ww, &cnt, fem_t2, rem * w_f2)
            skin_add_w(&jj, &ww, &cnt, tibia, w_knee)
        } else {
            ts := clamp((p_knee.y - p.y) / max(p_knee.y - p_ankle.y, 0.1), 0, 1)
            w_c1 := fitness_smoothstep(0.35, 0.85, ts)
            skin_add_w(&jj, &ww, &cnt, tibia, 1 - w_c1)
            skin_add_w(&jj, &ww, &cnt, calf_t1, w_c1)
        }
        return skin_pack_u8(jj, ww, cnt)
    }

    // Upper torso spine chain (inner seal inside torso only)
    spines := [6]int{pelvis, s1, s2, s3, s4, s5}
    for si in 0..<6 {
        dy := abs(p.y - rig.rest[spines[si]].y)
        w := max(0, 1 - dy / 0.14)
        skin_add_w(&jj, &ww, &cnt, spines[si], w * w)
    }
    if cnt == 0 {skin_add_w(&jj, &ww, &cnt, s3, 1)}
    return skin_pack_u8(jj, ww, cnt)
}

append_obj_subset :: proc(out_verts: ^[dynamic]asset.Vertex, out_skin: ^[dynamic]asset.Skin_Vertex,
                          out_idx: ^[dynamic]u32, obj: ^Obj_Mesh, rig: ^Emil_Rig_Info,
                          keep_tri: []bool, offset_m: f32, target_tris: int,
                          slot: u32, is_shorts: bool) {
    scratch := context.temp_allocator
    // Collect subset mesh
    vmap := make([]i32, len(obj.positions), scratch)
    slice.fill(vmap, -1)
    sub_pos := make([dynamic]eval.V3, 0, 20000, scratch)
    sub_idx := make([dynamic]u32, 0, 60000, scratch)
    for t, ti in obj.triangles {
        if !keep_tri[ti] {continue}
        for orig in t {
            if vmap[orig] < 0 {
                vmap[orig] = i32(len(sub_pos))
                append(&sub_pos, obj.positions[orig])
            }
            append(&sub_idx, u32(vmap[orig]))
        }
    }
    if len(sub_pos) < 8 || len(sub_idx) < 12 {return}

    // Simplify cleanly if requested
    final_pos := sub_pos[:]
    final_idx := sub_idx[:]
    if target_tris > 0 && len(sub_idx) / 3 > target_tris {
        pos_work := make([]eval.V3, len(sub_pos), scratch)
        copy(pos_work, sub_pos[:])
        idx_out := make([]u32, len(sub_idx), scratch)
        res, serr := geom.simplify(idx_out, sub_idx[:], sub_pos[:], target_tris * 3, 0.04,
            out_positions = pos_work)
        if serr == .None && res.index_count >= 12 {
            // Compact referenced vertices
            rm := make([]i32, len(pos_work), scratch)
            slice.fill(rm, -1)
            cp := make([dynamic]eval.V3, 0, len(pos_work), scratch)
            ci := make([dynamic]u32, 0, res.index_count, scratch)
            for k := 0; k + 2 < res.index_count; k += 3 {
                a, b, c := idx_out[k], idx_out[k+1], idx_out[k+2]
                if a == b || b == c || c == a {continue}
                for orig in ([3]u32{a, b, c}) {
                    if rm[orig] < 0 {
                        rm[orig] = i32(len(cp))
                        append(&cp, pos_work[orig])
                    }
                    append(&ci, u32(rm[orig]))
                }
            }
            final_pos = cp[:]
            final_idx = ci[:]
        }
    }

    // Compute smooth outward normals on subset (note: OBJ winding after X-flip is reversed, verify!)
    nrms := make([]eval.V3, len(final_pos), scratch)
    // Check average radial dot to guarantee outward winding
    ctr: eval.V3
    for p in final_pos {ctr += p}
    ctr /= f32(len(final_pos))
    outward_score: f64
    for k := 0; k + 2 < len(final_idx); k += 3 {
        a, b, c := final_idx[k], final_idx[k+1], final_idx[k+2]
        pa, pb, pc := final_pos[a], final_pos[b], final_pos[c]
        fn := linalg.cross(pb - pa, pc - pa)
        tri_c := (pa + pb + pc) * (1.0 / 3.0)
        outward_score += f64(linalg.dot(fn, tri_c - ctr))
    }
    flip_winding := outward_score < 0
    for k := 0; k + 2 < len(final_idx); k += 3 {
        if flip_winding {final_idx[k+1], final_idx[k+2] = final_idx[k+2], final_idx[k+1]}
        a, b, c := final_idx[k], final_idx[k+1], final_idx[k+2]
        fn := linalg.cross(final_pos[b] - final_pos[a], final_pos[c] - final_pos[a])
        nrms[a] += fn; nrms[b] += fn; nrms[c] += fn
    }
    for &n in nrms {
        l := linalg.length(n)
        n = l > 1e-8 ? n / l : eval.V3{0, 1, 0}
    }

    base_v := u32(len(out_verts))
    for p_raw, i in final_pos {
        n := nrms[i]
        p := p_raw + n * offset_m
        // Flatten waistband top & thigh hem edges of the athletic shorts into razor-clean tailored hems.
        if is_shorts {
            if p.y > 0.968 {p.y = 0.976}
            if p.y < 0.674 {p.y = 0.666}
        }
        ref := abs(n.x) < 0.85 ? eval.V3{1, 0, 0} : eval.V3{0, 1, 0}
        tan3 := eval.unit(linalg.cross(ref, n))
        append(out_verts, asset.Vertex{
            position = p,
            normal = mm.normal_pack(n),
            uv = {p.x * 2, p.y * 2},
            color = 0xffffffff,
            material = slot,
            tangent = mm.tangent_pack(tan3, 1),
        })
        append(out_skin, skin_obj_point(rig, p_raw, is_shorts))
    }
    for idx in final_idx {
        append(out_idx, base_v + idx)
    }
}

build_emil_fitness_shell :: proc(w: ^content.Writer, rig: ^Emil_Rig_Info,
                                 skel_id: base.Asset_Id, rig_joints: []asset.Rig_Joint,
                                 materials: [FITNESS_SHELL_SLOTS]base.Asset_Id) -> bool {
    skm_path := "/home/tzbk/code/mirai/bin/emil-fullbody-raw/skm_Emil.fbx"
    obj_path := "/home/tzbk/code/mirai/bin/emil-fullbody-raw/Emil_body_hiRes.obj"
    if !os.exists(skm_path) || !os.exists(obj_path) {return false}

    scratch := context.temp_allocator
    out_verts := make([dynamic]asset.Vertex, 0, 100000, scratch)
    out_skin := make([dynamic]asset.Skin_Vertex, 0, 100000, scratch)
    out_idx := make([dynamic]u32, 0, 300000, scratch)

    // 1. Extract articulated human Head (with buzz-cut scalp) + human Hands from skm_Emil.fbx!
    model, fail := importer.import_model(skm_path, []importer.Format{fbx.FORMAT})
    defer importer.model_destroy(&model)
    if fail.code != .None || len(model.meshes) == 0 || len(model.skeletons) == 0 {
        content.check(w, "skm_Emil.fbx", .Invalid)
        return false
    }
    skel := model.skeletons[0]
    body := model.meshes[0] // body_mesh

    // Map skm_Emil joint indices -> canonical 87-bone rig indices by bone name
    j_to_rig := make([]u16, len(body.joints), scratch)
    j_is_hand := make([]bool, len(body.joints), scratch)
    j_is_head := make([]bool, len(body.joints), scratch)
    for j, ji in body.joints {
        bn := base.text_get(skel.bones[j.node].name[:])
        idx, ok := rig.by_name[bn]
        j_to_rig[ji] = ok ? u16(idx) : 1
        j_is_hand[ji] = fitness_is_hand_bone(bn)
        j_is_head[ji] = fitness_is_head_bone(bn)
    }

    // Classify vertices of skm_Emil body_mesh: Head (y >= 1.485 or head/neck_02 weighted) & Hands (hand/finger weighted >= 22%)
    v_keep := make([]u8, len(body.vertices), scratch) // 0=skip, 1=head, 2=hand
    for v, vi in body.vertices {
        sv := body.skin[vi]
        hand_w, head_w: int
        for k in 0..<8 {
            ji := int(sv.joints[k])
            if ji < len(body.joints) {
                if j_is_hand[ji] {hand_w += int(sv.weights[k])}
                if j_is_head[ji] {head_w += int(sv.weights[k])}
            }
        }
        if hand_w >= 40 {
            v_keep[vi] = 2
        } else if v.position.y >= 1.505 || (head_w >= 90 && v.position.y >= 1.480) {
            v_keep[vi] = 1
        }
    }

    // Emit kept triangles for Head (slots 0/1) and Hands (slot 0)
    // Duplicate verts per slot cleanly so Hair/Skin seam is crisp.
    vmap_slot: [2][]i32
    for s in 0..<2 {
        vmap_slot[s] = make([]i32, len(body.vertices), scratch)
        slice.fill(vmap_slot[s], -1)
    }
    for k := 0; k + 2 < len(body.indices); k += 3 {
        a, b, c := body.indices[k], body.indices[k+1], body.indices[k+2]
        ka, kb, kc := v_keep[a], v_keep[b], v_keep[c]
        if ka == 0 || kb == 0 || kc == 0 {continue}
        if ka != kb || kb != kc {continue}
        pa := body.vertices[a].position + eval.V3{rig.x_shift, 0, 0}
        pb := body.vertices[b].position + eval.V3{rig.x_shift, 0, 0}
        pc := body.vertices[c].position + eval.V3{rig.x_shift, 0, 0}
        ctr := (pa + pb + pc) * (1.0 / 3.0)
        slot: u32 = 0
        if ka == 1 && fitness_is_hair_tri(ctr) {slot = 1}

        for orig in ([3]u32{a, b, c}) {
            if vmap_slot[slot][orig] < 0 {
                vmap_slot[slot][orig] = i32(len(out_verts))
                v := body.vertices[orig]
                v.position.x += rig.x_shift
                // Subtle inward taper right at the neck collar & wrist cut so edges tuck smoothly into muscles.
                n := mm.normal_unpack(v.normal)
                if ka == 1 && v.position.y < 1.525 {
                    t := fitness_smoothstep(1.525, 1.485, v.position.y)
                    v.position -= n * (0.0045 * t)
                }
                v.color = 0xffffffff
                v.material = slot
                append(&out_verts, v)

                // Remap skm_Emil skin weights onto canonical 87-bone rig
                sv_in := body.skin[orig]
                sv_out: asset.Skin_Vertex
                for s_i in 0..<8 {
                    ji := int(sv_in.joints[s_i])
                    sv_out.joints[s_i] = ji < len(j_to_rig) ? j_to_rig[ji] : 1
                    sv_out.weights[s_i] = sv_in.weights[s_i]
                }
                append(&out_skin, sv_out)
            }
            append(&out_idx, u32(vmap_slot[slot][orig]))
        }
    }

    // 2. Extract Athletic Compression Shorts (slot 2), Human Feet (slot 0), and Inner Core Seal (slot 3) from Emil_body_hiRes.obj!
    obj, obj_ok := parse_emil_hires_obj(obj_path, rig.x_shift, scratch)
    if !obj_ok {
        content.check(w, "Emil_body_hiRes.obj", .Invalid)
        return false
    }
    keep_shorts := make([]bool, len(obj.triangles), scratch)
    keep_feet := make([]bool, len(obj.triangles), scratch)
    keep_core := make([]bool, len(obj.triangles), scratch)
    for t, ti in obj.triangles {
        c := (obj.positions[t[0]] + obj.positions[t[1]] + obj.positions[t[2]]) * (1.0 / 3.0)
        // Compression shorts: iliac crest waist (0.978) down to upper-mid thigh (0.665), excluding hands/forearms!
        if c.y >= 0.665 && c.y <= 0.978 && abs(c.x) < 0.28 {
            keep_shorts[ti] = true
        }
        // Human feet & ankles
        if c.y < 0.132 {
            keep_feet[ti] = true
        }
        // Inner upper-torso core seal only (strictly inside ribcage/scapula so it never pokes through flanks!)
        if c.y >= 1.06 && c.y <= 1.48 && abs(c.x) < 0.155 {
            keep_core[ti] = true
        }
    }
    append_obj_subset(&out_verts, &out_skin, &out_idx, &obj, rig, keep_shorts, 0.0075, 16000, 2, true)
    append_obj_subset(&out_verts, &out_skin, &out_idx, &obj, rig, keep_feet, 0.001, 5000, 0, false)
    append_obj_subset(&out_verts, &out_skin, &out_idx, &obj, rig, keep_core, -0.018, 4000, 3, false)

    desc := asset.Mesh_Desc{
        skeleton = skel_id,
        joints = rig_joints,
        slots = make([]asset.Material_Slot, FITNESS_SHELL_SLOTS, scratch),
    }
    for mat, i in materials {
        desc.slots[i] = {id = u32(i), material = mat}
    }
    source := asset.Mesh_Source{vertices = out_verts[:], skin = out_skin[:]}
    if !asset.mesh_build(source, out_idx[:], &desc.geometry, scratch) {
        content.check(w, "EmilFitnessShell.mesh", .Invalid)
        return false
    }
    content.document_write(w, "gym/EmilFitnessShell.mesh", desc,
        proc(doc: ^asset.Document, types: ^asset.Types, id: base.Asset_Id,
             desc: asset.Mesh_Desc, a: runtime.Allocator) -> asset.Error {
            value := desc
            value.id = id
            return asset.mesh_document(doc, types, value, a)
        })
    return true
}
