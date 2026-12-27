package mirai_render

import "core:strconv"
import "core:strings"
import "core:testing"
import "mirai:rhi"

@(test)
atmospheric_tints_are_unitless_and_leave_the_sun_alone :: proc(t: ^testing.T) {
	sun := Sun_Desc{enabled = true, color = 1, illuminance = 2000}
	e := Environment{sky = 100, sky_from = 50, sky_from_weight = 0.25, air = AIR_EARTH,
	                 sky_atmosphere = true, sky_from_atmosphere = true, sky_tint = 1}
	clear, tinted, painted: Gpu_Frame
	frame_sun_sky(&clear, sun, e, 0.125, 0, true, false)
	e.sky_tint, e.sky_from_tint = {0, 0.5, 2}, {2, 1, 0}
	frame_sun_sky(&tinted, sun, e, 0.125, 0, true, false)
	testing.expect_value(t, tinted.sky_color, Vec4{0, 0.5, 2, 0.125})
	testing.expect_value(t, tinted.sky_from, Vec4{2, 1, 0, 0.25})
	testing.expect_value(t, tinted.sun_color, clear.sun_color)
	e.sky_atmosphere, e.sky_from_atmosphere = false, false
	frame_sun_sky(&painted, sun, e, 0.125, 0, true, false)
	testing.expect_value(t, painted.sky_color.xyz, Vec3{12.5, 12.5, 12.5})
	testing.expect_value(t, painted.sky_from.xyz, Vec3{6.25, 6.25, 6.25})
}

@(test)
glass_points_and_probe_hits_read_light_lists_and_keep_shadow_rays :: proc(t: ^testing.T) {
	for id in ([]Shader_Id{.Glass_Points_Comp, .Glass_Points_Hw_Comp, .Ddgi_Light_Comp, .Ddgi_Light_Hw_Comp}) {
		code := &SHADERS[id]
		reads: bit_set[0 ..< rhi.MAX_BINDING_SLOTS; u64]
		for b in code.bindings {
			if b.kind != .Texture_Table {reads += {int(b.slot)}}
		}
		testing.expectf(t, SLOT_LIGHT_LISTS in reads, "%s reads the shadowless list", code.name)
		testing.expect(t, SLOT_LIGHT_TREE in reads && SLOT_LIGHTS in reads)
		testing.expect(t, SLOT_TLAS in reads || SLOT_TLAS_NODES in reads)
		testing.expect(t, SLOT_PROBES in reads)
		if id == .Glass_Points_Comp || id == .Glass_Points_Hw_Comp {
			testing.expectf(t, SLOT_LAYERS in reads && SLOT_PASS5 not_in reads,
				"%s reads the layers without the per-pixel sun atlas", code.name)
		}
		testing.expect(t, rhi.pipeline_bindings(code) <= rhi.MAX_PIPELINE_BINDINGS)
	}
}

@(test)
lighting_visibility_reads_the_scene_and_writes_requested_attributes :: proc(t: ^testing.T) {
	testing.expect(t, rhi.pipeline_bindings(&SHADERS[.Vis_Bin_Comp]) <= rhi.MAX_PIPELINE_BINDINGS)
	{
		id := Shader_Id.Vis_Shade_Comp
		code := &SHADERS[id]
		testing.expect(t, len(code.constants) <= rhi.MAX_SHADER_CONSTANTS)
		writes, reads: bit_set[0 ..< rhi.MAX_BINDING_SLOTS; u64]
		for b in code.bindings {
			#partial switch b.kind {
			case .Storage_Texture: writes += {int(b.slot)}
			case .Sampled_Texture: reads += {int(b.slot)}
			case .Accel: testing.expectf(t, false, "%s traces no rays", code.name)
			}
		}
		testing.expect(t, rhi.pipeline_bindings(code) <= rhi.MAX_PIPELINE_BINDINGS)
		// Vertex hooks add the moved stream.
		testing.expect(t, rhi.pipeline_bindings(code) + 1 <= rhi.MAX_PIPELINE_BINDINGS)
		testing.expectf(t, SLOT_PASS2 in writes && SLOT_TLAS_REFS in writes, "%s writes marks and scatter", code.name)
		testing.expect(t, SLOT_PASS5 in writes)
		testing.expect(t, SLOT_PASS9 in reads && SLOT_MOTION in writes && SLOT_BLAS_NODES in writes)
		testing.expectf(t, SLOT_DIRECT_BLOCKERS in reads && SLOT_GLASS_DEPTH in reads, "%s reads both contact pairs", code.name)
		testing.expectf(t, SLOT_PASS7 in reads && SLOT_PASS8 in reads, "%s reads light points and the sun atlas", code.name)
	}
}

