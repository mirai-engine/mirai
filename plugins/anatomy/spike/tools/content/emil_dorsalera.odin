// Full-body Epic Emil LOD0 seated lat-pulldown (dorsalera) scene, 87-bone skeleton,
// animated equipment synchronization, and 16-slot live Muscle_Fiber activation tracks.
package main

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import "mirai:asset"
import "mirai:cook/content"
import "mirai:std/anim"
import "mirai:std/base"
import mm "mirai:std/math"
import "plugins:anatomy/editor/eval"

EMIL_SLOTS :: 16
EMIL_BONES :: 87

// Map all 21 anatomical Emil groups into 16 Material_Live slots (INSTANCE_VALUES_MAX == 16).
emil_group_slot :: proc(g: eval.Emil_Group) -> u32 {
    switch g {
    case .Biceps:              return 0
    case .Triceps:             return 1
    case .Deltoid_Anterior:    return 2
    case .Deltoid_Lateral:     return 3
    case .Deltoid_Posterior:   return 4
    case .Pectoralis:          return 5
    case .Latissimus_Dorsi:    return 6
    case .Trapezius:           return 7
    case .Upper_Back_Rotators: return 8
    case .Forearm_Flexors:     return 9
    case .Forearm_Extensors:   return 10
    case .Rectus_Abdominis, .Obliques, .Erector_Spinae, .Neck:
        return 11
    case .Gluteus:             return 12
    case .Quadriceps, .Adductors:
        return 13
    case .Hamstrings:          return 14
    case .Calves, .Tibialis:   return 15
    }
    return 11
}

emil_flip :: proc(p: eval.V3, x_shift: f32 = 0) -> eval.V3 {
    return {-p.x + x_shift, p.y, -p.z}
}

emil_jname :: proc(j: ^eval.Emil_Joint) -> string {
    n := 0
    for n < len(j.name) && j.name[n] != 0 {n += 1}
    return string(j.name[:n])
}

emil_parent_name :: proc(name: string) -> string {
    switch name {
    case "root": return ""
    case "pelvis": return "root"
    case "spine_01": return "pelvis"
    case "spine_02": return "spine_01"
    case "spine_03": return "spine_02"
    case "spine_04": return "spine_03"
    case "spine_05": return "spine_04"
    case "neck_01": return "spine_05"
    case "neck_02": return "neck_01"
    case "head": return "neck_02"
    case "FACIAL_C_Jaw", "FACIAL_L_Eye", "FACIAL_R_Eye": return "head"
    case "FACIAL_L_Pupil": return "FACIAL_L_Eye"
    case "FACIAL_R_Pupil": return "FACIAL_R_Eye"
    case "clavicle_l", "clavicle_r": return "spine_05"
    case "humerus_l": return "clavicle_l"
    case "humerus_r": return "clavicle_r"
    case "humerus_l_twist_01", "humerus_l_twist_02": return "humerus_l"
    case "humerus_r_twist_01", "humerus_r_twist_02": return "humerus_r"
    case "ulna_l": return "humerus_l"
    case "ulna_r": return "humerus_r"
    case "ulna_l_twist_00", "ulna_l_twist_01", "ulna_l_twist_02": return "ulna_l"
    case "ulna_r_twist_00", "ulna_r_twist_01", "ulna_r_twist_02": return "ulna_r"
    case "hand_l": return "ulna_l"
    case "hand_r": return "ulna_r"
    case "femur_l", "femur_r": return "pelvis"
    case "femur_twist_01_l", "femur_twist_02_l": return "femur_l"
    case "femur_twist_01_r", "femur_twist_02_r": return "femur_r"
    case "tibia_l": return "femur_l"
    case "tibia_r": return "femur_r"
    case "calf_twist_01_l", "calf_twist_02_l": return "tibia_l"
    case "calf_twist_01_r", "calf_twist_02_r": return "tibia_r"
    case "ankle_l": return "tibia_l"
    case "ankle_r": return "tibia_r"
    case "ball_l": return "ankle_l"
    case "ball_r": return "ankle_r"
    }
    // Finger chains: *_metacarpal_l/r -> hand_l/r, *_01 -> metacarpal (or hand for thumb), *_02 -> *_01, *_03 -> *_02
    side := "_l" if strings.has_suffix(name, "_l") else "_r"
    hand := "hand_l" if side == "_l" else "hand_r"
    if strings.contains(name, "_metacarpal_") {return hand}
    if strings.has_prefix(name, "thumb_01_") {return hand}
    if strings.has_prefix(name, "thumb_02_") {return fmt.tprintf("thumb_01%s", side)}
    if strings.has_prefix(name, "thumb_03_") {return fmt.tprintf("thumb_02%s", side)}
    for finger in ([4]string{"index", "middle", "ring", "pinky"}) {
        if strings.has_prefix(name, fmt.tprintf("%s_01_", finger)) {
            return fmt.tprintf("%s_metacarpal%s", finger, side)
        }
        if strings.has_prefix(name, fmt.tprintf("%s_02_", finger)) {
            return fmt.tprintf("%s_01%s", finger, side)
        }
        if strings.has_prefix(name, fmt.tprintf("%s_03_", finger)) {
            return fmt.tprintf("%s_02%s", finger, side)
        }
    }
    return "pelvis"
}

