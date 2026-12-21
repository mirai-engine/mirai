package mirai_render

import "core:fmt"
import "core:strings"
import "core:testing"
import "mirai:rhi"

@(private = "file")
Glass_Case :: struct {
	name:      string,
	passes:    []Render_Pass_Desc,
	layers:    int,
	materials: bool,
}

@(private = "file")
glass_cases :: proc() -> []Glass_Case {
	@(static, rodata) drawless := [?]Render_Pass_Desc{{stage = .Geometry}, {stage = .Direct}, {stage = .Composite}, {stage = .Resolve}, {stage = .Output}}
	@(static, rodata) lit := [?]Render_Pass_Desc{{stage = .Geometry}, {stage = .Direct}, {stage = .Composite}, {stage = .Lit}, {stage = .Resolve}, {stage = .Output}}
	@(static) cases: [7]Glass_Case
	cases = {
		{"full without glass", standard_pipeline_passes(.Full), 0, false},
		{"full, one layer", standard_pipeline_passes(.Full), 1, false},
		{"full, two layers with materials", standard_pipeline_passes(.Full), 2, true},
		{"light, one layer with materials", standard_pipeline_passes(.Light), 1, true},
		{"light, two layers", standard_pipeline_passes(.Light), 2, false},
		{"Lit without Transparency", lit[:], 2, true},
		{"no stage draws glass", drawless[:], 2, true},
	}
	return cases[:]
}

@(private = "file")
glass_pass :: proc(r: ^Renderer, t: ^Targets, plan: ^Render_Plan, c: Glass_Case) -> Pass {
	t^ = {full_width = 965, full_height = 603, resolved_width = 1440, resolved_height = 900, output_width = 1440, output_height = 900}
	t.glass_count, t.glass_materials = c.layers, c.materials
	return Pass{r = r, t = t, plan = plan, shade = true, use_gi = true}
}

// The glass layers a view drew take the heap of its transient targets for
// the passes that declare them: Glass from the Lit to the Transparency stage,
// the nearest depth as Water_Depth on to Output. A pipeline without a stage
// that draws glass backs none of it, though later stages may read Water_Depth.
@(test)
glass_layers_live_where_the_plan_declares_them :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.settings.contact_occlusion = true
	buffer: [512]u8
	descs := TRANSIENT_TARGETS
	for c in glass_cases() {
		plan: Render_Plan
		ok, error := plan_compile(&plan, {passes = c.passes}, buffer[:])
		if !testing.expect(t, ok, error) {continue}
		targets: Targets
		p := glass_pass(r, &targets, &plan, c)
		key := transient_key(&p)
		drawn := .Transparency in plan.stages
		for target in ([]Transient_Target{.Glass_Points, .Glass_Probes, .Composition}) {
			testing.expectf(t, (key.lives[target].first >= 0) == (drawn && c.layers > 0), "%s: %v", c.name, target)
		}
		for layer, k in GLASS_TARGETS {
			for target, i in layer {
				backed := drawn && k < c.layers && (i != 6 || c.materials)
				want := Lifetime{-1, -1}
				if backed {want = plan.lifetime[.Water_Depth] if target == .Glass_Depth else plan.lifetime[.Glass]}
				testing.expectf(t, key.lives[target] == want, "%s: %v lives %v, not %v", c.name, target, key.lives[target], want)
				resource := Render_Resource.Water_Depth if target == .Glass_Depth else .Glass
				testing.expectf(t, descs[target].resource == resource, "%v is of %v", target, descs[target].resource)
			}
		}
		testing.expect(t, key.lives[.Glass_Effect].first < 0, c.name)
		if !drawn || c.layers == 0 {continue}
		targets.glass_wet = true
		wet := transient_key(&p)
		testing.expect(t, wet.lives[.Glass_Effect] == plan.lifetime[.Glass_Points], c.name)
		destroy_glass_targets(r, &targets)
		testing.expect(t, transient_key(&p).lives[.Glass_Effect].first < 0, c.name)
		// What lives before the glass or after it shares its bytes; Water_Depth meets the post effects.
		for other in ([]Transient_Target{.Visibility, .Direct_Samples, .Direct_Points, .Contact, .Post_Hdr}) {
			if key.lives[other].first < 0 {continue}
			testing.expectf(t, !overlap(key.lives[.Glass_Albedo], key.lives[other]), "%s: the glass overlaps %v", c.name, other)
		}
		testing.expect(t, key.lives[.Glass_Depth].last == plan.output, c.name)
	}
}

@(test)
forward_coverage_keeps_the_heap_when_the_draw_leaves_sight :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	buffer: [512]u8
	plan: Render_Plan
	ok, error := plan_compile(&plan, {passes = standard_pipeline_passes(.Full)}, buffer[:])
	if !testing.expect(t, ok, error) {return}
	targets: Targets
	p := glass_pass(r, &targets, &plan, {})
	testing.expect(t, transient_key(&p).lives[.Composition].first < 0)
	p.draw_forward = true
	key := transient_key(&p)
	testing.expect(t, key.lives[.Composition].first >= 0 && key.lives[.Glass_Depth].first < 0)
	targets.composition, p.draw_forward = 1, false
	testing.expect(t, transient_key(&p) == key)
	targets.composition = 0
	plan.custom_uses += {.Composition}
	testing.expect(t, transient_key(&p) == key)
}

