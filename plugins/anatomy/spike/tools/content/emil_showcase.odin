package main

import "core:c"
import "core:fmt"
import "core:math/linalg"
import "core:os"
import "core:strings"
import stbi "vendor:stb/image"
import "mirai:asset"
import "mirai:cook/content"
import "mirai:std/base"
import "mirai:std/geom"
import mm "mirai:std/math"
import "plugins:anatomy/editor/eval"

load_emil_png :: proc(path: string) -> (tex: eval.Evaluated_Texture, ok: bool) {
    cpath := strings.clone_to_cstring(path, context.temp_allocator)
    w, h, ch: c.int
    pixels := stbi.load(cpath, &w, &h, &ch, 4)
    if pixels == nil || w <= 0 || h <= 0 {return {}, false}
    defer stbi.image_free(pixels)
    n := int(w * h * 4)
    buf, err := make([dynamic]u8, n, context.allocator)
    if err != nil {return {}, false}
    copy(buf[:], (cast([^]u8)pixels)[:n])
    return {width = u32(w), height = u32(h), rgba8 = buf}, true
}

emil_posed_mesh :: proc(w: ^content.Writer, asset_path: string, layer: eval.Emil_Mesh,
                        posed: []eval.Emil_Posed, mat: base.Asset_Id) {
    mb: geom.Mesh_Buffer
    geom.mesh_buffer_init(&mb, context.temp_allocator)
    for p in posed {
        // Flip +Z front -> Mirai -Z front (180 deg turn around +Y, det=+1, preserves triangle winding)
        pos := eval.V3{-p.position.x, p.position.y, -p.position.z}
        nrm := eval.unit(eval.V3{-p.normal.x, p.normal.y, -p.normal.z})
        append(&mb.positions, pos)
        append(&mb.normals, nrm)
        append(&mb.uvs, p.uv)
        append(&mb.colors, [4]f32{p.color.x, p.color.y, p.color.z, p.color.w})
    }
    for tri in layer.triangles {
        append(&mb.indices, tri.x, tri.y, tri.z)
        append(&mb.materials, 0)
    }
    content.mesh(w, asset_path, &mb, mat)
}

pivot_rotation :: proc(pivot, axis: eval.V3, angle_rad: f32) -> mm.Mat4 {
    q := mm.quat_axis_angle(eval.unit(axis), angle_rad)
    r := mm.transform_matrix({{}, q, {1, 1, 1}})
    t_pos := mm.transform_matrix({pivot, 1, {1, 1, 1}})
    t_neg := mm.transform_matrix({-pivot, 1, {1, 1, 1}})
    return t_pos * r * t_neg
}

