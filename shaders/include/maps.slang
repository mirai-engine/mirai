// The maps of depth that light a view (render/maps.odin): squares of an atlas,
// each a face that sees the scene from a light: the levels of the sun about
// the eye, the directions of the sky, the faces of the local lights.
#ifndef MIRAI_MAPS_SLANG
#define MIRAI_MAPS_SLANG
#include <shared_constants.slang>

// What surrounds the eye reads the levels of the sun from SUN_AROUND on
// (around.comp), that one as far from it as SUN_AROUND_REACH metres at most and
// each of the others twice as far as the one before: there their casters are
// drawn whatever the view shows.
static const uint SUN_AROUND = 4u;
static const float SUN_AROUND_REACH = 64.0;

// A face: the rows that take a place from its eye to the clip space of the
// face, and how its square is of that of the atlas (scale xy, offset zw).
struct Map_Face {
    float4 x;
    float4 y;
    float4 z;
    float4 w;
    float4 eye;
    float4 square;
};

// The clip position of a place in the atlas of a face, and how far inside the
// square of the face it is, along each side.
float4 map_clip(Map_Face f, float3 world, out float4 inside) {
    float3 p = world - f.eye.xyz;
    float4 c = float4(dot(f.x.xyz, p) + f.x.w, dot(f.y.xyz, p) + f.y.w, dot(f.z.xyz, p) + f.z.w, dot(f.w.xyz, p) + f.w.w);
    inside = float4(c.w - c.x, c.w + c.x, c.w - c.y, c.w + c.y);
    c.xy = c.xy * f.square.xy + c.w * f.square.zw;
    return c;
}
#endif
