#include "native.slang"
// The light each cell of each volume (y) receives in a view (media.slang): what
// the sun gives through the scene and the glass, times what the medium lets
// through over its cells towards the sun, in a, which the march takes with the
// phase towards the eye; the local lights and the light around in rgb. A cell
// without density receives nothing.
#define PARTICLES_WRITABLE
#include "particle_programs.slang"
#include "media.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1
#define VOLUME_SUN_STEPS 32u

struct Params_Block { uint volumes; uint pad0; uint pad1; uint pad2; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    Particle_Volume_Row v = particle_volume_at(params.volumes + id.y * PARTICLE_VOLUME_ROW_BYTES);
    Particle_Grid_Row g = particle_grid_row_at(v.grid);
    if (id.x >= g.cells.x * g.cells.y * g.cells.z) return;
    uint3 along = uint3(id.x % g.cells.x, (id.x / g.cells.x) % g.cells.y, id.x / (g.cells.x * g.cells.y));
    int3 index = g.first + int3(along);
    uint at;
    if (!particle_grid_cell(g, index, at)) return;
    uint copy = particle_grid_copy(g);
    uint address = v.light + at * 16u;
    if (!(particle_grid_read(g, copy, index, 0u).x * v.density > 0.0)) {
        particle_world_bytes.Store4(address, uint4(0u));
        return;
    }
    float3 position = particle_grid_middle(g, index);
    float sun = frame.sun_direction.w >= 0.5 && frame.sun_shares.y > 0.0 ? sun_reaches_medium(position, g.cell_size) : 0.0;
    if (sun > 0.0) {
        // What the medium stops on the way to the sun, cell by cell out of its region.
        float3 lo = g.corner, hi = g.corner + float3(g.cells) * g.cell_size;
        float optical = 0.0;
        for (uint i = 1u; i <= VOLUME_SUN_STEPS; i++) {
            float3 ahead = position + frame.sun_direction.xyz * (float(i) * g.cell_size);
            if (any(ahead < lo) || any(ahead > hi)) break;
            optical += max(particle_grid_sample_row(g, copy, ahead, 0u).x, 0.0) * v.density * g.cell_size;
        }
        sun *= exp(-optical) * luminance(sun_tinted(position));
    }
    float3 eye_ray = normalize(position - frame.camera_position.xyz);
    float4 clip = view_clip(position);
    float2 uv = saturate(clip.xy / max(clip.w, 1e-4) * float2(0.5, -0.5) + 0.5);
    float3 around = media_ambient(position) + media_local(position, eye_ray, v.anisotropy, g.cell_size, uv, view_depth(position));
    particle_world_bytes.Store4(address, asuint(float4(finite_or_zero(around), isfinite(sun) ? max(sun, 0.0) : 0.0)));
}
