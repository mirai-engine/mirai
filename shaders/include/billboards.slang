// The quads and ribbons a game draws in a frame (engine/render/billboards.odin),
// blended over the lit image of each view: what their stages share.
#ifndef MIRAI_BILLBOARDS_SLANG
#define MIRAI_BILLBOARDS_SLANG
#include "depth.slang"
#include "media_grid.slang"

// A quad, as render.Billboard_Gpu: 80 bytes.
struct Billboard {
    float4 center_width; // xyz the center in the world, w the width in metres
    float4 axis_height;  // xyz the axis it stands along (Axis) or its normal (Plane), w the height in metres
    float4 color;        // linear rgb and alpha
    float4 uv;           // the rect of its texture: low u, low v, high u, high v
    float4 look;         // x its emission, y metres it fades over (soft), z its roll in radians, w its bits (BILLBOARD_*)
};

// A point of a ribbon, as render.Ribbon_Point_Gpu: 48 bytes. A ribbon is the
// points from one after the last of the one before to its own last
// (BILLBOARD_RIBBON_END).
struct Ribbon_Point {
    float4 position_width; // xyz in the world, w the width across in metres
    float4 color;          // linear rgb and alpha
    float4 look;           // x its emission, y metres it fades over, z the u of its texture there, w its bits
};

// The draws of both: the side of glass the pass draws (render.Glass_Side)
// and how many quads or points there are.
struct Billboard_Params { uint pass; uint count; uint pad0; uint pad1; Media_Grid media; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Billboard_Params> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);

struct Billboard_Varyings {
    float4 position : SV_Position;
    [[vk::location(0)]] float4 color : TEXCOORD0;
    [[vk::location(1)]] float2 uv : TEXCOORD1;
    [[vk::location(2)]] float3 world : TEXCOORD2;     // relative to the origin of the frame
    [[vk::location(3)]] float2 emission_soft : TEXCOORD3;
    [[vk::location(4)]] nointerpolation uint bits : TEXCOORD4;
};

// A place given in the world, relative to the origin of the frame.
float3 billboard_place(float3 world) { return world - float3(frame.origin.xyz) * ORIGIN_STEP; }

// Of the varyings of a corner that draws nothing: a triangle of no area.
Billboard_Varyings billboard_none() {
    Billboard_Varyings o = (Billboard_Varyings)0;
    o.position = float4(0.0, 0.0, 0.0, 1.0);
    return o;
}
#endif
