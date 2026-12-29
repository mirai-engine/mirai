// The visible clusters of a view are placed in their raster bins
// (cull_bins.comp) a group of CULL_BINS_GROUP at a time: the cull of the
// clusters (cull_clusters.comp) counts the groups of each phase, and the
// clusters of the tested bins of each phase by depth bucket.
#ifndef MIRAI_CULL_BINS_SLANG
#define MIRAI_CULL_BINS_SLANG
#define CULL_BINS_GROUP 64u
// The place a listed bin has among those of the raster (RASTER_BINS): one of
// a program (raster_bin_programmed) after those of the rows.
uint raster_bin_of_program(uint slot) { return slot << RASTER_BIN_PROGRAM_SHIFT; }
bool raster_bin_programmed(uint bin) { return bin >= RASTER_ROW_BINS; }
uint raster_bin_index(uint bin) { return raster_bin_programmed(bin) ? RASTER_ROW_BINS - 1u + (bin >> RASTER_BIN_PROGRAM_SHIFT) : bin; }
// Whether the clusters of a listed bin draw nearest first, by depth bucket.
bool raster_bin_sorted(uint bin) { return (bin & RASTER_BIN_TESTED) != 0u && !raster_bin_programmed(bin); }
// The word of the buckets of a phase and a tested bin (two-sided or not) a
// bucket counts its clusters in; past those of both phases, the cursor its
// clusters take their places with.
uint cull_depth_word(uint phase, uint sided, uint bucket) { return (phase * 2u + sided) * RASTER_DEPTH_BUCKETS + bucket; }
#define CULL_DEPTH_COUNTS (2u * 2u * RASTER_DEPTH_BUCKETS)
#define CULL_DEPTH_WORDS (2u * CULL_DEPTH_COUNTS)
// Past them, those of the triangles a round of the raster lists of each
// bucket of both tested bins (raster_lists.slang): how many, then where they
// start.
// The bin and the depth bucket a listed cluster has, in one word; the entry
// the raster keeps of it adds the slot of the program whose stage places its
// vertices (batch_program_slot, 0: the stage of the engine) from bit
// RASTER_SLOT_SHIFT (abi.RASTER_ENTRY_BIN).
uint cull_listed_word(uint bin, uint bucket) { return bin | (bucket << 8u); }
uint cull_listed_bin(uint word) { return word & 0xffu; }
uint cull_listed_bucket(uint word) { return (word >> 8u) & 0xffu; }
uint raster_listed_word(uint listed, uint slot) { return listed | (slot << RASTER_SLOT_SHIFT); }
uint raster_listed_slot(uint word) { return word >> RASTER_SLOT_SHIFT; }
#endif
