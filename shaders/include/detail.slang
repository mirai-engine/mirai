// The level of its chain a copy is drawn at. A level is fine enough where its
// error spans at most frame.cut.x pixels (of cards a mask cuts, the mean of how
// far they are from those that stand for them); from there to where that of the next
// one does, its vertices move to their places in the next, so a copy never
// changes shape of a sudden: the levels are one number, its whole part the
// level and the rest how far it is on its way to the next. The last level of a
// chain is nothing: a copy reaches it as small as frame.cut.y pixels across.
#ifndef MIRAI_DETAIL_SLANG
#define MIRAI_DETAIL_SLANG
#include "scene.slang"

// Where the detail of a view is chosen from: its eye and the nearest it looks
// (w), how wide a pixel is there and per metre farther, and the axis distance
// runs along (zero: from the eye whichever way).
struct Detail {
    float4 eye;
    float2 footprint;
    float3 axis;
    float error;  // pixels
    float least;  // pixels across below which nothing is drawn; 0: none
};

Detail view_detail() {
    Detail d;
    d.eye = frame.detail_eye;
    d.footprint = frame.detail_footprint.xy;
    d.axis = float3(0.0);
    d.error = frame.cut.x;
    d.least = frame.cut.y;
    return d;
}

// How wide a pixel is at the point of a sphere nearest the eye.
float detail_width(Detail d, float3 center, float radius) {
    float3 v = center - d.eye.xyz;
    float distance = (any(d.axis != 0.0) ? dot(v, d.axis) : length(v)) - radius;
    return max(d.footprint.x + d.footprint.y * max(distance, d.eye.w), 1e-9);
}

// The longest axis a transform scales by.
float transform_scale(float4 m[3]) {
    float3 x = float3(m[0].x, m[1].x, m[2].x), y = float3(m[0].y, m[1].y, m[2].y), z = float3(m[0].z, m[1].z, m[2].z);
    return sqrt(max(dot(x, x), max(dot(y, y), dot(z, z))));
}

// What a level is judged by: its error, or what of it shows where a mask cuts it.
float level_error(Level l, bool masked) { return masked && l.spread > 0.0 ? l.spread : l.error; }

// The level, with its way to the next, of a copy scaled by `scale` whose box
// is in that sphere of the world. count-1 and past it: it is gone. masked: its
// material cuts its triangles by a mask.
float detail_level(Chain c, Detail d, float3 center, float radius, float scale, bool masked) {
    float width = detail_width(d, center, radius);
    uint last = c.level_count - 1u;
    if (d.error <= 0.0) return 0.0;
    // The pixels of the error of the last level: as many as allowed where the copy is as small as the least.
    float gone = d.least > 0.0 ? d.error * (2.0 * radius / width) / d.least : FLT_MAX;
    if (gone <= d.error) return float(last);
    uint level = 0u;
    float here = 0.0;
    for (uint k = 1u; k < last; k++) {
        float pixels = level_error(levels[c.first_level + k], masked) * scale / width;
        if (pixels > d.error) {
            return float(level) + saturate((d.error - here) / max(pixels - here, 1e-6));
        }
        level = k;
        here = pixels;
    }
    return float(level) + (gone < FLT_MAX ? saturate((d.error - here) / max(gone - here, 1e-6)) : 0.0);
}
#endif
