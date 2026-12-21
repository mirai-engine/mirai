// What the cull passes count in a frame (render.Gpu_Cull_Stats): kinds:
// instances, clusters and triangles drawn of each render.Draw_Kind; tested: of
// each, the instances tested and the clusters the cuts of those visible gave
// to test, with their triangles; rastered: of each, the triangles its raster
// drew; small: of each, the triangles of the clusters drawn whose box spans
// less than a pixel each way (raster_triangle_shows); late: those phase 1 drew; dropped: what passed the capacity of each list of the cull
// (render.Cull_List), which the renderer grows from it; raster: the vertices
// written and the triangles listed for the raster of the visibility target,
// and the clusters a round left to the next (raster_lists.slang); resolved:
// what the resolve of the G-buffer shaded (vis_resolve.frag): pixels, the
// helpers of their quads, and the quads it evaluated again; probe_rays: what the probes
// traced and lit, which the renderer copies in; lists: what the lists of the
// lights without shadows of the view held (render.Light_List_Stats);
// raster_need: the most vertices and triangles the view would hold in a round
// of its raster; shadow: what the maps of the shadows of the view drew
// (render.Shadow_Stats); probe: how the cull treated the instance
// Params_Block.probe names (CULL_PROBE_*), and the finest level of its mesh
// its cut takes plus one (0: none); most: of dropped and raster_need, the most any view
// of the frame counted (cull_stats_fold.comp), which the lists grow from;
// shadow_need: the most vertices and triangles across the rounds of one
// shadow atlas; shadow_rows: what each level
// of the sun drew in the last view that drew maps
// (render.Shadow_Map_Stats). All but most, shadow_need and shadow_rows count
// a view: the next clears them.
#ifndef MIRAI_CULL_STATS_SLANG
#define MIRAI_CULL_STATS_SLANG
#include "common.slang"
// What an instance draws, for the counts of the frame (render.Draw_Kind),
// which an instance of a batch takes from its row.
uint draw_kind(Instance inst) { return min(asuint(inst.bounds_max.w), DRAW_KINDS - 1u); }
// Adds the value of each lane of a wave to the word of its key: one atomic
// where the lanes share their key, one a lane where they do not.
#define WAVE_KEYED_ADD(word, key, value) { uint v_ = (value); if (WaveActiveAllEqual(key)) { uint s_ = WaveActiveSum(v_); if (WaveIsFirstLane() && s_ != 0u) InterlockedAdd(word, s_); } else if (v_ != 0u) InterlockedAdd(word, v_); }
// The words of render.Shadow_Stats: the maps drawn, the instances that
// handed clusters over (once for each map), the clusters listed, those of
// masked materials apart, their triangles, the clusters left out for lack of
// room, the vertices and the triangles the raster placed, then by kind the
// triangles it drew and those of them narrower than a texel.
#define SHADOW_STATS_MAPS 0u
#define SHADOW_STATS_INSTANCES 1u
#define SHADOW_STATS_CLUSTERS 2u
#define SHADOW_STATS_MASKED 3u
#define SHADOW_STATS_TRIANGLES 4u
#define SHADOW_STATS_LEFT 5u
#define SHADOW_STATS_VERTICES 6u
#define SHADOW_STATS_RASTER_TRIANGLES 7u
#define SHADOW_STATS_RASTERED 8u
#define SHADOW_STATS_SMALL (SHADOW_STATS_RASTERED + DRAW_KINDS)
#define SHADOW_STATS (SHADOW_STATS_SMALL + DRAW_KINDS)
// And of render.Shadow_Map_Stats, a row for each level of the sun:
// by kind its instances, its clusters,
// then by kind its triangles drawn and those narrower than a texel.
#define SHADOW_ROW_INSTANCES 0u
#define SHADOW_ROW_CLUSTERS DRAW_KINDS
#define SHADOW_ROW_RASTERED (SHADOW_ROW_CLUSTERS + 1u)
#define SHADOW_ROW_SMALL (SHADOW_ROW_RASTERED + DRAW_KINDS)
#define SHADOW_ROW_WORDS (SHADOW_ROW_SMALL + DRAW_KINDS)
#define CULL_LIST_TESTS 0u
#define CULL_LIST_VISIBLE 1u
#define CULL_LIST_CANDIDATES 2u
#define CULL_LIST_SHADOW_GROUPS 3u
#define CULL_LIST_SHADOW_TESTS 4u
#define CULL_LIST_SHADOW_ENTRIES 5u
#define CULL_LIST_RASTER_VERTICES 6u
#define CULL_LIST_RASTER_TRIANGLES 7u
#define CULL_LISTS 8u
struct Stats_Block { uint visible_instances; uint visible_triangles; uint culled_instances; uint occluded_instances; uint probes_traced; uint visible_clusters; uint kinds[3 * DRAW_KINDS]; uint tested[3 * DRAW_KINDS]; uint rastered[DRAW_KINDS]; uint small[DRAW_KINDS]; uint late[3]; uint dropped[CULL_LISTS]; uint raster[3]; uint resolved[3]; uint probe_rays[2]; uint lists[4]; uint raster_need[2]; uint shadow[SHADOW_STATS]; uint probe[2]; uint most_dropped[CULL_LISTS]; uint most_raster_need[2]; uint views_shadow[SHADOW_STATS]; uint shadow_need[2]; uint shadow_rows[SHADOW_SUN_MAPS * SHADOW_ROW_WORDS]; };
#endif
