#ifndef MIRAI_BOX_INTERVAL
#define MIRAI_BOX_INTERVAL

// The interval of a ray inside a centred box, in units of the direction.
float2 box_interval(float3 origin, float3 direction, float3 extent) {
    bool3 parallel = abs(direction) < 1e-20;
    float3 inv = 1.0 / select(parallel, float3(1.0), direction);
    float3 a = (-extent - origin) * inv;
    float3 b = ( extent - origin) * inv;
    float3 low = select(parallel, float3(-1e30), min(a, b));
    float3 high = select(parallel, float3(1e30), max(a, b));
    if (any(parallel & (abs(origin) > extent))) return float2(1.0, 0.0);
    return float2(max(low.x, max(low.y, low.z)), min(high.x, min(high.y, high.z)));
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