Emil_Rig_Info :: struct {
    count: int,
    names: [EMIL_BONES]string,
    parent: [EMIL_BONES]int,
    rest: [EMIL_BONES]eval.V3,
    x_shift: f32,
    by_name: map[string]int,
}

emil_rig_init :: proc(joints: []eval.Emil_Joint, a: runtime.Allocator) -> (r: Emil_Rig_Info, ok: bool) {
    if len(joints) != EMIL_BONES {return {}, false}
    r.count = len(joints)
    r.by_name = make(map[string]int, EMIL_BONES * 2, a)
    // Compute x_shift so pelvis sits dead-center at X = 0 in Mirai ENGINE_SPACE.
    pelvis_idx := -1
    for &j, i in joints {
        nm := strings.clone(emil_jname(&j), a)
        r.names[i] = nm
        r.by_name[nm] = i
        if nm == "pelvis" {pelvis_idx = i}
    }
    if pelvis_idx < 0 {return {}, false}
    p_inv := linalg.inverse(joints[pelvis_idx].inverse_bind)
    p_raw := eval.V3{p_inv[0, 3], p_inv[1, 3], p_inv[2, 3]}
    r.x_shift = p_raw.x // because flip(p).x = -p.x + x_shift == 0 at pelvis

    for &j, i in joints {
        inv := linalg.inverse(j.inverse_bind)
        raw := eval.V3{inv[0, 3], inv[1, 3], inv[2, 3]}
        r.rest[i] = emil_flip(raw, r.x_shift)
        pnm := emil_parent_name(r.names[i])
        if pnm == "" {
            r.parent[i] = -1
        } else {
            pi, found := r.by_name[pnm]
            if !found || pi >= i {return {}, false}
            r.parent[i] = pi
        }
    }
    return r, true
}

Emil_Pose :: struct {
    time: f32,
    pos: [EMIL_BONES]eval.V3,
    rot: [EMIL_BONES]mm.Quat,
    slots: [EMIL_SLOTS]f32,
    gym_ref: eval.Gym_Frame, // Drives gym_equipment / gym_rig in exact lockstep
}

emil_fk :: proc(r: ^Emil_Rig_Info, f: ^Emil_Pose) {
    for i in 1..<r.count {
        p := r.parent[i]
        f.pos[i] = f.pos[p] + mm.quat_rotate(f.rot[p], r.rest[i] - r.rest[p])
    }
}

emil_qx :: proc(a: f32) -> mm.Quat {return mm.quat_axis_angle({1, 0, 0}, a)}
emil_qy :: proc(a: f32) -> mm.Quat {return mm.quat_axis_angle({0, 1, 0}, a)}
emil_qz :: proc(a: f32) -> mm.Quat {return mm.quat_axis_angle({0, 0, 1}, a)}

