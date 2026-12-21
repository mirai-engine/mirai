#include "native.slang"
// The light each cell of each volume (y) receives, from the light of media
// (media.slang): the sun through the scene, times what the medium lets
// through over its cells towards the sun, the local lights and the light
// around, the same in every frame for the same scene. rgb keeps what comes
// from around and from the local lights, a what the sun gives, which the
// march takes with the phase towards the eye. A cell without density
// receives nothing.
//! variant hw MIRAI_HW_RT=1
#define PARTICLES_WRITABLE
#include "media.slang"
#include "particle_programs.slang"
#include <extension_hooks.slang>
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

struct Params_Block { uint mode; uint emitters; uint count; uint parity; uint step; uint last; uint volumes; uint iteration; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    Particle_Volume_Row v = particle_volume_at(params.volumes + id.y * PARTICLE_VOLUME_ROW_BYTES);
    Field_Grid g = particle_grid_row_at(v.grid);
    if (id.x >= g.cells.x * g.cells.y * g.cells.z) return;
    uint3 along = uint3(id.x % g.cells.x, (id.x / g.cells.x) % g.cells.y, id.x / (g.cells.x * g.cells.y));
    int3 index = g.first + int3(along);
    uint at;
    if (!field_grid_cell(g, index, at)) return;
    uint copy = field_grid_copy(g);
    uint address = v.light + at * 16u;
    if (!(field_grid_read(g, copy, index, 0u).x * v.density > 0.0)) {
        particle_world_bytes.Store4(address, uint4(0u));
        return;
    }
    float3 position = particle_grid_middle(g, index);
    float sun = 0.0;
    if (frame.sun_direction.w >= 0.5 && frame.sun_shares.y > 0.0) {
        float through = field_sun_through(g, copy, position, frame.sun_direction.xyz, v.density);
        sun = float(trace_visible(position, frame.sun_direction.xyz, sun_reach(position, frame.sun_direction.xyz))) * through;
    }
    float3 up = float3(0.0, 1.0, 0.0);
    float4 now = float4(media_ambient(position, up) + media_local_light(position, up, 0.0), sun);
    particle_world_bytes.Store4(address, asuint(float4(finite_or_zero(now.rgb), isfinite(now.a) ? max(now.a, 0.0) : 0.0)));
}
