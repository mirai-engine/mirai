package mirai_render

import "core:math"
import "core:math/linalg"
import "mirai:render/abi"
import "mirai:rhi"

// The local lights in a grid of the world, for the samples of the direct
// light of a pixel to spread over the lights of its cell
// (shaders/include/direct_grid.slang): every cell lists the lights whose range
// reaches some point of it, each as likely as what it could give the cell, in
// an alias table (Vose), so that a cell with many lights draws one with a
// number and two reads.
//
// The CPU places the grid around the lights; the GPU fills it in the frame a
// light changed (shaders/light_grid.comp.slang): it counts the lights of each
// cell down the tree of the lights and reserves rows for each wave. A row
// for each cell, x first, then y, then z, names its first entry and count;
// LIGHT_GRID_WEIGHT_ROWS for each light, what a pixel weighs it by
// (shaders/include/light_weight.slang); a cursor, a row of what the lists of
// the lights without shadows hold (Light_List_Stats), then the entries: a light, the entry
// of its cell a draw goes to when this one does not keep it, the chance that
// it keeps it, and the chance of drawing that light in the cell (the bits of
// f32s).
//
// Each cell also lists the lights that cast no shadows that may reach a point
// of it, with any normal, in the order of the leaves of their tree
// (shaders/light_grid.comp.slang), filled with the rest: a pixel sums its
// cell's list with no walk (shaders/include/light_lists.slang). The lists are
// words of Scene_State.light_grid_lists; one that does not fit what a list
// holds, or the words placed, has its points walk the tree.
Light_Grid :: struct {
	origin: Vec3,   // the corner of the first cell
	cell:   f32,    // metres a side
	size:   [3]u32, // cells along each axis; none when no light reaches anywhere
	rows:   int,    // cells, light records, allocation cursor and upper bound on entries
	words:  int,    // of the lists of the lights without shadows: the first LIGHT_GRID_LIST_HEADERS, a word for each cell and room for the lists
	shadowed: bool, // some light has entries: without, the samples of a point find none in its cell
	shaped:   bool, // a rectangle, capsule or projected texture needs full light evaluation
}

// Metres a side of a cell, unless the lights reach farther than
// LIGHT_GRID_ROWS_MAX rows of 16 bytes hold.
LIGHT_GRID_CELL :: f32(1)
// Expand both the CPU reservation and the GPU cell by this share at a rounded edge.
LIGHT_LIST_MARGIN :: f32(0.001)
LIGHT_GRID_ROWS_MAX :: 1 << 21
LIGHT_GRID_WEIGHT_ROWS :: abi.LIGHT_WEIGHT_ROWS

// The farthest a light reaches for the grid, metres: past it the cells hold it whole.
LIGHT_GRID_REACH_MAX :: f32(1e9)

// What the lists of the cells held (Gpu_Cull_Stats.lists).
Light_List_Stats :: struct {
	cells:   u32, // with a list
	entries: u32, // of all their lists
	walked:  u32, // cells with more to list than a list holds, whose points walk the tree
	longest: u32, // the entries of the longest list
}

// Whether a frame has lights without shadows: of the scene, which the lists
// of the cells hold, or those extensions write on the GPU
// (frame_dynamic_lights).
@(private)
lights_listed :: proc "contextless" (f: Gpu_Frame) -> bool {return f.shadowless_lights != 0 || f.dynamic_lights.x != 0}

// An empty shadow tree followed by a full binary tree of n lamps takes
// 1 + (2n - 1) nodes. Equality proves every scene index names a listed
// lamp. A capped grid can run out of words and use the grouped tree walk.
// Even a short list may require an area response or projected texture.
@(private)
compact_lights :: proc "contextless" (f: ^Gpu_Frame, lights: int, grid: ^Light_Grid) -> bool {
	return !grid.shaped && 0 < grid.words && grid.words < LIGHT_GRID_WORDS_MAX &&
	       f.dynamic_lights.x == 0 && f.shadowless_lights == 1 && 0 < lights &&
	       lights < abi.LIGHT_LIST_WORDS && f.light_nodes == 2 * u32(lights)
}

// The most words the lists of the cells take: past them a cell walks.
LIGHT_GRID_WORDS_MAX :: 1 << 22
LIGHT_GRID_LIST_WIDTH :: abi.LIGHT_GRID_LIST_WIDTH
LIGHT_GRID_LIST_HEADERS :: abi.LIGHT_GRID_LIST_HEADERS

// The placement seen by all passes, including those of plugins. A grid
// with only shadowless lamps has lists but no sampling table.
@(private)
light_grid_frame :: proc "contextless" (g: Light_Grid) -> (place: Vec4, cells: [4]u32) {
	if g.rows == 0 {return}
	place.xyz, place.w = g.origin, g.cell
	cells.xyz = g.size
	if g.shadowed {cells.w = g.size.x * g.size.y * g.size.z}
	return
}

