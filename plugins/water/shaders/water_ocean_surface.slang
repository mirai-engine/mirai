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
//! parameter foam_grid {"default":[256,0.4,20,2.5],"min":0}
//! parameter ripple_map {"default":4294967295}
//! parameter ripple_corner {"default":4294967295}
//! parameter atlas {"default":[0,0,0,0],"min":0}
//! parameter atlas_more {"default":[1,0.075,1.333,0],"min":0}
//! parameter atlas_color {"default":[0.016,0.0736,0.16],"min":0,"max":1,"color":true}
//! parameter atlas_bubble {"default":[0,0.02,0.016],"min":0,"max":1,"color":true}
import fresnel;
#include "water_ripple_surface.slang"
namespace Water_Ocean {
// The maps of the cascades of the ocean (water_ocean_resolve.comp), as indices of the texture table: A and
// B of each and the moments of B.xy. Each map has a full chain of averages.
// sides, metres of each patch.
// foam_map: the grid of foam around the camera (water_ocean_foam.comp); foam_grid: x metres a side of it,
// y the Jacobian under which foam is made, z how fast a second, w seconds it decays by 1/e in (the Water).
// atlas: the scatter term of Atlas (the video of Acerola, ch. 6; GarrettGunnell/Water FFTWater.shader), k1 of the
// wave peaks, k2 of the face toward the eye, k3 toward the sun and k4 of bubbles, all 0 none; atlas_more: x the
// height modifier of k1, y the Beckmann roughness of its masking, z the index of the surface; atlas_color its
// scatter color and atlas_bubble that of its bubbles.
// ripple_map: the heights of the ripples the bodies make on its plane (physics.fluid_ripples), ripple_corner
// where their grid is and its cells.
struct Parameters {float3 tint;float roughness;float foam;uint4 maps_a;uint4 maps_b;float4 sides;uint4 moments;uint foam_map;uint foam_corner;float4 foam_grid;uint ripple_map;uint ripple_corner;float4 atlas;float4 atlas_more;float3 atlas_color;float3 atlas_bubble;};
static const uint NONE = 0xffffffffu;
static const int FOAM_SIDE = 1024; // water.OCEAN_FOAM_SIDE: texels a side of the grid of foam
// An i32 of four RGBA8 bytes (water.ocean_record writes the corner of the grid so).
int corner_of(float4 v) {
    uint4 b = uint4(round(saturate(v) * 255.0));
    return asint(b.x | (b.y << 8u) | (b.z << 16u) | (b.w << 24u));
}
// Smith's masking of a direction s by Beckmann's lobe of roughness a about h: Lambda, in the rational fit of
// Walter et al. 2007 as the repository of the video writes it (SmithMaskingBeckmann).
float atlas_masking(float3 h, float3 s, float a) {
    float hdots = max(0.001, saturate(dot(h, s)));
    float x = hdots / (a * sqrt(max(1.0 - hdots * hdots, 1e-8)));
    return x < 1.6 ? (1.0 - 1.259 * x + 0.396 * x * x) / (3.535 * x + 2.181 * x * x) : 0.0;
}

// The light the sun scatters out of the water toward the eye as Atlas fakes it (the video, ch. 6): what of
// it is not reflected, (1 - F) of the scatter of the wave peaks lit from behind (k1, by their height h over
// the still surface), of the face toward the eye (k2) and toward the sun (k3), and of bubbles (k4). F is
// Fresnel's (Tessendorf eq. 62) where the repository has a Schlick of its own. Unshadowed; none of a sun at
// or under the horizon. Looking straight at the sun (v = -l) the half way has no direction: its limit is
// across l, which the masking reads as its floor.
float3 atlas_scatter(Mirai_Surface_Context ctx, Parameters p, float3 n, float h) {
    if (!(ctx.sun_direction.w > 0.5) || !any(p.atlas > 0.0)) return float3(0.0);
    float3 l = normalize(ctx.sun_direction.xyz), v = ctx.view_direction;
    if (!(l.y > 0.0)) return float3(0.0);
    float3 sun = ctx.sun_color * 3.14159265; // its illuminance
    float3 sum = l + v;
    float3 half_way = dot(sum, sum) > 1e-8 ? normalize(sum) : float3(0.0);
    float lifted = max(h, 0.0) * p.atlas_more.x;
    float k1 = p.atlas.x * lifted * pow(saturate(dot(l, -v)), 4.0) * pow(0.5 - 0.5 * dot(l, n), 3.0);
    float k2 = p.atlas.y * pow(saturate(dot(v, n)), 2.0);
    float k3 = p.atlas.z * saturate(dot(n, l));
    float k4 = p.atlas.w;
    float3 scatter = (k1 + k2) * p.atlas_color * sun / (1.0 + atlas_masking(half_way, l, max(p.atlas_more.y, 1e-3)));
    scatter += k3 * p.atlas_color * sun + k4 * p.atlas_bubble * sun;
    return (1.0 - fresnel_dielectric(dot(v, n), max(p.atlas_more.z, 1.0))) * scatter;
}

// The surface of the ocean where the water that rests at a point of the
// sheet is: the rest point is the vertex place of the grid (uv0) from its
// middle (the pivot of its instance). The footprint of that coordinate
// filters the displaced sheet, including when its axes are very unequal.
Mirai_Surface evaluate(Mirai_Surface_Context ctx, Parameters p) {
    Mirai_Surface s=mirai_surface_default(ctx);
    s.specular_ior=p.atlas_more.z;
    Mirai_Dual2 grid=mirai_uv0(ctx);
    float2 rest=ctx.object_position.xz+ctx.uv0;
    float4 a=float4(0),b=float4(0);
    float3 covariance=float3(0.0);
    float footprint=256.0*sqrt(max(dot(grid.dx,grid.dx),dot(grid.dy,grid.dy)));
    for (uint c=0u;c<4u;c++) {
        if (p.maps_a[c]==NONE || p.maps_b[c]==NONE || p.moments[c]==NONE || !(p.sides[c]>0)) continue;
        float side=p.sides[c];
        float2 shift=float2(origin_phase(ctx.origin,float3(1.0/side,0,0)),origin_phase(ctx.origin,float3(0,0,1.0/side)));
        // Texel i holds the field at i/256 of the patch and is sampled at its centre, (i + 0.5)/256.
        float2 uv=shift+rest/side+0.5/256.0;
        float2 dx=grid.dx/side, dy=grid.dy/side;
        a+=mirai_sample_texture_grad(p.maps_a[c],uv,dx,dy);
        float4 first=mirai_sample_texture_grad(p.maps_b[c],uv,dx,dy);
        b+=first;
        // Below a texel, filtering s^2 and subtracting filtered(s)^2 measures
        // interpolation between taps, not variation within the pixel. That
        // variance vanishes on every grid line and stripes the sun's reflection.
        // Bring in LEAN as the pixel starts to cover neighbouring samples.
        float span=footprint/side;
        if (span>0.5) {
            float3 second=mirai_sample_texture_grad(p.moments[c],uv,dx,dy).xyz;
            covariance+=smoothstep(0.5,2.0,span)*
                        (second-float3(first.xy*first.xy,first.x*first.y));
        }
    }
    // Half precision can put a rank-one covariance just outside its domain.
    covariance.xy=max(covariance.xy,0.0);
    float limit=sqrt(covariance.x*covariance.y);
    covariance.z=clamp(covariance.z,-limit,limit);
    // Where the map folds so far both tangents meet (a degenerate fold), their cross product is nought and
    // has no direction: the vertex's normal stands in for it, not a NaN the history of the view would keep.
    float3 n=cross(float3(a.w,b.y,1.0+b.w),float3(1.0+b.z,b.x,a.w));
    if (!(dot(n,n)>1e-20)) n=ctx.vertex_normal;
    // The ripples the bodies make tilt it by their slope, of the place the water is (a.x, a.z: lambda D), as
    // the physics feels them.
    n=water_ripple_tilt(p.ripple_map,p.ripple_corner,ctx.origin,rest+float2(a.x,a.z),n);
    if (dot(n,ctx.vertex_normal)<0) n=-n;
    s.normal=normalize(n);
    s.base_color=p.tint;
    // Foam where the whole map folds (Tessendorf eq. 45): as much as stands where the surface keeps folding
    // as now (the steady foam of water_ocean_foam.comp), from the Jacobian of this pixel, and where the grid
    // reaches, the foam it kept after the folds passed.
    float j=(1.0+b.z)*(1.0+b.w)-a.w*a.w;
    float foam=saturate(p.foam_grid.z*p.foam_grid.w*max(p.foam_grid.y-j,0.0));
    if (p.foam_map!=NONE && p.foam_grid.x>0) {
        // The grid holds the texels of the world from its corner on: the texel of the rest point, exact far
        // from the centre of the world (origin_lattice), within it, and its foam fades out over the last 64
        // texels to its edge, past which a texel holds another place.
        float near=0.0;
        if (p.foam_corner!=NONE) {
            float scale=float(FOAM_SIDE)/p.foam_grid.x;
            int3 whole;float3 part;
            origin_lattice(ctx.origin,float3(scale,scale,scale),whole,part);
            int2 texel=whole.xz+int2(floor(part.xz+rest*scale));
            // Its two texels as they are: bytes of an i32 each, which no filter may blend.
            int2 low=int2(corner_of(mirai_load_texture(p.foam_corner,int2(0,0))),corner_of(mirai_load_texture(p.foam_corner,int2(1,0))));
            int2 inside=texel-low;
            int edge=min(min(inside.x,FOAM_SIDE-1-inside.x),min(inside.y,FOAM_SIDE-1-inside.y));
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
    s.emission+=atlas_scatter(ctx,p,s.normal,a.y);
    // Foam lies over the glass as fibres that scatter white light.
    float covered=saturate(foam*p.foam);
    s.fuzz_weight=covered;
    s.fuzz_color=float3(1.0);
    s.fuzz_roughness=1.0;
    water_lobe(s,p.roughness,covariance*(1.0-covered));
    s.roughness=lerp(s.roughness,0.6,covered);
    return s;
}
}