emil_dorsalera_pose :: proc(r: ^Emil_Rig_Info, phase: f32) -> (f: Emil_Pose, ok: bool) {
    t := min(1, min(phase, 1 - phase) / 0.45)
    depth := t * t * (3 - 2 * t)
    f.time = phase * 4.0
    for i in 0..<r.count {
        f.rot[i] = 1
        f.pos[i] = r.rest[i]
    }

    pelvis := r.by_name["pelvis"]
    femur := [2]int{r.by_name["femur_l"], r.by_name["femur_r"]}
    femur_t1 := [2]int{r.by_name["femur_twist_01_l"], r.by_name["femur_twist_01_r"]}
    femur_t2 := [2]int{r.by_name["femur_twist_02_l"], r.by_name["femur_twist_02_r"]}
    tibia := [2]int{r.by_name["tibia_l"], r.by_name["tibia_r"]}
    calf_t1 := [2]int{r.by_name["calf_twist_01_l"], r.by_name["calf_twist_01_r"]}
    calf_t2 := [2]int{r.by_name["calf_twist_02_l"], r.by_name["calf_twist_02_r"]}
    ankle := [2]int{r.by_name["ankle_l"], r.by_name["ankle_r"]}
    ball := [2]int{r.by_name["ball_l"], r.by_name["ball_r"]}

    // 1. Seated lower body: thighs 90 deg forward (-Z), shins vertical, feet flat on floor.
    for side in 0..<2 {
        sign := f32(2 * side - 1) // -1 left (-X), +1 right (+X)
        q_thigh := emil_qy(sign * 0.05) * emil_qx(math.PI * 0.5)
        f.rot[femur[side]] = q_thigh
        f.rot[femur_t1[side]] = q_thigh
        f.rot[femur_t2[side]] = q_thigh
        q_shin := emil_qx(-0.04)
        f.rot[tibia[side]] = q_shin
        f.rot[calf_t1[side]] = q_shin
        f.rot[calf_t2[side]] = q_shin
        f.rot[ankle[side]] = 1
        f.rot[ball[side]] = 1
    }

    // 2. Clean progressive torso lean back during the pull (+X rotation leans +Y -> +Z).
    torso := f32(0.02 + 0.14 * depth)
    spine_names := [5]string{"spine_01", "spine_02", "spine_03", "spine_04", "spine_05"}
    spine_fracs := [5]f32{0.15, 0.35, 0.60, 0.82, 1.00}
    for nm, k in spine_names {
        f.rot[r.by_name[nm]] = emil_qx(torso * spine_fracs[k])
    }
    q_torso := emil_qx(torso)
    f.rot[r.by_name["neck_01"]] = emil_qx(torso * 0.55)
    f.rot[r.by_name["neck_02"]] = emil_qx(torso * 0.35)
    q_head := emil_qx(torso * 0.22)
    f.rot[r.by_name["head"]] = q_head
    for fnm in ([5]string{"FACIAL_C_Jaw", "FACIAL_L_Eye", "FACIAL_L_Pupil", "FACIAL_R_Eye", "FACIAL_R_Pupil"}) {
        f.rot[r.by_name[fnm]] = q_head
    }

    // Clavicular elevation at overhead stretch -> depression at peak lat contraction.
    clavs := [2]int{r.by_name["clavicle_l"], r.by_name["clavicle_r"]}
    for side in 0..<2 {
        sign := f32(2 * side - 1)
        roll := sign * (0.09 - 0.12 * depth)
        f.rot[clavs[side]] = q_torso * emil_qz(roll)
    }

    // FK once to plant feet cleanly on Y = 0 and center pelvis on the bench seat (Z = 0).
    emil_fk(r, &f)
    dy := min(r.rest[ankle[0]].y - f.pos[ankle[0]].y, r.rest[ankle[1]].y - f.pos[ankle[1]].y)
    dz := -f.pos[pelvis].z
    f.pos[0] = {0, dy, dz}
    emil_fk(r, &f)

    // 3. Two-bone arm IK onto the wide-grip overhead lat-pulldown bar.
    humerus := [2]int{r.by_name["humerus_l"], r.by_name["humerus_r"]}
    hum_t1 := [2]int{r.by_name["humerus_l_twist_01"], r.by_name["humerus_r_twist_01"]}
    hum_t2 := [2]int{r.by_name["humerus_l_twist_02"], r.by_name["humerus_r_twist_02"]}
    ulna := [2]int{r.by_name["ulna_l"], r.by_name["ulna_r"]}
    ulna_t0 := [2]int{r.by_name["ulna_l_twist_00"], r.by_name["ulna_r_twist_00"]}
    ulna_t1 := [2]int{r.by_name["ulna_l_twist_01"], r.by_name["ulna_r_twist_01"]}
    ulna_t2 := [2]int{r.by_name["ulna_l_twist_02"], r.by_name["ulna_r_twist_02"]}
    hand := [2]int{r.by_name["hand_l"], r.by_name["hand_r"]}

    // Reference seated shoulder height (independent of depth lean) for clean vertical cable pull.
    seated_sh_y := f.pos[pelvis].y + (r.rest[humerus[0]].y - r.rest[pelvis].y)
    grip_half_x := f32(0.43)
    bar_z := f32(-0.18)
    wrist_y := seated_sh_y + 0.40 - 0.42 * depth

    grips: [2]eval.V3
    for side in 0..<2 {
        sign := f32(2 * side - 1)
        suf := "_l" if side == 0 else "_r"
        sh := f.pos[humerus[side]]
        target := eval.V3{sign * grip_half_x, wrist_y, bar_z}
        pole := sh + mm.quat_rotate(q_torso, {sign * 0.62, -1.0, 0.30})

        xf :: proc(f: ^Emil_Pose, idx: int) -> mm.Transform {
            return {f.pos[idx], f.rot[idx], {1, 1, 1}}
        }
        solved, valid := anim.two_bone_ik(xf(&f, humerus[side]), xf(&f, ulna[side]), xf(&f, hand[side]),
                                          target, pole)
        if !valid {return {}, false}

        f.rot[humerus[side]] = solved.root.rotation
        f.rot[hum_t1[side]] = solved.root.rotation
        f.rot[hum_t2[side]] = solved.root.rotation
        f.rot[ulna[side]] = solved.joint.rotation
        f.rot[ulna_t0[side]] = solved.joint.rotation

        // Overhand pronated grip aligned with the 17 deg downward slope of the lat-bar rubber handles.
        mid_idx := r.by_name[fmt.tprintf("middle_01%s", suf)]
        idx_idx := r.by_name[fmt.tprintf("index_01%s", suf)]
        pnk_idx := r.by_name[fmt.tprintf("pinky_01%s", suf)]
        palm_rest := r.rest[mid_idx] - r.rest[hand[side]]
        // Angled handle shaft direction (matches gym_equipment.odin tip slope atan2(-0.0585, 0.19) ~= -17 deg)
        handle_slope := f32(-0.29)
        handle_axis := eval.unit(eval.V3{-sign * math.cos(handle_slope), -math.sin(handle_slope), 0})
        palm_dir := eval.unit(mm.quat_rotate(emil_qz(sign * handle_slope), eval.V3{0, 0.88, -0.47}))
        aim := mm.quat_between(eval.unit(palm_rest), palm_dir)
        span := mm.quat_rotate(aim, r.rest[idx_idx] - r.rest[pnk_idx])
        across := eval.unit(span - palm_dir * linalg.dot(palm_dir, span))
        roll := math.atan2(linalg.dot(linalg.cross(across, handle_axis), palm_dir),
                           linalg.dot(across, handle_axis))
        q_hand := mm.quat_axis_angle(palm_dir, roll) * aim
        f.rot[hand[side]] = q_hand

        // Distribute forearm pronation smoothly along ulna twist bones!
        f.rot[ulna_t1[side]] = mm.quat_slerp(solved.joint.rotation, q_hand, 0.35)
        f.rot[ulna_t2[side]] = mm.quat_slerp(solved.joint.rotation, q_hand, 0.72)

        // Wrap fingers cleanly OVER and AROUND the 2.1cm rubber handle without clipping the knuckles.
        // Outward palm normal (perpendicular to palm_dir and bar shaft, pointing forward -Z / down -Y).
        palm_out := eval.unit(eval.V3{0, -0.44, -0.90})
        curl_axis := eval.unit(eval.V3{math.cos(handle_slope), sign * math.sin(handle_slope), 0})
        for finger in ([4]string{"index", "middle", "ring", "pinky"}) {
            mc := r.by_name[fmt.tprintf("%s_metacarpal%s", finger, suf)]
            // Keep metacarpals slightly back so knuckles clear the bar's rear face cleanly.
            f.rot[mc] = mm.quat_axis_angle(curl_axis, 0.08) * q_hand
            // Proximal arches over top of bar, middle wraps front face, distal hooks underneath.
            angles := [3]f32{-0.88, -1.88, -2.65}
            for ang, k in angles {
                fi := r.by_name[fmt.tprintf("%s_%02d%s", finger, k + 1, suf)]
                f.rot[fi] = mm.quat_axis_angle(curl_axis, ang) * q_hand
            }
        }
        // Oppose thumb around the underside/front of the bar (adduct laterally toward palm + curl forward).
        opp_axis := eval.unit(eval.V3{0, -sign, 0.25})
        t_opp := [3]f32{0.65, 1.05, 1.35}
        t_curl := [3]f32{-0.45, -1.05, -1.55}
        for k in 0..<3 {
            ti := r.by_name[fmt.tprintf("thumb_%02d%s", k + 1, suf)]
            f.rot[ti] = mm.quat_axis_angle(curl_axis, t_curl[k]) *
                        mm.quat_axis_angle(opp_axis, t_opp[k]) * q_hand
        }
        // Place the 2.1cm radius handle center 3.6cm in front of the palm surface, right inside the finger hook!
        grips[side] = target + palm_dir * (linalg.length(palm_rest) * 0.94) + palm_out * 0.036
    }

    emil_fk(r, &f)

    // 4. Biomechanical dorsalera activation per slot:
    // High-contrast Fitness look (resting muscles <= 0.14 stay crisp sculptural gray;
    // primary back & arm pullers glow coral-orange -> vivid red across every rep).
    base_act := [EMIL_SLOTS]f32{
        0.26, // 0 Biceps (synergist)
        0.04, // 1 Triceps (resting sculptural gray)
        0.04, // 2 Deltoid_Anterior (resting gray)
        0.10, // 3 Deltoid_Lateral (resting gray)
        0.34, // 4 Deltoid_Posterior (primary rear delt!)
        0.04, // 5 Pectoralis (resting gray)
        0.48, // 6 Latissimus_Dorsi (primary mover!)
        0.42, // 7 Trapezius (mid/lower trap primary!)
        0.44, // 8 Upper_Back_Rotators (rhomboids/teres/infra primary!)
        0.18, // 9 Forearm_Flexors (subtle grip warm)
        0.06, // 10 Forearm_Extensors (resting sculptural gray)
        0.08, // 11 Core/Neck (resting sculptural gray!)
        0.04, // 12 Gluteus (covered by shorts, resting gray)
        0.05, // 13 Quadriceps/Adductors (resting sculptural gray)
        0.04, // 14 Hamstrings (resting sculptural gray)
        0.04, // 15 Calves/Tibialis (resting sculptural gray)
    }
    peak_act := [EMIL_SLOTS]f32{
        0.78, // 0 Biceps
        0.08, // 1 Triceps (stays clean sculptural gray!)
        0.08, // 2 Deltoid_Anterior
        0.16, // 3 Deltoid_Lateral
        0.84, // 4 Deltoid_Posterior
        0.08, // 5 Pectoralis
        1.00, // 6 Latissimus_Dorsi
        0.92, // 7 Trapezius
        0.95, // 8 Upper_Back_Rotators
        0.48, // 9 Forearm_Flexors
        0.12, // 10 Forearm_Extensors (stays sculptural gray!)
        0.14, // 11 Core/Neck (stays sculptural gray like dorianfit reference!)
        0.08, // 12 Gluteus
        0.10, // 13 Quadriceps
        0.08, // 14 Hamstrings
        0.08, // 15 Calves
    }
    for s in 0..<EMIL_SLOTS {
        f.slots[s] = base_act[s] + (peak_act[s] - base_act[s]) * depth
    }

    // 5. Populate Gym_Frame reference fields consumed by eval.gym_equipment / eval.gym_rig.
    f.gym_ref.time = f.time
    f.gym_ref.grip = grips
    f.gym_ref.bar = (grips[0] + grips[1]) * 0.5
    f.gym_ref.position[15] = (f.pos[femur[0]] + f.pos[femur[1]]) * 0.5 // hip height for bench pad
    f.gym_ref.position[17] = (f.pos[tibia[0]] + f.pos[tibia[1]]) * 0.5 // knee pos for thigh roller
    return f, true
}

