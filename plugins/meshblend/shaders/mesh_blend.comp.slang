#include "native.slang"
// Read the whole neighbourhood before any tile writes back to the lit image.
#include "mesh_blend.slang"

[[vk::binding(SLOT_PASS3, 0)]] Texture2D<float4> image_in : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);
[[vk::binding(SLOT_PASS4, 0)]] RWStructuredBuffer<uint2> surfaces : register(MIRAI_REGISTER(u, SLOT_PASS4), space0);
[[vk::binding(SLOT_PASS6, 0)]] StructuredBuffer<uint> tiles : register(MIRAI_REGISTER(t, SLOT_PASS6), space0);

// The kernel: eight directions, each the opposite of another, and the rings
// along them as parts of the radius of the search; the first ring is that
// of the neighbouring pixels.
static const uint DIRECTIONS = 8u;
static const float2 KERNEL_DIRECTIONS[8] = {
    float2(1.0, 0.0), float2(0.7071067812, 0.7071067812), float2(0.0, 1.0), float2(-0.7071067812, 0.7071067812),
    float2(-1.0, 0.0), float2(-0.7071067812, -0.7071067812), float2(0.0, -1.0), float2(0.7071067812, -0.7071067812),
};
static const uint RINGS = 4u;
static const float RING_PARTS[4] = {0.0, 0.25, 0.5, 1.0};
static const uint GROUPS = 2u; // other groups a pixel blends with at most
static const uint NO_GROUP = 0xffu;

struct Side {
    float3 color;
    float weight;
};

// Where the kernel met another group first along each direction: between lo,
// on the own group, and hi, on that group; NO_GROUP where it met none.
struct Hits {
    float lo[8];
    float hi[8];
    uint group[8];
    Blend_Value other[2];
    uint groups;
};

int2 offset_pixel(int2 p, float2 offset) { return int2(floor(float2(p) + 0.5 + offset)); }

uint hash(uint v) {
    v = (v ^ (v >> 16)) * 0x7feb352du;
    v = (v ^ (v >> 15)) * 0x846ca68bu;
    return v ^ (v >> 16);
}
float unit(uint v) { return float(hash(v) >> 8) * (1.0 / 16777216.0); }
float cell_noise(int3 p) { return unit(uint(p.x) * 1973u ^ uint(p.y) * 9277u ^ uint(p.z) * 26699u); }
float value_noise(int3 base, float3 p) {
    int3 cell = base + int3(floor(p));
    float3 t = frac(p);
    t = t * t * (3.0 - 2.0 * t);
    float a = lerp(cell_noise(cell), cell_noise(cell + int3(1, 0, 0)), t.x);
    float b = lerp(cell_noise(cell + int3(0, 1, 0)), cell_noise(cell + int3(1, 1, 0)), t.x);
    float c = lerp(cell_noise(cell + int3(0, 0, 1)), cell_noise(cell + int3(1, 0, 1)), t.x);
    float d = lerp(cell_noise(cell + int3(0, 1, 1)), cell_noise(cell + int3(1, 1, 1)), t.x);
    return lerp(lerp(a, b, t.y), lerp(c, d, t.y), t.z);
}

// Walks the rings of the kernel along each direction to the first surface of
// another group within the width of the seam they make.
Hits kernel_hits(int2 p, Sample self, float radius) {
    Hits hits;
    hits.groups = 0u;
    hits.other[0] = self.data;
    hits.other[1] = self.data;
    for (uint k = 0u; k < DIRECTIONS; k++) {
        hits.lo[k] = 0.0;
        hits.hi[k] = 0.0;
        hits.group[k] = NO_GROUP;
        float previous = 0.0;
        for (uint ring = 0u; ring < RINGS; ring++) {
            float distance = max(1.0, RING_PARTS[ring] * radius);
            if (distance <= previous) continue;
            previous = distance;
            int2 q = offset_pixel(p, KERNEL_DIRECTIONS[k] * distance);
            uint id = id_drawn(q);
            if (id == self.id) {
                hits.lo[k] = distance;
                continue;
            }
            if (id == 0u) break;
            Blend_Value data = instance_data(id);
            if (same_group(data, self.data)) {
                hits.lo[k] = distance;
                continue;
            }
            float width = pair_width(self.data, data);
            if (width <= 0.0 || distance > max(projected(seam_width(width, self.depth), self.depth), 1.0)) break;
            uint g = 0u;
            while (g < hits.groups) {
                if (same_group(hits.other[g], data)) break;
                g++;
            }
            if (g == GROUPS) break;
            if (g == hits.groups) {
                hits.other[g] = data;
                hits.groups++;
            }
            hits.hi[k] = distance;
            hits.group[k] = g;
            break;
        }
    }
    return hits;
}

bool group_at(int2 p, Blend_Value group) {
    uint id = id_drawn(p);
    if (id == 0u) return false;
    Blend_Value data = instance_data(id);
    return same_group(data, group);
}

