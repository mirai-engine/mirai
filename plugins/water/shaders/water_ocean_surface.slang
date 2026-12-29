//! mirai surface Water_Ocean
// The water plugin draws it in the glass of water it makes for a plane of the
// model Fourier without a material of its own, and fills the maps.
//! use glass
//! parameter tint {"default":[1,1,1],"min":0,"max":1,"color":true}
//! parameter roughness {"default":0.02,"min":0,"max":1}
//! parameter foam {"default":1,"min":0,"max":4}
//! parameter maps_a {"default":[4294967295,4294967295,4294967295,4294967295]}
//! parameter maps_b {"default":[4294967295,4294967295,4294967295,4294967295]}
//! parameter sides {"default":[1,1,1,1],"min":0}
//! parameter moments {"default":[4294967295,4294967295,4294967295,4294967295]}
//! parameter foam_map {"default":4294967295}
//! parameter foam_corner {"default":4294967295}
//! parameter foam_grid {"default":[128,0.4,20,2.5],"min":0}
//! parameter ripple_map {"default":4294967295}
//! parameter ripple_corner {"default":4294967295}
//! parameter shore_foam {"default":0,"min":0}
#include <constants/plugins/water.slang>
#include "water_ocean.slang"
#include "water_ripple_surface.slang"
namespace Water_Ocean {
// The maps of the cascades of the ocean (water_ocean_columns.comp), as indices of the texture table: A and
// B of each and the moments of their slopes. Each map has a full chain of averages.
// sides, metres of each patch.
// foam_map: the grid of foam around the camera (water_ocean_foam.comp); foam_grid: x metres a side of it,
// y the Jacobian under which foam is made, z how fast a second, w seconds it decays by 1/e in (the Water).
// ripple_map: the heights of the ripples the bodies make on its plane (physics.fluid_ripples), ripple_corner
// where their grid is and its cells.
struct Parameters {float3 tint;float roughness;float foam;uint4 maps_a;uint4 maps_b;float4 sides;uint4 moments;uint foam_map;uint foam_corner;float4 foam_grid;uint ripple_map;uint ripple_corner;float shore_foam;};
static const uint NONE = 0xffffffffu;
static const float WAKE_JACOBIAN = 1.15; // under which a fresh wake is foam: over 1, the still surface
// An i32 of four RGBA8 bytes (water.ocean_record writes the corner of the grid so).
int corner_of(float4 v) {
    uint4 b = uint4(round(saturate(v) * 255.0));
    return asint(b.x | (b.y << 8u) | (b.z << 16u) | (b.w << 24u));
}
// The surface of the ocean where the water that rests at a point of the
// sheet is: the rest point is the vertex place of the grid (uv0) from its
// middle (the pivot of its instance). The footprint of that coordinate
// filters the displaced sheet, including when its axes are very unequal.
Mirai_Surface evaluate(Mirai_Surface_Context ctx, Parameters p) {
    Mirai_Surface s=mirai_surface_default(ctx);
    s.specular_ior=1.333; // water.WATER_IOR, also used for refraction
    Mirai_Dual2 grid=mirai_uv0(ctx);
    float2 rest=ctx.object_position.xz+ctx.uv0;
    float4 a=float4(0),b=float4(0);
    float3 covariance=float3(0.0);
    float footprint=256.0*sqrt(max(dot(grid.dx,grid.dx),dot(grid.dy,grid.dy)));
    for (uint c=0u;c<4u;c++) {
        if (p.maps_a[c]==NONE || p.maps_b[c]==NONE || p.moments[c]==NONE || !(p.sides[c]>0)) continue;
        float side=p.sides[c];
        float span=footprint/side;
        if (span>64.0) {
            // Only the band power survives. Its uniform fourth channel follows
            // changes of wind and amplitude without a new material row.
            float power=mirai_load_texture(p.moments[c],int2(0,0)).w;
            covariance.xy+=0.5*power;
            continue;
        }
        float2 shift=float2(origin_phase(ctx.origin,float3(1.0/side,0,0)),origin_phase(ctx.origin,float3(0,0,1.0/side)));
        // Texel i holds the field at i/256 of the patch and is sampled at its centre, (i + 0.5)/256.
        float2 uv=shift+rest/side+0.5/256.0;
        float2 dx=grid.dx/side, dy=grid.dy/side;
        float4 moved=mirai_sample_texture_grad(p.maps_a[c],uv,dx,dy);
        float4 folded=mirai_sample_texture_grad(p.maps_b[c],uv,dx,dy);
        float2 slope=float2(folded.x,moved.w);
        a+=moved;
        b+=folded;
        // Below a texel, filtering s^2 and subtracting filtered(s)^2 measures
        // interpolation between taps, not variation within the pixel. That
        // variance vanishes on every grid line and stripes the sun's reflection.
        // Bring in LEAN as the pixel starts to cover neighbouring samples.
        if (span>0.5) {
            float3 second=mirai_sample_texture_grad(p.moments[c],uv,dx,dy).xyz;
            covariance+=smoothstep(0.5,2.0,span)*
                        (second-float3(slope*slope,slope.x*slope.y));
        }
    }
    // Half precision can put a rank-one covariance just outside its domain.
    covariance.xy=max(covariance.xy,0.0);
    float limit=sqrt(covariance.x*covariance.y);
    covariance.z=clamp(covariance.z,-limit,limit);
    // Match the sheet at its rim. Unresolved slopes still widen the reflection.
    float weight=ocean_wave_weight(ctx.uv0,ctx.object_high.x);
    a*=weight;
    b*=weight;
    float3 n=ocean_normal(a,b,ctx.vertex_normal);
    // The ripples the bodies make tilt it by their slope, of the place the water is (a.x, a.z: lambda D), as
    // the physics feels them.
    float3 ripple=water_ripple(p.ripple_map,p.ripple_corner,ctx.origin,rest+float2(a.x,a.z));
    n=water_ripple_tilt(ripple.xy*weight,n);
    if (dot(n,ctx.vertex_normal)<0) n=-n;
    // Keep a positive view cosine through normal packing at grazing incidence.
    float facing=dot(n,ctx.view_direction);
    s.normal=normalize(n+ctx.view_direction*max(1e-3-facing,0.0));
    s.base_color=p.tint;
    // Foam where the whole map folds (Tessendorf eq. 45): as much as stands where the surface keeps folding
    // as now (the steady foam of water_ocean_foam.comp), from the Jacobian of this pixel, and where the grid
    // reaches, the foam it kept after the folds passed.
    float j=ocean_jacobian(b);
    // A wake of a body raises the Jacobian under which it is made: its foam has the pattern of the crests, and
    // breaks up as the wake fades.
    float foam=saturate(p.foam_grid.z*p.foam_grid.w*max(lerp(p.foam_grid.y,WAKE_JACOBIAN,ripple.z)-j,0.0));
    if (p.foam_map!=NONE && p.foam_grid.x>0) {
        // The grid holds the texels of the world from its corner on: the texel of the rest point, exact far
        // from the centre of the world (origin_lattice), within it, and its foam fades out over the last 64
        // texels to its edge, past which a texel holds another place.
        float near=0.0;
        if (p.foam_corner!=NONE) {
            float scale=float(OCEAN_FOAM_SIDE)/p.foam_grid.x;
            int3 whole;float3 part;
            origin_lattice(ctx.origin,float3(scale,scale,scale),whole,part);
            int2 texel=whole.xz+int2(floor(part.xz+rest*scale));
            // Its two texels as they are: bytes of an i32 each, which no filter may blend.
            int2 low=int2(corner_of(mirai_load_texture(p.foam_corner,int2(0,0))),corner_of(mirai_load_texture(p.foam_corner,int2(1,0))));
            int2 inside=texel-low;
            int edge=min(min(inside.x,OCEAN_FOAM_SIDE-1-inside.x),min(inside.y,OCEAN_FOAM_SIDE-1-inside.y));
            near=saturate(float(edge)/64.0);
        }
        float2 shift=float2(origin_phase(ctx.origin,float3(1.0/p.foam_grid.x,0,0)),origin_phase(ctx.origin,float3(0,0,1.0/p.foam_grid.x)));
        // The grid is coarser than the pixel: what folds now stays drawn from the pixel, and the foam kept
        // is a layer whose cover goes as 1 / J of the water it lies on now (J is the change of area of the
        // map, eq. 45), gathered on the crests and thinned between them.
        if (near>0) {
            float kept=mirai_sample_texture_level(p.foam_map,shift+rest/p.foam_grid.x,0).x;
            foam=max(foam,near*saturate(kept/max(j,0.25)));
        }
    }
    // Foam lies over the glass as fibres that scatter white light.
    float covered=max(saturate(foam*p.foam),water_shore_foam(ctx,p.shore_foam));
    s.fuzz_weight=covered;
    s.fuzz_color=float3(1.0);
    s.fuzz_roughness=1.0;
    water_lobe(s,p.roughness,covariance*(1.0-covered));
    s.roughness=lerp(s.roughness,0.6,covered);
    return s;
}
}