// The cull leaves the class of the layers of a row between its program and the
// bits of its inputs (visible_program_word), and the bins read it per pixel.
@(test)
visible_program_word_keeps_its_fields_apart :: proc(t: ^testing.T) {
	source := string(#load("../shaders/include/visibility.slang"))
	number :: proc(t: ^testing.T, source, name: string) -> uint {
		at := strings.index(source, name)
		if !testing.expectf(t, at >= 0, "%s is gone", name) {return 0}
		rest := source[at + len(name):]
		end := strings.index_byte(rest, 'u')
		value, ok := strconv.parse_uint(rest[:max(end, 0)], 10)
		testing.expectf(t, ok, "%s: %q", name, rest[:max(end, 0)])
		return value
	}
	layers := number(t, source, "VISIBLE_LAYERS_SHIFT = ")
	tangents := number(t, source, "VISIBLE_TANGENTS = 1u << ")
	two_sided := number(t, source, "VISIBLE_TWO_SIDED = 1u << ")
	override := number(t, source, "VISIBLE_OVERRIDE_SHIFT = ")
	testing.expect(t, uint(1) << layers >= POINTS_PROGRAM_CAPACITY, "every program id fits under the class")
	testing.expect(t, layers + 2 <= tangents && tangents < two_sided && two_sided < override)
	// The CPU gives the row bins in the order of the classes: none, simple, full.
	for name, class in ([3]string{"NONE", "SIMPLE", "FULL"}) {
		define := strings.concatenate({"#define VISIBLE_LAYERS_", name, " "}, context.temp_allocator)
		testing.expect_value(t, number(t, source, define), uint(class))
	}
}

@(test)
visibility_rows_split_only_mixed_classes_without_programs :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	vertices, indices := edit_grid(2, 1)
	defer delete(vertices)
	defer delete(indices)
	mesh, ok := edit_add(r, vertices[:], indices[:], {1, 1})
	if !testing.expect(t, ok) {return}
	plain, unlit, coat := DEFAULT_MATERIAL, DEFAULT_MATERIAL, DEFAULT_MATERIAL
	stylized, leaf := DEFAULT_MATERIAL, DEFAULT_MATERIAL
	unlit.unlit, coat.coat.weight, stylized.stylized.enabled = true, 1, true
	leaf.diffuse_transmission.weight = 1
	if !testing.expect(t, materials_set(r, {plain, unlit, coat, stylized, leaf}), r.error) {return}
	Case :: struct {
		a, b: Material_Handle,
		count: u32,
		base: rhi.Shader_Constants,
		simple, full: bool,
	}
	mask := rhi.Shader_Constants{VIS_SHADE_COMP_UNLAYERED, VIS_SHADE_COMP_SIMPLE}
	for c in ([]Case{
		{1, 2, 0, {VIS_SHADE_COMP_UNLAYERED}, false, false},
		{3, 4, 0, {VIS_SHADE_COMP_SIMPLE}, false, false},
		{5, 5, 0, {}, false, false},
		{1, 3, 2, {VIS_SHADE_COMP_UNLAYERED}, true, false},
		{2, 5, 3, {VIS_SHADE_COMP_UNLAYERED}, false, true},
		{4, 5, 3, {VIS_SHADE_COMP_UNLAYERED}, true, true},
	}) {
		instances := []Instance_Desc{
			{object_id = 1, mesh = mesh, transform = 1, material = c.a},
			{object_id = 2, mesh = mesh, transform = 1, material = c.b},
		}
		if !testing.expect(t, scene_given(r, instances, nil, {}, {}), r.error) {return}
		scene_active_programs_update(&r.scene)
		p := Pass{r = r, surface_needs = surface_needs(&r.scene, nil)}
		modes := visibility_modes(&p)
		testing.expectf(t, modes.count == c.count, "rows %v, %v used %d bins", c.a, c.b, modes.count)
		testing.expect_value(t, visibility_flags(&p, &modes, 0, 0) & mask, c.base)
		if modes.count == 0 {continue}
		testing.expect_value(t, modes.layers[1] != {}, c.simple)
		testing.expect_value(t, modes.layers[2] != {}, c.full)
		if c.simple {
			flags := visibility_flags(&p, &modes, 1, 0)
			testing.expect(t, flags & mask == {VIS_SHADE_COMP_SIMPLE})
		}
		if c.full {testing.expect(t, visibility_flags(&p, &modes, 2, 0) & mask == {})}
	}

	// Coat and fuzz on the same override need only the full row dispatch.
	fuzzy := coat
	fuzzy.fuzz.weight = 1
	instances := []Instance_Desc{
		{object_id = 1, mesh = mesh, transform = 1, material = 1},
		{object_id = 2, mesh = mesh, transform = 1, material = 1},
	}
	instance_material_values_hold(r, &instances[1].material_values, 1, plain, fuzzy)
	if !testing.expect(t, scene_given(r, instances, nil, {}, {}), r.error) {return}
	r.points.programs = POINTS_PROGRAM_CAPACITY
	p := Pass{r = r, nested_count = 1, surface_needs = surface_needs(&r.scene, nil)}
	modes := visibility_modes(&p)
	testing.expect_value(t, modes.count, u32(POINTS_PROGRAM_CAPACITY + 2))
	testing.expect(t, modes.layers[POINTS_PROGRAM_CAPACITY] == {})
	testing.expect(t, modes.layers[POINTS_PROGRAM_CAPACITY + 1] == {.Coat, .Fuzz})
	testing.expect(t, visibility_flags(&p, &modes, POINTS_PROGRAM_CAPACITY + 1, 1) & mask == {})
}

