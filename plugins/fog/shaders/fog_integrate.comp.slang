#include "native.slang"
// The fog along each column of the grid, from the eye (fog.fog_record): in
// each cell, the light that reaches the eye from it and from those before
// it, and the share of what lies behind the cell that they let through. A
// cell adds its light over its length, dimmed by itself on the way
// (Hillaire 2015). Each cell takes its medium and the light of those around
// it in its slice (fog_tent).
// Past the grid the same volumes go on along the ray of the column in
// fog.far slices, the last without end, each in closed form: what the mean
// density of each volume, thinned by its blend, stops between where the slice
// enters and leaves it,
// and what it scatters of the sun, by what of it reaches the slice through
// the scene (fog_light.comp, by the same tent), and of the light around where
// the grid ends, with its phase. The light of the end of the grid and that of
// the slices past it are the same terms, so the fog goes on with no seam.
#include "media.slang"
#define FOG_VOLUMES_SLOT SLOT_PASS3
#include "fog_volumes.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

// fog_light.comp: the light of the cells of the grid, and past it what of the sun reaches each slice.
[[vk::binding(SLOT_PASS0, 0)]] Texture3D<float4> light_now : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
// rgb the light that reaches the eye from the far side of the cell on, a the share it lets through.
[[vk::binding(SLOT_PASS1, 0)]] [[vk::image_format("rgba16f")]] RWTexture3D<float4> seen : register(MIRAI_REGISTER(u, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] Texture3D<float4> medium_now : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);

// Four bilinear reads reconstruct the 1:2:1 tent of a slice. Halve
// the weight of the outer taps where the sampler repeats an edge cell.
float3 fog_tent(uint2 column, uint z) {
    float3 step = rcp(float3(fog.grid.xy, fog.grid.z + fog.far));
    float3 low = float3(column, float(z) + 0.5) * step;
    float2 a = select(column == 0u, float2(0.5), float2(1.0));
    float2 b = select(column + 1u == fog.grid.xy, float2(0.5), float2(1.0));
    float4 first = light_now.SampleLevel(linear_sampler, low, 0.0) * a.x
        + light_now.SampleLevel(linear_sampler, low + float3(step.x, 0.0, 0.0), 0.0) * b.x;
    float4 last = light_now.SampleLevel(linear_sampler, low + float3(0.0, step.y, 0.0), 0.0) * a.x
        + light_now.SampleLevel(linear_sampler, low + float3(step.xy, 0.0), 0.0) * b.x;
    float4 light = first * a.y + last * b.y;
    return light.a > 0.0 ? light.rgb / light.a : float3(0.0);
}

// The light of a slice past the grid from a to b, and in a what it stops:
// each volume by its mean density along the share of the slice in it, the
// one that replaces what is below taking that share of it. through: what of
// the sun reaches the slice through the scene.
float4 fog_beyond(float3 a, float3 b, float3 eye_ray, float3 around, float3 through) {
    float3 sun_dir = frame.sun_direction.xyz;
    bool sun_on = frame.sun_direction.w > 0.5;
    float3 middle = 0.5 * (a + b);
    float3 sun = sun_on ? media_sun_light(middle) * fog_shade_sun(middle, DRY_NONE) * through : float3(0.0);
    float3 ambient = around * fog_shade_sky(middle, DRY_NONE);
    float cosine = dot(eye_ray, sun_dir);
    float length = distance(a, b);
    float depth = 0.0;
    float3 sent = float3(0.0); // what each volume scatters over what it stops, times what it stops
    for (uint i = 0u; i < fog.grid.w; i++) {
        Fog_Volume v = fog_volumes[i];
        if (fog_carve(v, FOG_CARVE_DRY) || (v.volume.kind.y != 0u && !(v.medium.a > 0.0))) continue;
        float start, end;
        fog_volume_segment(v, a, b, start, end);
        fog_start_segment(v, a, b, start);
        if (!(end > start)) continue;
        float weight = fog_segment_weight(v, a, b, start, end);
        float stopped = weight * fog_optical_depth(v, lerp(a.y, b.y, start), lerp(a.y, b.y, end), (end - start) * length);
        float3 light = sun * media_phase(cosine, v.params.y);
        bool glass = fog_carve(v, FOG_CARVE_GLASS);
        if (!glass && !fog_carve(v, FOG_CARVE_SUN_ONLY)) light += ambient;
        // What it sends for each of what it stops: the share it scatters of its light, and its glow.
        float3 sends = v.medium.rgb / max(v.medium.a, 1e-12) * light + render_units(v.glow.rgb);
        float3 by = sends * stopped;
        if (v.volume.kind.y != 0u) {
            if (!glass) depth += stopped;
            sent += by;
        } else {
            float share = (end - start) * weight;
            depth = depth * (1.0 - share) + stopped;
            sent = sent * (1.0 - share) + by;
        }
    }
    return float4(sent, depth);
}