point_segment_dist2 :: proc(p, a, b: eval.V3) -> f32 {
    ab := b - a
    d2 := linalg.dot(ab, ab)
    if d2 < 1e-10 {return linalg.dot(p - a, p - a)}
    t := clamp(linalg.dot(p - a, ab) / d2, 0, 1)
    q := a + ab * t
    return linalg.dot(p - q, p - q)
}

// Remap layer joint indices by name onto the canonical 87-bone Emil rig, and assign
// rigid hand_l/r skeletal phalanx vertices to their exact finger bones so fingers wrap the bar.
quantize_skin_weights :: proc(v: eval.Emil_Vertex, pos: eval.V3, remap: []u16,
                              rig: ^Emil_Rig_Info, refine_hand_bones: bool) -> asset.Skin_Vertex {
    sv: asset.Skin_Vertex
    best := 0
    best_w := f32(-1)
    sum := 0
    for k in 0..<8 {
        sv.joints[k] = remap[v.joints[k]]
        w := int(clamp(v.weights[k], 0, 1) * 255 + 0.5)
        sv.weights[k] = u8(w)
        sum += w
        if v.weights[k] > best_w {
            best_w = v.weights[k]
            best = k
        }
    }
    diff := 255 - sum
    sv.weights[best] = u8(clamp(int(sv.weights[best]) + diff, 0, 255))

    if refine_hand_bones && sv.weights[best] >= 200 {
        hl := u16(rig.by_name["hand_l"])
        hr := u16(rig.by_name["hand_r"])
        if sv.joints[best] == hl || sv.joints[best] == hr {
            suf := "_l" if sv.joints[best] == hl else "_r"
            hand_i := int(sv.joints[best])
            best_bone := hand_i
            // Keep wrist/carpals (within 3.2 cm of hand joint) rigid on hand_l/r.
            best_d2 := f32(0.032 * 0.032)
            // Test all 4 finger chains (metacarpal -> 01 -> 02 -> 03 -> tip) + thumb (01 -> 02 -> 03 -> tip).
            for finger in ([4]string{"index", "middle", "ring", "pinky"}) {
                mc := rig.by_name[fmt.tprintf("%s_metacarpal%s", finger, suf)]
                j1 := rig.by_name[fmt.tprintf("%s_01%s", finger, suf)]
                j2 := rig.by_name[fmt.tprintf("%s_02%s", finger, suf)]
                j3 := rig.by_name[fmt.tprintf("%s_03%s", finger, suf)]
                tip := rig.rest[j3] + (rig.rest[j3] - rig.rest[j2]) * 0.9
                segs := [4]struct{bone: int, a, b: eval.V3}{
                    {mc, rig.rest[mc], rig.rest[j1]},
                    {j1, rig.rest[j1], rig.rest[j2]},
                    {j2, rig.rest[j2], rig.rest[j3]},
                    {j3, rig.rest[j3], tip},
                }
                for seg in segs {
                    d2 := point_segment_dist2(pos, seg.a, seg.b)
                    if d2 < best_d2 {best_d2 = d2; best_bone = seg.bone}
                }
            }
            t1 := rig.by_name[fmt.tprintf("thumb_01%s", suf)]
            t2 := rig.by_name[fmt.tprintf("thumb_02%s", suf)]
            t3 := rig.by_name[fmt.tprintf("thumb_03%s", suf)]
            ttip := rig.rest[t3] + (rig.rest[t3] - rig.rest[t2]) * 0.9
            tsegs := [3]struct{bone: int, a, b: eval.V3}{
                {t1, rig.rest[t1], rig.rest[t2]},
                {t2, rig.rest[t2], rig.rest[t3]},
                {t3, rig.rest[t3], ttip},
            }
            for seg in tsegs {
                d2 := point_segment_dist2(pos, seg.a, seg.b)
                if d2 < best_d2 {best_d2 = d2; best_bone = seg.bone}
            }
            if best_bone != hand_i {
                sv = {}
                sv.joints[0] = u16(best_bone)
                sv.weights[0] = 255
            }
        }
    }
    return sv
}

