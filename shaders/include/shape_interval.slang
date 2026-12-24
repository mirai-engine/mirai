// The solids a volume of the world can be, in closed form: the stretch of a
// ray inside one, in units of the direction, and how deep in one a point is.
// What carves, dims and weighs by volume reads them here: fog, water, the
// bodies of media, the dry rooms cut out of glass. The solids of revolution
// are the twin of std/math/revolution.odin.
#ifndef MIRAI_SHAPE_INTERVAL
#define MIRAI_SHAPE_INTERVAL

static const float SHAPE_FAR = 1e30;
static const float2 SHAPE_MISS = float2(1.0, 0.0); // a stretch that ends before it starts: none

// The interval of a ray inside a centred box.
float2 box_interval(float3 origin, float3 direction, float3 extent) {
    bool3 parallel = abs(direction) < 1e-20;
    float3 inv = 1.0 / select(parallel, float3(1.0), direction);
    float3 a = (-extent - origin) * inv;
    float3 b = ( extent - origin) * inv;
    float3 low = select(parallel, float3(-1e30), min(a, b));
    float3 high = select(parallel, float3(1e30), max(a, b));
    if (any(parallel & (abs(origin) > extent))) return SHAPE_MISS;
    return float2(max(low.x, max(low.y, low.z)), min(high.x, min(high.y, high.z)));
}

// A solid of revolution along y: a cylinder `tall` from its middle to each end
// and, with caps, a ball around each end: a capsule; a sphere, with tall 0. It
// is convex, so its parts leave one stretch. One function for the three: every
// stage that lights a point carries it.
float2 round_interval(float3 origin, float3 direction, float radius, float tall, bool caps) {
    float2 span = float2(SHAPE_FAR, -SHAPE_FAR);
    [loop]
    for (int part = caps ? -1 : 0; part <= (caps ? 1 : 0); part++) {
        // The side is a ball seen along y. From where the ray passes nearest
        // to the middle, which keeps the digits of one that comes from far.
        bool side = part == 0;
        float3 o = side ? float3(origin.x, 0.0, origin.z) : float3(origin.x, origin.y - float(part) * tall, origin.z);
        float3 d = side ? float3(direction.x, 0.0, direction.z) : direction;
        float dd = dot(d, d);
        bool along = !(dd > 1e-12 * dot(direction, direction));
        float middle = along ? 0.0 : -dot(o, d) / dd;
        float3 nearest = o + d * middle;
        float left = radius * radius - dot(nearest, nearest);
        if (!(left >= 0.0)) continue;
        float reach = along ? SHAPE_FAR : sqrt(left / dd);
        float2 inside = float2(middle - reach, middle + reach);
        if (side) {
            if (abs(direction.y) > 1e-20) {
                float2 ends = (float2(-tall, tall) - origin.y) / direction.y;
                inside = float2(max(inside.x, min(ends.x, ends.y)), min(inside.y, max(ends.x, ends.y)));
            } else if (abs(origin.y) > tall) {
                continue;
            }
        }
        if (inside.x <= inside.y) span = float2(min(span.x, inside.x), max(span.y, inside.y));
    }
    return span;
}

// What of a stretch of a ray lies over a height: y, dy its height and its climb.
float2 interval_above(float2 span, float height, float y, float dy) {
    if (abs(dy) < 1e-12) return y >= height ? span : SHAPE_MISS;
    float t = (height - y) / dy;
    return dy > 0.0 ? float2(max(span.x, t), span.y) : float2(span.x, min(span.y, t));
}

// volume.Volume_Shape, the kind.x of a Gpu_Volume. extent: half its size
// along each axis, of a capsule with its round ends.
static const uint SHAPE_UNBOUNDED = 0u;
static const uint SHAPE_BOX = 1u;
static const uint SHAPE_SPHERE = 2u;
static const uint SHAPE_PLANE = 3u;    // everything under its y
static const uint SHAPE_OUTLINE = 4u;  // by its box here
static const uint SHAPE_CAPSULE = 5u;
static const uint SHAPE_CYLINDER = 6u;
static const uint SHAPE_NONE = 8u;     // volume.VOLUME_NONE; 7, a cone, is never sent

