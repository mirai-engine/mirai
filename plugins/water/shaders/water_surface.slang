//! mirai surface Water_Surface
// The water plugin draws it in the glass of water it makes for a surface without a material.
//! use glass
//! parameter tint {"default":[1,1,1],"min":0,"max":1,"color":true}
//! parameter roughness {"default":0.02,"min":0,"max":1}
//! parameter detail {"default":1,"min":0,"max":4}
//! parameter foam_roughness {"default":0.6,"min":0,"max":1}
//! parameter ripple_map {"default":4294967295}
//! parameter ripple_corner {"default":4294967295}
//! parameter shore_foam {"default":0,"min":0}
#include "water.slang"
#include "water_ripple_surface.slang"
namespace Water_Surface {
// ripple_map, ripple_corner: the ripples the bodies make (water_ripple_surface.slang). They tilt a river, whose
// ribbon is made once; the vertices of a sheet take them. Both have foam, as rough as foam_roughness, on the
// way of the bodies.
struct Parameters {float3 tint;float roughness;float detail;float foam_roughness;uint ripple_map;uint ripple_corner;float shore_foam;};
// The surface of the water of the plugin water: a glass the small waves bend
// (water.slang, in the same bands as the caustics). tint filters what is seen
// through it. On a river the waves drift with its flow, which the blue of
// the vertex color being 0 says its red and green carry (river.odin): two
// copies of them carried by the flow half a turn apart, each faded out as it
// starts again, so they drift without being stretched.
static const float FLOW_REACH = 8.0; // m/s, water.FLOW_REACH
static const float FLOW_TURN = 2.0;  // s a copy drifts before it starts again
Mirai_Surface evaluate(Mirai_Surface_Context ctx, Parameters p) {
    Mirai_Surface s=mirai_surface_default(ctx);
    s.specular_ior=1.333; // water.WATER_IOR, also used for refraction
    float2 dx=ctx.position_dx.xz, dy=ctx.position_dy.xz;
    float2 detail;
    float3 covariance;
    bool river=ctx.vertex_color.b<0.5;
    if (river) {
        float2 place=water_detail_place(ctx.world_position.xz,ctx.origin);
        float2 flow=(ctx.vertex_color.rg*2.0-1.0)*FLOW_REACH;
        float a=frac(ctx.time/FLOW_TURN), b=frac(ctx.time/FLOW_TURN+0.5);
        float3 other;
        float2 first=water_detail(place-flow*(a*FLOW_TURN),ctx.time,dx,dy,covariance);
        float2 second=water_detail(place-flow*(b*FLOW_TURN),ctx.time,dx,dy,other);
        float blend=abs(2.0*a-1.0);
        detail=lerp(first,second,blend);
        covariance=lerp(covariance,other,blend);
    } else {
        // Bend the crests continuously instead of crossing two straight wave fields.
        float2 place=ctx.world_position.xz + origin_wrap(ctx.origin,float3(WATER_SURFACE_SIZE)).xz;
        float frequency=6.2831853/WATER_SURFACE_SIZE;
        float2 phase=place.yx*frequency;
        float2 large=phase*float2(17,23), small=phase*float2(91,119);
        float2 bend=0.85*sin(large)+0.13*sin(small);
        float2 shear=frequency*(0.85*float2(17,23)*cos(large)+0.13*float2(91,119)*cos(small));
        detail=water_detail(place+bend,ctx.time,dx+shear*dx.yx,dy+shear*dy.yx,covariance,false);
    }
    float2 slope=detail*p.detail;
    // Both faces of the same wave bend together.
    s.normal=normalize(ctx.normal-float3(slope.x,0.0,slope.y)*ctx.normal.y);
    float3 ripple=water_ripple(p.ripple_map,p.ripple_corner,ctx.origin,ctx.world_position.xz);
    if (river) s.normal=water_ripple_tilt(ripple.xy,s.normal);
    // Where a body left its wake, foam where small waves of half the length lie flattest: on three quarters of
    // it at first and on less as the wake fades. As on the ocean, fibres over the glass that scatter white light.
    float foam=0.0;
    if (ripple.z>0.0) {
        float3 unused;
        float2 small=water_detail(2.0*water_detail_place(ctx.world_position.xz,ctx.origin),ctx.time,2.0*dx,2.0*dy,unused);
        foam=saturate(80.0*(0.055*ripple.z-length(small)));
    }
    s.base_color=p.tint;
    foam=max(foam,water_shore_foam(ctx,p.shore_foam));
    s.fuzz_weight=foam;
    s.fuzz_color=float3(1.0);
    s.fuzz_roughness=1.0;
    water_lobe(s,p.roughness,covariance*(p.detail*p.detail*(1.0-foam)));
    s.roughness=lerp(s.roughness,p.foam_roughness,foam);
    return s;
}
}