// Shadowless lamps stay in the grid. GI, glass and extension nodes need
// ray structures independently of the transient direct sampling targets.
@(test)
lighting_allocates_only_for_active_consumers :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	if !testing.expect(t, pipelines_init(r), r.error) {return}
	_, plan := view_plan(r, 0, true)
	targets := Targets{full_width = 800, full_height = 600}
	p := Pass{r = r, t = &targets, plan = plan, draw = true}
	defer delete(r.scene.light_tree)
	defer delete(r.scene.translucent)
	leaf := Gpu_Light_Node{flags = GPU_LIGHT_NODE_LEAF | 1 << GPU_LIGHT_NODE_COUNT_SHIFT}
	append(&r.scene.light_tree, LIGHT_NODE_NONE, leaf)
	append(&r.scene.translucent, Translucent{additive = true, forward = true})
	r.scene.sun.enabled = true
	r.settings.contact_occlusion = true
	check :: proc(t: ^testing.T, p: ^Pass, points, rays: bool, loc := #caller_location) {
		key := transient_key(p)
		for target in ([]Transient_Target{.Direct_Samples, .Direct_Sun, .Direct_Points, .Direct_Blockers}) {
			active := points && (target != .Direct_Blockers || !p.r.hardware_rt)
			testing.expectf(t, (key.lives[target].first >= 0) == active, "%v backed", target, loc = loc)
		}
		testing.expect_value(t, frame_rays_needed(p.r, {camera = p.camera}), rays, loc = loc)
	}
	check(t, &p, false, false)
	r.settings.sun_shadows = true
	// Sun filtering stays in visibility shading for every perspective quality.
	for samples in ([3]u32{1, 7, 15}) {
		r.settings.direct_samples = samples
		check(t, &p, false, false)
	}
	p.camera.projection = .Orthographic
	check(t, &p, true, true)
	p.camera.projection = .Perspective
	r.settings.detail_rays = true
	check(t, &p, false, false)
	// The frame builds one ray scene even when this camera misses the leaves.
	defer delete(r.scene.writers)
	append(&r.scene.writers, Surface_Writer{needs = {.Layers, .Transmission}})
	check(t, &p, false, true)
	p.surface_needs = {.Layers, .Transmission}
	check(t, &p, true, true)
	r.hardware_rt = true
	check(t, &p, true, true)
	p.surface_needs = {}
	r.frame_layout.nested = true
	r.node_uses = {.Nested_Views}
	check(t, &p, true, true)
	r.node_uses = {}
	r.hardware_rt = false
	r.settings.detail_rays = false
	r.scene.sun.shadowless = true
	check(t, &p, false, false)
	r.scene.light_tree[0] = leaf
	check(t, &p, true, true)
	r.scene.light_tree[0] = LIGHT_NODE_NONE
	r.frame_layout.light_hooks = true
	check(t, &p, true, true)
	r.frame_layout.light_hooks = false
	r.node_uses = {.Ray_Scene}
	check(t, &p, false, true)
	r.node_uses = {}
	r.settings.gi_enabled, p.use_gi = true, true
	check(t, &p, false, true)
	testing.expect(t, transient_key(&p).lives[.Contact].first >= 0)
	r.settings.gi_enabled, p.use_gi = false, false
	r.scene.translucent[0].glass = true
	check(t, &p, false, true)
	r.scene.translucent[0].glass = false
	check(t, &p, false, false)
}

