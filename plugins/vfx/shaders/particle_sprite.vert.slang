#include "native.slang"
// A quad per particle of the list an emitter draws, facing the camera, along
// its velocity or flat on the ground. A ribbon joins each particle to the next
// one of its list in the same ribbon, along the curve through them: a quad
// per piece of each segment (Particle_State.pieces), placed on the cubic that
// leaves each end along the mean of the directions to its neighbours, wide
// across its path toward the camera or along the +Y its emitter had where each
// particle was born, its texture along the metres from its head. The scale of
// the effect, by that the program of the emitter gives the particle, stretches
// the x and y of a quad and the width of a ribbon or a beam. The program of
// the emitter has the last word on what it shows. Each gives the fragment its
// normal and its tangent along u of its texture, which a normal map, a
// Surface program and the sun of a lit one shade by.
#define PARTICLE_STATES_READ
#include "particle_programs.slang"

struct Params_Block { uint emitter; uint pass; uint outlined; uint pad1; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);

float2 flipbook_uv(uint2 tiles, float2 corner, float frame_index) {
    float frames = float(tiles.x * tiles.y);
    float f = mod(frame_index, max(frames, 1.0));
    float column = mod(f, float(tiles.x));
    float row = floor(f / float(tiles.x));
    return (corner + float2(column, row)) / float2(tiles);
}

