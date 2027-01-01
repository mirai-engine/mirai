#include "native.slang"
//! variant hw MIRAI_HW_RT=1
// The points of receivers without thin transmission weigh only incoming light.
//! constant unlayered MIRAI_NO_TRANSMISSION
// Unified RT direct-light sampling pass (direct_samples.slang): evaluates all
// local shadowed lights, extension/portal lights, and (when sun CSM does not
// cover the point) the sun. A light takes one ray of each point, two at most
// (disc_rays), to the place across it the point holds in a fixed 5x5 pattern
// that direct_points.comp weighs whole, so that no noise is left to hide and
// nothing turns with the frame. Under HWRT, traces directly without
// direct_rays.comp or the blockers texture. Under SWRT, tests blockers gathered
// by direct_rays.comp in shared memory. A thin surface that lets light through
// (direct_thin) takes the lights of both of its sides: the light of each is
// also that of its other side (shading_back), and a ray towards that side
// leaves from there through the thin surfaces in the way, each leaving what
// the surface lets through (trace_shadow).
#include "lighting.slang"
#include <extension_hooks.slang>
#include "pixel.slang"
#include "direct_samples.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

#include "direct_receivers.slang"
// The receiver direct_points.comp filters: x the luminance of its local light
// with nothing in the way, y the part of it that got there, z 16 * flags (1:
// what changed reaches its shadow, 2: some light samples it at some places of
// the pattern only) + the width of its penumbra in points, SOFT_MOST at most,
// w its geometric normal (receiver_normal), by which the filter tells its surface.
[[vk::binding(SLOT_PASS2, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> out_samples : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);
#ifndef MIRAI_HW_RT
[[vk::binding(SLOT_DIRECT_BLOCKERS, 0)]] Texture2D<uint> blockers : register(MIRAI_REGISTER(t, SLOT_DIRECT_BLOCKERS), space0);
#endif
[[vk::binding(SLOT_PASS6, 0)]] StructuredBuffer<uint4> light_grid : register(MIRAI_REGISTER(t, SLOT_PASS6), space0);
[[vk::binding(SLOT_PASS7, 0)]] [[vk::image_format("r16f")]] RWTexture2D<float> out_sun : register(MIRAI_REGISTER(u, SLOT_PASS7), space0);
#include "shadow_maps.slang"
#include "direct_grid.slang"

#define GROUP_SIZE uint(MIRAI_GROUP_X * MIRAI_GROUP_Y)
groupshared uint samples_weights[GROUP_SIZE * DIRECT_FEW / 2u];

// The square of 5x5 points of the pattern holds 25 places across a light, one
// each: any 5 in a row or a column are a fifth of the disc apart. A ray `ray`
// of the `rays` of a point goes to x of sixteen across the light, turned by y,
// as light_point takes them: the spiral of all the rays of the square.
#define DISC_PLACES 25u
uint disc_place(int2 p) {
    uint2 q = uint2(p);
    return 5u * ((2u * q.x + q.y) % 5u) + (q.x + 2u * q.y) % 5u;
}
float2 disc_point(uint place, uint rays, uint ray) {
    float i = float(place + DISC_PLACES * ray);
    float k = 16.0 * (i + 0.5) / float(DISC_PLACES * rays);
    return float2(k, (i - floor(k)) * 2.3999632);
}

// The width in points of the penumbra of what stops a ray `near` metres along
// the `far` to a light of radius spread * far, where a point is `width` metres.
#define SOFT_MOST 8.0
float penumbra_width(float near, float far, float spread, float width) {
    return min(2.0 * spread * near * far / (max(far - near, 1e-3) * width), SOFT_MOST);
}

// A normal in a half float: octahedral, 247 steps an axis, in the 61440 codes
// of the normal numbers, which every texture write keeps to the bit.
float receiver_normal(float3 normal) {
    uint2 q = uint2(round((clamp(oct_encode(normal), -1.0, 1.0) * 0.5 + 0.5) * 246.0));
    uint code = q.x + 247u * q.y;
    return asfloat((code / 30720u << 31u) | ((code % 30720u << 13u) + 0x38800000u));
}

float samples_weight(uint i, uint index) { return asfloat((samples_weights[(i >> 1u) * GROUP_SIZE + index] << ((i & 1u) != 0u ? 0u : 16u)) & 0xFFFF0000u); }

#ifndef MIRAI_HW_RT
#define DIRECT_LIST_MAX 64u
#define DIRECT_TABLE 256u
groupshared uint list_table[DIRECT_TABLE];
groupshared uint list_count;
groupshared uint list_ids[DIRECT_LIST_MAX];
groupshared uint list_mesh[DIRECT_LIST_MAX];
groupshared uint list_pose[DIRECT_LIST_MAX];
groupshared uint list_tested[DIRECT_LIST_MAX];
groupshared float4 list_spheres[DIRECT_LIST_MAX];
groupshared float4 list_lo[DIRECT_LIST_MAX];
groupshared float4 list_hi[DIRECT_LIST_MAX];
groupshared float4 list_inverse[DIRECT_LIST_MAX * 3u];

void list_add(uint id) {
    if (id == DIRECT_NONE) return;
    uint slot = (id * 2654435761u) >> 24u;
    for (uint probe = 0u; probe < DIRECT_TABLE; probe++) {
        uint at = (slot + probe) & (DIRECT_TABLE - 1u);
        uint was;
        InterlockedCompareExchange(list_table[at], INVALID, id, was);
        if (was == id) return;
        if (was != INVALID) continue;
        uint entry;
        InterlockedAdd(list_count, 1u, entry);
        if (entry >= DIRECT_LIST_MAX) return;
        Instance inst = scene_instance(id);
        float3 lo = inst.bounds_min.xyz, hi = inst.bounds_max.xyz;
        list_ids[entry] = id;
        list_mesh[entry] = inst.meta.x;
        list_pose[entry] = inst.pose_slot;
        list_tested[entry] = inst.tested;
        list_lo[entry] = float4(lo, 0.0);
        list_hi[entry] = float4(hi, 0.0);
        list_spheres[entry] = float4(0.5 * (lo + hi), 0.5 * length(hi - lo));
        for (uint row = 0u; row < 3u; row++) list_inverse[entry * 3u + row] = inst.world_inv[row];
        return;
    }
}

uint2 list_cone(float3 o, float3 axis, float far, float spread) {
    uint2 mask = uint2(0u);
    uint known = min(list_count, DIRECT_LIST_MAX);
    for (uint i = 0u; i < known; i++) {
        float4 sphere = list_spheres[i];
        float3 to = sphere.xyz - o;
        float t = clamp(dot(to, axis), 0.0, far);
        float3 off = to - axis * t;
        float room = sphere.w + spread * t;
        if (dot(off, off) <= room * room) mask[i >> 5u] |= 1u << (i & 31u);
    }
    return mask;
}

uint2 list_all() {
    uint known = min(list_count, DIRECT_LIST_MAX);
    return uint2(known >= 32u ? 0xFFFFFFFFu : (1u << known) - 1u, known >= 64u ? 0xFFFFFFFFu : known > 32u ? (1u << (known - 32u)) - 1u : 0u);
}
#endif

// How far along a ray of a sample what stops it is, below 0 where nothing
// does: of the list, whose order changes from frame to frame, the nearest of
// what each instance gives. thin: the ray of the other side of a thin surface,
// which goes through the thin surfaces in the way each leaving `each`, and
// `through` what of the light gets there. The software tracer tests the likely
// blockers the rays of the points met (direct_rays.comp), which hold what stops
// a ray, not each thin surface it crosses: a thin ray goes through the whole
// scene.
float direct_hit(float3 o, float3 w, float reach, uint2 mask, bool thin, float3 each, out float through) {
    through = 1.0;
#ifndef MIRAI_HW_RT
    if (!thin) {
        trace_steps = 0u;
        float3 inv = safe_inverse(w);
        float nearest = reach;
        bool stopped = false;
        for (uint word = 0u; word < 2u; word++) {
            uint bits = mask[word];
            while (bits != 0u) {
                uint i = word * 32u + firstbitlow(bits);
                bits &= bits - 1u;
                float4 sphere = list_spheres[i];
                float3 to = sphere.xyz - o;
                float3 off = to - w * clamp(dot(to, w), 0.0, reach);
                if (dot(off, off) > sphere.w * sphere.w) continue;
                float3 lo = (list_lo[i].xyz - o) * inv;
                float3 hi = (list_hi[i].xyz - o) * inv;
                if (max(max(min(lo.x, hi.x), min(lo.y, hi.y)), max(min(lo.z, hi.z), 0.0)) > min(min(max(lo.x, hi.x), max(lo.y, hi.y)), min(max(lo.z, hi.z), nearest))) continue;
                float4 inverse[3] = {list_inverse[i * 3u], list_inverse[i * 3u + 1u], list_inverse[i * 3u + 2u]};
                Hit hit;
                hit.t = reach;
                hit.instance = INVALID;
                hit.primitive = INVALID;
                hit.bary = float2(0.0);
                if (trace_blas(list_mesh[i], list_pose[i], transform_point(inverse, o), transform_vector(inverse, w), 0.0, hit, list_ids[i], true, list_tested[i], BLEND_PASSES)) {
                    nearest = min(nearest, hit.t);
                    stopped = true;
                }
            }
        }
        return stopped ? nearest : -1.0;
    }
#endif
    ray_through = float3(1.0);
    ray_through_each = each;
    ray_through_crossed = 0u;
    ray_through_instance = INVALID;
    Hit found = trace_ray_impl(o, w, 0.0, reach, true, thin ? BLEND_PASSES | BLEND_THIN : BLEND_PASSES, RAY_SHADOWS);
    through = luminance(ray_through);
    return found.instance != INVALID ? found.t : -1.0;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint index : SV_GroupIndex) {
    int scale = int(max(params.scale, 1u));
    int2 p = direct_group_pixel(group.xy, index);
    int2 source = p * scale;
    int2 size = direct_points(scale);
    bool sampled = all(p < size);

#ifdef MIRAI_HW_RT
    if (!sampled) return;
#else
    if (index == 0u) list_count = 0u;
    for (uint i = index; i < DIRECT_TABLE; i += uint(MIRAI_GROUP_X * MIRAI_GROUP_Y)) list_table[i] = INVALID;
    GroupMemoryBarrierWithGroupSync();
    for (int g = 0; g < 9; g++) {
        int2 q = p + int2(g % 3 - 1, g / 3 - 1) * 8;
        if (all(q >= 0) && all(q < size)) list_add(blockers.Load(int3(q, 0)) & ~DIRECT_CHANGED);
    }
    GroupMemoryBarrierWithGroupSync();
    if (index < frame.moved.x) {
        uint moved = asuint(frame.moved_boxes[2u * index].w);
        if (moved < frame.instance_count) {
            Instance mover = scene_instance(moved);
            if ((mover.meta.w & (INSTANCE_FLAG_HIDDEN | INSTANCE_FLAG_BLENDED)) == 0u && (mover.meta.x & INSTANCE_UNSHADOWED) == 0u) list_add(moved);
        }
    }
    GroupMemoryBarrierWithGroupSync();
    if (!sampled) return;
#endif
    float depth = opaque_depth_at(g_depth, source);
    if (depth_empty(depth)) {
        out_samples[p] = float4(0.0, 1.0, 0.0, 0.0);
        out_sun[p] = -1.0;
        return;
    }
    float2 uv = (float2(source) + 0.5) * frame.inv_resolution;
    Pixel pixel = pixel_at(source, uv, depth);
    // Weigh visibility by incident irradiance. The full-resolution receiver
    // evaluates the BRDF once with its actual layers, textures and normal.
    uint id = vis_geometry_id(source, depth), row_id = vis_geometry_row(id);
    float3 plane = vis_geometry_plane(source, depth, pixel, id);
    float3 swayed = pixel_rest(source, depth);
    float3 rest = pixel.position - swayed;
    Vis_Geometry_Frame smooth = vis_geometry_frame(id, rest, pixel.view, plane, false);
    float3 normal = smooth.normal;
    float footprint = frame.footprint.x + frame.footprint.y * pixel.distance;
    bool thin = false;
    float3 transmit = float3(0.0);
    if (!MIRAI_NO_TRANSMISSION && row_id != INVALID) {
        Material receiver = material_row(row_id);
        thin = !smooth.hair && direct_thin(receiver.layers);
        if (thin) {
            Material_Diffuse_Transmission leaf = materials[row_id].blocks.diffuse_transmission;
            Shading receiver_surface = shading_surface(pixel.position, normal, -pixel.view, float3(0.0), receiver.metallic, receiver.roughness);
            transmit = saturate(leaf.color) * saturate(leaf.weight) * (1.0 - saturate(receiver.metallic)) * base_diffuse_share(receiver_surface);
        }
    }
    float3 origin = offset_origin(rest, plane, view_bias(pixel.distance));
    bool both = thin || smooth.hair;
    float3 weighed = both ? float3(0.0) : normal;
    float3 behind = offset_origin(rest, -plane, view_bias(pixel.distance));
    // The side of a sheet a ray leaves from is that of its plane.
    float3 horizon = both ? plane : normal;
    bool marked = false;
    bool changes = frame.moved.x > 0u || frame.moved.y > 0u || (frame.moved.z & MOVED_LIGHTS_ALL) != 0u;
    uint disc = disc_place(p), disc_rays = (params.rays + 1u) / 2u;
    float point_width = float(scale) * footprint;
#ifndef MIRAI_HW_RT
    marked = (blockers.Load(int3(p, 0)) & DIRECT_CHANGED) != 0u;
#endif
    uint4 row = direct_cell(pixel.position);
    uint count = direct_items(row);
    bool sun_given = !direct_sun_sampled(sun_mapped(), thin, params.traced);
    float sun = sun_given ? 0.0 : direct_sun_weight(pixel.position, weighed);
    float sun_part = -1.0;
    float total = sun;
    float least = 3.402823e38;
    for (uint i = 0u; i < count; i++) {
        uint item = direct_item(row, i);
        float w = direct_item_weight(row, item, pixel.position, weighed);
        uint bits = asuint(w) >> 16u;
        if (bits != 0u) least = min(least, item == DIRECT_CELL_TABLE ? 0.0 : asfloat(bits << 16u));
        if ((i & 1u) == 0u) samples_weights[(i >> 1u) * GROUP_SIZE + index] = bits;
        else samples_weights[(i >> 1u) * GROUP_SIZE + index] |= bits << 16u;
        total += w;
    }
    float3 open = float3(0.0), lit = float3(0.0);
    // The luminance that does not get there, and that by the width of its penumbra.
    float hidden = 0.0, softness = 0.0;
    bool rare = false;
    uint m = max(params.samples, 1u);
    uint place = direct_place(p);
    if (total > 0.0) {
        float step = total / float(m);
        rare = least < step;
        float cutoff = light_cutoff() / float(m);
        float next = direct_start(place) * step;
        float upto = 0.0;
        uint k = 0u, i = 0u;
        while (k < m) {
            uint item = INVALID, first = k;
            float w = 0.0;
            while (i <= count) {
                item = i < count ? direct_item(row, i) : INVALID;
                w = i < count ? samples_weight(i, index) : sun;
                i++;
                upto += w;
                first = k;
                while (k < m && next < upto) {
                    k++;
                    next += step;
                }
                if (k > first && w > 0.0) break;
            }
            if (k == first || !(w > 0.0)) break;
            float factor = total / (float(m) * w);
            bool whole = w >= step;
            // A light the samples take whole, or of the table of the cell
            // (DIRECT_CELL_TABLE) a light for each sample, drawn by its chance
            // with one ray: one call in the source of their lobes and of their
            // rays, as a second would be a second copy of them.
            bool table = item == DIRECT_CELL_TABLE;
            bool of_sun = item == INVALID;
            uint run = k - first;
            uint rays = table ? 1u : min(run, disc_rays);
            for (uint q = first; q < (table ? k : first + 1u); q++) {
                uint light = item;
                float scale = whole ? 1.0 : float(run) * factor;
                if (table) {
                    float chance;
                    light = direct_table_draw(row, (float(q - first) + direct_start(place)) / float(run), chance);
                    scale = factor / max(chance, 1e-6);
                }
                float3 radiance = float3(0.0), axis = frame.sun_direction.xyz;
                float far = 1e5, spread = params.sun_radius;
                bool shaped = false;
                if (!of_sun) {
                    Light chosen = lights[light];
                    [loop]
                    for (uint side = 0u; side < (thin ? 2u : 1u); side++) {
                        float3 n = smooth.hair ? float3(0.0) : (side == 0u ? normal : -normal);
                        radiance += light_contribution(chosen, pixel.position, n, axis, far, footprint);
                    }
                    float3 toward = chosen.position_range.xyz - rest;
                    far = length(toward);
                    axis = toward / max(far, 1e-6);
                    spread = light_extent(chosen) / max(far, 1e-4);
                    shaped = light_is_rect(chosen) || light_is_capsule(chosen);
                }
                float3 share = radiance * scale;
                if (!of_sun && !(luminance(share) > cutoff)) continue;
                open += share;
                if (changes && !table && !of_sun && light_moved(light)) marked = true;
                if (changes && !table && !marked) marked = occluder_changed_in_cone(origin, axis, far, spread);
#ifdef MIRAI_HW_RT
                uint2 mask = uint2(0u);
#else
                uint2 mask = table ? list_all() : list_cone(origin, axis, far, spread);
                if (!table && !thin && all(mask == 0u)) {
                    if (of_sun) sun_part = 1.0;
                    lit += share;
                    continue;
                }
#endif
                float seen = 0.0, met = 0.0, soft = 0.0;
                for (uint j = 0u; j < rays; j++) {
                    float2 at = disc_point(disc, rays, j);
                    float3 direction;
                    float reach;
                    bool turned = false;
                    // The surface sees no light below its horizon: the ray goes
                    // to the place across the center of the light instead.
                    [loop]
                    for (uint across = 0u; across < (both ? 1u : 2u); across++) {
                        if (across != 0u) at = shaped ? float2(16.0 - at.x, at.y) : float2(at.x, at.y + PI);
                        direct_ray(light, origin, at.x, at.y, params.sun_radius, direction, reach);
                        turned = !(dot(direction, horizon) > 0.0);
                        if (!turned) break;
                    }
                    if (table && changes && !marked) marked = light_moved(light) || occluder_changed(origin, direction, reach, INVALID, reach);
                    if (turned && !both && !table) continue;
                    bool other = both && turned;
                    met += 1.0;
                    float through;
                    float3 from = other ? behind : origin;
                    // A light the smooth normal sees from under the plane: the
                    // ray would meet the triangle it leaves.
                    if (!other && !(dot(direction, plane) > 0.0)) {
                        from += smooth.lift;
                        direct_ray(light, from, at.x, at.y, params.sun_radius, direction, reach);
                    }
                    float near = direct_hit(from, direction, reach, mask, thin && other, transmit, through);
                    if (near < 0.0) {
                        // What thin surfaces take has no distance: the widest.
                        seen += through;
                        soft += (1.0 - through) * SOFT_MOST;
                    } else {
                        soft += penumbra_width(near, far, spread, point_width);
                    }
                }
                float reached = met > 0.0 ? seen / met : 1.0;
                float weight = of_sun ? sun : luminance(share);
                hidden += weight * (1.0 - reached);
                softness += weight * soft / max(met, 1.0);
                if (of_sun) {
                    sun_part = reached;
                    continue;
                }
                lit += share * reached;
            }
        }
    }
#ifdef MIRAI_HOOK_LIGHTS
    // Extension/portal lights sampled deterministically at half-res with the
    // same 5x5 pattern, 2-segment portal rays, and zero per-frame jitter.
    uint ext_count = mirai_extension_light_count();
    uint ext_rays = min(m, disc_rays);
    // Each from each side of a thin surface: what the light of the other is
    // there, and its rays from there.
    uint ext_sides = thin ? 2u : 1u;
    for (uint at = 0u; at < ext_count * ext_sides; at++) {
        uint ei = at / ext_sides;
        bool other = thin && at % ext_sides != 0u;
        float3 from_side = other ? behind : origin, side_normal = other ? -horizon : horizon;
        Extension_Light ext;
        if (!mirai_extension_light(ei, from_side, side_normal, float2(-1.0, 0.0), ext)) continue;
        float3 radiance = ext.irradiance;
        if (!(luminance(radiance) > light_cutoff())) continue;
        open += radiance;
        if (ext.reach <= 0.0 && ext.beyond_reach <= 0.0) {
            lit += radiance;
            continue;
        }
        if (changes && !marked) {
            float total_reach = ext.reach + ext.beyond_reach;
            float cone = ext.radius / max(total_reach, 1e-4);
            marked = occluder_changed_in_cone(from_side, ext.direction, ext.reach, cone);
            if (!marked && ext.beyond_reach > 0.0) {
                marked = occluder_changed_in_cone(ext.beyond_origin, ext.beyond_direction, ext.beyond_reach, cone);
            }
        }
        float seen = 0.0, met = 0.0, soft = 0.0;
        for (uint j = 0u; j < ext_rays; j++) {
            float2 at_light = disc_point(disc, ext_rays, j);
            Extension_Light sample_ext;
            bool faces = false;
            [loop]
            for (uint across = 0u; across < 2u && !faces; across++) {
                if (across != 0u) at_light.y += PI;
                if (!mirai_extension_light(ei, from_side, side_normal, at_light, sample_ext)) sample_ext = ext;
                faces = dot(sample_ext.direction, side_normal) > 0.0;
            }
            if (!faces) continue;
            met += 1.0;
            float near = -1.0;
            float3 from = from_side;
            if (!other && !(dot(sample_ext.direction, plane) > 0.0)) {
                from += smooth.lift;
                if (!mirai_extension_light(ei, from, side_normal, at_light, sample_ext)) sample_ext = ext;
            }
            float3 direction = sample_ext.direction;
            float reach = sample_ext.reach;
            [loop]
            for (uint segment = 0u; segment < 2u; segment++) {
                Hit hit = trace_ray_impl(from, direction, 0.0, reach, true, BLEND_PASSES, RAY_SHADOWS);
                if (hit.instance != INVALID) {
                    near = (segment == 0u ? 0.0 : sample_ext.reach) + hit.t;
                    break;
                }
                if (sample_ext.beyond_reach <= 0.0) break;
                from = sample_ext.beyond_origin;
                direction = sample_ext.beyond_direction;
                reach = sample_ext.beyond_reach;
            }
            float total_reach = sample_ext.reach + max(sample_ext.beyond_reach, 0.0);
            if (near < 0.0) seen += 1.0;
            else soft += penumbra_width(near, total_reach, ext.radius / max(total_reach, 1e-4), point_width);
        }
        float reached = met > 0.0 ? seen / met : 1.0;
        hidden += luminance(radiance) * (1.0 - reached);
        softness += luminance(radiance) * soft / max(met, 1.0);
        lit += radiance * reached;
    }
#endif
    float open_luma = luminance(finite_or_zero(open));
    float part = open_luma > 0.0 ? saturate(luminance(lit) / open_luma) : 1.0;
    float width = hidden > 0.0 ? min(softness / hidden, SOFT_MOST) : 0.0;
    float flags = (rare ? 2.0 : 0.0) + (marked ? 1.0 : 0.0);
    out_samples[p] = float4(open_luma, is_finite(part) ? part : 1.0, 16.0 * flags + (is_finite(width) ? width : SOFT_MOST), receiver_normal(plane));
    out_sun[p] = is_finite(sun_part) ? sun_part : 1.0;
}