@(test)
visibility_bins_keep_only_their_own_layers_and_direct_samples :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.allocator = context.allocator
	r.programs = {loaded = true, programs = {
		{id = 1, domain = .Surface},
		{id = 2, domain = .Surface, standard = true},
		{id = 3, domain = .Surface, layers = {.Diffuse_Transmission}},
		{id = 4, domain = .Surface, standard = true},
	}}
	scene_init(r)
	defer scene_destroy(r)
	r.points.programs = 5
	for id in 1 ..< 5 {r.visibility_shading.stages.pipelines[id] = 1}
	vertices, indices := edit_grid(2, 1)
	defer delete(vertices)
	defer delete(indices)
	mesh, ok := edit_add(r, vertices[:], indices[:], {0, 1})
	if !testing.expect(t, ok) {return}
	plain, coat, leaf, extra := DEFAULT_MATERIAL, DEFAULT_MATERIAL, DEFAULT_MATERIAL, DEFAULT_MATERIAL
	plain.program_id, coat.program_id, leaf.program_id, extra.program_id = 1, 2, 3, 4
	coat.coat.weight = 1
	unused := plain
	unused.fuzz.weight = 1
	if !testing.expect(t, materials_set(r, {plain, coat, leaf, extra, unused}), r.error) {return}
	fuzzy := extra
	fuzzy.fuzz.weight = 1
	instances := []Instance_Desc{
		{object_id = 1, mesh = mesh, transform = 1},
		{object_id = 2, mesh = mesh, transform = 1, material = 3},
		{object_id = 3, mesh = mesh, transform = 1, material = 4},
	}
	instance_material_values_hold(r, &instances[2].material_values, 4, extra, fuzzy)
	if !testing.expect(t, scene_given(r, instances, nil, {enabled = true}, {}), r.error) {return}
	_, err := batch_set(r, 0, 0, {mesh = mesh, material = 2, tint = 1},
	                    {batch_instance({}, 1, {1, 1, 1})})
	if !testing.expect_value(t, err, "") {return}
	batches_build(r)
	scene_active_programs_update(&r.scene)
	r.settings.sun_shadows, r.settings.detail_rays = true, true
	targets := Targets{direct_points = 1}
	p := Pass{r = r, t = &targets, maps = true, direct_points = true, surface_needs = surface_needs(&r.scene, nil)}
	modes := visibility_modes(&p)
	testing.expect_value(t, modes.count, r.points.programs)
	testing.expect(t, modes.layers[4] == {.Fuzz})
	Case :: struct {id: u32, unlayered, simple: bool}
	for c in ([]Case{{0, true, false}, {1, true, true}, {2, false, true},
	                {3, false, true}, {4, false, false}}) {
		flags := visibility_flags(&p, &modes, c.id, 0)
		testing.expectf(t, (VIS_SHADE_COMP_UNLAYERED in flags) == c.unlayered &&
		                   (VIS_SHADE_COMP_SIMPLE in flags) == c.simple &&
		                   VIS_SHADE_COMP_DIRECTIONAL in flags,
		                "program %d has flags %v", c.id, flags)
	}
	testing.expect(t, VIS_SHADE_COMP_DIRECTIONAL not_in visibility_flags(&p, &modes, 1, 1))
	p.frame.shadowless_lights = 1
	modes = visibility_modes(&p)
	testing.expect(t, VIS_SHADE_COMP_LISTED in visibility_flags(&p, &modes, 1, 0))
	testing.expect(t, VIS_SHADE_COMP_LISTED in visibility_flags(&p, &modes, 3, 0))
	testing.expect(t, visibility_flags(&p, &modes, 3, 1) & {VIS_SHADE_COMP_LISTED, VIS_SHADE_COMP_DIRECTIONAL} ==
	                  {VIS_SHADE_COMP_LISTED}, "a nested view takes each light by itself, sampled ones included")
	p.camera.projection = .Orthographic
	testing.expect(t, visibility_modes(&p).unsampled == {})
	p.camera.projection = .Perspective
	r.frame_layout.light_hooks = true
	modes = visibility_modes(&p)
	testing.expect(t, modes.unsampled == {} && modes.classes == 2)
	// The directional class reads the bit as a sun without shadows.
	testing.expect_value(t, VIS_SHADE_COMP_UNSHADOWED in visibility_flags(&p, &modes, 3, 0, .None), !sun_maps_needed(r))
	testing.expect(t, VIS_SHADE_COMP_UNSHADOWED not_in visibility_flags(&p, &modes, 3, 0, .Each),
	               "a light of an extension may have any shape")
	r.frame_layout.light_hooks, p.maps = false, false
	testing.expect(t, visibility_modes(&p).unsampled == {})

	// A fading coat and an uncompiled leaf each reach the row shader.
	r.programs.programs[1].detail = 1
	modes = visibility_modes(&p)
	simple, full := r.points.programs, r.points.programs + 1
	mask := rhi.Shader_Constants{VIS_SHADE_COMP_UNLAYERED, VIS_SHADE_COMP_SIMPLE}
	testing.expect_value(t, modes.count, simple + 1)
	testing.expect(t, modes.layers[simple] == {.Coat} && program_bit_has(&modes.ready, 2))
	testing.expect(t, visibility_flags(&p, &modes, 0, 0) & mask == {VIS_SHADE_COMP_UNLAYERED})
	testing.expect(t, visibility_flags(&p, &modes, simple, 0) & mask == {VIS_SHADE_COMP_SIMPLE})
	r.visibility_shading.stages.pipelines[3] = 0
	modes = visibility_modes(&p)
	testing.expect_value(t, modes.count, full + 1)
	testing.expect(t, !program_bit_has(&modes.ready, 3))
	testing.expect(t, modes.layers[full] == {.Diffuse_Transmission})
	testing.expect(t, visibility_flags(&p, &modes, full, 0) & mask == {})
	testing.expect(t, visibility_flags(&p, &modes, 0, 0) & mask == {VIS_SHADE_COMP_UNLAYERED})
	// An override adds fuzz to a plain row while its program is pending.
	r.visibility_shading.stages.pipelines[4] = 0
	modes = visibility_modes(&p)
	testing.expect(t, modes.layers[full] == {.Diffuse_Transmission, .Fuzz})
	p.motion = true
	testing.expect_value(t, visibility_moved_capacity(&p), u32(MOVED_POSITION_WORDS / 6))
	r.scene.visible_moved, p.nested_count = 1, 1
	testing.expect(t, VIS_SHADE_COMP_SIMPLE not_in visibility_flags(&p, &modes, 1, 0))
	r.scene.visible_moved = 0
}