float2 shape_interval(uint shape, float3 origin, float3 direction, float3 extent) {
    if (shape == SHAPE_BOX || shape == SHAPE_OUTLINE) return box_interval(origin, direction, extent);
    if (shape == SHAPE_SPHERE || shape == SHAPE_CAPSULE || shape == SHAPE_CYLINDER) {
        bool caps = shape != SHAPE_CYLINDER;
        return round_interval(origin, direction, extent.x, extent.y - (caps ? extent.x : 0.0), caps);
    }
    if (shape == SHAPE_PLANE) {
        if (abs(direction.y) <= 1e-20) return origin.y > 0.0 ? SHAPE_MISS : float2(-SHAPE_FAR, SHAPE_FAR);
        float t = -origin.y / direction.y;
        return direction.y > 0.0 ? float2(-SHAPE_FAR, t) : float2(t, SHAPE_FAR);
    }
    return shape == SHAPE_UNBOUNDED ? float2(-SHAPE_FAR, SHAPE_FAR) : SHAPE_MISS;
}

// Metres from a point inside to the border, below 0 outside (volume.depth).
float shape_depth(uint shape, float3 p, float3 extent) {
    if (shape == SHAPE_PLANE) return -p.y;
    if (shape == SHAPE_UNBOUNDED) return SHAPE_FAR;
    if (shape >= SHAPE_NONE) return -1.0;
    float3 left = extent - abs(p);
    float depth = min(left.x, min(left.y, left.z));
    bool caps = shape == SHAPE_SPHERE || shape == SHAPE_CAPSULE;
    if (caps || shape == SHAPE_CYLINDER) {
        // From its axis, or past the straight part of it from the end of it.
        float past = caps ? max(abs(p.y) - (extent.y - extent.x), 0.0) : 0.0;
        float side = extent.x - length(float3(p.x, past, p.z));
        depth = caps ? side : min(side, left.y);
    }
    return depth;
}

// What a body fills of its box, whose sides are 1 in the space of its rows
// (render.media_fill): MEDIA_BOX, MEDIA_PLANE, MEDIA_CYLINDER along its y, or
// from MEDIA_CAPSULE up the same with round ends, 2 plus the height of the box
// over its width: 3 is a sphere in a cube.
static const float MEDIA_BOX = 0.0;
static const float MEDIA_PLANE = 1.0; // everything under a height: the box bounds it only sideways
static const float MEDIA_CYLINDER = 2.0;
static const float MEDIA_CAPSULE = 3.0;

float2 boxed_interval(float fill, float4 to_box[3], float3 origin, float3 direction) {
    float3 o = transform_point(to_box, origin), d = transform_vector(to_box, direction);
    if (fill < MEDIA_CYLINDER) return box_interval(o, d, float3(0.5));
    bool caps = fill > MEDIA_CYLINDER;
    float tall = caps ? fill - 2.0 : 1.0;
    o.y *= tall;
    d.y *= tall;
    return round_interval(o, d, 0.5, 0.5 * tall - (caps ? 0.5 : 0.0), caps);
}

bool boxed_holds(float fill, float4 to_box[3], float3 position) {
    float3 p = transform_point(to_box, position);
    if (any(abs(p) > 0.5)) return false;
    if (fill < MEDIA_CYLINDER) return true;
    float past = fill > MEDIA_CYLINDER ? max(abs(p.y) * (fill - 2.0) - 0.5 * (fill - 3.0), 0.0) : 0.0;
    return dot(p.xz, p.xz) + past * past <= 0.25;
}

// Keep the first connected interval. Only disjoint intervals can require
// a second sweep from its end. The result is independent of volume order.
struct Ray_Gap { float2 span; bool more; };

void gap_add(inout Ray_Gap gap, float2 span, float start, float end) {
    span = float2(max(span.x, start), min(span.y, end));
    if (span.x >= span.y) return;
    if (gap.span.x >= gap.span.y) {
        gap.span = span;
    } else if (span.y < gap.span.x || span.x > gap.span.y) {
        if (span.x < gap.span.x) gap.span = span;
        gap.more = true;
    } else {
        gap.span = float2(min(gap.span.x, span.x), max(gap.span.y, span.y));
    }
}
#endif
