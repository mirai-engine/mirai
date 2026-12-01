package mirai_render

import "core:mem"
import "mirai:render/abi"
import "mirai:rhi"

// What the last view the last frame drew costs by mesh and by material: the
// copies and triangles of its draws, and the pixels they ended up owning. It is
// read back from what the cull and the raster of that view left, when it is
// asked for: no frame counts anything for it.
Cost_Row :: struct {
	copies:    u32, // of a slot of it, drawn
	triangles: u32, // of them
	pixels:    u32, // of the visibility target
}

// A row for each Mesh_Handle and each Material_Handle of the scene.
Cost :: struct {
	meshes:    []Cost_Row,
	materials: []Cost_Row,
}

// Waits for the GPU; between frames. The rows are of allocator. An error says
// what is missing.
renderer_cost :: proc(r: ^Renderer, allocator := context.allocator) -> (cost: Cost, problem: string) {
	s := &r.scene
	c := &s.cull
	t := &r.main.targets
	if r.view_count > 0 {t = &r.views[0].targets}
	draws := u32(len(s.draws.rows))
	if r.frame == 0 || t.visibility == 0 || c.copies == 0 || c.arguments == 0 || draws == 0 {return {}, "no frame drew the scene in the viewport"}
	memory: [6]mem.Allocator_Error
	copies, lists, arguments: []u8
	pixels: [][2]u32
	arguments, memory[0] = make([]u8, (abi.DRAWS_FIRST + 2 * draws * abi.DRAW_WORDS) * size_of(u32), r.allocator)
	defer delete(arguments, r.allocator)
	copies, memory[1] = make([]u8, rhi.buffer_size(r.device, c.copies), r.allocator)
	defer delete(copies, r.allocator)
	lists, memory[2] = make([]u8, rhi.buffer_size(r.device, c.lists), r.allocator)
	defer delete(lists, r.allocator)
	pixels, memory[3] = make([][2]u32, t.width * t.height, r.allocator)
	defer delete(pixels, r.allocator)
	cost.meshes, memory[4] = make([]Cost_Row, len(s.meshes), allocator)
	cost.materials, memory[5] = make([]Cost_Row, len(s.materials), allocator)
	if memory != {} {
		delete(cost.meshes, allocator)
		delete(cost.materials, allocator)
		return {}, "out of memory for the cost of a frame"
	}
	if !rhi.buffer_read(r.device, c.arguments, 0, arguments) || !rhi.buffer_read(r.device, c.copies, 0, copies) || !rhi.buffer_read(r.device, c.lists, 0, lists) || !rhi.texture_read(r.device, t.visibility, slice_bytes(pixels)) {
		delete(cost.meshes, allocator)
		delete(cost.materials, allocator)
		return {}, rhi.device_error(r.device)
	}
	words := ([^]u32)(raw_data(arguments))[:len(arguments) / 4]
	rows := ([^]Gpu_Copy)(raw_data(copies))[:len(copies) / size_of(Gpu_Copy)]
	listed := ([^]Gpu_Listed)(raw_data(lists))[:len(lists) / size_of(Gpu_Listed)]
	for phase in u32(0) ..< 2 {
		for count, class in s.class_draws {
			drawn := min(words[phase * CLASSES + u32(class)], count)
			for k in 0 ..< drawn {
				at := abi.DRAWS_FIRST + (c.first_draw[class] + phase * draws + k) * abi.DRAW_WORDS
				triangles, instances, first := words[at] / 3, words[at + 1], words[at + 4]
				for entry in listed[min(int(first), len(listed)):][:min(int(instances), len(listed) - min(int(first), len(listed)))] {
					if int(entry.copy) >= len(rows) {continue}
					cost_add(s, &cost, &rows[entry.copy], {1, triangles, 0})
				}
			}
		}
	}
	for pixel in pixels {
		if pixel[0] != 0 && int(pixel[0]) <= len(rows) {cost_add(s, &cost, &rows[pixel[0] - 1], {0, 0, 1})}
	}
	return cost, ""
}

@(private = "file")
cost_add :: proc(s: ^Scene_State, cost: ^Cost, copy: ^Gpu_Copy, row: Cost_Row) {
	add :: proc(rows: []Cost_Row, at: u32, row: Cost_Row) {
		if int(at) >= len(rows) {return}
		rows[at].copies += row.copies
		rows[at].triangles += row.triangles
		rows[at].pixels += row.pixels
	}
	instance := copy.instance & abi.COPY_INSTANCE
	mesh := GPU_NONE
	if int(instance) < len(s.instances) {
		mesh = s.instances[instance].meta.x & INSTANCE_MESH_MASK
	} else {
		group := (instance - u32(len(s.instances))) / BATCH_GROUP
		if group < s.batch.groups.count {
			if drawn := s.values.rows[s.batch.groups.first + group]; int(drawn) < len(s.batch.rows) {mesh = s.batch.rows[drawn].meta.x & INSTANCE_MESH_MASK}
		}
	}
	add(cost.meshes, mesh, row)
	add(cost.materials, copy.material, row)
}