@(test)
visibility_light_shapes_are_independent_of_list_overflow :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	defer delete(r.scene.lights)
	defer delete(r.scene.light_tree)
	p := Pass{r = r}
	p.frame.shadowless_lights = 1
	r.scene.sun.enabled = true
	Case :: struct {count: int, cone, half_length: f32, projected, compact, shaped: bool}
	for c in ([]Case{
		{2, 0.7, 0, false, true, false},
		{78, GPU_LIGHT_POINT, 0, false, false, false},
		{78, 0.7, 0, false, false, false},
		{2, 0.7, 0, true, false, true},
		{78, GPU_LIGHT_POINT, 1, false, false, true},
		{78, GPU_LIGHT_RECT, 1, false, false, true},
	}) {
		resize(&r.scene.lights, c.count)
		for &l in r.scene.lights {
			l = {position_range = {0, 0, 0, 2}, direction_cone = {0, 0, 0, GPU_LIGHT_POINT}}
		}
		last := &r.scene.lights[c.count - 1]
		last.direction_cone.w, last.size.y = c.cone, c.half_length
		if c.projected {last.size.w = transmute(f32)GPU_LIGHT_TEXTURE}
		r.scene.light_grid = light_grid_place(r.scene.lights[:], shadows = false)
		p.frame.light_nodes = 2 * u32(c.count)
		lighting_test_trees(&r.scene.light_tree, 0, c.count)
		testing.expect_value(t, r.scene.light_grid.shaped, c.shaped)
		for maps in ([2]bool{false, true}) {
			r.settings.sun_shadows, p.maps, p.direct_points = maps, maps, maps
			modes := visibility_modes(&p)
			crowded := c.count > VISIBILITY_LIGHTS_FEW
			testing.expect_value(t, modes.classes, u32(len(Visibility_Lights) if crowded else 1))
			if crowded {
				testing.expect(t, visibility_binned(&p))
				each := visibility_flags(&p, &modes, 0, 0, .Each)
				walked := visibility_flags(&p, &modes, 0, 0, .Walked)
				none := visibility_flags(&p, &modes, 0, 0, .None)
				testing.expect(t, VIS_SHADE_COMP_LISTED in each && VIS_SHADE_COMP_DIRECTIONAL not_in each)
				testing.expect(t, VIS_SHADE_COMP_LISTED not_in walked && VIS_SHADE_COMP_DIRECTIONAL not_in walked)
				testing.expect(t, VIS_SHADE_COMP_DIRECTIONAL in none && VIS_SHADE_COMP_LISTED not_in none)
				testing.expect_value(t, VIS_SHADE_COMP_UNSHADOWED in each, !c.shaped)
				testing.expect_value(t, VIS_SHADE_COMP_UNSHADOWED in walked, !c.shaped)
				testing.expect_value(t, VIS_SHADE_COMP_UNSHADOWED in none, !maps)
				continue
			}
			flags := visibility_flags(&p, &modes, 0, 0)
			testing.expect_value(t, VIS_SHADE_COMP_LISTED in flags, true)
			testing.expect_value(t, VIS_SHADE_COMP_DIRECTIONAL in flags, c.compact)
			fast := !maps if c.compact else !c.shaped
			testing.expect_value(t, VIS_SHADE_COMP_UNSHADOWED in flags, fast)
			if maps {
				nested := visibility_flags(&p, &modes, 0, 1)
				testing.expect_value(t, VIS_SHADE_COMP_UNSHADOWED in nested, !c.shaped)
			}
		}
	}
}

