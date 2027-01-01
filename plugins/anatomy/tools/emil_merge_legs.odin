// Merge Epic Emil's full-body lower-body muscles and skeleton bones from ArtSource
// musculoskeletal.fbx into emil_anatomy.bin using Mirai's native FBX importer and QEM simplifier.
// Run via:
//   odin run plugins/bioforge/tools/emil_merge_legs.odin -file \
//     -collection:mirai=. -collection:kai=. -collection:plugins=./plugins -ignore-unknown-attributes
package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import importer "mirai:cook/import"
import "mirai:cook/import/fbx"
import "mirai:std/geom"
import mm "mirai:std/math"
import "plugins:anatomy/editor/eval"

V3 :: eval.V3
V2 :: eval.V2

smoothstep :: proc(edge0, edge1, x: f32) -> f32 {
    if edge1 <= edge0 {return x >= edge1 ? 1 : 0}
    t := clamp((x - edge0) / (edge1 - edge0), 0, 1)
    return t * t * (3 - 2 * t)
}

joint_name_str :: proc(j: ^eval.Emil_Joint) -> string {
    n := 0
    for n < len(j.name) && j.name[n] != 0 {n += 1}
    return string(j.name[:n])
}

find_joint :: proc(joints: []eval.Emil_Joint, name: string) -> u16 {
    for &j, i in joints {
        if joint_name_str(&j) == name {return u16(i)}
    }
    panic(fmt.tprintf("missing required Emil joint: %s", name))
}

joint_rest_pos :: proc(j: eval.Emil_Joint) -> V3 {
    // inverse_bind maps rest world -> joint local; invert to recover rest world position.
    inv := linalg.inverse(j.inverse_bind)
    return {inv[0, 3], inv[1, 3], inv[2, 3]}
}

Lower_Rig :: struct {
    pelvis: u16,
    femur, femur_t1, femur_t2, tibia, calf_t2, calf_t1, ankle, ball: [2]u16,
    p_pelvis: V3,
    p_femur, p_tibia, p_ankle, p_ball: [2]V3,
}

build_lower_rig :: proc(joints: []eval.Emil_Joint) -> (r: Lower_Rig) {
    r.pelvis = find_joint(joints, "pelvis")
    r.p_pelvis = joint_rest_pos(joints[r.pelvis])
    suffixes := [2]string{"_l", "_r"}
    for s, side in suffixes {
        r.femur[side] = find_joint(joints, fmt.tprintf("femur%s", s))
        r.femur_t1[side] = find_joint(joints, fmt.tprintf("femur_twist_01%s", s))
        r.femur_t2[side] = find_joint(joints, fmt.tprintf("femur_twist_02%s", s))
        r.tibia[side] = find_joint(joints, fmt.tprintf("tibia%s", s))
        r.calf_t2[side] = find_joint(joints, fmt.tprintf("calf_twist_02%s", s))
        r.calf_t1[side] = find_joint(joints, fmt.tprintf("calf_twist_01%s", s))
        r.ankle[side] = find_joint(joints, fmt.tprintf("ankle%s", s))
        r.ball[side] = find_joint(joints, fmt.tprintf("ball%s", s))

        r.p_femur[side] = joint_rest_pos(joints[r.femur[side]])
        r.p_tibia[side] = joint_rest_pos(joints[r.tibia[side]])
        r.p_ankle[side] = joint_rest_pos(joints[r.ankle[side]])
        r.p_ball[side] = joint_rest_pos(joints[r.ball[side]])
    }
    return
}

