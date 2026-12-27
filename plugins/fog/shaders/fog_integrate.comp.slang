//! variant fields FOG_FIELDS=1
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
// the scene (fog_far_light.comp), and of the light around where
// the grid ends, with its phase. The light of the end of the grid and that of
// the slices past it are the same terms, so the fog goes on with no seam.
#include "media.slang"
#define FOG_VOLUMES_SLOT SLOT_PASS3
#include "fog_volumes.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

// fog_lit and fog_far_light.comp: the light of the cells of the grid, and past it what of the sun reaches each slice.
[[vk::binding(SLOT_PASS0, 0)]] Texture3D<float4> light_now : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
// rgb the light that reaches the eye from the far side of the cell on, a the share it lets through.
[[vk::binding(SLOT_PASS1, 0)]] [[vk::image_format("rgba16f")]] RWTexture3D<float4> seen : register(MIRAI_REGISTER(u, SLOT_PASS1), space0);
#ifdef FOG_FIELDS
// The thread of a column owns all its cells. Keep the optical depth of
// the fields so far in the spare channel of their coefficients.
[[vk::binding(SLOT_PASS2, 0)]] [[vk::image_format("rgba16f")]] RWTexture3D<float4> medium_now : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);
#else
[[vk::binding(SLOT_PASS2, 0)]] Texture3D<float4> medium_now : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
#endif

[[vk::binding(SLOT_PASS4, 0)]] Texture2D<float4> column_reach : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);

