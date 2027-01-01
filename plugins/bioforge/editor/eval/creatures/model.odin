// Indexed, right-handed, +Y up, +Z forward. All distances are in meters.
package creatures

import "core:math"

Model :: struct {
    name:       string,
    positions:  [][3]f32,
    normals:    [][3]f32, // Optional. Generated from shared vertices if empty.
    texcoords:  [][2]f32, // Optional. Top-left UV origin, as in glTF.
    colors:     [][3]f32, // Optional. Linear RGB factors in [0,1] for GLB only.
    primitives: []Primitive,
    joints:     []Joint,  // Optional. Bind pose with axes parallel to world axes.
    joint_ids:  [][4]u16, // Optional pair with weights. Indices into joints.
    weights:    [][4]f32,
    albedo_png: []u8,     // Optional 8-bit sRGB modulation on the GLB Clay material.
}

Primitive :: struct {
    name:      string,
    indices:   []u32,  // Counterclockwise triangles into Model.positions.
    color:     [4]f32, // Linear RGBA. The all-zero sentinel selects matte clay.
    roughness: f32,     // GLB roughness factor. 0 selects the matte default (0.77).
    double_sided: bool, // GLB only. Keep thin, open sheets visible from both sides.
    maps:      Detail_Maps,
}

// Repeatable material detail on UV set 0. The albedo modulates vertex tints.
// Normals are linear tangent space. Roughness is in the green channel of
// a linear metallic-roughness map. A positive cutoff selects a masked sheet.
Detail_Maps :: struct {
    albedo, normal, roughness: []byte,
    strength, cutoff: f32,
}

Joint :: struct {
    name:     string,
    parent:   int,   // Index of parent joint or -1 at the root.
    position: [3]f32, // Bind position in model space.
}
@(private)
finite :: proc(v: [$N]f32) -> bool {
    for value in v {
        if math.is_nan(value) || math.is_inf(value) {
            return false
        }
    }
    return true
}

// Validates the surface and returns area-weighted normals, or a normalized
// copy of m.normals when supplied. Call on the welded mesh before splitting
// UV seams. The caller owns the result, allocated with context.allocator.
surface_normals :: proc(m: Model) -> (normals: [][3]f32, err: string) {
    n := len(m.positions)
    if n == 0 || len(m.primitives) == 0 {
        return nil, "expected a non-empty triangle mesh"
    }
    if len(m.normals) != 0 && len(m.normals) != n {
        return nil, "normal count differs from position count"
    }
    if len(m.texcoords) != 0 && len(m.texcoords) != n {
        return nil, "UV count differs from position count"
    }
    if len(m.colors) != 0 && len(m.colors) != n {
        return nil, "color count differs from position count"
    }
    for v in m.positions {
        if !finite(v) {return nil, "non-finite position"}
    }
    for uv in m.texcoords {
        if !finite(uv) {return nil, "non-finite UV"}
    }
    for rgb in m.colors {
        for value in rgb {
            if !(value >= 0 && value <= 1) {
                return nil, "vertex color must be finite and in [0,1]"
            }
        }
    }
    normals = make([][3]f32, n)
    owned := normals
    defer if err != "" {delete(owned)}
    compute := len(m.normals) == 0
    if !compute {
        copy(normals, m.normals)
    }
    for p in m.primitives {
        if len(p.indices) == 0 || len(p.indices)%3 != 0 {
            return nil, "each primitive must contain complete triangles"
        }
        if !finite(p.color) {return nil, "non-finite color"}
        if !(p.roughness >= 0 && p.roughness <= 1) {
            return nil, "material roughness must be finite and in [0,1]"
        }
        for value in p.color {
            if value < 0 || value > 1 {return nil, "material color must be in [0,1]"}
        }
        for i := 0; i < len(p.indices); i += 3 {
            a, b, c := p.indices[i], p.indices[i+1], p.indices[i+2]
            if int(a) >= n || int(b) >= n || int(c) >= n {
                return nil, "triangle index out of range"
            }
            if a == b || b == c || a == c {
                return nil, "triangle repeats a vertex"
            }
            u := m.positions[b] - m.positions[a]
            v := m.positions[c] - m.positions[a]
            // Magnitude is twice the triangle area, giving area-weighted normals.
            normal := [3]f32{u.y*v.z-u.z*v.y, u.z*v.x-u.x*v.z, u.x*v.y-u.y*v.x}
            if normal == {} || !finite(normal) {
                return nil, "triangle has zero or non-finite area"
            }
            if compute {
                normals[a] += normal
                normals[b] += normal
                normals[c] += normal
            }
        }
    }
    for &v in normals {
        length := math.sqrt(v.x*v.x + v.y*v.y + v.z*v.z)
        if !(length > 0) || math.is_inf(length) {
            return nil, "cannot compute surface normal. Check winding and remove unused vertices"
        }
        v /= length
    }
    return normals, ""
}