// What the grid holds of light i: its entries, with which its samples trace
// rays (shadowed), or its place in the lists of the cells (listed). Without
// shadows (Settings.local_shadows off) every light casts none.
@(private = "file")
light_grid_holds :: proc "contextless" (l: Gpu_Light, i: int, shadowless: []bool, shadows: bool) -> (shadowed, listed: bool) {
	if !light_placed(l) || !(l.position_range.w > 0) {return}
	shadowed = shadows && !(i < len(shadowless) && shadowless[i])
	return shadowed, !shadowed
}

// The grid around what the lights reach (light_reach, by cut), each with its record: the lights
// whose samples trace rays, and those that cast no shadows, which take no
// entries but the lists of the cells. The lights of shadowless that are true
// cast none.
light_grid_place :: proc(lights: []Gpu_Light, shadowless: []bool = nil, shadows := true, cut: f32 = 0) -> (grid: Light_Grid) {
	lo, hi := Vec3{max(f32), max(f32), max(f32)}, Vec3{-max(f32), -max(f32), -max(f32)}
	for l, i in lights {
		shadowed, listed := light_grid_holds(l, i, shadowless, shadows)
		grid.shadowed ||= shadowed
		grid.shaped ||= light_rect(l) || l.size.y > 0 || transmute(u32)l.size.w & GPU_LIGHT_TEXTURE != 0
		if !shadowed && !listed {continue}
		range := min(light_reach(l, cut), LIGHT_GRID_REACH_MAX)
		reach := Vec3{range, range, range}
		lo, hi = linalg.min(lo, l.position_range.xyz - reach), linalg.max(hi, l.position_range.xyz + reach)
	}
	if !(lo.x <= hi.x) {return}
	// Shadowless lists have a bounded tree fallback. Limit the work
	// to rebuild them without changing the sampling grid for shadow rays.
	cell_limit := LIGHT_GRID_ROWS_MAX if grid.shadowed else 1 << 18
	span := hi - lo
	volume := f64(max(span.x, 1)) * f64(max(span.y, 1)) * f64(max(span.z, 1))
	grid.cell = max(LIGHT_GRID_CELL, f32(math.cbrt(volume / f64(cell_limit))))
	for {
		// Keep a fixed lattice, with the coordinate planes just inside cells.
		// Depth rounding on a floor at zero must not alternate sampling tables.
		grid.origin = (linalg.floor(lo / grid.cell + LIGHT_LIST_MARGIN) - LIGHT_LIST_MARGIN) * grid.cell
		// Cover the whole range even if a bound rounded onto a cell boundary.
		for axis in 0 ..< 3 {
			if grid.origin[axis] > lo[axis] {grid.origin[axis] -= grid.cell}
			extent := (hi[axis] - grid.origin[axis]) / grid.cell
			n := u32(clamp(math.ceil(extent), 1, LIGHT_GRID_ROWS_MAX))
			if n < LIGHT_GRID_ROWS_MAX && grid.origin[axis] + f32(n) * grid.cell < hi[axis] {n += 1}
			grid.size[axis] = n
		}
		cells := int(grid.size.x) * int(grid.size.y) * int(grid.size.z)
		grid.rows = cells + LIGHT_GRID_WEIGHT_ROWS * len(lights) + 2
		// One index per lamp and a count for each nonempty list.
		reached := 0
		last := Vec3{f32(grid.size.x - 1), f32(grid.size.y - 1), f32(grid.size.z - 1)}
		for l, i in lights {
			shadowed, listed := light_grid_holds(l, i, shadowless, shadows)
			if !shadowed && !listed {continue}
			range := min(light_reach(l, cut), LIGHT_GRID_REACH_MAX)
			if listed {range += grid.cell * LIGHT_LIST_MARGIN}
			a := linalg.clamp(linalg.floor((l.position_range.xyz - range - grid.origin) / grid.cell), Vec3{}, last)
			b := linalg.clamp(linalg.floor((l.position_range.xyz + range - grid.origin) / grid.cell), Vec3{}, last)
			box := b - a + 1
			if shadowed {grid.rows += int(box.x) * int(box.y) * int(box.z)} else {reached += int(box.x) * int(box.y) * int(box.z)}
		}
		room := min(abi.LIGHT_LIST_WORDS * cells, min(cells, reached) + reached)
		grid.words = min(LIGHT_GRID_LIST_HEADERS + cells + room, LIGHT_GRID_WORDS_MAX)
		// One cell that holds every light is as far as it goes. The words of
		// the cells take at most half of those of the lists.
		if cells <= cell_limit && grid.rows <= LIGHT_GRID_ROWS_MAX && LIGHT_GRID_LIST_HEADERS + 2 * cells <= LIGHT_GRID_WORDS_MAX || cells == 1 {return}
		grid.cell *= 1.26
	}
}

// The passes that fill the grid: Count also writes the lists of the cells, so
// Fill, which only builds the tables of the lights that cast shadows, runs
// only for a grid with some.
light_grid_passes :: proc "contextless" (grid: Light_Grid) -> []Pipeline_Id {
	return LIGHT_GRID_PASSES[:] if grid.shadowed else LIGHT_GRID_PASSES[:2]
}
@(private = "file", rodata)
LIGHT_GRID_PASSES := [?]Pipeline_Id{.Light_Grid_Weights, .Light_Grid_Count, .Light_Grid_Fill}