// The seam along a direction, between lo on the own group and hi on the
// other: false where the ray crosses something of neither.
bool bisect(int2 p, float2 direction, Blend_Value own, Blend_Value other, inout float lo, inout float hi) {
    for (uint step = 0u; step < 8u; step++) {
        if (hi - lo <= 0.5) break;
        float middle = (lo + hi) * 0.5;
        uint id = id_drawn(offset_pixel(p, direction * middle));
        if (id == 0u) return false;
        Blend_Value data = instance_data(id);
        if (same_group(data, other)) hi = middle;
        else if (same_group(data, own)) lo = middle;
        else return false;
    }
    return true;
}

// The point of the seam between the last pixel of the own group at lo and the
// first of the other at hi along a direction, where the two surfaces carried
// on from those pixels meet, and how surely they touch there: 1 while they
// meet, down to 0 as they come apart in depth, where one only covers the
// other on the screen.
bool seam_at(int2 p, float2 direction, float lo, float hi, Sample self, Blend_Value other, float width, out float3 seam, out float contact) {
    seam = float3(0.0);
    contact = 0.0;
    int2 near_p = offset_pixel(p, direction * lo);
    int2 edge_p = offset_pixel(p, direction * hi);
    Sample near_s = sample_at(near_p);
    Sample edge_s = sample_at(edge_p);
    if (near_s.id == 0u || edge_s.id == 0u) return false;
    float footprint = frame.footprint.x + frame.footprint.y * max(near_s.depth, edge_s.depth);
    // At a grazing angle a continuous surface spans more of the world per pixel.
    float surface_footprint = footprint;
    float2 boundary_pixels = float2(edge_p - near_p);
    float pixels = max(length(boundary_pixels), 1.0);
    int2 source_p = offset_pixel(near_p, -boundary_pixels);
    int2 target_p = offset_pixel(edge_p, boundary_pixels);
    float3 source_tangent = float3(0.0), target_tangent = float3(0.0);
    bool source_known = group_at(source_p, self.data);
    bool target_known = group_at(target_p, other);
    if (source_known) {
        source_tangent = near_s.position - sample_at(source_p).position;
        surface_footprint = max(surface_footprint, length(source_tangent) / pixels);
    }
    if (target_known) {
        target_tangent = sample_at(target_p).position - edge_s.position;
        surface_footprint = max(surface_footprint, length(target_tangent) / pixels);
    }
    float3 boundary = edge_s.position - near_s.position;
    // Full up to half of how far apart they may be, none past it.
    contact = saturate(2.0 * (1.0 - length(boundary) / min(max(surface_footprint * 3.0, width * 0.1), width)));
    seam = (near_s.position + edge_s.position) * 0.5;
    if (source_known && target_known) {
        float3 difference = source_tangent - target_tangent;
        float difference2 = dot(difference, difference);
        float amount = difference2 > footprint * footprint * 1e-4 ?
                       saturate(dot(boundary - target_tangent, difference) / max(difference2, 1e-12)) : 0.5;
        float separation = length(boundary - lerp(target_tangent, source_tangent, amount));
        contact *= saturate(2.0 * (1.0 - separation / max(footprint * 0.5, width * 0.1)));
        seam = (near_s.position + source_tangent * amount + edge_s.position - target_tangent * (1.0 - amount)) * 0.5;
    }
    return contact > 0.0;
}

// How far the surface of the pixel reaches away from the seam: a thin object
// blends over no more than half of itself.
float object_radius(int2 p, Sample self, float2 direction, float seam_pixels, float radius) {
    float previous = 0.0;
    for (float distance = 2.0; distance <= radius; distance *= 2.0) {
        int2 q = offset_pixel(p, -direction * distance);
        if (!inside(q)) return radius;
        if (!group_at(q, self.data)) {
            float lo = previous, hi = distance;
            for (uint step = 0u; step < 3u; step++) {
                float middle = (lo + hi) * 0.5;
                if (group_at(offset_pixel(p, -direction * middle), self.data)) lo = middle;
                else hi = middle;
            }
            return min(radius, (seam_pixels + hi) * 0.5);
        }
        previous = distance;
    }
    return radius;
}

float closeness(float distance, float width) { return pow(saturate(1.0 - distance / max(width, 1e-4)), 2.0); }

// The surface of the other side along a direction, a little past its seam
// at hi, away from what the seam itself drew.
float3 other_color(int2 p, float2 direction, float hi, Blend_Value other) {
    int2 edge = offset_pixel(p, direction * hi);
    int2 interior = offset_pixel(p, direction * (hi + clamp(hi * 0.1, 1.0, 4.0)));
    float3 color = image_in.Load(int3(edge, 0)).rgb;
    if (!group_at(interior, other)) return color;
    return (color + image_in.Load(int3(interior, 0)).rgb) * 0.5;
}