classify_lower_muscle :: proc(name: string) -> (group: eval.Emil_Group, is_tendon: bool, achilles: bool, ok: bool) {
    lo := strings.to_lower(name, context.temp_allocator)
    switch {
    case strings.contains(lo, "gluteus"), strings.contains(lo, "iliacus"), strings.contains(lo, "tensorfasciae"):
        return .Gluteus, false, false, true
    case strings.contains(lo, "iliotibialtract"), strings.contains(lo, "patellarligament"):
        return .Quadriceps, true, false, true
    case strings.contains(lo, "quad"), strings.contains(lo, "sartorius"):
        return .Quadriceps, false, false, true
    case strings.contains(lo, "bicepsfemoris"), strings.contains(lo, "semitendinosus"),
         strings.contains(lo, "semimembranosus"), strings.contains(lo, "popliteus"):
        return .Hamstrings, false, false, true
    case strings.contains(lo, "adductor"), strings.contains(lo, "gracilis"), strings.contains(lo, "pectineus"):
        return .Adductors, false, false, true
    case strings.contains(lo, "gastrocnemius"), strings.contains(lo, "soleus"), strings.contains(lo, "plantaris"):
        return .Calves, false, true, true
    case strings.contains(lo, "flexordigitorum"), strings.contains(lo, "flexorhallucis"),
         strings.contains(lo, "tibialisposterior"):
        return .Calves, false, false, true
    case strings.contains(lo, "tibialisanterior"), strings.contains(lo, "extensor"),
         strings.contains(lo, "fibularis"):
        return .Tibialis, false, false, true
    }
    return {}, false, false, false
}

add_weight :: proc(joints: ^[8]u16, weights: ^[8]f32, count: ^int, j: u16, w: f32) {
    if w <= 1e-5 {return}
    for i in 0..<count^ {
        if joints[i] == j {
            weights[i] += w
            return
        }
    }
    if count^ < 8 {
        joints[count^] = j
        weights[count^] = w
        count^ += 1
    }
}

normalize_weights :: proc(joints: ^[8]u16, weights: ^[8]f32, count: int) {
    sum: f32
    for i in 0..<count {sum += weights[i]}
    if sum <= 1e-8 {
        joints[0] = 0
        weights[0] = 1
        for i in 1..<8 {joints[i] = 0; weights[i] = 0}
        return
    }
    inv := 1 / sum
    for i in 0..<count {weights[i] *= inv}
    for i in count..<8 {joints[i] = 0; weights[i] = 0}
}