// The roots of a tree of `shadowed` lights and of one of `alone` without
// shadows, with the nodes between them that lead from one to the other.
@(private = "file")
lighting_test_trees :: proc(nodes: ^[dynamic]Gpu_Light_Node, shadowed, alone: int) {
	clear(nodes)
	for count, tree in ([2]int{shadowed, alone}) {
		if count == 0 {
			if tree == 0 {append(nodes, LIGHT_NODE_NONE)}
			continue
		}
		root := u32(len(nodes))
		for i in 0 ..< count - 1 {
			append(nodes, Gpu_Light_Node{child = root + 2 * u32(i) + 2, flags = u32(count - i) << GPU_LIGHT_NODE_COUNT_SHIFT},
			       Gpu_Light_Node{flags = GPU_LIGHT_NODE_LEAF | 1 << GPU_LIGHT_NODE_COUNT_SHIFT})
		}
		append(nodes, Gpu_Light_Node{flags = GPU_LIGHT_NODE_LEAF | 1 << GPU_LIGHT_NODE_COUNT_SHIFT})
	}
}

// A shadowed light in view splits the tiles, so that only those it reaches
// leave the directional shader, and only a crowd of lights walks their tree.
@(test)
visibility_tiles_split_by_the_local_lights_they_take :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	defer delete(r.scene.light_tree)
	r.points.programs = 3
	r.scene.sun.enabled, r.settings.sun_shadows = true, true
	p := Pass{r = r, maps = true, direct_points = true}
	p.unjittered = 1
	mask := rhi.Shader_Constants{VIS_SHADE_COMP_DIRECTIONAL, VIS_SHADE_COMP_LISTED}
	none, each := rhi.Shader_Constants{VIS_SHADE_COMP_DIRECTIONAL}, rhi.Shader_Constants{VIS_SHADE_COMP_LISTED}
	Case :: struct {shadowed, alone: int, dynamic_lights, debug, classes: u32, sole: rhi.Shader_Constants}
	few :: VISIBILITY_LIGHTS_FEW
	for c in ([]Case{
		{1, 0, 0, 0, 2, {}},
		{few, few, 0, 0, 2, {}},
		{few + 1, 0, 0, 0, 3, {}},
		{1, few + 1, 0, 0, 3, {}},
		{1, 0, 1, 0, 1, each}, // Lights of the GPU may reach any tile.
		{few + 1, 0, 1, 0, 3, {}},
		{1, 0, 0, 1, 1, each}, // A debug view shows the points as they are.
		{few + 1, 0, 0, 1, 1, {}},
		{0, 1, 0, 0, 1, each},
		{0, few + 1, 0, 0, 3, {}},
	}) {
		lighting_test_trees(&r.scene.light_tree, c.shadowed, c.alone)
		p.frame.shadowless_lights = light_tree_shadowless(r.scene.light_tree[:])
		p.frame.light_nodes = u32(len(r.scene.light_tree))
		p.frame.dynamic_lights.x, p.frame.debug_view = c.dynamic_lights, c.debug
		testing.expect_value(t, p.frame.shadowless_lights != 0, c.alone != 0)
		modes := visibility_modes(&p)
		testing.expectf(t, modes.classes == c.classes, "%v split into %d classes", c, modes.classes)
		if modes.classes == 1 {
			testing.expectf(t, visibility_flags(&p, &modes, 0, 0) & mask == c.sole, "%v", c)
			continue
		}
		// The split needs the bins, and their buffers, even where one row shader draws every pixel.
		testing.expect_value(t, modes.count, 3)
		testing.expect(t, visibility_binned(&p))
		for view in u32(0) ..= 1 {
			testing.expect(t, visibility_flags(&p, &modes, 0, view, .None) & mask == none)
			testing.expect(t, visibility_flags(&p, &modes, 0, view, .Each) & mask == each)
			testing.expect(t, visibility_flags(&p, &modes, 0, view, .Walked) & mask == {})
		}
		// Only a light needs the shapes, only the sun its shadows.
		testing.expect(t, VIS_SHADE_COMP_UNSHADOWED not_in visibility_flags(&p, &modes, 0, 0, .None))
		testing.expect(t, VIS_SHADE_COMP_UNSHADOWED in visibility_flags(&p, &modes, 0, 0, .Each))
		// Normals before the points of the direct light light nothing.
		testing.expect_value(t, visibility_modes(&p, lighting = false).classes, 1)
	}
	// No shadowed light in view: one shader, as before any point is taken.
	lighting_test_trees(&r.scene.light_tree, 0, 0)
	p.frame = {}
	modes := visibility_modes(&p)
	testing.expect(t, modes.classes == 1 && modes.count == 0 && !visibility_binned(&p))
	testing.expect(t, visibility_flags(&p, &modes, 0, 0) & mask == none)
}