[shader("vertex")]
Particle_Varyings main(uint vertex_id : SV_VulkanVertexID, uint instance_id : SV_VulkanInstanceID) {
    Particle_Varyings output;

    bool analytical = (particle_emitters[params.emitter].range.w & FLAG_STATELESS) != 0u;
    bool outlined = params.outlined != 0u;
    if (outlined) {
        vertex_id = vertex_id % 3u == 0u ? 0u : vertex_id / 3u + vertex_id % 3u;
    } else if (analytical) {
        const uint corners[6] = {0u, 1u, 2u, 2u, 1u, 3u};
        vertex_id = corners[vertex_id];
    }
    float2 corner = float2(float(vertex_id & 1u), float(vertex_id >> 1u));
    float2 c = corner * 2.0 - 1.0;
    bool ribbon = particle_emitters[params.emitter].kinds.y == PARTICLE_RENDER_RIBBON;
    float3 world, center;
    float2 uv = float2(corner.x, 1.0 - corner.y);
    Particle p;
    Particle_Look look;
    uint index;
    float half_size;
    float3 light;
    float sun_vis = 0.0;
    float lamps_seen = 1.0;
    float life;
    float share = 1.0;
    float3 normal;
    float4 tangent;
    if (!ribbon) {
        uint ordinal = particle_emitters[params.emitter].kinds.y == PARTICLE_RENDER_BEAM
            ? instance_id / BEAM_PIECES : instance_id;
        float4 pose;
        Particle launch;
        if (!particle_vertex(params.emitter, ordinal, p, look, pose, launch)) {
            output = (Particle_Varyings)0;
            output.position = float4(2.0, 2.0, 2.0, 1.0);
            return output;
        }
    }
    if (ribbon) {
        // The segment of the instance: the last whose quads start at or before it.
        uint alive = particle_states[params.emitter].alive;
        uint starts = 2u * particle_emitters[params.emitter].program.y + particle_emitters[params.emitter].range.x;
        uint low = 0u, high = max(alive, 1u) - 1u;
        while (high - low > 1u) {
            uint middle = (low + high) >> 1u;
            if (particle_lists[starts + middle] <= instance_id) low = middle; else high = middle;
        }
        uint segment = low;
        uint first = particle_lists[starts + segment];
        uint pieces = max(particle_pieces(particles[particle_drawn(params.emitter, segment)]), 1u);
        float along_t = float(instance_id - first + (vertex_id >> 1u)) / float(pieces);
        index = particle_drawn(params.emitter, segment);
        uint next = particle_drawn(params.emitter, segment + 1u);
        p = particles[index];
        Particle q = particles[next];
        uint id = particle_ribbon(p);
        // The last of a ribbon and the first of the next are not joined.
        if (particle_ribbon(q) != id) {
            output = (Particle_Varyings)0;
            output.position = float4(2.0, 2.0, 2.0, 1.0);
            return output;
        }
        float3 a = particle_world(params.emitter, p.position);
        float3 b = particle_world(params.emitter, q.position);
        float3 ta = b - a, tb = b - a;
        if (segment > 0u) {
            Particle before = particles[particle_drawn(params.emitter, segment - 1u)];
            if (particle_ribbon(before) == id) ta = ribbon_tangent(particle_world(params.emitter, before.position), a, b);
        }
        if (segment + 2u < alive) {
            Particle after = particles[particle_drawn(params.emitter, segment + 2u)];
            if (particle_ribbon(after) == id) tb = ribbon_tangent(a, b, particle_world(params.emitter, after.position));
        }
        // Hermite, each end leaving along its direction scaled by the chord.
        float chord = length(b - a);
        float3 m0 = (length(ta) > 1e-6 ? normalize(ta) : float3(0.0)) * chord;
        float3 m1 = (length(tb) > 1e-6 ? normalize(tb) : float3(0.0)) * chord;
        float u = along_t, u2 = along_t * along_t, u3 = u2 * along_t;
        center = (2.0 * u3 - 3.0 * u2 + 1.0) * a + (u3 - 2.0 * u2 + u) * m0 + (3.0 * u2 - 2.0 * u3) * b + (u3 - u2) * m1;
        float3 along = (6.0 * u2 - 6.0 * u) * a + (3.0 * u2 - 4.0 * u + 1.0) * m0 + (6.0 * u - 6.0 * u2) * b + (3.0 * u2 - 2.0 * u) * m1;
        if (length(along) <= 1e-6) along = b - a;
        // What both ends show, as the frame kept it: no program runs per vertex.
        Particle_Look la = particle_draw_look(params.emitter, index);
        Particle_Look lb = particle_draw_look(params.emitter, next);
        look = along_t < 0.5 ? la : lb;
        look.color = lerp(la.color, lb.color, along_t);
        look.size = lerp(la.size, lb.size, along_t);
        look.scale = lerp(la.scale, lb.scale, along_t);
        p.velocity = lerp(particle_draw_velocity(params.emitter, p),
                          particle_draw_velocity(params.emitter, q), along_t);
        life = lerp(particle_life(p), particle_life(q), along_t);
        half_size = look.size * 0.5 * particle_look_scale(params.emitter, look).x;
        float3 side = cross(along, to_eye(center));
        if (particle_emitters[params.emitter].ribbon_axis == PARTICLE_RIBBON_AXIS_EMITTER_UP) {
            // The +Y of its emitter where each end was born, across the path.
            float4 pa = particle_pose(params.emitter, index), pb = particle_pose(params.emitter, next);
            if (dot(pa, pb) < 0.0) pb = -pb;
            float4 pose = normalize(lerp(pa, pb, along_t));
            float3 up = particle_world_vector(params.emitter, mul(particle_quat_matrix(pose), float3(0.0, 1.0, 0.0)));
            float3 path = particle_unit(along, float3(0.0));
            float3 across = up - path * dot(up, path);
            if (dot(across, across) > 1e-12) side = across;
        }
        side = length(side) > 1e-6 ? normalize(side) : frame.view[0].xyz;
        // Metres from its head: per ribbon_tile of them, or over its whole length.
        float2 trail_a = particle_trail(params.emitter, index), trail_b = particle_trail(params.emitter, next);
        float from_head = lerp(trail_a.x, trail_b.x, along_t);
        float tile = particle_emitters[params.emitter].scale.w;
        float tail = trail_a.y > 1e-6 ? saturate(from_head / trail_a.y) : 0.0;
        float2 style = particle_emitters[params.emitter].style.xy;
        half_size *= 1.0 - style.x * tail;
        look.color.a *= 1.0 - style.y * tail;
        world = center + side * c.x * half_size;
        uv = float2(corner.x, tile > 0.0 ? from_head / tile : tail);
        // v grows away from its head: up the texture is toward it.
        float3 path = particle_unit(along, side);
        normal = particle_unit(cross(side, path), to_eye(center));
        tangent = particle_tangent(normal, side, trail_b.x >= trail_a.x ? -path : path);
        light = (particle_emitters[params.emitter].range.w & PARTICLE_FLAG_LIT) != 0u ? lerp(particle_light(p), particle_light(q), along_t) : emission_render_units(float3(1.0), (particle_emitters[params.emitter].range.w & PARTICLE_FLAG_RELATIVE) != 0u);
        sun_vis = lerp(float((p.flags >> SUN_SHIFT) & 1u), float((q.flags >> SUN_SHIFT) & 1u), along_t);
        lamps_seen = lerp(particle_lamps_seen(p), particle_lamps_seen(q), along_t);
    } else if (particle_emitters[params.emitter].kinds.y == PARTICLE_RENDER_BEAM) {
        uint slot = params.emitter;
        life = particle_life(p);
        float t = float(instance_id % BEAM_PIECES + (vertex_id >> 1u)) / float(BEAM_PIECES);
        float4 beam = particle_emitters[slot].beam;
        float3 end = transform_vector(particle_emitters[slot].world, beam.xyz);
        float3 arc = transform_vector(particle_emitters[slot].world, float3(0, beam.w, 0));
        center = particle_world(slot, p.position) + t * end + 4.0 * t * (1.0 - t) * arc;
        float3 side = cross(end + 4.0 * (1.0 - 2.0 * t) * arc, to_eye(center));
        side = dot(side, side) > 1e-12 ? normalize(side) : frame.view[0].xyz;
        half_size = look.size * 0.5 * particle_look_scale(slot, look).x;
        world = center + side * c.x * half_size;
        uv = float2(corner.x, t);
        float3 path = particle_unit(end + 4.0 * (1.0 - 2.0 * t) * arc, side);
        normal = particle_unit(cross(side, path), to_eye(center));
        tangent = particle_tangent(normal, side, -path);
        light = (particle_emitters[slot].range.w & PARTICLE_FLAG_LIT) != 0u ? particle_light(p) : emission_render_units(float3(1.0), (particle_emitters[slot].range.w & PARTICLE_FLAG_RELATIVE) != 0u);
    } else {
        life = particle_life(p);
        center = particle_world(params.emitter, p.position);
        float3 to_camera = to_eye(center);
        half_size = look.size * 0.5;
        float3 right = frame.view[0].xyz;
        float3 up = frame.view[1].xyz;
        float rotation = p.rotation;
        float2 extent = half_size * particle_look_scale(params.emitter, look).xy;
        uint render = particle_emitters[params.emitter].kinds.y;
        if (render == PARTICLE_RENDER_HORIZONTAL) {
            right = float3(1.0, 0.0, 0.0);
            up = float3(0.0, 0.0, -1.0);
        }
        float align = render == PARTICLE_RENDER_VELOCITY ? 1.0 : particle_emitters[params.emitter].style.z;
        if (align > 0.0) {
            float3 velocity = particle_world_vector(params.emitter, p.velocity);
            float3 face = render == PARTICLE_RENDER_HORIZONTAL ? float3(0, 1, 0) : to_camera;
            float3 axis = velocity - face * dot(velocity, face);
            if (length(axis) > 1e-5) {
                float3 heading = normalize(axis);
                float3 across = normalize(cross(heading, face));
                if (align < 1.0) {
                    float3 initial = up * cos(rotation) - right * sin(rotation);
                    rotation = atan2(-dot(initial, across), dot(initial, heading)) * (1.0 - align);
                } else {
                    rotation = 0.0;
                }
                up = heading;
                right = across;
                extent.y += align * length(velocity) * particle_emitters[params.emitter].look.x * 0.5;
            }
        }
        float s = sin(rotation), co = cos(rotation);
        // A side thinner than two pixels is drawn two pixels wide, so that it
        // always covers the centre of one, showing the middle of its texture
        // across it (a hairline is its centre line), and what it draws counts
        // by the share of it the particle covers: a hairline streak or spark is
        // seen every frame with the light it has instead of falling between
        // pixel centres.
        float pixel = particle_sprite_least(center);
        float2 drawn = max(abs(extent), float2(pixel));
        share = (abs(extent.x) / drawn.x) * (abs(extent.y) / drawn.y);
        if (outlined) {
            uv = particle_outline(params.emitter, vertex_id, drawn, pixel);
            c = float2(uv.x, 1.0 - uv.y) * 2.0 - 1.0;
        }
        c += particle_emitters[params.emitter].beam.xy;
        if (abs(extent.x) < pixel) uv.x = 0.5;
        if (abs(extent.y) < pixel) uv.y = 0.5;
        extent = drawn * sign(extent + 1e-30);
        float3 r = right * co + up * s;
        float3 u = up * co - right * s;
        world = center + r * c.x * extent.x + u * c.y * extent.y;
        // u of the texture along r and v down along u, each turned by the sign of
        // its extent. One that faces the camera faces the eye from its centre.
        normal = particle_unit(cross(r, u), to_camera);
        if (particle_emitters[params.emitter].kinds.y == PARTICLE_RENDER_BILLBOARD) normal = particle_unit(to_camera, normal);
        tangent = particle_tangent(normal, particle_unit(r - normal * dot(r, normal), r) * sign(extent.x), u * sign(extent.y));
        // Unlit, its color is a luminance in nits, or what the exposed image shows.
        light = (particle_emitters[params.emitter].range.w & PARTICLE_FLAG_LIT) != 0u ? particle_light(p) : emission_render_units(float3(1.0), (particle_emitters[params.emitter].range.w & PARTICLE_FLAG_RELATIVE) != 0u);
    }
    output.center = center;
    output.velocity = particle_world_vector(params.emitter, p.velocity);
    output.position = view_clip(world);
    output.given_material = uint2(look.given, particle_emitters[params.emitter].mesh.w);
    output.color = look.color;
    // Lit and shaded where it is drawn, the sun where it reaches its centre: the fragment shades it.
    bool lit = (particle_emitters[params.emitter].range.w & PARTICLE_FLAG_LIT) != 0u;
    if (!ribbon) {
        sun_vis = float((p.flags >> SUN_SHIFT) & 1u);
        lamps_seen = particle_lamps_seen(p);
    }
    output.light = float4(light, lit && particle_shaded(params.emitter) ? sun_vis : 0.0);
    uint2 tiles = particle_emitters[params.emitter].flipbook.xy;
    uint mode = particle_emitters[params.emitter].modes.y;
    float last = float(max(tiles.x * tiles.y, 1u) - 1u);
    if (mode == PARTICLE_FLIPBOOK_CLAMP) look.frame = clamp(look.frame, 0.0, last);
    if (mode == PARTICLE_FLIPBOOK_RANDOM_FRAME) look.frame = floor(look.frame);
    float frame_index = floor(look.frame);
    float next_frame = frame_index + 1.0;
    if (mode == PARTICLE_FLIPBOOK_CLAMP) next_frame = min(next_frame, last);
    output.uv = float4(flipbook_uv(tiles, uv, frame_index), flipbook_uv(tiles, uv, next_frame));
    output.blend_depth_life = float4(look.frame - frame_index, dot(world - frame.camera_position.xyz, frame.camera_forward.xyz), life, lamps_seen);
    output.particle = float4(float(p.seed & 1023u) * 0.37, look.random, half_size, share);
    output.world = world;
    output.data0 = look.data[0]; output.data1 = look.data[1]; output.data2 = look.data[2]; output.data3 = look.data[3];
    output.normal = normal;
    output.tangent = tangent;
    output.vertex_color = float4(1.0);
    return output;
}
