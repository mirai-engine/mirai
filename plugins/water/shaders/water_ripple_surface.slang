#ifndef WATER_RIPPLE_SURFACE_SLANG
#define WATER_RIPPLE_SURFACE_SLANG
// The ripples the bodies make (physics.fluid_ripples) as surface programs read them: `map` the texture of their
// heights (in r, RIPPLE_CELLS a side, row by row from the lowest cell of their grid) and `corner` a 3 x 1
// texture of that lowest cell of the world (x and z as i32) and the metres of a cell (f32); 0xffffffff none.
// water.ripples_record writes both each frame.

// water_sheet lowers the grid to a horizontal floor inside a dry box.
// The enclosure supplies the reflecting surface there. The cut only bounds
// the volume, so no travelling highlights, wakes or foam cross the floor.
bool water_cut_floor(Mirai_Surface_Context ctx) {
    // The back face reverses both the X tangent and its handedness.
    return ctx.vertex_color.b >= 0.5 && ctx.tangent.w * ctx.tangent.x > 0.999
        && ctx.world_position.y < ctx.object_position.y;
}

static const int WATER_RIPPLE_SIDE = 64; // physics.RIPPLE_CELLS

// The covariance of unresolved slopes (xx, zz, xz) gives the principal
// axes of the lobe. The GGX model keeps the mean of its two squared alphas.
void water_lobe(inout Mirai_Surface s, float roughness, float3 covariance) {
    float alpha = roughness * roughness;
    float mean = alpha * alpha + covariance.x + covariance.y;
    s.roughness = sqrt(sqrt(saturate(mean)));
    float2 delta = float2(covariance.x - covariance.y, 2.0 * covariance.z);
    float gap = length(delta);
    if (gap <= max(1e-8, 0.01 * mean)) return;
    float2 axis = normalize(delta.x >= 0.0 ? float2(gap + delta.x, delta.y) : float2(delta.y, gap - delta.x));
    float3 tangent = float3(axis.x, 0.0, axis.y);
    if (abs(dot(s.normal, tangent)) > 0.999) return;
    s.specular_tangent = tangent;
    s.specular_anisotropy = 1.0 - sqrt(saturate((mean - gap) / (mean + gap)));
}

// An i32 of four RGBA8 bytes (water.ripples_record writes the corner so).
int water_ripple_bytes(float4 v) {
    uint4 b = uint4(round(saturate(v) * 255.0));
    return asint(b.x | (b.y << 8u) | (b.z << 16u) | (b.w << 24u));
}

// The height of a cell of the ripples (0 off their grid, as the physics takes it), read whole.
float water_ripple_texel(uint map, float2 cell) {
    float side = float(WATER_RIPPLE_SIDE);
    if (any(cell < 0.0) || any(cell > side - 1.0)) return 0.0;
    return mirai_load_texture(map, int2(cell)).x;
}

// A normal tilted by the slope of the ripples over `place` (x and z from the origin of the render, whose steps
// are `origin`), between the middles of their cells, the cells off their grid 0 as the physics takes them; as
// it is past their grid or without them.
float3 water_ripple_tilt(uint map, uint corner, int3 origin, float2 place, float3 n) {
    if (map == 0xffffffffu || corner == 0xffffffffu) return n;
    // Their bytes read whole: filtered, the texels of the corner would blend into other numbers.
    float cell = asfloat(water_ripple_bytes(mirai_load_texture(corner, int2(2, 0))));
    if (!(cell > 0)) return n;
    int2 low = int2(water_ripple_bytes(mirai_load_texture(corner, int2(0, 0))), water_ripple_bytes(mirai_load_texture(corner, int2(1, 0))));
    int3 whole;
    float3 part;
    origin_lattice(origin, float3(1.0 / cell), whole, part);
    // The slope of the bilinear surface between the middles of the cells, as the physics feels it
    // (fluid_ripple_at): the derivative of the interpolation, not a difference over neighbours.
    float2 u = float2(whole.xz - low) + part.xz + place / cell - 0.5;
    float2 first = floor(u);
    float2 f = u - first;
    float side = float(WATER_RIPPLE_SIDE);
    if (!(all(first >= -1.0) && all(first <= side - 1.0))) return n;
    float a = water_ripple_texel(map, first);
    float b = water_ripple_texel(map, first + float2(1, 0));
    float c = water_ripple_texel(map, first + float2(0, 1));
    float d = water_ripple_texel(map, first + float2(1, 1));
    float2 slope = float2((b - a) * (1.0 - f.y) + (d - c) * f.y, (c - a) * (1.0 - f.x) + (d - b) * f.x) / cell;
    return normalize(float3(n.x - slope.x * n.y, n.y, n.z - slope.y * n.y));
}
#endif