// The blend of the pixel with another group, from the direction of the
// kernel that met it nearest and the two beside it: the distance in the world
// to the line through their seam points, and the other side's surface past
// each seam, weighted by how near the pixel is to it.
Side side_of(int2 p, Sample self, Hits hits, uint g) {
    Side result;
    result.weight = 0.0;
    result.color = float3(0.0);
    if (g >= hits.groups) return result;
    uint best = 0u;
    float nearest = float(TILE_REACH_MAX * TILE) + 1.0;
    for (uint k = 0u; k < DIRECTIONS; k++) {
        if (hits.group[k] == g && hits.hi[k] < nearest) {
            nearest = hits.hi[k];
            best = k;
        }
    }
    Blend_Value other = hits.other[g];
    float own = pair_width(self.data, other);
    float width = seam_width(own, self.depth);
    float radius = seam_radius(width, self.depth);
    float2 direction = KERNEL_DIRECTIONS[best];
    float lo = hits.lo[best], hi = hits.hi[best];
    if (!bisect(p, direction, self.data, other, lo, hi)) return result;
    float3 seam;
    float contact;
    if (!seam_at(p, direction, lo, hi, self, other, width, seam, contact)) return result;
    float distance = length(self.position - seam);
    float footprint = frame.footprint.x + frame.footprint.y * self.depth;
    float weights = max(closeness(distance, width), 1e-3);
    result.color = other_color(p, direction, hi, other) * weights;
    // Beside it, where the kernel met the same group or, turned toward the
    // seam, would cross it no farther than 1.5 times as far.
    for (uint side = 0u; side < 2u; side++) {
        uint k = (best + (side == 0u ? 1u : DIRECTIONS - 1u)) % DIRECTIONS;
        float2 turned = KERNEL_DIRECTIONS[k];
        float near = 0.0, far = hits.hi[best] * 1.5 + 1.0;
        if (hits.group[k] == g) {
            near = hits.lo[k];
            far = hits.hi[k];
        } else if (far > radius || !group_at(offset_pixel(p, turned * far), other)) {
            continue;
        }
        if (!bisect(p, turned, self.data, other, near, far)) continue;
        float3 beside;
        float touch;
        if (!seam_at(p, turned, near, far, self, other, width, beside, touch)) continue;
        float3 along = beside - seam;
        float span = length(along);
        if (span >= 2.0 * footprint) distance = min(distance, length(cross(self.position - seam, along / span)));
        float weight = closeness(length(self.position - beside), width) * touch;
        result.color += other_color(p, turned, far, other) * weight;
        weights += weight;
    }
    float fade = 0.5 * closeness(distance, width) * contact;
    if (fade <= 1e-4) return result;
    width *= saturate(object_radius(p, self, direction, hi, radius) / max(radius, 1.0));
    fade = 0.5 * closeness(distance, width) * contact;
    if (fade <= 1e-4) return result;
    if (params.noise > 0.0) {
        // On the lattice of the world, as fine as the width of the seam before it widens far away.
        float scale = 1.0 / max(own * params.noise_scale, 1e-3);
        int3 whole;
        float3 part;
        origin_lattice(frame.origin.xyz, float3(scale), whole, part);
        float n = value_noise(whole, part + self.position * scale);
        fade *= lerp(1.0, 0.35 + 0.65 * n, params.noise * smoothstep(0.0, 0.2, distance / max(width, 1e-4)));
    }
    result.color /= weights;
    result.weight = clamp(fade, 0.0, 0.5);
    return result;
}

// Keep the meter in alpha and the full HDR range of the rgba16f target.
uint2 blended_at(int2 p) {
    uint2 keep = uint2(UNCHANGED, 0u);
    if (!inside(p)) return keep;
    Sample self = sample_at(p);
    if (self.id == 0u) return keep;
    float width = self.data.width > 0.0 ? self.data.width : params.widest;
    Hits hits = kernel_hits(p, self, seam_radius(seam_width(width, self.depth), self.depth));
    if (hits.groups == 0u) return keep;
    Side a = side_of(p, self, hits, 0u);
    Side b = side_of(p, self, hits, 1u);
    if (a.weight + b.weight <= 1e-4) return keep;
    float wa = a.weight / (1.0 - a.weight);
    float wb = b.weight / (1.0 - b.weight);
    float4 c = image_in.Load(int3(p, 0));
    c.rgb = (c.rgb + a.color * wa + b.color * wb) / (1.0 + wa + wb);
    return half_bits(c);
}

[shader("compute")]
[numthreads(TILE, TILE, 1)]
void main(uint3 group : SV_GroupID, uint3 local : SV_GroupThreadID) {
    uint slot = tile_slot(group.xy);
    if (slot >= tiles[ARGS_TILES]) return;
    int2 p = tile_pixel(tiles[list_word(slot)], local.xy);
    surfaces[surface_slot(slot, local.xy)] = blended_at(p);
}