// Metres inside a dry room along a column. Overlapping rooms displace
// the water once, including when the eye is outside all the rooms.
Ray_Gap fog_gap(Fog_Volume v, float3 origin, float3 ray, float near, float far) {
    Ray_Gap gap = (Ray_Gap)0;
    if (!fog_carve(v, FOG_CARVE_CARVED)) return gap;
    for (uint mask = fog.dry; mask != 0u; mask &= mask - 1u) {
        Fog_Volume dry = fog_volumes[firstbitlow(mask)];
        if (!dry_takes(dry.carve.x, v.carve.x)) continue;
        float start, end;
        fog_volume_segment(dry, origin, origin + ray * FOG_ENDLESS, start, end);
        gap_add(gap, float2(start, end) * FOG_ENDLESS, near, far);
    }
    return gap;
}

struct Wet_Path { float start, end; float3 loss; Ray_Gap gap; uint volume; };
Wet_Path wet_path(uint i, float3 origin, float3 ray) {
    Wet_Path path;
    Fog_Volume v = fog_volumes[i];
    fog_volume_segment(v, origin, origin + ray * FOG_ENDLESS, path.start, path.end);
    path.start *= FOG_ENDLESS;
    path.end *= FOG_ENDLESS;
    path.gap = fog_gap(v, origin, ray, path.start, path.end);
    path.volume = i;
    path.loss = v.carve.z > 0.0 ? v.shade.rgb : float3(v.medium.a);
    return path;
}

float3 wet_depth(Wet_Path path, float at, float3 origin, float3 ray) {
    float end = min(at, path.end);
    float wet = end - path.start;
    Ray_Gap gap = path.gap;
    wet -= max(min(end, gap.span.y) - gap.span.x, 0.0);
    for (uint i = 1u; gap.more && gap.span.y < end && i < fog.grid.w; i++) {
        gap = fog_gap(fog_volumes[path.volume], origin, ray, gap.span.y, end);
        wet -= gap.span.y - gap.span.x;
    }
    return path.loss * max(wet, 0.0);
}

// The common case of one ocean only intersects its bounds once per column.
struct Fog_Ray {
    float3 origin, direction;
    Wet_Path first;
    uint others;
};

float3 glass_depth_to(Fog_Ray ray, float at) {
    float3 depth = wet_depth(ray.first, at, ray.origin, ray.direction);
    for (uint mask = ray.others; mask != 0u; mask &= mask - 1u)
        depth += wet_depth(wet_path(firstbitlow(mask), ray.origin, ray.direction), at, ray.origin, ray.direction);
    return depth;
}

// The scalar channel governs the background, whose RGB absorption is
// already applied by the surface. All scattered light travels through both
// media. Keep that path out of the history of the lighting in world space.
void fog_accumulate(Fog_Ray ray, float near, float far, float4 cell, inout float4 seen) {
    if (fog.glass == 0u) {
        float through = exp(-cell.a);
        float mean = cell.a < 1e-3 ? 1.0 - 0.5 * cell.a : (1.0 - through) / cell.a;
        seen.rgb += seen.a * cell.rgb * mean;
        seen.a *= through;
        return;
    }
    float3 before = glass_depth_to(ray, near);
    float3 depth = cell.a + max(glass_depth_to(ray, far) - before, 0.0);
    seen.rgb += seen.a * exp(-before) * cell.rgb * mean_transmittance(depth);
    seen.a *= exp(-cell.a);
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (any(id.xy >= fog.grid.xy)) return;
    float2 uv = (float2(id.xy) + 0.5) / float2(fog.grid.xy);
    // Metres along the ray of the column for each metre of depth.
    float stretch = length(view_ray(uv));
    Fog_Ray ray;
    ray.origin = view_origin(uv);
    ray.direction = view_direction(uv);
    ray.first = (Wet_Path)0;
    ray.others = fog.glass;
    if (ray.others != 0u) {
        ray.first = wet_path(firstbitlow(ray.others), ray.origin, ray.direction);
        ray.others &= ray.others - 1u;
    }
    float4 integrated = float4(0.0, 0.0, 0.0, 1.0);
    float near = 0.0;
    for (uint z = 0u; z < fog.grid.z; z++) {
        float4 medium = medium_now.Load(int4(id.xy, z, 0));
        float amount = fog_amount(medium);
        // Empty and occluded cells transmit the previous integral unchanged.
        if (amount == 0.0) {
            seen[int3(id.xy, z)] = integrated;
            near = fog_slice_depth(float(z + 1u));
            continue;
        }
        float4 cell = float4(amount * fog_tent(id.xy, z), medium.a);
        float far = fog_slice_depth(float(z + 1u));
        float length = (far - near) * stretch;
        fog_accumulate(ray, near * stretch, far * stretch, cell * length, integrated);
        near = far;
        seen[int3(id.xy, z)] = integrated;
    }
    float3 eye_ray = view_direction(uv);
    float3 around = media_ambient(position_from_depth(uv, fog.distance), -eye_ray);
    float3 a = position_from_depth(uv, fog.distance);
    for (uint j = 0u; j < fog.far; j++) {
        float3 b = j + 1u < fog.far ? position_from_depth(uv, fog_far_depth(j)) : a + eye_ray * FOG_ENDLESS;
        float4 slice = fog_beyond(a, b, eye_ray, around, fog_tent(id.xy, fog.grid.z + j));
        fog_accumulate(ray, distance(ray.origin, a), distance(ray.origin, b), slice, integrated);
        seen[int3(id.xy, fog.grid.z + j)] = integrated;
        a = b;
    }
}
