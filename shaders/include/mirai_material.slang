#ifndef MIRAI_MATERIAL_CONTRACT
#define MIRAI_MATERIAL_CONTRACT
#include "origin.slang"
import mirai_dual;
// Shared authoring contract: programs never own render passes or native handles.
struct Mirai_Surface_Context {
    float3 world_position; // relative to the origin of the render, which follows the eye far from the centre of the world
    float3 view_direction; // unit, from the point toward the eye of the view that draws it, also where a ray finds the point
    float eye_distance;    // how far that eye is along view_direction (in an orthographic view, the depth): world_position + view_direction * eye_distance is the eye
    int3 origin;           // that origin in steps: what it adds to a wave, a pattern or a lattice of the world is in origin.slang
    float3 normal;        // the input normal: the interpolated one under the normal map of the material
    float3 vertex_normal; // the interpolated normal of the surface, facing as normal does
    float4 tangent;       // MikkTSpace tangent of the surface in the world; w the side of its bitangent, w * cross(vertex_normal, tangent)
    float2 uv0;
    float2 uv1;
    float time;
    float previous_time;
    // The sun of the view: sun_direction xyz towards it, w over 0.5 when there is one; sun_color its
    // illuminance over pi in render units, above the air of an atmosphere. Neither knows what shadows the
    // point: what a program makes of them is not shadowed.
    float4 sun_direction;
    float3 sun_color;
    float lod;
    float lod1;
    bool ray;
    // How far world_position moves to the next pixel of the image along x and
    // along y; for a ray, across the width of its cone at the point.
    float3 position_dx;
    float3 position_dy;
    // The color of the mesh at the point, as data (a mask, a blend): white
    // where the mesh has none. It does not multiply the base color of a
    // program, which reads it here.
    float4 vertex_color;
    // The object the point is of, in the world: its pivot, relative to the
    // origin like world_position, and its axes, each as long as its scale
    // along it and square to the others. What has no object (a preview, an
    // effect) has the world for one.
    float3 object_position;
    float3 object_x;
    float3 object_y;
    float3 object_z;
    float3 object_center; // of its bounds in the world, relative to the origin
    float object_radius;  // of the sphere around its bounds
    float3 object_low;    // the corners of the bounds of its mesh in its own space; zero without an object
    float3 object_high;
    // The point in the image of the view: screen from 0 to 1 from its top
    // left corner (for a ray, where the view would draw the point, outside 0
    // to 1 off the image) and screen_size that image in pixels; depth the
    // distance of the point along the view, and scene_depth that of the
    // opaque surface behind it where a pass draws over one (blended
    // surfaces), elsewhere the far end of the view.
    float2 screen;
    float2 screen_size;
    float depth;
    float scene_depth;
    // How wet the object is, 0 dry to 1 soaked, as a plugin gives it; 0
    // without an object. The engine darkens and smooths by it what the
    // material returns: a program reads it only for more (drops, puddles).
    float wet;
    // Where the values the object gives over those of its materials are; 0
    // without them. The engine reads it: a program receives those values in
    // its parameters.
    uint material_values;
    // The material the point shows, for mirai_surface_standard. The engine sets it.
    uint material;
    // The four numbers the game gives the instance of a batch that shows the
    // point, as it means them (a tint, a phase, damage, a height): zero
    // elsewhere (engine/render.instances_set custom, render.batch_set).
    float4 custom;
    // Particle anchor in the same frame as world_position and world velocity (m/s).
    float3 particle_center;
    float3 particle_velocity;
    // What the particle that draws the point gives its material, as its
    // program says (Mirai_Vfx_Visual.data), and which of them it gives: bit
    // i for particle_data[i]. None where no particle draws.
    float4 particle_data[4];
    uint particle_given;
    // Its random value, 0 to 1 (Mirai_Vfx_Visual.random), and its radius in
    // metres: half its sprite across. 0 where no particle draws.
    float particle_random;
    float particle_radius;
    // Its color at its age (Mirai_Vfx_Visual.color), which the program uses
    // as it will: white where no particle draws. vertex_color stays the color
    // of the mesh of a Mesh particle, white on a quad, a ribbon or a beam.
    float4 particle_color;
    // The share of its life it lived, 0 to 1; 0 where no particle draws.
    float particle_life;
    // Where it is between the frame of its flipbook at uv0 and the next at
    // uv1, 0 to 1: the engine blends the two by it, and a program that reads
    // the flipbook itself mixes by it. uv0 and uv1 come already moved along
    // the flipbook_motion of its effect. 0 where no particle draws.
    float particle_frame;
};
// A vector or a point of the world in the space of the object of ctx, and back.
float3 mirai_object_vector(Mirai_Surface_Context ctx, float3 v) {
    return float3(dot(v, ctx.object_x) / max(dot(ctx.object_x, ctx.object_x), 1e-30), dot(v, ctx.object_y) / max(dot(ctx.object_y, ctx.object_y), 1e-30), dot(v, ctx.object_z) / max(dot(ctx.object_z, ctx.object_z), 1e-30));
}
float3 mirai_object_point(Mirai_Surface_Context ctx, float3 p) { return mirai_object_vector(ctx, p - ctx.object_position); }
float3 mirai_world_vector(Mirai_Surface_Context ctx, float3 v) { return ctx.object_x * v.x + ctx.object_y * v.y + ctx.object_z * v.z; }
float3 mirai_world_point(Mirai_Surface_Context ctx, float3 p) { return ctx.object_position + mirai_world_vector(ctx, p); }
float3 mirai_object_scale(Mirai_Surface_Context ctx) { return float3(length(ctx.object_x), length(ctx.object_y), length(ctx.object_z)); }
// A vertex of what shows a Surface program that moves vertices (`//! vertex`),
// as its function vertex receives it: where the vertex is at rest, or as its
// skin poses it, in the space of the object, with what the mesh gives it, and
// the object in the world as Mirai_Surface_Context has it. A function that
// reads the time moves the vertices again every frame. Of an instance of a
// batch, the object is the instance, and the function runs where each view
// and each map of the sun draws it, which may read `frame` and place what
// faces the view (mirai_billboard_screen, mirai_billboard_axial of the world,
// back in the space of the object with mirai_object_point).
struct Mirai_Vertex_Context {
    float3 position;
    float3 normal;        // unit
    float4 tangent;       // xyz along u, w the side of its bitangent
    float2 uv0;
    float2 uv1;
    float4 vertex_color;  // white where the mesh has none
    float3 world_position; // of position, relative to the origin of the render
    int3 origin;          // that origin in steps (origin.slang)
    float3 object_position;
    float3 object_x;
    float3 object_y;
    float3 object_z;
    float3 object_low;    // the corners of the bounds of its mesh in its own space
    float3 object_high;
    float4 custom;        // the four numbers of its instance (Mirai_Surface_Context.custom)
    float time;
    float previous_time;
};
// Where the vertex goes, in the space of the object: the function keeps it
// within the reach its program declares of where it was.
struct Mirai_Vertex {
    float3 position;
    float3 normal;
    float4 tangent;
};
Mirai_Vertex mirai_vertex_default(Mirai_Vertex_Context ctx) {
    Mirai_Vertex v;
    v.position = ctx.position; v.normal = ctx.normal; v.tangent = ctx.tangent;
    return v;
}
// A vector or a point of the world in the space of the object of ctx, and back.
float3 mirai_object_vector(Mirai_Vertex_Context ctx, float3 v) {
    return float3(dot(v, ctx.object_x) / max(dot(ctx.object_x, ctx.object_x), 1e-30), dot(v, ctx.object_y) / max(dot(ctx.object_y, ctx.object_y), 1e-30), dot(v, ctx.object_z) / max(dot(ctx.object_z, ctx.object_z), 1e-30));
}
float3 mirai_object_point(Mirai_Vertex_Context ctx, float3 p) { return mirai_object_vector(ctx, p - ctx.object_position); }
float3 mirai_world_vector(Mirai_Vertex_Context ctx, float3 v) { return ctx.object_x * v.x + ctx.object_y * v.y + ctx.object_z * v.z; }
float3 mirai_world_point(Mirai_Vertex_Context ctx, float3 p) { return ctx.object_position + mirai_world_vector(ctx, p); }
// The values of the OpenPBR model at a point. A layer counts where its
// weight is above zero and the material declares it may have it.
struct Mirai_Surface {
    float3 base_color;
    float alpha;
    float3 normal;
    float metallic;
    float roughness;
    float occlusion;
    float3 emission;
    float3 specular_color;
    float specular_factor;
    float specular_ior;        // Fresnel only; the material's fixed IOR refracts its volume
    float specular_anisotropy; // 0 to 1: the specular lobe stretched along specular_tangent
    float3 specular_tangent;   // in the world, across normal
    float coat_weight;         // a clear coat over the base
    float coat_roughness;
    float3 coat_color;         // what of white light it leaves crossing it in and out at normal incidence
    float coat_ior;
    float3 coat_normal;
    float fuzz_weight;         // fibers over the coat and the base
    float3 fuzz_color;
    float fuzz_roughness;
    float diffuse_transmission_weight; // of the light the base scatters, the share that leaves through the other side of a thin surface
    float3 diffuse_transmission_color;
    float subsurface_weight;   // of the light the base scatters, the share that spreads under a solid before it leaves; it takes the place of diffuse_transmission
    float3 subsurface_color;   // the share of subsurface_radius each channel spreads over
    float subsurface_radius;   // metres
    bool hair;
    float3 hair_tangent;       // world space, root to tip
    float hair_scatter;        // multiple scattering fill
    float hair_backlit;        // transmitted lobe
    bool stylized;             // a painted look in place of the lobes: diffuse alone, across a terminator stylized_softness wide, and the light around by stylized_shade
    float stylized_softness;   // 1: Lambert's terminator; toward 0 a hard edge, the side that faces the light lit whole
    float3 stylized_shade;     // what it takes of the light around (the probes, the sky): the color and depth of its shadows
    bool unlit;                // it reflects no light: emission alone
};
// The values of the default material (asset.MATERIAL_DEFAULTS) at the point.
Mirai_Surface mirai_surface_default(Mirai_Surface_Context ctx);
// The standard model of the material that shows the program, at the point:
// its values with its maps (and what its entity gives over them), as it would
// be drawn without a program. A program that starts from it changes only what
// it is about (a dissolve, a wet rim, a pulse) and keeps the material's own
// colors, maps and layers; a material whose program names it loads its maps.
Mirai_Surface mirai_surface_standard(Mirai_Surface_Context ctx);
// A coating mixes ordinary PBR attributes, including ray-hit evaluation.
Mirai_Surface mirai_surface_mix(Mirai_Surface a, Mirai_Surface b, float mask) {
    float w=saturate(mask);
    a.base_color=lerp(a.base_color,b.base_color,w);a.alpha=lerp(a.alpha,b.alpha,w);
    a.normal=normalize(lerp(a.normal,b.normal,w));a.metallic=lerp(a.metallic,b.metallic,w);
    a.roughness=lerp(a.roughness,b.roughness,w);a.occlusion=lerp(a.occlusion,b.occlusion,w);
    a.emission=lerp(a.emission,b.emission,w);a.specular_color=lerp(a.specular_color,b.specular_color,w);
    a.specular_factor=lerp(a.specular_factor,b.specular_factor,w);a.specular_ior=lerp(a.specular_ior,b.specular_ior,w);
    a.specular_anisotropy=lerp(a.specular_anisotropy,b.specular_anisotropy,w);a.specular_tangent=normalize(lerp(a.specular_tangent,b.specular_tangent,w));
    a.coat_weight=lerp(a.coat_weight,b.coat_weight,w);a.coat_roughness=lerp(a.coat_roughness,b.coat_roughness,w);a.coat_color=lerp(a.coat_color,b.coat_color,w);
    a.coat_ior=lerp(a.coat_ior,b.coat_ior,w);a.coat_normal=normalize(lerp(a.coat_normal,b.coat_normal,w));
    a.fuzz_weight=lerp(a.fuzz_weight,b.fuzz_weight,w);a.fuzz_color=lerp(a.fuzz_color,b.fuzz_color,w);a.fuzz_roughness=lerp(a.fuzz_roughness,b.fuzz_roughness,w);
    a.diffuse_transmission_weight=lerp(a.diffuse_transmission_weight,b.diffuse_transmission_weight,w);a.diffuse_transmission_color=lerp(a.diffuse_transmission_color,b.diffuse_transmission_color,w);
    a.subsurface_weight=lerp(a.subsurface_weight,b.subsurface_weight,w);a.subsurface_color=lerp(a.subsurface_color,b.subsurface_color,w);a.subsurface_radius=lerp(a.subsurface_radius,b.subsurface_radius,w);
    a.stylized_softness=lerp(a.stylized_softness,b.stylized_softness,w);a.stylized_shade=lerp(a.stylized_shade,b.stylized_shade,w);
    a.hair=w<0.5?a.hair:b.hair;
    a.hair_tangent=lerp(a.hair_tangent,b.hair_tangent,w);
    a.hair_scatter=lerp(a.hair_scatter,b.hair_scatter,w);
    a.hair_backlit=lerp(a.hair_backlit,b.hair_backlit,w);
    a.stylized=w<0.5?a.stylized:b.stylized;a.unlit=w<0.5?a.unlit:b.unlit;
    return a;
}
// Of the pixel an effect writes. color is the image the effect before left,
// exposed before the tonemap; depth, the distance along the view of the
// surface seen there; normal, its normal in the world.
struct Mirai_PostProcess_Context {
    float2 uv;
    float2 resolution;
    float4 color;
    float depth;
    float3 normal;
    float time;
};
// Of the point of a node of a UI that a ui program colors. uv runs 0 to 1
// over the rectangle of the node from its top left corner; size is that
// rectangle in layout units; color, the color of the node in display values
// with straight alpha. The program returns a color like it, which the UI
// cuts to the rounded corners of the node and tints with its scope.
struct Mirai_Ui_Context {
    float2 uv;
    float2 size;
    float4 color;
    float time; // seconds of the world shown
};
// Of a direction a sky program colors, as an image of the whole sky gives
// it: the program returns the color there, which Sky.luminance multiplies
// into nits. direction is of the sky itself, which turns with its entity: y
// towards its zenith. sun_direction is towards the sun in that space, with
// sun 1 while a Sun is on and 0 without one (sun_direction is then the
// zenith). texel: radians from this direction to the next one drawn, over
// which a sharp edge softens (a sky program takes no derivatives).
struct Mirai_Sky_Context {
    float3 direction;
    float3 sun_direction;
    float sun;
    float texel;
};
// The outline of the game at a point of the image: the Outline of what is
// there, where the editor does not outline it.
struct Mirai_Outline {
    uint style;  // 1 to 15, of Outline_Styles; 0 none
    float depth; // distance along the view of the outlined surface
    bool behind; // another surface is in front of it
};
// The place of the point with how far it moves to the next pixel along x
// and along y (in a ray, across the width of its cone): position_dx and
// position_dy as a dual (mirai_dual.slang).
Mirai_Dual3 mirai_world_position(Mirai_Surface_Context ctx) { return mirai_dual(ctx.world_position, ctx.position_dx, ctx.position_dy); }
// Plain coordinates carry no transform. Use the first UV set or, on meshes
// without a usable UV footprint, one repeat per metre of the surface.
float4 material_plain_gradients(float4 uv0, float3 dx, float3 dy) {
    if (any(uv0 != 0.0)) return uv0;
    float width = sqrt(max(dot(dx, dx), dot(dy, dy)));
    return float4(width, 0.0, 0.0, width);
}
#ifdef MIRAI_MATERIAL_REFLECTION
Mirai_Surface mirai_surface_default(Mirai_Surface_Context ctx) {Mirai_Surface s=(Mirai_Surface)0;s.normal=ctx.normal;return s;}
Mirai_Dual2 mirai_uv0(Mirai_Surface_Context ctx) {return mirai_dual(ctx.uv0);}
Mirai_Dual2 mirai_uv1(Mirai_Surface_Context ctx) {return mirai_dual(ctx.uv1);}
Mirai_Dual3 mirai_vertex_normal(Mirai_Surface_Context ctx) {return mirai_dual(ctx.vertex_normal);}
float4 mirai_sample_texture(Mirai_Surface_Context ctx, uint index, Mirai_Dual2 uv) {return float4(1);}
Mirai_Surface mirai_surface_standard(Mirai_Surface_Context ctx) {return mirai_surface_default(ctx);}
float4 mirai_sample_texture(Mirai_Surface_Context ctx, uint index, float2 uv, float lod) {return float4(1);}
float4 mirai_sample_texture(Mirai_PostProcess_Context ctx, uint index, float2 uv, float lod) {return float4(1);}
float4 mirai_sample_texture_level(uint index, float2 uv, float level) {return float4(1);}
float4 mirai_sample_texture_grad(uint index, float2 uv, float2 dx, float2 dy) {return float4(1);}
float4 mirai_sample_texture_projected(Mirai_Surface_Context ctx, uint index, float3 u, float3 v, float metres) {return float4(1);}
float2 mirai_texture_size(uint index) {return float2(1);}
float4 mirai_load_texture(uint index, int2 texel) {return float4(1);}
float4 mirai_ground_color(Mirai_Surface_Context ctx, float3 world_position, float4 fallback) {return fallback;}
float4 mirai_scene_color(Mirai_PostProcess_Context ctx, float2 uv) {return ctx.color;}
float mirai_scene_depth(Mirai_PostProcess_Context ctx, float2 uv) {return ctx.depth;}
float3 mirai_scene_normal(Mirai_PostProcess_Context ctx, float2 uv) {return ctx.normal;}
Mirai_Outline mirai_outline(Mirai_PostProcess_Context ctx, float2 uv) {return (Mirai_Outline)0;}
float3 mirai_billboard_screen(float3 center, float2 corner, float2 size) {return center;}
float3 mirai_billboard_axial(float3 center, float3 axis, float2 corner, float2 size) {return center;}
#else
// The uv of the mesh at the point (of its first and its second set) and its
// interpolated normal, facing as ctx.vertex_normal does, with how much each
// changes to the next pixel along x and along y: exact in raster; in a ray,
// as wide as its cone, the same along both. What a program computes from
// them through the arithmetic of mirai_dual.slang carries its derivatives.
Mirai_Dual2 mirai_uv0(Mirai_Surface_Context ctx);
Mirai_Dual2 mirai_uv1(Mirai_Surface_Context ctx);
Mirai_Dual3 mirai_vertex_normal(Mirai_Surface_Context ctx);
// A dual UV carries its own gradients through transforms and branches.
// Filtering includes the view bias or, for rays, the widest footprint axis.
float4 mirai_sample_texture(Mirai_Surface_Context ctx, uint index, Mirai_Dual2 uv);
// Plain UVs use the triangle's UV0 gradients in compute and screen derivatives
// in fragment stages. lod is a bias in raster and the footprint level in a ray.
// Use a dual UV or explicit gradients for scaled, projected or secondary UVs.
float4 mirai_sample_texture(Mirai_Surface_Context ctx, uint index, float2 uv, float lod);
float4 mirai_sample_texture(Mirai_PostProcess_Context ctx, uint index, float2 uv, float lod);
float4 mirai_sample_texture_level(uint index, float2 uv, float level);
float4 mirai_sample_texture_grad(uint index, float2 uv, float2 dx, float2 dy);
// A texture laid over the world: uv = (dot(p,u), dot(p,v)) / metres of one
// repeat, filtered by the footprint of the point, raster or ray, and in any
// branch.
float4 mirai_sample_texture_projected(Mirai_Surface_Context ctx, uint index, float3 u, float3 v, float metres);
// The texels of a texture across and down at its finest resident level: the
// whole texture, since a program keeps every level of its textures.
float2 mirai_texture_size(uint index);
// A texel of the level 0 of a texture that does not stream, as a plugin writes
// its data (a map of weights, a table), unfiltered: no residency follows it.
float4 mirai_load_texture(uint index, int2 texel);
// The base color of the ground under a place (relative to the origin, as
// ctx.world_position), as the terrain there shows it, from above: rgb, and in
// a what of the place it covers. What stands on the ground takes its color
// from it with one sample (grass that matches the soil it grows on) instead
// of the material of the terrain. Where no terrain keeps the color of its
// ground (none there, a hole of it, one not baked yet) it gives fallback, and
// at the edge of a hole a blend of both. In a cave it is the ground of the
// slab of heights the place is in, a chunk of its terrain high, or where that
// one has none, of the slab under it.
float4 mirai_ground_color(Mirai_Surface_Context ctx, float3 world_position, float4 fallback);
// What an effect reads at any uv of the image, 0 to 1 from the top left
// corner, as ctx holds it for its own pixel.
float4 mirai_scene_color(Mirai_PostProcess_Context ctx, float2 uv);
float mirai_scene_depth(Mirai_PostProcess_Context ctx, float2 uv);
float3 mirai_scene_normal(Mirai_PostProcess_Context ctx, float2 uv);
Mirai_Outline mirai_outline(Mirai_PostProcess_Context ctx, float2 uv);
// A corner of a quad of `size` metres centred at a place of the world, which
// faces the view of the frame (scene.slang): what the function vertex of an
// instance of a batch places, then takes back to its object
// (mirai_object_point). corner: -1 or +1 along x and y.
float3 mirai_billboard_screen(float3 center, float2 corner, float2 size);
float3 mirai_billboard_axial(float3 center, float3 axis, float2 corner, float2 size);
#endif
// What programs make of the place itself, so a look is a few lines of intent.
// A value from 0 to 1 of a cell of a lattice.
float mirai_cell_value(int3 cell) {
    uint h = uint(cell.x) * 0x8da6b343u ^ uint(cell.y) * 0xd8163841u ^ uint(cell.z) * 0xcb1ab31fu;
    h ^= h >> 15u; h *= 0x2c1b3c6du; h ^= h >> 12u; h *= 0x297a2d39u; h ^= h >> 15u;
    return float(h >> 8u) * (1.0 / 16777216.0);
}
// Value noise of the world, 0 to 1, with a feature every `metres`: the same
// at a place of the world wherever the origin of the render is, on the
// lattice of the origin (origin.slang). position: relative to that origin.
float mirai_noise_at(int3 origin, float3 position, float metres) {
    float scale = 1.0 / max(metres, 1e-6);
    int3 whole;
    float3 part;
    origin_lattice(origin, float3(scale), whole, part);
    float3 at = part + position * scale;
    float3 low = floor(at);
    float3 f = at - low;
    f = f * f * (3.0 - 2.0 * f);
    int3 c = whole + int3(low);
    float x00 = lerp(mirai_cell_value(c), mirai_cell_value(c + int3(1, 0, 0)), f.x);
    float x10 = lerp(mirai_cell_value(c + int3(0, 1, 0)), mirai_cell_value(c + int3(1, 1, 0)), f.x);
    float x01 = lerp(mirai_cell_value(c + int3(0, 0, 1)), mirai_cell_value(c + int3(1, 0, 1)), f.x);
    float x11 = lerp(mirai_cell_value(c + int3(0, 1, 1)), mirai_cell_value(c + int3(1, 1, 1)), f.x);
    return lerp(lerp(x00, x10, f.y), lerp(x01, x11, f.y), f.z);
}
float mirai_noise(Mirai_Surface_Context ctx, float metres) { return mirai_noise_at(ctx.origin, ctx.world_position, metres); }
float mirai_noise(Mirai_Vertex_Context ctx, float metres) { return mirai_noise_at(ctx.origin, ctx.world_position, metres); }
// A texture laid over the world along its three axes, `metres` a repeat, each
// by how much the surface faces it: what has no UVs worth reading (a rock, a
// terrain, a brush) takes it without seams. sharpness, 1 and above, narrows
// the blend between the three.
float4 mirai_sample_triplanar(Mirai_Surface_Context ctx, uint index, float metres, float sharpness) {
    float3 weights = pow(abs(ctx.vertex_normal), float3(max(sharpness, 1.0)));
    weights /= max(weights.x + weights.y + weights.z, 1e-6);
    float4 x = mirai_sample_texture_projected(ctx, index, float3(0.0, 0.0, 1.0), float3(0.0, 1.0, 0.0), metres);
    float4 y = mirai_sample_texture_projected(ctx, index, float3(1.0, 0.0, 0.0), float3(0.0, 0.0, 1.0), metres);
    float4 z = mirai_sample_texture_projected(ctx, index, float3(1.0, 0.0, 0.0), float3(0.0, 1.0, 0.0), metres);
    return x * weights.x + y * weights.y + z * weights.z;
}
// How much of a second layer shows over a first where they meet, from the
// height of each there (0 to 1) and `mask`, the share of the second (0 to 1):
// the higher one wins, within `contrast` (above 0; small is a hard edge), so
// sand fills the gaps between stones before it covers them. For
// mirai_surface_mix.
float mirai_height_blend(float first, float second, float mask, float contrast) {
    float a = first + 1.0 - saturate(mask), b = second + saturate(mask);
    float top = max(a, b) - max(contrast, 1e-4);
    float wa = max(a - top, 0.0), wb = max(b - top, 0.0);
    return wb / max(wa + wb, 1e-6);
}
#endif