emil_build_skinned_mesh :: proc(w: ^content.Writer, asset_path: string,
                                layer: eval.Emil_Mesh, rig: ^Emil_Rig_Info,
                                skel_id: base.Asset_Id, rig_joints: []asset.Rig_Joint,
                                materials: []base.Asset_Id, is_muscles: bool) {
    scratch := context.temp_allocator
    // Build exact per-layer joint index remap onto the canonical skeleton (Muscles != Skeleton order!).
    remap := make([]u16, len(layer.joints), scratch)
    for &j, ji in layer.joints {
        idx, found := rig.by_name[emil_jname(&j)]
        if !found {
            content.check(w, asset_path, .Invalid)
            return
        }
        remap[ji] = u16(idx)
    }

    nv := len(layer.vertices)
    vertices := make([]asset.Vertex, nv, scratch)
    skin := make([]asset.Skin_Vertex, nv, scratch)
    indices := make([]u32, len(layer.triangles) * 3, scratch)

    for v, i in layer.vertices {
        pos := emil_flip(v.position, rig.x_shift)
        nrm := eval.unit(eval.V3{-v.normal.x, v.normal.y, -v.normal.z})
        tan3 := eval.unit(eval.V3{-v.tangent.x, v.tangent.y, -v.tangent.z})
        tan3 = eval.unit(tan3 - nrm * linalg.dot(nrm, tan3))
        if linalg.length(tan3) < 0.5 {
            ref := abs(nrm.x) < 0.85 ? eval.V3{1, 0, 0} : eval.V3{0, 1, 0}
            tan3 = eval.unit(linalg.cross(ref, nrm))
        }
        mat_slot: u32 = 0
        col: u32 = 0xffffffff
        if is_muscles {
            g := eval.Emil_Group(int(v.color.w))
            mat_slot = emil_group_slot(g)
            // Keep blue=0 so animated @field/Material_Live.<slot>.activation drives real-time glow!
            if g >= .Gluteus {
                belly_u8 := u32(clamp(v.color.x, 0, 1) * 255 + 0.5)
                col = 72 | (u32(g) << 8) | (0 << 16) | (belly_u8 << 24)
            } else {
                // In Fitness mode, narrow Epic's thoracolumbar fascia on Latissimus_Dorsi to a clean
                // central spine V so the entire lower/lateral lat lights up in coral-orange fibers!
                fascia_keep: f32 = 0.62
                if g == .Latissimus_Dorsi {
                    v_half_w := f32(0.018) + 0.034 * fitness_smoothstep(1.28, 0.96, pos.y)
                    fascia_keep = 0.85 * fitness_smoothstep(v_half_w + 0.024, v_half_w - 0.012, abs(pos.x))
                } else if g == .Trapezius {
                    // Keep narrow central spine ligament clean, open up full trap diamond
                    fascia_keep = 0.80 * fitness_smoothstep(0.028, 0.008, abs(pos.x))
                }
                alpha_u8 := u32(clamp(fascia_keep, 0, 1) * 255 + 0.5)
                col = 128 | (u32(g) << 8) | (0 << 16) | (alpha_u8 << 24)
            }
        }
        vertices[i] = {
            position = pos,
            normal = mm.normal_pack(nrm),
            uv = v.uv,
            color = col,
            material = mat_slot,
            tangent = mm.tangent_pack(tan3, v.tangent.w),
        }
        skin[i] = quantize_skin_weights(v, pos, remap, rig, !is_muscles)
    }
    for tri, i in layer.triangles {
        indices[3*i+0] = tri.x
        indices[3*i+1] = tri.y
        indices[3*i+2] = tri.z
    }

    // Pure Epic 8-weight + twist-bone skinning with vertex colors preserved for Muscle_Fiber shader!
    source := asset.Mesh_Source{vertices = vertices, skin = skin, flags = {.Has_Colors}}

    desc := asset.Mesh_Desc{
        skeleton = skel_id,
        joints = rig_joints,
        slots = make([]asset.Material_Slot, len(materials), scratch),
    }
    for mat, i in materials {
        desc.slots[i] = {id = u32(i), material = mat}
    }
    if !asset.mesh_build(source, indices, &desc.geometry, scratch) {
        content.check(w, asset_path, .Invalid)
        return
    }
    content.document_write(w, asset_path, desc,
        proc(doc: ^asset.Document, types: ^asset.Types, id: base.Asset_Id,
             desc: asset.Mesh_Desc, a: runtime.Allocator) -> asset.Error {
            value := desc
            value.id = id
            return asset.mesh_document(doc, types, value, a)
        })
}