@(test)
contact_keeps_the_heap_when_the_last_layer_leaves_sight :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.settings.contact_occlusion = true
	buffer: [512]u8
	plan: Render_Plan
	ok, error := plan_compile(&plan, {passes = standard_pipeline_passes(.Full)}, buffer[:])
	if !testing.expect(t, ok, error) {return}
	for needs in ([2]Gbuffer_Needs{{.Layers, .Coat_Only}, {.Transmission}}) {
		targets: Targets
		p := glass_pass(r, &targets, &plan, {})
		cold := transient_key(&p)
		testing.expect(t, cold.lives[.Contact_Back].first < 0)
		p.gbuffer = needs
		warm := transient_key(&p)
		testing.expect(t, warm.lives[.Contact_Back].first >= 0)
		targets.contact_back, p.gbuffer = 1, {}
		testing.expect(t, !pass_lets_through(&p) && transient_key(&p) == warm)
		p.use_gi = false
		testing.expect(t, transient_key(&p).lives[.Contact_Back].first < 0)
		p.use_gi = true
		release_layer_targets(r, &targets)
		testing.expect(t, transient_key(&p) == cold)
	}
}

// Placed by lifetime, two targets live at once never share a byte, every
// offset keeps its alignment and the heap holds no more than all of them.
// With glass the heap of a view at 67% of 1440x900 holds less than the heap
// without it and the dedicated layers did, with or without an HDR effect.
@(test)
transient_placement_shares_only_disjoint_lifetimes :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.settings.contact_occlusion, r.settings.direct_half_resolution = true, true
	buffer: [512]u8
	ALIGN :: u64(64 << 10)
	bytes_of :: proc(key: Transient_Key) -> (length, alignment: [Transient_Target]u64) {
		points := [2]u64{u64(key.width + key.scale - 1) / u64(key.scale), u64(key.height + key.scale - 1) / u64(key.scale)}
		for desc, target in TRANSIENT_TARGETS {
			if key.lives[target].first < 0 {continue}
			pixels: u64
			switch desc.extent {
			case .Scene:    pixels = u64(key.width) * u64(key.height)
			case .Points:   pixels = points.x * points.y
			case .Half, .Probe_Pair:
				pixels = (u64(key.width + 1) / 2) * (u64(key.height + 1) / 2)
				if desc.extent == .Probe_Pair {pixels *= 2}
			case .Resolved: pixels = u64(key.resolved_width) * u64(key.resolved_height)
			case .Output:   pixels = u64(key.output_width) * u64(key.output_height)
			}
			length[target], alignment[target] = (pixels * u64(rhi.format_size(desc.format)) + ALIGN - 1) / ALIGN * ALIGN, ALIGN
		}
		return
	}
	descs := TRANSIENT_TARGETS
	report: strings.Builder
	strings.builder_init(&report, context.temp_allocator)
	for post in ([2]bool{false, true}) do for c in glass_cases() {
		// An effect before the tonemap: two images at the resolved size in Output.
		r.postprocesses.count = 1 if post else 0
		r.postprocesses.entries[0] = {enabled = true, program = 1}
		plan: Render_Plan
		ok, error := plan_compile(&plan, {passes = c.passes}, buffer[:])
		if !testing.expect(t, ok, error) {continue}
		targets: Targets
		p := glass_pass(r, &targets, &plan, c)
		p.decals = true
		key := transient_key(&p)
		length, alignment := bytes_of(key)
		offsets, size := transient_place(key.lives, length, alignment)
		total, glass: u64
		for target in Transient_Target {
			if length[target] == 0 {continue}
			total += length[target]
			if descs[target].resource == .Glass || target == .Glass_Depth {glass += length[target]}
			testing.expectf(t, offsets[target] % ALIGN == 0 && offsets[target] + length[target] <= size, "%s: %v at %d", c.name, target, offsets[target])
			for other in Transient_Target {
				if other == target || length[other] == 0 || !overlap(key.lives[target], key.lives[other]) {continue}
				apart := offsets[target] + length[target] <= offsets[other] || offsets[other] + length[other] <= offsets[target]
				testing.expectf(t, apart, "%s: %v and %v are live at once and share bytes", c.name, target, other)
			}
		}
		testing.expectf(t, size <= total && (total == 0) == (size == 0), "%s: a heap of %d for %d", c.name, size, total)
		if glass == 0 {continue}
		// The same view with its layers as targets of their own.
		without := key
		for layer in GLASS_TARGETS {for each in layer {without.lives[each] = {-1, -1}}}
		l, a := bytes_of(without)
		_, before := transient_place(without.lives, l, a)
		testing.expectf(t, size < before + glass, "%s: %d bytes in the heap, %d before", c.name, size, before + glass)
		fmt.sbprintf(&report, "\n  %s%s: %.1f MiB in place of %.1f MiB", c.name, ", HDR effect" if post else "", f64(size) / (1 << 20), f64(before + glass) / (1 << 20))
	}
	// Disjoint lives share an offset; one alignment of 0 stands for 1.
	lives: [Transient_Target]Lifetime
	length, alignment: [Transient_Target]u64
	for &life in lives {life = {-1, -1}}
	lives[.Visibility], lives[.Glass_Albedo], lives[.Glass_Normal] = {0, 0}, {1, 2}, {2, 3}
	length[.Visibility], length[.Glass_Albedo], length[.Glass_Normal] = 300, 100, 10
	alignment[.Visibility], alignment[.Glass_Albedo] = 256, 256
	offsets, size := transient_place(lives, length, alignment)
	testing.expect_value(t, offsets[.Glass_Albedo], u64(0))
	testing.expect_value(t, offsets[.Glass_Normal], u64(100))
	testing.expect_value(t, size, u64(300))
	fmt.printfln("transient targets at 965x603 with decals and contact:%s", strings.to_string(report))
}

