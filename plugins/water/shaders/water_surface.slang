//! mirai surface Water_Surface
// The water plugin draws it in the glass of water it makes for a surface without a material.
//! use blend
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
// (water.slang, the same the caustics follow). tint filters what is seen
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
    if (water_cut_floor(ctx)) {
        s.base_color=p.tint;
        s.roughness=p.roughness;
        s.specular_factor=0.0;
        return s;
    }
    float2 place=water_detail_place(ctx.world_position.xz,ctx.origin);
    float2 dx=ctx.position_dx.xz, dy=ctx.position_dy.xz;
    float2 detail;
    float3 covariance;
    if (ctx.vertex_color.b < 0.5) {
        float2 flow=(ctx.vertex_color.rg*2.0-1.0)*FLOW_REACH;
        float a=frac(ctx.time/FLOW_TURN), b=frac(ctx.time/FLOW_TURN+0.5);
        float3 other;
        float2 first=water_detail(place-flow*(a*FLOW_TURN),ctx.time,dx,dy,covariance);
        float2 second=water_detail(place-flow*(b*FLOW_TURN),ctx.time,dx,dy,other);
        float blend=abs(2.0*a-1.0);
        detail=lerp(first,second,blend);
        covariance=lerp(covariance,other,blend);
    } else {
        float choice=water_patch(ctx.world_position.xz,ctx.origin);
        detail=0.0;
        covariance=0.0;
        if (choice<1.0) detail=water_detail(place,ctx.time,dx,dy,covariance);
        if (choice>0.0) {
            // Rotate the slopes and their covariance back to world space.
            float3 c;
            float2 tilted=water_detail(sun_pattern_turn(place),ctx.time,
                                       sun_pattern_turn(dx),sun_pattern_turn(dy),c);
            float2 x=sun_pattern_turn(float2(1,0)), z=sun_pattern_turn(float2(0,1));
            float2 cx=float2(dot(c.xz,x),dot(c.zy,x)), cz=float2(dot(c.xz,z),dot(c.zy,z));
            float3 other=float3(dot(x,cx),dot(z,cz),dot(x,cz));
            // Preserve mean square slope through the transition.
            float2 w=normalize(float2(1.0-choice,choice));
            detail=w.x*detail+w.y*float2(dot(tilted,x),dot(tilted,z));
            covariance=lerp(covariance,other,w.y*w.y);
        }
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