// A 1:4:1 filter and cubic reconstruction each contribute 1/3 cell^2
// of variance per axis. Drop the missing outer weight at a clamped edge.
float3 fog_tent(uint2 column, uint z) {
    float3 step = rcp(float3(fog.grid.xy, fog.grid.z + fog.far));
    float3 low = float3(float2(column) + 1.0 / 6.0, float(z) + 0.5) * step;
    step.xy *= 2.0 / 3.0;
    float2 a = select(column == 0u, float2(2.0 / 3.0), float2(1.0));
    float2 b = select(column + 1u == fog.grid.xy, float2(2.0 / 3.0), float2(1.0));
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
    // The middle of a slice past the grid stands for all of it, hundreds of metres: the sun without the
    // pattern of the water, which would only flicker there, through the water only where the middle is in
    // a medium whose glass shades it (the water under its troughs); all of it elsewhere.
    float3 sun = float3(0.0);
    if (sun_on && any(through != 0.0)) {
        bool wet = false;
        for (uint i = 0u; i < fog.grid.w && !wet; i++) {
            Fog_Volume v = fog_volumes[i];
            wet = v.carve.z > 0.0 && fog_volume_share(v, middle) > 0.0;
        }
        float3 water = wet ? sun_through(middle, false, false).beam : float3(1.0);
        sun = sun_light(middle) * frame.sun_shares.y * water * through;
    }
    // The probes hold the light around through the bodies of media; the sky that stands for them comes down
    // through them to the middle of the slice.
    float3 ambient = indirect_cached() ? around : media_ambient(middle, -eye_ray);
    float cosine = dot(eye_ray, sun_dir);
    float length = distance(a, b);
    if (fog.dims != 0u) {
        float2 dims = float2(1.0);
        for (uint i = 0u; i < fog.grid.w; i++) {
            Fog_Volume v = fog_volumes[i];
            if (fog_carve(v, FOG_CARVE_DRY)) continue;
            float start, end;
            fog_volume_segment(v, a, b, start, end);
            fog_start_segment(v, a, b, start);
            if (end > start) dims = fog_dims_mix(dims, v, (end - start) * fog_segment_weight(v, a, b, start, end));
        }
        sun *= dims.x;
        ambient *= dims.y;
    }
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
        float3 scatter = glass ? wet_scatter(v, middle) : v.medium.rgb;
        float3 sends = scatter / max(v.medium.a, 1e-12) * light + render_units(v.glow.rgb);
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

// The scalar channel governs the background, whose RGB absorption is
// already applied by the surface. All scattered light travels through both
// media. Keep that path out of the history of the lighting in world space.
void fog_accumulate(Fog_Ray ray, float near, float far, float4 cell, inout float4 seen, inout float4 glass) {
    if (!fog_set_any(fog.glass)) {
        float through = exp(-cell.a);
        float mean = cell.a < 1e-3 ? 1.0 - 0.5 * cell.a : (1.0 - through) / cell.a;
        seen.rgb += seen.a * cell.rgb * mean;
        seen.a *= through;
        return;
    }
    // Adjacent slices share an endpoint. Empty slices can still span absorbing glass.
    float3 before = glass.rgb;
    [loop]
    for (uint side = glass.w != near ? 0u : 1u; side < 2u; side++) {
        before = glass.rgb;
        glass = float4(glass_depth_to(ray, side == 0u ? near : far), side == 0u ? near : far);
    }
    float3 depth = cell.a + max(glass.rgb - before, 0.0);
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
    Fog_Ray ray = fog_ray(uv);
    float4 integrated = float4(0.0, 0.0, 0.0, 1.0);
    float near = 0.0;
    float field_depth = 0.0;
    float4 glass = float4(0.0, 0.0, 0.0, -1.0);
    // Past what the column and those around it see, every slice holds what the
    // last seen one does: whatever reads there finds the same fog.
    float reach = column_reach.Load(int3(id.xy, 0)).r;
    uint z = 0u;
    for (; z < fog.grid.z && !fog_slice_hidden(z, reach); z++) {
        float far = fog_slice_depth(float(z + 1u));
        float length = (far - near) * stretch;
#ifdef FOG_FIELDS
        float4 medium = medium_now[uint3(id.xy, z)];
        float amount = medium.x;
        field_depth += medium.y * length;
        if (field_depth > 0.0) {
            medium.z = min(field_depth, 65000.0);
            medium_now[uint3(id.xy, z)] = medium;
        }
#else
        float4 medium = medium_now.Load(int4(id.xy, z, 0));
        float amount = fog_amount(medium);
#endif
        // Empty and occluded cells transmit the previous integral unchanged.
        if (amount > 0.0) {
            float4 cell = float4(amount * fog_tent(id.xy, z), medium.a);
            fog_accumulate(ray, near * stretch, far * stretch, cell * length, integrated, glass);
        }
        near = far;
        seen[int3(id.xy, z)] = integrated;
    }
    if (z < fog.grid.z) {
        for (uint k = z; k < fog.grid.z + fog.far; k++) seen[int3(id.xy, k)] = integrated;
#ifdef FOG_FIELDS
        if (field_depth > 0.0) {
            for (uint k = z; k < fog.grid.z; k++) medium_now[uint3(id.xy, k)] = float4(0.0, 0.0, min(field_depth, 65000.0), 0.0);
        }
#endif
        return;
    }
    float3 eye_ray = view_direction(uv);
    float3 end = position_from_depth(uv, fog.distance);
    float3 around = media_ambient(end, -eye_ray);
    float3 a = position_from_depth(uv, fog.distance);
    for (uint j = 0u; j < fog.far; j++) {
        if (fog_slice_hidden(fog.grid.z + j, reach)) {
            seen[int3(id.xy, fog.grid.z + j)] = integrated;
            continue;
        }
        float3 b = j + 1u < fog.far ? position_from_depth(uv, fog_far_depth(j)) : a + eye_ray * FOG_ENDLESS;
        float4 slice = fog_beyond(a, b, eye_ray, around, fog_tent(id.xy, fog.grid.z + j));
        fog_accumulate(ray, distance(ray.origin, a), distance(ray.origin, b), slice, integrated, glass);
        seen[int3(id.xy, fog.grid.z + j)] = integrated;
        a = b;
    }
}
