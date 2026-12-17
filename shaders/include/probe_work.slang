// Both primary and shadow rays skip small instances and report mask texture levels.
#define MIRAI_TEXTURE_FEEDBACK
#define MIRAI_TRACE_PROBES
#define CHOSEN_WRITABLE
#define PROBE_HITS_SLOT SLOT_PASS1
#define PROBE_CHANGES_SLOT SLOT_PASS3
#include "lighting.slang"
#include "probe_hits.slang"
#include <extension_hooks.slang>
#define MIRAI_GROUP_X 32
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

[[vk::binding(SLOT_PASS0, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> ray_data : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);

// A sky or back-face hit already wrote ray_data. Other rays gather bounces,
// with new direct light only when the surface or its lights changed.
#define PROBE_DONE 0u
#define PROBE_BOUNCE 1u
#define PROBE_LIGHT 2u
[[vk::binding(SLOT_PASS5, 0)]]
RWStructuredBuffer<Probe_Work> work : register(MIRAI_REGISTER(u, SLOT_PASS5), space0);