// Fills the grid, after the lights and their tree reached the GPU.
@(private)
light_grid_record :: proc(r: ^Renderer, cmd: ^rhi.Command_List) {
	s := &r.scene
	if !s.light_grid_dirty {return}
	s.light_grid_dirty = false
	cells := s.light_grid.size.x * s.light_grid.size.y * s.light_grid.size.z
	if cells == 0 || s.light_grid_buffer == 0 || s.light_grid_lists == 0 {return}
	rhi.cmd_timestamp(cmd, "light grid")
	render_zone(r, "light grid")
	Params :: struct {origin: Vec3, cell: f32, size: [3]u32, cells, lights, rows, words: u32, margin: f32}
	params := Params{
		origin = s.light_grid.origin, cell = s.light_grid.cell, size = s.light_grid.size, cells = cells,
		lights = u32(len(s.lights)), rows = u32(s.light_grid.rows), words = u32(s.light_grid.words),
		margin = s.light_grid.cell * LIGHT_LIST_MARGIN,
	}
	for id in light_grid_passes(s.light_grid) {
		rhi.cmd_bind_pipeline(cmd, r.pipelines[id])
		set_params(cmd, &params)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS0, s.light_grid_buffer)
		rhi.cmd_bind_texture(cmd, SLOT_PASS1, s.light_grid_lists)
		#partial switch id {
		case .Light_Grid_Weights: rhi.cmd_dispatch(cmd, groups(params.lights, 64))
		case:                     rhi.cmd_dispatch(cmd, groups(cells, 64))
		}
	}
}

// The texture of the lists of the cells for the passes that read them
// (SLOT_LIGHT_LISTS): a dummy while there is no grid, whose size is then none.
@(private)
light_grid_lists :: proc(r: ^Renderer) -> rhi.Texture {
	s := &r.scene
	return s.light_grid_lists if s.light_grid.rows > 0 && s.light_grid_lists != 0 else r.dummy_uint
}

// What the lists of the cells hold, into the stats of the view (Gpu_Cull_Stats.lists).
@(private)
light_grid_stats_record :: proc(r: ^Renderer, cmd: ^rhi.Command_List) {
	s := &r.scene
	if s.light_grid.rows == 0 || s.light_grid_buffer == 0 {return}
	cells := int(s.light_grid.size.x * s.light_grid.size.y * s.light_grid.size.z)
	row := cells + LIGHT_GRID_WEIGHT_ROWS * len(s.lights) + 1
	rhi.cmd_copy_buffer(cmd, s.light_grid_buffer, u64(row * size_of([4]u32)), r.stats_buffer, u64(offset_of(Gpu_Cull_Stats, lists)), size_of(Light_List_Stats))
}

// Places the grid again when a light changed and makes its buffer; the frame
// fills it (light_grid_record).
@(private)
light_grid_update :: proc(r: ^Renderer) -> bool {
	s := &r.scene
	if s.light_grid_stale {
		s.light_grid = light_grid_place(s.lights[:], s.light_shadowless[:], r.settings.local_shadows, light_reach_cut(s.lights_scale))
		s.light_grid_stale = false
		s.light_grid_dirty = true
		s.light_grid_placed += 1
	}
	if s.light_grid.rows == 0 {return true}
	ok, recreated := ensure_buffer(r, &s.light_grid_buffer, u64(s.light_grid.rows * size_of([4]u32)), {.Storage}, "light grid")
	if recreated {s.light_grid_dirty = true}
	rows := u32(s.light_grid.words + LIGHT_GRID_LIST_WIDTH - 1) / LIGHT_GRID_LIST_WIDTH
	if s.light_grid_lists == 0 || s.light_grid_list_rows < rows {
		if s.light_grid_lists != 0 {rhi.texture_destroy(r.device, s.light_grid_lists)}
		s.light_grid_list_rows = min(rows + rows / 2, (LIGHT_GRID_WORDS_MAX + LIGHT_GRID_LIST_WIDTH - 1) / LIGHT_GRID_LIST_WIDTH)
		s.light_grid_lists = rhi.texture_create(r.device, {width = LIGHT_GRID_LIST_WIDTH, height = s.light_grid_list_rows, format = .R32_Uint, usage = {.Sampled, .Storage}, name = "light grid lists"})
		if s.light_grid_lists == 0 {s.light_grid_list_rows = 0}
		s.light_grid_dirty = true
	}
	if s.light_grid_lists == 0 {return false}
	// A light tree can list groups beyond the estimate. Give it the spare
	// words of the allocated texture before making pixels walk the tree.
	s.light_grid.words = min(int(s.light_grid_list_rows) * LIGHT_GRID_LIST_WIDTH, LIGHT_GRID_WORDS_MAX)
	return ok
}