skin_lower_muscle :: proc(r: ^Lower_Rig, p: V3, side: int, group: eval.Emil_Group, name_lo: string) -> ([8]u16, [8]f32) {
    joints: [8]u16
    weights: [8]f32
    cnt := 0

    hip := r.p_femur[side]
    knee := r.p_tibia[side]
    ankle := r.p_ankle[side]
    ball := r.p_ball[side]

    femur_vec := knee - hip
    femur_len2 := max(linalg.dot(femur_vec, femur_vec), 1e-6)
    t_femur := linalg.dot(p - hip, femur_vec) / femur_len2

    shin_vec := ankle - knee
    shin_len2 := max(linalg.dot(shin_vec, shin_vec), 1e-6)
    t_shin := linalg.dot(p - knee, shin_vec) / shin_len2

    // Hip / gluteal muscles bridge pelvis -> proximal femur cleanly without pinching when seated.
    if group == .Gluteus {
        w_pelvis := smoothstep(hip.y - 0.09, hip.y + 0.04, p.y)
        w_femur := 1 - w_pelvis
        add_weight(&joints, &weights, &cnt, r.pelvis, w_pelvis)
        add_weight(&joints, &weights, &cnt, r.femur[side], w_femur * 0.85)
        add_weight(&joints, &weights, &cnt, r.femur_t1[side], w_femur * 0.15)
        normalize_weights(&joints, &weights, cnt)
        return joints, weights
    }

    // Patellar ligament bridges distal femur -> proximal tibia across the patella.
    if strings.contains(name_lo, "patellarligament") {
        w_tibia := smoothstep(knee.y + 0.01, knee.y - 0.05, p.y)
        add_weight(&joints, &weights, &cnt, r.femur_t2[side], 1 - w_tibia)
        add_weight(&joints, &weights, &cnt, r.tibia[side], w_tibia)
        normalize_weights(&joints, &weights, cnt)
        return joints, weights
    }

    // Thigh muscles (quadriceps, hamstrings, adductors, sartorius, gracilis, IT band)
    if group == .Quadriceps || group == .Hamstrings || group == .Adductors {
        // Proximal hip blend into pelvis
        w_pelvis: f32 = 0
        if p.y > hip.y - 0.05 {
            w_pelvis = 0.72 * smoothstep(hip.y - 0.05, hip.y + 0.06, p.y)
        }
        // Distal knee blend into tibia for muscles crossing the knee joint
        w_tibia: f32 = 0
        if p.y < knee.y + 0.045 {
            w_tibia = smoothstep(knee.y + 0.045, knee.y - 0.045, p.y)
        }
        rem := max(0, 1 - w_pelvis - w_tibia)
        tf := clamp(t_femur, 0, 1)
        // Smooth partition across femur (0.0), femur_twist_01 (0.35), femur_twist_02 (0.75)
        w_f0 := max(0, 1 - tf / 0.42)
        w_f1 := max(0, 1 - abs(tf - 0.38) / 0.42)
        w_f2 := max(0, (tf - 0.35) / 0.65)
        fsum := max(w_f0 + w_f1 + w_f2, 1e-6)
        add_weight(&joints, &weights, &cnt, r.pelvis, w_pelvis)
        add_weight(&joints, &weights, &cnt, r.femur[side], rem * (w_f0 / fsum))
        add_weight(&joints, &weights, &cnt, r.femur_t1[side], rem * (w_f1 / fsum))
        add_weight(&joints, &weights, &cnt, r.femur_t2[side], rem * (w_f2 / fsum))
        add_weight(&joints, &weights, &cnt, r.tibia[side], w_tibia)
        normalize_weights(&joints, &weights, cnt)
        return joints, weights
    }

    // Lower-leg muscles (calves, tibialis, fibularis, foot flexors/extensors)
    w_femur: f32 = 0
    if p.y > knee.y - 0.025 {
        w_femur = 0.65 * smoothstep(knee.y - 0.025, knee.y + 0.045, p.y)
    }
    w_foot: f32 = 0
    if p.y < ankle.y + 0.035 {
        w_foot = smoothstep(ankle.y + 0.035, ankle.y - 0.025, p.y)
    }
    w_ball: f32 = 0
    if w_foot > 0 && p.z > ankle.z + 0.055 {
        w_ball = w_foot * smoothstep(ankle.z + 0.055, ball.z + 0.01, p.z)
    }
    w_ankle := max(0, w_foot - w_ball)
    rem := max(0, 1 - w_femur - w_foot)
    ts := clamp(t_shin, 0, 1)
    w_s0 := max(0, 1 - ts / 0.42)
    w_s1 := max(0, 1 - abs(ts - 0.38) / 0.42)
    w_s2 := max(0, (ts - 0.35) / 0.65)
    ssum := max(w_s0 + w_s1 + w_s2, 1e-6)

    add_weight(&joints, &weights, &cnt, r.femur_t2[side], w_femur)
    add_weight(&joints, &weights, &cnt, r.tibia[side], rem * (w_s0 / ssum))
    add_weight(&joints, &weights, &cnt, r.calf_t2[side], rem * (w_s1 / ssum))
    add_weight(&joints, &weights, &cnt, r.calf_t1[side], rem * (w_s2 / ssum))
    add_weight(&joints, &weights, &cnt, r.ankle[side], w_ankle)
    add_weight(&joints, &weights, &cnt, r.ball[side], w_ball)
    normalize_weights(&joints, &weights, cnt)
    return joints, weights
}

skin_lower_bone :: proc(r: ^Lower_Rig, name_lo: string, side: int) -> ([8]u16, [8]f32) {
    joints: [8]u16
    weights: [8]f32
    switch {
    case strings.contains(name_lo, "femure"):
        joints[0] = r.femur[side]; weights[0] = 1
    case strings.contains(name_lo, "capela"):
        joints[0] = r.femur_t2[side]; weights[0] = 0.5
        joints[1] = r.tibia[side]; weights[1] = 0.5
    case strings.contains(name_lo, "tibia"), strings.contains(name_lo, "fibula"):
        joints[0] = r.tibia[side]; weights[0] = 1
    case strings.contains(name_lo, "prox"):
        joints[0] = r.ball[side]; weights[0] = 1
    case:
        joints[0] = r.ankle[side]; weights[0] = 1
    }
    return joints, weights
}

