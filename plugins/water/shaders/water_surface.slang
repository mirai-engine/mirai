//! mirai surface Water_Surface
// The water plugin draws it in the glass of water it makes for a surface without a material.
//! use glass
//! parameter tint {"default":[1,1,1],"min":0,"max":1,"color":true}
//! parameter roughness {"default":0.02,"min":0,"max":1}
//! parameter detail {"default":1,"min":0,"max":4}
//! parameter wakes {"default":1,"min":0,"max":4}
//! parameter wake_step {"default":0.15,"min":0.02,"max":2}
//! parameter foam_roughness {"default":0.6,"min":0,"max":1}
//! parameter ripple_map {"default":4294967295}
//! parameter ripple_corner {"default":4294967295}
#include "water.slang"
#include "vfx_world_texture.slang"
#include "water_ripple_surface.slang"
namespace Water_Surface {
// ripple_map, ripple_corner: the ripples of a river, whose ribbon is made once (water_ripple_surface.slang);
// none on a sheet, whose vertices take them.
struct Parameters {float3 tint;float roughness;float detail;float wakes;float wake_step;float foam_roughness;uint ripple_map;uint ripple_corner;};
// The surface of the water of the plugin water: a glass the small waves bend
// (water.slang, in the same bands as the caustics). tint filters what is seen
// through it. On a river the waves drift with its flow, which the blue of
// the vertex color being 0 says its red and green carry (river.odin): two
// copies of them carried by the flow half a turn apart, each faded out as it
// starts again, so they drift without being stretched. The wakes of what
// moves across the water (the grid water_wakes, water.WAKE_GRID: x height, z
// foam) bend it by wakes times their slope, found wake_step metres apart, and
// their foam turns it white and as rough as foam_roughness.
static const float FLOW_REACH = 8.0; // m/s, water.FLOW_REACH
static const float FLOW_TURN = 2.0;  // s a copy drifts before it starts again
Mirai_Surface evaluate(Mirai_Surface_Context ctx, Parameters p) {
    Mirai_Surface s=mirai_surface_default(ctx);
    s.specular_ior=1.333; // water.WATER_IOR, also used for refraction
    float2 dx=ctx.position_dx.xz, dy=ctx.position_dy.xz;
    float2 detail;
    float3 covariance;
    if (ctx.vertex_color.b < 0.5) {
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
    float4 wake=vfx_world_texture("water_wakes",ctx.world_position);
    float step=max(p.wake_step,1e-3);
    float2 ahead=float2(vfx_world_texture("water_wakes",ctx.world_position+float3(step,0.0,0.0)).x,
                        vfx_world_texture("water_wakes",ctx.world_position+float3(0.0,0.0,step)).x);
    slope+=(ahead-wake.x)*(p.wakes/step);
    // Both faces of the same wave bend together.
    s.normal=normalize(ctx.normal-float3(slope.x,0.0,slope.y)*ctx.normal.y);
    s.normal=water_ripple_tilt(p.ripple_map,p.ripple_corner,ctx.origin,ctx.world_position.xz,s.normal);
    float foam=saturate(wake.z);
    s.base_color=lerp(p.tint,float3(1.0),foam);
    water_lobe(s,p.roughness,covariance*(p.detail*p.detail*(1.0-foam)));
    s.roughness=lerp(s.roughness,p.foam_roughness,foam);
    return s;
}
}