build_emil_dorsalera_demo :: proc(w: ^content.Writer) -> bool {
    dir := "/home/tzbk/code/mirai/bin/emil-anatomy"
    bin_path := fmt.tprintf("%s/emil_anatomy.bin", dir)
    if !os.exists(bin_path) {return false}

    anat, err := eval.emil_anatomy_load_file(bin_path, context.allocator)
    if err != .None {content.check(w, "emil_dorsalera_load", .Invalid); return true}
    defer eval.emil_anatomy_destroy(&anat)

    rig, rig_ok := emil_rig_init(anat.layers[.Muscles].joints, context.temp_allocator)
    if !rig_ok {content.check(w, "emil_rig_init", .Invalid); return true}

    // 1. Load Epic's real Emil textures (4K tendon mask, T_Emil_Fiber_BC & T_Emil_Fiber_N)
    mask_img, ok1 := load_emil_png(fmt.tprintf("%s/emil_muscle_mask.png", dir))
    if !ok1 {content.check(w, "emil_muscle_mask.png", .Invalid); return true}
    defer delete(mask_img.rgba8)
    fiber_bc_img, ok3 := load_emil_png(fmt.tprintf("%s/emil_fiber_bc.png", dir))
    if !ok3 {content.check(w, "emil_fiber_bc.png", .Invalid); return true}
    defer delete(fiber_bc_img.rgba8)
    fiber_n_img, ok4 := load_emil_png(fmt.tprintf("%s/emil_fiber_n.png", dir))
    if !ok4 {content.check(w, "emil_fiber_n.png", .Invalid); return true}
    defer delete(fiber_n_img.rgba8)

    mask_id := write_tex(w, "assets/gym/emil_muscle_mask.tex", &mask_img, {})
    fiber_bc_id := write_tex(w, "assets/gym/emil_fiber_bc.tex", &fiber_bc_img, {.Srgb})
    fiber_n_id := write_tex(w, "assets/gym/emil_fiber_n.tex", &fiber_n_img, {})

    // 2. Write Emil's 87-bone skeleton asset (gym/EmilGym.skeleton)
    skel_bones: [EMIL_BONES]asset.Skeleton_Bone
    rig_joints: [EMIL_BONES]asset.Rig_Joint
    for i in 0..<rig.count {
        nm := rig.names[i]
        b := &skel_bones[i]
        base.text_set(b.name[:], nm)
        base.text_set(b.path[:], nm)
        b.target = base.name_hash(nm)
        b.parent = i32(rig.parent[i])
        b.translation = rig.rest[i]
        if rig.parent[i] >= 0 {b.translation -= rig.rest[rig.parent[i]]}
        b.rotation = 1
        b.scale = {1, 1, 1}
        rig_joints[i] = {node = u32(i), inverse_bind = mm.transform_matrix({-rig.rest[i], 1, {1, 1, 1}})}
    }
    skel_id := content.document_write(w, "gym/EmilGym.skeleton", skel_bones[:],
        proc(doc: ^asset.Document, types: ^asset.Types, id: base.Asset_Id,
             bones: []asset.Skeleton_Bone, a: runtime.Allocator) -> asset.Error {
            return asset.skeleton_document(doc, types, {id = id, bones = bones}, a)
        })

    // 3. Sample 121 animation frames (4.0s smooth rep cycle)
    N_FRAMES :: 121
    frames := make([]Emil_Pose, N_FRAMES, context.temp_allocator)
    for &f, i in frames {
        ok: bool
        f, ok = emil_dorsalera_pose(&rig, f32(i) / f32(N_FRAMES - 1))
        if !ok {content.check(w, "emil_dorsalera_pose", .Invalid); return true}
    }

    // 4. Write dorsalera.anim (87 bone rotations + root pos + 16 Material_Live activations + 6 equipment tracks)
    n_body := EMIL_BONES + 1 + EMIL_SLOTS
    tracks := make([]asset.Animation_Track_Desc, n_body + 6, context.temp_allocator)
    keys := make([]anim.Keyframe, len(tracks) * N_FRAMES, context.temp_allocator)
    for i in 0..<EMIL_BONES {
        tr := &tracks[i]
        tr^ = {target = rig.names[i], property = .Rotation, keys = keys[i * N_FRAMES:][:N_FRAMES]}
        for &f, k in frames {
            q := f.rot[i]
            if rig.parent[i] >= 0 {
                q = linalg.quaternion_inverse(f.rot[rig.parent[i]]) * q
            }
            tr.keys[k] = {time = f.time, value = {q.x, q.y, q.z, q.w}}
        }
    }
    // Root translation track
    {
        tr := &tracks[EMIL_BONES]
        tr^ = {target = "root", property = .Position, keys = keys[EMIL_BONES * N_FRAMES:][:N_FRAMES]}
        for &f, k in frames {
            p := f.pos[0]
            tr.keys[k] = {time = f.time, value = {p.x, p.y, p.z, 0}}
        }
    }
    // 16 live Muscle_Fiber activation tracks
    for s in 0..<EMIL_SLOTS {
        ti := EMIL_BONES + 1 + s
        tr := &tracks[ti]
        tr^ = {
            target = fmt.tprintf("@field/Material_Live.%d.activation", s),
            property = .Float,
            keys = keys[ti * N_FRAMES:][:N_FRAMES],
        }
        for &f, k in frames {
            tr.keys[k] = {time = f.time, value = {f.slots[s], 0, 0, 0}}
        }
    }
    // 6 equipment tracks synchronized identically with Emil's hands!
    eq_targets := [6]string{"GymBar", "GymStack", "GymCable", "GymCable", "GymReturnCable", "GymReturnCable"}
    for i in 0..<6 {
        ti := n_body + i
        tr := &tracks[ti]
        tr^ = {
            target = eq_targets[i],
            property = (i == 3 || i == 5) ? .Scale : .Position,
            keys = keys[ti * N_FRAMES:][:N_FRAMES],
        }
        for &f, k in frames {
            gr := eval.gym_rig(&f.gym_ref, &frames[0].gym_ref)
            center, length := gym_return(gr)
            val := ([6]eval.V3{gr.bar, gr.stack, gr.cable, {1, gr.cable_length, 1}, center, {1, length, 1}})[i]
            tr.keys[k] = {time = f.time, value = {val.x, val.y, val.z, 0}}
        }
    }
    clips := []asset.Animation_Clip_Desc{
        {name = "dorsalera", tracks = tracks[:n_body], skeleton = skel_id},
        {name = "equipment", tracks = tracks[n_body:]},
    }
    content.document_write(w, "dorsalera.anim", clips,
        proc(doc: ^asset.Document, types: ^asset.Types, id: base.Asset_Id,
             desc: []asset.Animation_Clip_Desc, a: runtime.Allocator) -> asset.Error {
            return asset.animation_document(doc, types, {id = id, clips = desc}, a)
        })

    // 5. Materials: 16 Fitness Muscle_Fiber slots + Fitness human shell (sculptural skin, buzzed hair,
    // matte dark compression shorts, inner crevice seal) + Gym rig.
    mats := gym_studio_materials(w, false)

    fit_skin_info := asset.MATERIAL_DEFAULTS
    fit_skin_info.base_color = {0.49, 0.51, 0.54}
    fit_skin_info.roughness = 0.54
    fit_skin_mat := content.material_write(w, "gym/Emil_Fitness_Skin.mat", fit_skin_info)

    fit_hair_info := asset.MATERIAL_DEFAULTS
    fit_hair_info.base_color = {0.095, 0.10, 0.11}
    fit_hair_info.roughness = 0.84
    fit_hair_mat := content.material_write(w, "gym/Emil_Fitness_Hair.mat", fit_hair_info)

    fit_shorts_info := asset.MATERIAL_DEFAULTS
    fit_shorts_info.base_color = {0.032, 0.035, 0.042}
    fit_shorts_info.roughness = 0.78
    fit_shorts_mat := content.material_write(w, "gym/Emil_Fitness_Shorts.mat", fit_shorts_info)

    fit_under_info := asset.MATERIAL_DEFAULTS
    fit_under_info.base_color = {0.42, 0.44, 0.47}
    fit_under_info.roughness = 0.64
    fit_under_mat := content.material_write(w, "gym/Emil_Fitness_Under.mat", fit_under_info)

    muscle_mats: [EMIL_SLOTS]base.Asset_Id
    for s in 0..<EMIL_SLOTS {
        info := asset.MATERIAL_DEFAULTS
        info.emission_mode = .Relative
        p_act := asset.Material_Parameter{components = 1}
        base.text_set(p_act.name[:], "activation")
        p_emit := asset.Material_Parameter{components = 1, value = {0.05, 0, 0, 0}}
        base.text_set(p_emit.name[:], "emissive_boost")
        p_fit := asset.Material_Parameter{components = 1, value = {1.0, 0, 0, 0}}
        base.text_set(p_fit.name[:], "fitness_mode")
        p_mask := asset.Material_Parameter{kind = .Texture, components = 1, texture = mask_id}
        base.text_set(p_mask.name[:], "tendon_mask")
        p_fbc := asset.Material_Parameter{kind = .Texture, components = 1, texture = fiber_bc_id}
        base.text_set(p_fbc.name[:], "fiber_bc")
        p_fn := asset.Material_Parameter{kind = .Texture, components = 1, texture = fiber_n_id}
        base.text_set(p_fn.name[:], "fiber_normal")
        muscle_mats[s] = content.material_write(w, fmt.tprintf("gym/Emil_Muscle_%02d.mat", s),
            info, {p_act, p_emit, p_fit, p_mask, p_fbc, p_fn}, "Muscle_Fiber")
    }

    // 6. Build full-body skinned Emil Fitness muscles + human shell (head/hands/shorts/feet) + machine props
    emil_build_skinned_mesh(w, "gym/EmilGymBody.mesh", anat.layers[.Muscles], &rig,
                            skel_id, rig_joints[:], muscle_mats[:], true)
    has_shell := build_emil_fitness_shell(w, &rig, skel_id, rig_joints[:],
                                          {fit_skin_mat, fit_hair_mat, fit_shorts_mat, fit_under_mat})
    gym_props(w, .Dorsalera, &frames[0].gym_ref, &mats)
    if w.failed {return true}

    // 7. Write dorsalera.scene: dark charcoal studio + high-contrast 3-point lighting + closer hero framing
    scene := strings.builder_make(allocator = context.temp_allocator)
    strings.write_string(&scene, `{"entities":[
      {"name":"Slate","components":{"Sky":{"atmosphere":false,"use_background":true,"luminance":[14,16,20],"background":[2.0,2.4,3.1]}}},
      {"name":"Key","position":[1.9,2.6,1.9],"rotation_deg":[-28,36,0],"scale":[1.25,1.45,1],
       "components":{"Rect_Light":{"color":[1,0.96,0.92],"luminance":1180}}},
      {"name":"Fill","position":[-2.1,1.9,1.3],"rotation_deg":[-18,-54,0],"scale":[1.6,1.6,1],
       "components":{"Rect_Light":{"color":[0.76,0.86,1],"luminance":240}}},
      {"name":"Rim","position":[-0.3,2.5,-2.0],"rotation_deg":[-26,172,0],"scale":[1.2,1.1,1],
       "components":{"Rect_Light":{"color":[0.94,0.97,1],"luminance":860}}},
      {"name":"Studio","preset":"camera","position":[1.34,1.22,2.14],"rotation_deg":[-6.5,30,0],
       "components":{"Camera":{"active":true,"fov":0.67}}},
      {"id":"0x0000000000000067","name":"GymBody","components":{
        "Mesh_Renderer":{"mesh":"gym/EmilGymBody.mesh"},
        "Animation":{"asset":"dorsalera.anim","clip":"dorsalera","loop":true,"playing":true,"fade":0}}},`)
    if has_shell {
        strings.write_string(&scene, `
      {"name":"GymShell","components":{
        "Mesh_Renderer":{"mesh":"gym/EmilFitnessShell.mesh"},
        "Pose_Source":{"rig":"0x0000000000000067"}}},`)
    }
    strings.write_string(&scene, `
      {"name":"GymTower","components":{
        "Mesh_Renderer":{"mesh":"gym/GymTower.mesh"},
        "Animation":{"asset":"dorsalera.anim","clip":"equipment","loop":true,"playing":true,"fade":0}},
        "children":[`)
    top_rig := eval.gym_rig(&frames[0].gym_ref, &frames[0].gym_ref)
    center, length := gym_return(top_rig)
    names := Gym_Props
    for pos, i in ([4]eval.V3{top_rig.bar, top_rig.stack, top_rig.cable, center}) {
        if i > 0 {strings.write_string(&scene, ",")}
        h := ([4]f32{1, 1, top_rig.cable_length, length})[i]
        fmt.sbprintf(&scene, `{{"name":"%s","position":[%f,%f,%f],"scale":[1,%f,1],
          "components":{{"Mesh_Renderer":{{"mesh":"gym/%s.mesh"}}}}}}`,
          names[i+1], pos.x, pos.y, pos.z, h, names[i+1])
    }
    strings.write_string(&scene, "]}]}")
    content.scene_write(w, "dorsalera.scene", strings.to_string(scene))
    return true
}
