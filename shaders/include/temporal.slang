#ifndef MIRAI_TEMPORAL_SLANG
#define MIRAI_TEMPORAL_SLANG
// The water grid recentres in whole cells. Its vertices are not material
// points. Reproject the interface in world space only when it contributes
// more than the background. Motion is previous minus current UV, no jitter.
bool temporal_sheet(int3 q, out float depth, out float2 motion) {
    motion = float2(0.0);
    depth = glass_depth.Load(q).r;
    if (depth <= 0.0 || composition.Load(q).g < 0.5) return false;
    float2 uv = (float2(q.xy) + 0.5) * frame.inv_resolution;
    float4 clip = view_clip_previous(position_from_depth(uv, depth));
    float2 before = clip.w > 1e-5 ? clip.xy / clip.w * float2(0.5, -0.5) + 0.5 : float2(-1.0);
    motion = before - uv + frame.jitter.xy * frame.inv_resolution;
    return true;
}
#endif