build_emil_showcase :: proc(w: ^content.Writer) {
    dir := "/home/tzbk/code/mirai/bin/emil-anatomy"
    bin_path := fmt.tprintf("%s/emil_anatomy.bin", dir)
    if !os.exists(bin_path) {return}

    anat, err := eval.emil_anatomy_load_file(bin_path, context.allocator)
    if err != .None {content.check(w, "emil_anatomy", .Invalid); return}
    defer eval.emil_anatomy_destroy(&anat)

    mask_img, ok1 := load_emil_png(fmt.tprintf("%s/emil_muscle_mask.png", dir))
    if !ok1 {content.check(w, "emil_muscle_mask.png", .Invalid); return}
    defer delete(mask_img.rgba8)

    skel_nrm, ok2 := load_emil_png(fmt.tprintf("%s/emil_skel_normal.png", dir))
    if !ok2 {content.check(w, "emil_skel_normal.png", .Invalid); return}
    defer delete(skel_nrm.rgba8)

    mask_id := write_tex(w, "assets/emil/emil_muscle_mask.tex", &mask_img, {})
    skel_nrm_id := write_tex(w, "assets/emil/emil_skel_normal.tex", &skel_nrm, {.Normal_Map})

    fiber_bc_img, ok3 := load_emil_png(fmt.tprintf("%s/emil_fiber_bc.png", dir))
    fiber_n_img, ok4 := load_emil_png(fmt.tprintf("%s/emil_fiber_n.png", dir))
    defer if ok3 {delete(fiber_bc_img.rgba8)}
    defer if ok4 {delete(fiber_n_img.rgba8)}

    // 1. Epic Emil LOD0 Muscle_Fiber material with 4K tendon mask + T_Emil_Fiber_BC/N
    m_info := asset.MATERIAL_DEFAULTS
    m_info.emission_mode = .Relative
    m_params := make([dynamic]asset.Material_Parameter, 0, 3, context.temp_allocator)
    t_param: asset.Material_Parameter
    base.text_set(t_param.name[:], "tendon_mask")
    t_param.kind = .Texture
    t_param.components = 1
    t_param.texture = mask_id
    append(&m_params, t_param)
    if ok3 {
        fb_id := write_tex(w, "assets/emil/emil_fiber_bc.tex", &fiber_bc_img, {.Srgb})
        p := asset.Material_Parameter{kind = .Texture, components = 1, texture = fb_id}
        base.text_set(p.name[:], "fiber_bc")
        append(&m_params, p)
    }
    if ok4 {
        fn_id := write_tex(w, "assets/emil/emil_fiber_n.tex", &fiber_n_img, {})
        p := asset.Material_Parameter{kind = .Texture, components = 1, texture = fn_id}
        base.text_set(p.name[:], "fiber_normal")
        append(&m_params, p)
    }
    muscle_mat := content.material_write(w, "emil/Emil_Muscles.mat", m_info, m_params[:], "Muscle_Fiber")

    // 2. Epic Emil LOD0 Skeleton material with baked anatomical normal map relief
    s_info := asset.MATERIAL_DEFAULTS
    s_info.base_color = {0.58, 0.53, 0.44}
    s_info.roughness = 0.66
    s_info.maps.normal.texture = skel_nrm_id
    s_info.normal_scale = 1.15
    skel_mat := content.material_write(w, "emil/Emil_Skeleton.mat", s_info)

    // 3. Translucent X-Ray skin shell
    x_info := asset.MATERIAL_DEFAULTS
    x_info.alpha_mode = .Blend
    x_info.unlit = true
    skin_mat := content.material_write(w, "emil/Emil_Skin.mat", x_info, nil, "Translucent_Skin")

    // Evaluate Neutral LOD0 (all 97 muscle shells + skeleton)
    for layer_kind in ([2]eval.Emil_Layer{.Muscles, .Skeleton}) {
        layer := anat.layers[layer_kind]
        pal := make([]mm.Mat4, len(layer.joints), context.temp_allocator)
        for &m in pal {m = 1}
        widths := make([]f32, max(1, len(layer.endpoints)), context.temp_allocator)
        posed := make([]eval.Emil_Posed, len(layer.vertices), context.temp_allocator)
        drive: [eval.Emil_Group]f32
        if eval.emil_evaluate(layer, pal, drive, widths, posed, 0.12) != .None {
            content.check(w, "emil_neutral", .Invalid); return
        }
        out_name := "assets/emil/Emil_Neutral_Muscles.mesh" if layer_kind == .Muscles else "assets/emil/Emil_Neutral_Skeleton.mesh"
        mat_id := muscle_mat if layer_kind == .Muscles else skel_mat
        emil_posed_mesh(w, out_name, layer, posed, mat_id)
    }

    // Evaluate Flexed Bicep-Curl + Chest/Shoulder Activation LOD0 (8-weight + twist bones!)
    flex_drive: [eval.Emil_Group]f32
    flex_drive[.Biceps] = 1.0
    flex_drive[.Pectoralis] = 0.82
    flex_drive[.Deltoid_Anterior] = 0.76
    flex_drive[.Deltoid_Lateral] = 0.54
    flex_drive[.Forearm_Flexors] = 0.70
    flex_drive[.Rectus_Abdominis] = 0.52
    flex_drive[.Obliques] = 0.36
    flex_drive[.Trapezius] = 0.45
    flex_drive[.Latissimus_Dorsi] = 0.42

    elbow_l := eval.V3{0.368, 1.158, -0.033}
    hand_l := eval.V3{0.538, 1.086, 0.133}
    shoulder_l := eval.V3{0.165, 1.376, 0.002}
    elbow_r := eval.V3{-0.378, 1.160, -0.020}
    hand_r := eval.V3{-0.505, 1.096, 0.176}
    shoulder_r := eval.V3{-0.178, 1.388, 0.018}

    sh_l := pivot_rotation(shoulder_l, {0.15, 0.25, 0.95}, 0.52)
    curl_l := pivot_rotation(elbow_l, {-0.35, -0.78, -0.52}, 1.48)
    fore_axis_l := eval.unit(hand_l - elbow_l)

    sh_r := pivot_rotation(shoulder_r, {0.15, -0.25, -0.95}, 0.52)
    curl_r := pivot_rotation(elbow_r, {-0.35, 0.78, 0.52}, 1.48)
    fore_axis_r := eval.unit(hand_r - elbow_r)

    for layer_kind in ([3]eval.Emil_Layer{.Muscles, .Skeleton, .Skin}) {
        layer := anat.layers[layer_kind]
        pal := make([]mm.Mat4, len(layer.joints), context.temp_allocator)
        for &j, ji in layer.joints {
            jlen := 0
            for jlen < len(j.name) && j.name[jlen] != 0 {jlen += 1}
            nm := string(j.name[:jlen])
            m: mm.Mat4 = 1
            switch {
            case nm == "humerus_l" || nm == "humerus_l_twist_01" || nm == "humerus_l_twist_02":
                m = sh_l
            case nm == "ulna_l" || nm == "ulna_l_twist_00":
                m = sh_l * curl_l
            case nm == "ulna_l_twist_01":
                m = sh_l * curl_l * pivot_rotation(elbow_l, fore_axis_l, 0.26)
            case nm == "ulna_l_twist_02":
                m = sh_l * curl_l * pivot_rotation(elbow_l, fore_axis_l, 0.52)
            case strings.has_suffix(nm, "_l") && (nm == "hand_l" ||
                 strings.has_prefix(nm, "index_") || strings.has_prefix(nm, "middle_") ||
                 strings.has_prefix(nm, "ring_") || strings.has_prefix(nm, "pinky_") ||
                 strings.has_prefix(nm, "thumb_")):
                m = sh_l * curl_l * pivot_rotation(elbow_l, fore_axis_l, 0.78)
            case nm == "humerus_r" || nm == "humerus_r_twist_01" || nm == "humerus_r_twist_02":
                m = sh_r
            case nm == "ulna_r" || nm == "ulna_r_twist_00":
                m = sh_r * curl_r
            case nm == "ulna_r_twist_01":
                m = sh_r * curl_r * pivot_rotation(elbow_r, fore_axis_r, -0.26)
            case nm == "ulna_r_twist_02":
                m = sh_r * curl_r * pivot_rotation(elbow_r, fore_axis_r, -0.52)
            case strings.has_suffix(nm, "_r") && (nm == "hand_r" ||
                 strings.has_prefix(nm, "index_") || strings.has_prefix(nm, "middle_") ||
                 strings.has_prefix(nm, "ring_") || strings.has_prefix(nm, "pinky_") ||
                 strings.has_prefix(nm, "thumb_")):
                m = sh_r * curl_r * pivot_rotation(elbow_r, fore_axis_r, -0.78)
            }
            pal[ji] = m
        }
        widths := make([]f32, max(1, len(layer.endpoints)), context.temp_allocator)
        posed := make([]eval.Emil_Posed, len(layer.vertices), context.temp_allocator)
        if eval.emil_evaluate(layer, pal, flex_drive, widths, posed, 0.14) != .None {
            content.check(w, "emil_flexed", .Invalid); return
        }
        switch layer_kind {
        case .Muscles:  emil_posed_mesh(w, "assets/emil/Emil_Flexed_Muscles.mesh", layer, posed, muscle_mat)
        case .Skeleton: emil_posed_mesh(w, "assets/emil/Emil_Flexed_Skeleton.mesh", layer, posed, skel_mat)
        case .Skin:     emil_posed_mesh(w, "assets/emil/Emil_Flexed_Skin.mesh", layer, posed, skin_mat)
        }
    }

    showcase_scene := `{"entities":[
        {"name":"Slate","components":{"Sky":{"atmosphere":false,"use_background":true,"luminance":[18,20,23],"background":[4,4.6,5.7]}}},
        {"name":"Key","position":[1.45,2.25,-1.15],"rotation_deg":[-30,129,0],"scale":[1.15,1.25,1],"components":{"Rect_Light":{"color":[1,0.92,0.85],"luminance":950}}},
        {"name":"Fill","position":[-1.45,1.69,-1.15],"rotation_deg":[-10,-127,0],"scale":[1.55,1.55,1],"components":{"Rect_Light":{"color":[0.82,0.9,1],"luminance":95}}},
        {"name":"Rim","position":[-0.95,2.05,0.55],"rotation_deg":[-30,-60,0],"scale":[0.45,1.15,1],"components":{"Rect_Light":{"color":[0.99,0.95,0.86],"luminance":720}}},
        {"name":"Emil_Neutral_Skeleton","position":[-0.56,0,0],"components":{"Mesh_Renderer":{"mesh":"emil/Emil_Neutral_Skeleton.mesh"}}},
        {"name":"Emil_Neutral_Muscles","position":[-0.56,0,0],"components":{"Mesh_Renderer":{"mesh":"emil/Emil_Neutral_Muscles.mesh"}}},
        {"name":"Emil_Flexed_Skeleton","position":[0.56,0,0],"components":{"Mesh_Renderer":{"mesh":"emil/Emil_Flexed_Skeleton.mesh"}}},
        {"name":"Emil_Flexed_Muscles","position":[0.56,0,0],"components":{"Mesh_Renderer":{"mesh":"emil/Emil_Flexed_Muscles.mesh"}}}
    ]}`
    content.scene_write(w, "emil_showcase.scene", showcase_scene)
}