principal_axis :: proc(pts: []V3) -> (mean, axis: V3) {
    for p in pts {mean += p}
    mean /= f32(max(1, len(pts)))
    cov: [6]f64 // xx, xy, xz, yy, yz, zz
    for p in pts {
        d := [3]f64{f64(p.x - mean.x), f64(p.y - mean.y), f64(p.z - mean.z)}
        cov[0] += d.x * d.x
        cov[1] += d.x * d.y
        cov[2] += d.x * d.z
        cov[3] += d.y * d.y
        cov[4] += d.y * d.z
        cov[5] += d.z * d.z
    }
    // Power iteration for dominant eigenvector (muscle longitudinal fibre axis)
    v := [3]f64{0.13, 0.98, 0.11}
    for _ in 0..<24 {
        w := [3]f64{
            cov[0]*v.x + cov[1]*v.y + cov[2]*v.z,
            cov[1]*v.x + cov[3]*v.y + cov[4]*v.z,
            cov[2]*v.x + cov[4]*v.y + cov[5]*v.z,
        }
        len_w := math.sqrt(w.x*w.x + w.y*w.y + w.z*w.z)
        if len_w < 1e-12 {break}
        v = w / len_w
    }
    if v.y < 0 {v = -v} // orient axis generally bottom -> top (+Y)
    axis = eval.unit(V3{f32(v.x), f32(v.y), f32(v.z)})
    if linalg.length(axis) < 0.5 {axis = {0, 1, 0}}
    return
}

simplify_compact :: proc(raw_pos: []V3, raw_idx: []u32, target_tris: int) -> ([]V3, [][3]u32) {
    pos_work := make([]V3, len(raw_pos), context.temp_allocator)
    copy(pos_work, raw_pos)
    idx_out := make([]u32, len(raw_idx), context.temp_allocator)
    idx_count := len(raw_idx)
    if len(raw_idx) / 3 > target_tris {
        res, err := geom.simplify(idx_out, raw_idx, raw_pos, target_tris * 3, 0.08,
            out_positions = pos_work)
        if err == .None && res.index_count >= 12 {
            idx_count = res.index_count
        } else {
            copy(idx_out, raw_idx)
            copy(pos_work, raw_pos)
        }
    } else {
        copy(idx_out, raw_idx)
    }

    remap := make([]i32, len(pos_work), context.temp_allocator)
    slice.fill(remap, -1)
    out_pos := make([dynamic]V3, 0, len(pos_work), context.temp_allocator)
    out_tri := make([dynamic][3]u32, 0, idx_count / 3, context.temp_allocator)
    for t := 0; t + 2 < idx_count; t += 3 {
        a, b, c := idx_out[t], idx_out[t+1], idx_out[t+2]
        if a == b || b == c || c == a {continue}
        tri: [3]u32
        for orig, k in ([3]u32{a, b, c}) {
            if remap[orig] < 0 {
                remap[orig] = i32(len(out_pos))
                append(&out_pos, pos_work[orig])
            }
            tri[k] = u32(remap[orig])
        }
        // Skip zero-area degenerate triangles
        pa, pb, pc := out_pos[tri[0]], out_pos[tri[1]], out_pos[tri[2]]
        if linalg.length(linalg.cross(pb - pa, pc - pa)) < 1e-10 {continue}
        append(&out_tri, tri)
    }
    return out_pos[:], out_tri[:]
}

compute_normals :: proc(pos: []V3, tris: [][3]u32) -> []V3 {
    nrms := make([]V3, len(pos), context.temp_allocator)
    for t in tris {
        pa, pb, pc := pos[t[0]], pos[t[1]], pos[t[2]]
        fn := linalg.cross(pb - pa, pc - pa)
        nrms[t[0]] += fn
        nrms[t[1]] += fn
        nrms[t[2]] += fn
    }
    for &n in nrms {
        l := linalg.length(n)
        n = l > 1e-8 ? n / l : V3{0, 1, 0}
    }
    return nrms
}

write_emil_bin :: proc(path: string, layers: [eval.Emil_Layer]eval.Emil_Mesh) {
    buf := make([dynamic]u8, 0, 64 * 1024 * 1024, context.allocator)
    defer delete(buf)
    header := [8]u8{'E', 'M', 'I', 'L', 1, 0, 0, 0}
    append(&buf, ..header[:])
    for layer in eval.Emil_Layer {
        m := layers[layer]
        counts := [4]u32{u32(len(m.joints)), u32(len(m.vertices)), u32(len(m.triangles)), u32(len(m.endpoints))}
        append(&buf, ..mem.slice_to_bytes(counts[:]))
        append(&buf, ..mem.slice_to_bytes(m.joints))
        append(&buf, ..mem.slice_to_bytes(m.vertices))
        append(&buf, ..mem.slice_to_bytes(m.triangles))
        append(&buf, ..mem.slice_to_bytes(m.endpoints))
    }
    ok := os.write_entire_file(path, buf[:])
    if ok != nil {
        fmt.eprintln("Failed to write", path, ok)
        os.exit(1)
    }
}