// One subsurface in a cinematic shot leaves every other bin its lit shader:
// the bins mark what does not scatter. Without bins the only shader does.
@(test)
visibility_only_scattering_bins_lose_the_lit_shader :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	p := Pass{r = r, surface_needs = {.Subsurface}}
	modes := Visibility_Modes{programs = 3, count = 5, classes = 1, lit = true}
	modes.layers[1], modes.layers[2] = {.Subsurface}, {.Coat}
	modes.layers[3], modes.layers[4] = {.Coat}, {.Fuzz, .Subsurface}
	lit :: proc(p: ^Pass, modes: ^Visibility_Modes, id: u32) -> bool {
		return VIS_SHADE_COMP_LIT in visibility_flags(p, modes, id, 0)
	}
	for id in u32(0) ..< 5 {testing.expect_value(t, lit(&p, &modes, id), id != 1 && id != 4)}
	// Outside a cinematic shot nothing spreads, whatever the materials hold.
	p.surface_needs = {}
	for id in u32(0) ..< 5 {testing.expect(t, lit(&p, &modes, id))}
	p.surface_needs, modes.count = {.Subsurface}, 0
	testing.expect(t, !lit(&p, &modes, 0))
	// A debug view and given light keep the full outputs in every bin.
	modes.count, modes.lit = 5, false
	for id in u32(0) ..< 5 {testing.expect(t, !lit(&p, &modes, id))}
	p.surface_needs = {}
	testing.expect(t, visibility_modes(&p).lit)
	p.frame.debug_view = 1
	testing.expect(t, !visibility_modes(&p).lit)
	p.frame.debug_view, p.frame.flags = 0, FRAME_FLAG_GI_GIVEN
	testing.expect(t, !visibility_modes(&p).lit)
	p.frame.flags, p.use_gi = 0, true
	testing.expect(t, !visibility_modes(&p).lit)
	p.gathered = true
	testing.expect(t, visibility_modes(&p).lit)
}