// A view finds the heap of its key among those of other views and takes its
// glass layers from it, every frame; without a free heap it says so and holds none.
@(test)
transient_heaps_are_shared_by_key_and_refused_past_capacity :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	buffer: [512]u8
	plan: Render_Plan
	ok, error := plan_compile(&plan, {passes = standard_pipeline_passes(.Full)}, buffer[:])
	if !testing.expect(t, ok, error) {return}
	targets: Targets
	p := glass_pass(r, &targets, &plan, {layers = 2, materials = true})
	key := transient_key(&p)
	for &entry, i in r.transients {
		entry.heap, entry.users, entry.key = rhi.Heap(i + 1), 1, key
		entry.key.width += u32(i + 1)
	}
	testing.expect(t, !transient_targets(&p))
	testing.expectf(t, strings.contains(r.error, "heaps the views share are in use"), "the error says %q", r.error)
	testing.expect_value(t, targets.transient, 0)
	testing.expect(t, targets.glass[0].albedo == 0 && targets.glass[1].layers == 0)

	shared := &r.transients[3]
	shared.key = key
	for &texture, target in shared.textures {texture = rhi.Texture(100 + int(target))}
	r.error = ""
	testing.expect(t, transient_targets(&p), r.error)
	testing.expect_value(t, targets.transient, 4)
	testing.expect_value(t, shared.users, 2)
	for layer, k in GLASS_TARGETS {
		for target in layer {testing.expect_value(t, transient_slot(&targets, target)^, rhi.Texture(100 + int(target)))}
		testing.expect_value(t, targets.glass[k].albedo, shared.textures[layer[0]])
		testing.expect_value(t, targets.glass[k].layers, shared.textures[layer[6]])
	}
	// The layers went with a change of settings; the heap that holds them gives them back.
	targets.glass = {}
	testing.expect(t, transient_targets(&p), r.error)
	testing.expect_value(t, shared.users, 2)
	testing.expect_value(t, targets.glass[0].depth, shared.textures[.Glass_Depth])
}

// Each glass target is checked as the resource the stage contracts name: a
// stage that does not declare Glass reaches no layer, and Water_Depth, the
// nearest depth, is read on to Output.
@(test)
glass_layer_accesses_are_checked_against_the_stage_contracts :: proc(t: ^testing.T) {
	when !USES_CHECKED {return}
	r := new(Renderer)
	defer free(r)
	cmd := new(rhi.Command_List)
	defer free(cmd)
	p := Pass{r = r, cmd = cmd, view = &r.main, t = &r.main.targets, previous = 1}
	albedo, near, far := rhi.Texture(11), rhi.Texture(12), rhi.Texture(13)
	p.t.glass[0].albedo, p.t.glass[0].depth, p.t.glass[1].depth = albedo, near, far
	Case :: struct {stage: Render_Stage, texture: rhi.Texture, write, valid: bool}
	for c in ([]Case{
		{.Lit, albedo, true, true}, {.Transparency, albedo, false, true}, {.Transparency, far, true, true},
		{.Resolve, albedo, false, false}, {.Output, far, false, false}, {.Composite, near, false, false},
		{.Resolve, near, false, true}, {.Output, near, false, true}, {.Output, near, true, false},
	}) {
		stage := Plan_Pass{stage = c.stage}
		testing.expect(t, stage_contract(c.stage, &stage))
		r.error = ""
		uses_check_begin(&p)
		r.use_log.entries[0], r.use_log.count = {texture = c.texture, write = c.write}, 1
		testing.expectf(t, uses_check_end(&p, &stage) == c.valid, "%v %s %d: %s", c.stage, "writes" if c.write else "reads", c.texture, r.error)
		testing.expect_value(t, r.error == "", c.valid)
	}
}