main :: proc() {
    upper_path := "/home/tzbk/code/mirai/bin/emil-anatomy/emil_upper_backup.bin"
    fbx_path := "/home/tzbk/code/mirai/bin/emil-fullbody-raw/musculoskeletal.fbx"
    out_path := "/home/tzbk/code/mirai/bin/emil-anatomy/emil_anatomy.bin"

    anat, err := eval.emil_anatomy_load_file(upper_path, context.allocator)
    if err != .None {
        fmt.eprintln("Failed to load upper Emil backup:", err)
        os.exit(1)
    }
    defer eval.emil_anatomy_destroy(&anat)

    model, fail := importer.import_model(fbx_path, []importer.Format{fbx.FORMAT})
    defer importer.model_destroy(&model)
    if fail.code != .None {
        fmt.eprintln("Failed to import musculoskeletal.fbx:", fail)
        os.exit(1)
    }

    rig := build_lower_rig(anat.layers[.Muscles].joints)

    // Copy existing upper-body muscles & skeleton into dynamic arrays so we can append lower body.
    mus_verts := make([dynamic]eval.Emil_Vertex, 0, len(anat.layers[.Muscles].vertices) + 80000)
    mus_tris := make([dynamic]eval.Tri, 0, len(anat.layers[.Muscles].triangles) + 120000)
    mus_ends := make([dynamic][2]u32, 0, len(anat.layers[.Muscles].endpoints) + 70)
    append(&mus_verts, ..anat.layers[.Muscles].vertices)
    append(&mus_tris, ..anat.layers[.Muscles].triangles)
    append(&mus_ends, ..anat.layers[.Muscles].endpoints)

    // Reclassify superficial ascending lower-trapezius shells (Y=[1.15..1.43], Z<-0.05) that
    // the upper-body height heuristic mistagged as deep Erector_Spinae.
    upper_shells := len(anat.layers[.Muscles].endpoints)
    for sh in 0..<upper_shells {
        y_min, y_max, z_sum: f32 = 1e9, -1e9, 0
        cnt := 0
        is_erector := false
        for &v in mus_verts {
            if int(v.shell) != sh {continue}
            if eval.Emil_Group(int(v.color.w)) == .Erector_Spinae {is_erector = true}
            y_min = min(y_min, v.position.y)
            y_max = max(y_max, v.position.y)
            z_sum += v.position.z
            cnt += 1
        }
        if is_erector && cnt > 0 && y_min > 1.12 && y_max > 1.38 && (z_sum / f32(cnt)) < -0.05 {
            for &v in mus_verts {
                if int(v.shell) == sh {v.color.w = f32(eval.Emil_Group.Trapezius)}
            }
        }
    }

    skel_verts := make([dynamic]eval.Emil_Vertex, 0, len(anat.layers[.Skeleton].vertices) + 30000)
    skel_tris := make([dynamic]eval.Tri, 0, len(anat.layers[.Skeleton].triangles) + 50000)
    append(&skel_verts, ..anat.layers[.Skeleton].vertices)
    append(&skel_tris, ..anat.layers[.Skeleton].triangles)

    group_counts: [eval.Emil_Group]int
    added_mus_shells := 0
    added_skel_parts := 0

    for &mesh in model.meshes {
        nm := mesh.name
        lo := strings.to_lower(nm, context.temp_allocator)
        cy := (mesh.bounds_min.y + mesh.bounds_max.y) * 0.5
        is_mus := strings.contains(nm, "_mus_")
        is_lower := is_mus ? (cy < 0.96 || mesh.bounds_min.y < 0.85) : (cy < 0.95 || mesh.bounds_min.y < 0.85)
        if !is_lower {continue}

        // Convert FBX ENGINE_SPACE (-Z front, +X right) -> Emil glTF space (+Z front, +X left) via 180 deg Y turn.
        raw_pos := make([]V3, len(mesh.vertices), context.temp_allocator)
        for v, i in mesh.vertices {
            raw_pos[i] = {-v.position.x, v.position.y, -v.position.z}
        }

        // Determine side from suffix (_L = 0, _R = 1)
        side := 0
        if strings.has_suffix(nm, "_R") || strings.has_suffix(lo, "_r") {
            side = 1
        } else if !(strings.has_suffix(nm, "_L") || strings.has_suffix(lo, "_l")) {
            // Skip _skel_hips (already present in upper-body Emil Skeleton!)
            if strings.contains(lo, "hips") {continue}
            side = (mesh.bounds_min.x + mesh.bounds_max.x) > 0 ? 1 : 0
        }

        if is_mus {
            group, is_tendon, achilles, ok := classify_lower_muscle(nm)
            if !ok {
                fmt.eprintln("WARNING: unclassified lower muscle:", nm)
                continue
            }
            target_tris := 1500
            if strings.contains(lo, "quad") || strings.contains(lo, "gluteusmax") || strings.contains(lo, "gastroc") {
                target_tris = 2200
            }
            pos, tris := simplify_compact(raw_pos, mesh.indices, target_tris)
            if len(pos) < 8 || len(tris) < 4 {continue}
            nrms := compute_normals(pos, tris)
            mean, axis := principal_axis(pos)

            // Build orthonormal frame around longitudinal fibre axis for seamless cylindrical UVs.
            ref := abs(axis.x) < 0.85 ? V3{1, 0, 0} : V3{0, 0, 1}
            u_dir := eval.unit(linalg.cross(ref, axis))
            w_dir := eval.unit(linalg.cross(axis, u_dir))

            // Project along axis to find endpoints, slices, and centerline radial vectors.
            proj := make([]f32, len(pos), context.temp_allocator)
            t_min, t_max := f32(1e9), f32(-1e9)
            i_min, i_max := 0, 0
            for p, i in pos {
                t := linalg.dot(p - mean, axis)
                proj[i] = t
                if t < t_min {t_min = t; i_min = i}
                if t > t_max {t_max = t; i_max = i}
            }
            span := max(t_max - t_min, 1e-4)

            // Transverse slice centerline (12 bins, matching bake_emil_anatomy.py)
            N_BINS :: 12
            bin_sum: [N_BINS]V3
            bin_cnt: [N_BINS]int
            for p, i in pos {
                b := clamp(int(((proj[i] - t_min) / span) * N_BINS), 0, N_BINS - 1)
                bin_sum[b] += p
                bin_cnt[b] += 1
            }
            bin_ctr: [N_BINS]V3
            for b in 0..<N_BINS {
                if bin_cnt[b] > 0 {
                    bin_ctr[b] = bin_sum[b] / f32(bin_cnt[b])
                } else {
                    t_mid := t_min + (f32(b) + 0.5) / N_BINS * span
                    bin_ctr[b] = mean + axis * t_mid
                }
            }

            base_v := u32(len(mus_verts))
            shell_id := u32(len(mus_ends))
            for p, i in pos {
                v_coord := clamp((proj[i] - t_min) / span, 0, 1)
                b_f := clamp(v_coord * f32(N_BINS) - 0.5, 0, f32(N_BINS - 1))
                b0 := int(math.floor(b_f))
                b1 := min(N_BINS - 1, b0 + 1)
                frac := b_f - f32(b0)
                ctr := bin_ctr[b0] * (1 - frac) + bin_ctr[b1] * frac
                diff := p - ctr
                rad := diff - axis * linalg.dot(diff, axis)

                // Circumferential UV u in [0, 1] and fiber-orthogonal tangent so bitangent = +axis.
                theta := math.atan2(linalg.dot(rad, w_dir), linalg.dot(rad, u_dir))
                u_coord := theta / (2 * math.PI) + 0.5

                n := nrms[i]
                // Fiber direction projected onto tangent plane -> tangent = cross(fiber, n) so -1 * cross(n, tangent) = fiber!
                fiber := eval.unit(axis - n * linalg.dot(n, axis))
                if linalg.length(fiber) < 0.5 {
                    fiber = eval.unit(u_dir - n * linalg.dot(n, u_dir))
                }
                tan3 := eval.unit(linalg.cross(fiber, n))
                if linalg.length(tan3) < 0.5 {tan3 = {1, 0, 0}}

                // Anatomical tendon vs muscle belly mask (encoded in Emil_Vertex.color.x for emil_evaluate)
                belly: f32
                if is_tendon {
                    belly = 0.14
                } else if achilles {
                    // Long distal Achilles tendon transitioning smoothly into gastrocnemius/soleus belly
                    belly = smoothstep(0.16, 0.38, v_coord) * smoothstep(1.0, 0.88, v_coord)
                } else if group == .Gluteus {
                    belly = smoothstep(0.03, 0.13, v_coord) * smoothstep(0.99, 0.88, v_coord)
                } else {
                    belly = smoothstep(0.06, 0.18, v_coord) * smoothstep(0.96, 0.84, v_coord)
                }

                jj, ww := skin_lower_muscle(&rig, p, side, group, lo)
                append(&mus_verts, eval.Emil_Vertex{
                    position = p,
                    normal = n,
                    tangent = {tan3.x, tan3.y, tan3.z, 1},
                    uv = {u_coord, v_coord},
                    joints = jj,
                    weights = ww,
                    color = {belly, 0, 0, f32(group)},
                    radial = rad,
                    shell = shell_id,
                })
            }
            for t in tris {
                append(&mus_tris, eval.Tri{base_v + t[0], base_v + t[1], base_v + t[2]})
            }
            append(&mus_ends, [2]u32{base_v + u32(i_min), base_v + u32(i_max)})
            group_counts[group] += 1
            added_mus_shells += 1
        } else {
            // Lower-body skeleton bone
            target_tris := strings.contains(lo, "femure") ? 2000 : len(mesh.indices) / 3
            pos, tris := simplify_compact(raw_pos, mesh.indices, target_tris)
            if len(pos) < 4 || len(tris) < 2 {continue}
            nrms := compute_normals(pos, tris)
            jj, ww := skin_lower_bone(&rig, lo, side)
            base_v := u32(len(skel_verts))
            for p, i in pos {
                n := nrms[i]
                ref := abs(n.x) < 0.85 ? V3{1, 0, 0} : V3{0, 1, 0}
                tan3 := eval.unit(linalg.cross(ref, n))
                append(&skel_verts, eval.Emil_Vertex{
                    position = p,
                    normal = n,
                    tangent = {tan3.x, tan3.y, tan3.z, 1},
                    uv = {0.5, 0.5},
                    joints = jj,
                    weights = ww,
                    color = {0, 1, 0, 0},
                    radial = {},
                    shell = 0,
                })
            }
            for t in tris {
                append(&skel_tris, eval.Tri{base_v + t[0], base_v + t[1], base_v + t[2]})
            }
            added_skel_parts += 1
        }
    }

    out_layers := anat.layers
    out_layers[.Muscles].vertices = mus_verts[:]
    out_layers[.Muscles].triangles = mus_tris[:]
    out_layers[.Muscles].endpoints = mus_ends[:]
    out_layers[.Skeleton].vertices = skel_verts[:]
    out_layers[.Skeleton].triangles = skel_tris[:]

    write_emil_bin(out_path, out_layers)

    // Round-trip validation via eval.emil_anatomy_load_file
    check, check_err := eval.emil_anatomy_load_file(out_path, context.allocator)
    if check_err != .None {
        fmt.eprintln("ROUND-TRIP VALIDATION FAILED:", check_err)
        os.exit(1)
    }
    defer eval.emil_anatomy_destroy(&check)

    fmt.printf("SUCCESS: wrote full-body Emil -> %s\n", out_path)
    fmt.printf("  Muscles : %d verts, %d tris, %d shells (+%d lower shells)\n",
        len(check.layers[.Muscles].vertices), len(check.layers[.Muscles].triangles),
        len(check.layers[.Muscles].endpoints), added_mus_shells)
    fmt.printf("  Skeleton: %d verts, %d tris (+%d lower bones)\n",
        len(check.layers[.Skeleton].vertices), len(check.layers[.Skeleton].triangles),
        added_skel_parts)
    for g in eval.Emil_Group {
        if group_counts[g] > 0 {
            fmt.printf("    %-18v +%d shells\n", g, group_counts[g])
        }
    }
}