// Both reference stages trace even when the regular stages of the frame
// need no rays. A disabled view must not keep the ray structures live.
@(test)
reference_passes_request_rays_in_active_views :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	if !testing.expect(t, pipelines_init(r), r.error) {return}
	gi: Reference_Gi
	for which in ([3]Reference_Set{{.Lights}, {.Gi}, {.Lights, .Gi}}) {
		handle := reference_pipeline(r, which, &gi)
		if !testing.expect(t, handle != 0) {continue}
		testing.expect(t, renderer_main_pipeline(r, handle) && frame_rays_needed(r, {}))
		testing.expect(t, renderer_main_pipeline(r, 0) && !frame_rays_needed(r, {}))
		views := [2]Frame_View{{}, {texture = 1, pipeline = handle}}
		testing.expect(t, frame_rays_needed(r, {views = views[:]}))
		views[1].disabled = true
		testing.expect(t, !frame_rays_needed(r, {views = views[:]}))
	}
}

@(test)
simulation_declares_normals_only_for_compiled_readers :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.shader_assets.extensions = {
		{name = "emit.comp", bindings = {{slot = SLOT_PASS7, kind = .Sampled_Texture}}},
		{name = "emit_hw.comp", bindings = {{slot = SLOT_PASS8, kind = .Sampled_Texture}}},
		{name = "rough.comp", bindings = {{slot = SLOT_PASS8, kind = .Sampled_Texture}}},
	}
	testing.expect(t, !stage_compute_reads_normal(r, "emit", 8))
	r.hardware_rt = true
	testing.expect(t, stage_compute_reads_normal(r, "emit", 8))
	testing.expect(t, stage_compute_reads_normal(r, "rough", 8))
	testing.expect(t, !stage_compute_reads_normal(r, "emit", 10))
}
