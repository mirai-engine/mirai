package mirai_render

import "core:fmt"
import "core:strings"
import "core:testing"
import "mirai:rhi"

// A renderer of the embedded shaders on a device of nothing but its
// description, which traces rays by hardware: what a list of keys starts it
// with is listed without a GPU.
@(private = "file")
keys_renderer :: proc(t: ^testing.T) -> ^Renderer {
	r := new(Renderer)
	r.allocator = context.temp_allocator
	r.device = new(rhi.Device)
	rhi.device_info(r.device).features.ray_query = true
	_, problem := embedded_shaders_decode(&r.shader_codes, &r.embedded_programs, context.temp_allocator)
	testing.expect_value(t, problem, "")
	return r
}

@(private = "file")
keys_renderer_free :: proc(r: ^Renderer) {
	free(r.device)
	free(r)
}

// With a list, the start makes what the runs bound, the variants they hold
// with it, and leaves the generic stages the frames reach through
// pipeline_of alone to the threads, unless a run bound them; a stage a pass
// binds straight is made as before. Without a list, or with one that is no
// list, it starts as it always did; a key that names what the shaders lack
// is skipped.
@(test)
pipeline_keys_start_with_what_runs_bound_and_leave_generics_last :: proc(t: ^testing.T) {
	r := keys_renderer(t)
	defer keys_renderer_free(r)
	unlayered := r.shader_codes[.Direct_Samples_Hw_Comp].constants[DIRECT_SAMPLES_COMP_UNLAYERED]
	recorded := fmt.tprintf("%s\n20000 Direct_Samples hardware - %s\n", PIPELINE_KEYS_HEADER, unlayered)
	Case :: struct {
		name:              string,
		texts:             []string,
		built, deferred:   []Pipeline_Key, // targets among the builds and among those left for later
		not_built:         []Pipeline_Key,
	}
	translucent := Pipeline_Key{id = .Translucent}
	samples := Pipeline_Key{id = .Direct_Samples, rays = .Hardware}
	variant := Pipeline_Key{id = .Direct_Samples, rays = .Hardware, constants = {DIRECT_SAMPLES_COMP_UNLAYERED}}
	subsurface := Pipeline_Key{id = .Subsurface}
	cull := Pipeline_Key{id = .Cull}
	threads: Pipeline_Thread
	cases := []Case{
		{"no list", nil, {translucent, samples, subsurface, cull}, {}, {variant}},
		{"a list that is no list", {"mirai pipeline keys 0\n0 Subsurface any -\n"}, {translucent, samples, subsurface, cull}, {}, {variant}},
		{"the keys first, the generics no run bound last", {recorded}, {variant, cull}, {translucent, samples, subsurface}, {translucent, samples, subsurface}},
		{"a generic a run bound", {recorded, PIPELINE_KEYS_HEADER + "\n20000 Subsurface any -\n"}, {variant, subsurface, cull}, {translucent, samples}, {translucent, samples}},
		{"keys of what the shaders lack", {PIPELINE_KEYS_HEADER + "\n1 No_Such_Stage any -\n1 Direct_Samples hardware - no_such_constant\n1 Translucent any No_Such_Program\n1 Direct_Samples any -\n"},
		 {cull}, {translucent, samples, subsurface}, {translucent, samples, subsurface, variant}},
	}
	for c in cases {
		r.variants, r.variant_count, r.program_graphics, r.pipelines = {}, 0, {}, {}
		keys, listed, _ := pipeline_keys_resolve(r, c.texts, context.temp_allocator)
		start_keys: Maybe([]Pipeline_Key)
		if listed {start_keys = keys[:]}
		list: Pipeline_List
		builds := make([dynamic]Pipeline_Build, context.temp_allocator)
		deferred := make([dynamic]Pipeline_Build, context.temp_allocator)
		testing.expect(t, pipeline_builds(r, &list, &builds, {.Any, .Hardware}, true, nil, keys = start_keys, deferred = &deferred), c.name)
		has :: proc(r: ^Renderer, builds: []Pipeline_Build, key: Pipeline_Key) -> bool {
			target := pipeline_slot(r, key.id, key.rays, key.constants)
			for build in builds {if build.target == target {return true}}
			return false
		}
		for key in c.built {testing.expectf(t, has(r, builds[:], key), "%s: %v is made at the start", c.name, key)}
		for key in c.deferred {testing.expectf(t, has(r, deferred[:], key), "%s: %v is left for later", c.name, key)}
		for key in c.not_built {testing.expectf(t, !has(r, builds[:], key), "%s: %v is not made at the start", c.name, key)}
		if len(c.deferred) == 0 {testing.expectf(t, len(deferred) == 0, "%s: nothing is left for later", c.name)}
		for build in deferred {
			v := variant_of(r, build.target)
			testing.expectf(t, v == nil || v.state == .Asked, "%s: what is left for later counts as asked for", c.name)
		}
		// Those of the start made, the hardware tracer lacks none: what is
		// left for later is asked of the threads once it is settled.
		for build in builds {build.target^ = 1}
		r.pipeline_thread = &threads
		testing.expectf(t, tracer_missing(r, .Hardware) == "", "%s: the tracer lacks %s", c.name, tracer_missing(r, .Hardware))
		r.pipeline_thread = nil
	}
}

// A reload must invalidate the image drawn by a keyed specialization, even
// before its generic pipeline is installed. Pending jobs and the other tracer
// contribute nothing to that image.
@(test)
shader_reload_counts_keyed_variants_before_their_generics :: proc(t: ^testing.T) {
	r := keys_renderer(t)
	defer keys_renderer_free(r)
	r.hardware_rt = true
	keys := []Pipeline_Key{
		{id = .Subsurface, constants = {SUBSURFACE_COMP_COARSE}},
		{id = .Direct_Samples, rays = .Hardware, constants = {DIRECT_SAMPLES_COMP_UNLAYERED}},
	}
	list: Pipeline_List
	builds := make([dynamic]Pipeline_Build, context.temp_allocator)
	deferred := make([dynamic]Pipeline_Build, context.temp_allocator)
	if !testing.expect(t, pipeline_builds(r, &list, &builds, {.Any, .Hardware}, false, nil, keys = keys, deferred = &deferred)) {return}
	check :: proc(t: ^testing.T, r: ^Renderer, id: Shader_Id, active: bool) {
		codes := r.shader_codes
		codes[id].threadgroup[0] += 1
		scene, probes := shader_reload_changes(r, &codes)
		testing.expectf(t, scene == active && !probes, "%v active %v, scene %v, probes %v", id, active, scene, probes)
	}
	check(t, r, .Subsurface_Comp, false)
	for build in builds {build.target^ = 1}
	testing.expect_value(t, r.pipelines[.Subsurface], rhi.Pipeline(0))
	check(t, r, .Subsurface_Comp, true)
	check(t, r, .Contact_Ao_Hw_Comp, false)
	check(t, r, .Direct_Samples_Hw_Comp, true)
	r.hardware_rt = false
	check(t, r, .Direct_Samples_Hw_Comp, false)
	check(t, r, .Subsurface_Comp, true)
}

// A pass that takes a generic stage left to the threads waits for it, and one
// that falls back to it while its variant is made waits for the variant
// instead; who only looks waits for neither.
@(test)
pipeline_keys_a_pass_waits_for_a_generic_left_for_later :: proc(t: ^testing.T) {
	r := keys_renderer(t)
	defer keys_renderer_free(r)
	threads := new(Pipeline_Thread)
	defer free(threads)
	r.pipeline_thread = threads
	threads.jobs[0] = {owner = &r.pipelines[.Subsurface], state = .Made, made = 7}
	threads.busy = 1
	testing.expect_value(t, pipeline_of(r, .Subsurface, waits = false)^, 0)
	testing.expect_value(t, pipeline_of(r, .Subsurface)^, 7)
	testing.expect_value(t, threads.busy, 0)

	// The variant spares work; the generic it falls back to is not made.
	r.pipelines[.Subsurface] = 0
	spare := rhi.Shader_Constants{SUBSURFACE_COMP_COARSE}
	target := pipeline_slot(r, .Subsurface, .Any, spare)
	variant_of(r, target).state = .Asked
	threads.jobs[0] = {owner = &r.pipelines[.Subsurface], state = .Asked}
	threads.jobs[1] = {owner = target, state = .Made, made = 9}
	threads.busy = 2
	testing.expect_value(t, pipeline_of(r, .Subsurface, spare, spare, waits = false)^, 0)
	testing.expect_value(t, pipeline_of(r, .Subsurface, spare, spare), target)
	testing.expect_value(t, target^, 9)
	testing.expect_value(t, threads.busy, 1)

	// Who only looks at a traced generic left for later does not make the
	// frames wait for it.
	traced := pipeline_slot(r, .Contact_Ao, .Software)
	variant_of(r, traced).state = .Asked
	threads.jobs[2] = {owner = traced, state = .Asked}
	threads.busy = 2
	testing.expect_value(t, pipeline_of(r, .Contact_Ao, waits = false)^, 0)
	testing.expect_value(t, threads.jobs[2].needed, 0)
}

// What is wrong with a list is said, and none of it is taken: it is read
// from disk, from a game anyone can edit.
@(test)
pipeline_keys_reject_what_is_no_list :: proc(t: ^testing.T) {
	H :: PIPELINE_KEYS_HEADER + "\n"
	long := strings.repeat("a", PIPELINE_KEY_NAME + 1, context.temp_allocator)
	many := strings.builder_make(context.temp_allocator)
	strings.write_string(&many, H)
	for _ in 0 ..= PIPELINE_KEYS_MAX {strings.write_string(&many, "1 Cull any -\n")}
	Case :: struct {name, text: string, keys: int}
	cases := []Case{
		{"a list", H + "3 Cull any -\r\n\n4 Contact_Ao hardware - screen unlayered\n7 Translucent software Water_Surface\n", 3},
		{"an empty list", H, 0},
		{"nothing", "", -1},
		{"another version", "mirai pipeline keys 4\n1 Cull any -\n", -1},
		{"no day", H + "x Cull any -\n", -1},
		{"a signed day", H + "-1 Cull any -\n", -1},
		{"a day too long", H + "123456789 Cull any -\n", -1},
		{"no program", H + "1 Cull any\n", -1},
		{"two spaces", H + "1 Cull  any -\n", -1},
		{"an unknown tracer", H + "1 Cull both -\n", -1},
		{"a stage that cannot be one", H + "1 Cu/ll any -\n", -1},
		{"a name too long", strings.concatenate({H, "1 ", long, " any -\n"}, context.temp_allocator), -1},
		{"a constant that cannot be one", H + "1 Cull any - a.b\n", -1},
		{"more constants than a shader has", H + "1 Cull any - a b c d e f g h i j\n", -1},
		{"more keys than a list holds", strings.to_string(many), -1},
		{"bytes past the size of a list", strings.concatenate({H, strings.repeat("1 Cull any -\n", PIPELINE_KEYS_BYTES / 12, context.temp_allocator)}, context.temp_allocator), -1},
		{"a zero byte", H + "1 Cull\x00 any -\n", -1},
		{"stages of extensions", H + "2 extension Lit fog_light - - Opaque 0 0 None 0\n2 extension Blend particle_sprite particle_distort Water_Surface Additive 9 1 None 0\n", 2},
		{"an extension short of a field", H + "2 extension Lit fog_light - - Opaque 0 0\n", -1},
		{"an extension of too many targets", H + "2 extension Decal decal_box - - Premultiplied 256 0 None 0\n", -1},
		{"an extension that half distorts", H + "2 extension Blend p - - Additive 0 2 None 0\n", -1},
		{"an extension that half writes depth", H + "2 extension Blend p - - Additive 0 0 None 2\n", -1},
		{"an extension without a shader", H + "2 extension Lit - - - Opaque 0 0 None 0\n", -1},
	}
	for c in cases {
		out := make([dynamic]Pipeline_Key_Text, context.temp_allocator)
		append(&out, Pipeline_Key_Text{stage = "kept"})
		problem := pipeline_keys_parse(c.text, &out)
		if c.keys < 0 {
			testing.expectf(t, problem != "" && len(out) == 1, "%s: refused (%q), nothing taken", c.name, problem)
		} else {
			testing.expectf(t, problem == "" && len(out) == 1 + c.keys, "%s: %d keys (%q)", c.name, len(out) - 1, problem)
		}
	}
}

// A list written again takes the keys of the one before: a key bound keeps
// the latest day, one no run bound for PIPELINE_KEY_DAYS goes, the keys are
// sorted once each, and one that was no list is replaced.
@(test)
pipeline_keys_merge_and_expire :: proc(t: ^testing.T) {
	H :: PIPELINE_KEYS_HEADER + "\n"
	today := i64(20_000)
	Case :: struct {name, previous, written: string}
	cases := []Case{
		{"none before", "", H},
		{"sorted, once each, the latest day", H + "19990 Translucent hardware - unlayered\n19995 Cull any -\n19999 Cull any -\n",
		 H + "19999 Cull any -\n19990 Translucent hardware - unlayered\n"},
		{"one no run bound for long goes", fmt.tprintf("%s%d Cull any -\n%d Subsurface any -\n", H, today - PIPELINE_KEY_DAYS - 1, today - PIPELINE_KEY_DAYS), fmt.tprintf("%s%d Subsurface any -\n", H, today - PIPELINE_KEY_DAYS)},
		{"a day past today is today", H + "30000 Cull any -\n", H + "20000 Cull any -\n"},
		{"one that was no list", "mirai pipeline keys 0\n1 Cull any -\n", H},
		{"stages of extensions as any other", H + "19999 extension Lit fog_light - - Opaque 0 0 None 0\n19990 extension Lit fog_light - - Opaque 0 0 None 0\n", H + "19999 extension Lit fog_light - - Opaque 0 0 None 0\n"},
	}
	for c in cases {
		written := renderer_pipeline_keys(nil, c.previous, today, context.temp_allocator)
		testing.expectf(t, written == c.written, "%s: wrote %q", c.name, written)
		testing.expectf(t, renderer_pipeline_keys(nil, written, today, context.temp_allocator) == written, "%s: written again, the same", c.name)
	}
}

// The stages of extensions of a list are what stage_pipeline is asked for,
// field by field; one of a stage or blend the renderer does not know, or of
// a program the shaders lack, is skipped.
@(test)
pipeline_keys_resolve_stages_of_extensions :: proc(t: ^testing.T) {
	r := keys_renderer(t)
	defer keys_renderer_free(r)
	text := PIPELINE_KEYS_HEADER + "\n1 extension Lit fog_light - - Opaque 0 0 None 0\n1 extension Blend particle_sprite particle_distort - Additive 9 1 Back 1\n" +
		"1 extension Nowhere fog_light - - Opaque 0 0 None 0\n1 extension Lit fog_light - - Opaque 0 0 Sideways 0\n1 extension Lit fog_light - - Sideways 0 0 None 0\n1 extension Blend particle_sprite - No_Such_Program Alpha 0 0 None 0\n1 extension Unknown g - - Opaque 0 0 None 0\n"
	extensions := make([dynamic]Stage_Pipeline_Desc, context.temp_allocator)
	keys, listed, problem := pipeline_keys_resolve(r, {text}, context.temp_allocator, &extensions)
	testing.expect(t, listed && len(keys) == 0, problem)
	testing.expect_value(t, len(extensions), 2)
	if len(extensions) == 2 {
		testing.expect(t, extensions[0] == Stage_Pipeline_Desc{stage = .Lit, shader = "fog_light", name = "fog_light", blend = .Opaque})
		testing.expect(t, extensions[1] == Stage_Pipeline_Desc{stage = .Blend, shader = "particle_sprite", name = "particle_sprite", fragment = "particle_distort", blend = .Additive, cull = .Back, targets = {.Color, .Emission}, distortion = true, depth = true})
	}
}

// The faces a stage leaves out and the depth it writes reach its pipeline and tell it from the others, live and from a
// list.
@(test)
stage_pipelines_cull_and_write_depth_as_asked :: proc(t: ^testing.T) {
	r := keys_renderer(t)
	defer keys_renderer_free(r)
	threads := new(Pipeline_Thread)
	defer free(threads)
	r.pipeline_thread, r.pipelines_async, threads.kept_unhealthy = threads, true, true
	r.shader_assets.extensions = {r.shader_codes[.Ui_Vert], r.shader_codes[.Ui_Frag]}
	r.shader_assets.extensions[0].name, r.shader_assets.extensions[1].name = "shield.vert", "shield.frag"
	extensions := make([dynamic]Stage_Pipeline_Desc, context.temp_allocator)
	text := PIPELINE_KEYS_HEADER + "\n1 extension Blend shield - - Additive 0 0 None 0\n1 extension Blend shield - - Additive 0 0 Back 0\n1 extension Blend shield - - Additive 0 0 Front 0\n1 extension Blend shield - - Additive 0 0 None 1\n"
	pipeline_keys_resolve(r, {text}, context.temp_allocator, &extensions)
	if !testing.expect_value(t, len(extensions), 4) {return}
	for listed in ([2]bool{false, true}) {
		if listed {pipeline_keys_ahead(r, extensions[:])}
		for cull in rhi.Cull_Mode {stage_pipeline(r, {stage = .Blend, shader = "shield", name = "shield", blend = .Additive, cull = cull})}
		stage_pipeline(r, {stage = .Blend, shader = "shield", name = "shield", blend = .Additive, depth = true})
		if !testing.expect(t, threads.busy == 4 && r.extension_key_count == 4, "a pipeline of each, asked for once") {return}
		for i in 0 ..< 4 {testing.expect(t, threads.jobs[i].graphics.depth_write == (i == 3) && r.extension_keys[i].depth == (i == 3))}
		for cull, i in rhi.Cull_Mode {
			testing.expect_value(t, threads.jobs[i].graphics.cull, cull)
			testing.expect_value(t, r.extension_keys[i].cull, cull)
		}
		stage_pipelines_destroy(r)
		threads.jobs, threads.busy = {}, 0
	}
}

@(test)
pipeline_keys_replay_opaque_lit_attachments :: proc(t: ^testing.T) {
	r := keys_renderer(t)
	defer keys_renderer_free(r)
	threads := new(Pipeline_Thread)
	defer free(threads)
	r.pipeline_thread, r.pipelines_async, threads.kept_unhealthy = threads, true, true
	r.shader_assets.extensions = {r.shader_codes[.Ui_Vert], r.shader_codes[.Ui_Frag]}
	r.shader_assets.extensions[0].name = "particle_mesh.vert"
	p := Pass{r = r}
	s := Stage_Pass{stage = .Lit, pass = &p}
	for suffix, i in ([4]string{"", "_motion", "_normal", "_motion_normal"}) {
		p.motion, p.export_normal = i & 1 != 0, i & 2 != 0
		fragment := fmt.tprintf("particle_mesh%s", suffix)
		r.shader_assets.extensions[1].name = fmt.tprintf("%s.frag", fragment)
		pass_opaque_pipeline(&s, "particle_mesh")
		if !testing.expect_value(t, r.extension_key_count, 1) {return}
		key := r.extension_keys[0]
		kept := string(key.fragment[:key.fragment_length])
		testing.expect_value(t, kept, fragment)
		stage_pipelines_destroy(r)
		threads.jobs, threads.busy = {}, 0

		text := fmt.tprintf("%s\n1 extension Lit particle_mesh %s - Opaque 0 0 None 0\n",
		                    PIPELINE_KEYS_HEADER, kept)
		extensions := make([dynamic]Stage_Pipeline_Desc, context.temp_allocator)
		_, listed, problem := pipeline_keys_resolve(r, {text}, context.temp_allocator, &extensions)
		if !testing.expect(t, listed && len(extensions) == 1, problem) {return}
		pipeline_keys_ahead(r, extensions[:])
		if !testing.expect_value(t, threads.busy, 1) {return}
		job := &threads.jobs[0]
		testing.expect_value(t, job.owner, &r.stage_pipelines[key.row].pipeline)
		testing.expect_value(t, job.graphics.fragment, &r.shader_assets.extensions[1])
		testing.expect(t, job.graphics.depth_write && job.graphics.depth_format == .D32_Float)
		testing.expect_value(t, job.graphics.color_count, 1 + int(p.motion) + int(p.export_normal))
		if p.motion {testing.expect_value(t, job.graphics.color_formats[1], .RG16_Float)}
		if p.export_normal {
			testing.expect_value(t, job.graphics.color_formats[1 + int(p.motion)], .R32_Uint)
		}
		pass_opaque_pipeline(&s, "particle_mesh")
		testing.expect_value(t, threads.busy, 1)
		stage_pipelines_destroy(r)
		threads.jobs, threads.busy = {}, 0
	}
}

// What a frame goes without goes first, then what no frame needed, and the
// generic pipelines a list left for later after all of those.
@(test)
pipeline_keys_generics_left_for_later_go_last :: proc(t: ^testing.T) {
	ahead := Pipeline_Job{state = .Asked}
	last := Pipeline_Job{state = .Asked, last = true}
	needed := Pipeline_Job{state = .Asked, needed = 3, last = true}
	Case :: struct {name: string, jobs: []Pipeline_Job, next: int}
	cases := []Case{
		{"what no frame needed before a generic left for later", {last, ahead, last}, 1},
		{"a generic left for later a frame needs goes first", {ahead, last, needed}, 2},
		{"generics alone, the first", {last, last}, 0},
		{"none while another is in the driver", {last, Pipeline_Job{state = .Making}}, -1},
		{"none while another waits for memory", {Pipeline_Job{state = .Asked, needed = 0}, last}, 0},
		{"one beside another generic in the driver", {Pipeline_Job{state = .Making, last = true}, last}, 1},
	}
	for c in cases {testing.expectf(t, pipeline_job_next(c.jobs) == c.next, "%s: %d", c.name, pipeline_job_next(c.jobs))}
}

// What a start with a list asks ahead of the threads while its last compiles
// run (pipeline_ahead_ask) is of the tracer the start makes, before it is
// settled. Settled the same, nothing is asked again and the tracer lacks none
// of it; settled the other, the features are asked again for that one. A
// start that asked nothing during its compiles asks once it is settled.
@(test)
pipeline_keys_ahead_of_a_start_take_the_tracer_it_makes :: proc(t: ^testing.T) {
	r := keys_renderer(t)
	defer keys_renderer_free(r)
	r.hardware_rt_verified = true
	front := r.shader_codes[.Layer_Light_Hw_Comp].constants[LAYER_LIGHT_COMP_FRONT]
	text := fmt.tprintf("%s\n1 Layer_Light hardware - %s\n", PIPELINE_KEYS_HEADER, front)
	hardware_jobs :: proc(r: ^Renderer, threads: ^Pipeline_Thread) -> (count: int) {
		for job in threads.jobs {if job.state != .Free && job.featured && job.feature == .Glass && job.rays == .Hardware {count += 1}}
		return
	}
	Case :: struct {
		name:           string,
		assumed:        Pipeline_Rays, // the tracer the start makes
		during:         bool,          // its compiles were still running once each was taken
		during_jobs:    bool,          // jobs of rays traced by hardware asked then
	}
	cases := []Case{
		{"asked during the start for the hardware it makes", .Hardware, true, true},
		{"asked during the start for software, settled on hardware", .Software, true, false},
		{"the start ended before it asked", .Hardware, false, false},
	}
	for c in cases {
		r.variants, r.variant_count, r.program_graphics, r.pipelines = {}, 0, {}, {}
		r.later, r.hardware_rt = {.Glass}, false
		r.features_ready, r.features_tried, r.features_making, r.features_short = {}, {}, {}, {}
		threads := new(Pipeline_Thread)
		r.pipeline_thread = threads
		keys, listed, problem := pipeline_keys_resolve(r, {text}, context.temp_allocator)
		testing.expectf(t, listed, "%s: %s", c.name, problem)
		r.pipeline_keys = keys
		list: Pipeline_List
		builds := make([dynamic]Pipeline_Build, context.temp_allocator)
		deferred := make([dynamic]Pipeline_Build, context.temp_allocator)
		testing.expect(t, pipeline_builds(r, &list, &builds, {.Any, .Hardware}, true, nil, keys = keys[:], deferred = &deferred), c.name)
		for build in builds {build.target^ = 1}
		ahead := Start_Ahead{tracer = c.assumed}
		if c.during {pipeline_ahead_ask(r, &ahead)}
		testing.expectf(t, (hardware_jobs(r, threads) > 0) == c.during_jobs, "%s: %d jobs of hardware rays during the start", c.name, hardware_jobs(r, threads))
		asked := threads.busy
		testing.expectf(t, pipeline_ahead_settle(r, &ahead), "%s: settled: %s", c.name, r.error)
		testing.expectf(t, r.hardware_rt, "%s: rays traced by hardware", c.name)
		testing.expectf(t, .Glass not_in r.later && .Glass in r.features_making, "%s: glass asked ahead of the frames", c.name)
		testing.expectf(t, hardware_jobs(r, threads) > 0, "%s: its variant of hardware rays is asked", c.name)
		if c.during && c.assumed == .Hardware {testing.expectf(t, threads.busy == asked, "%s: asked once, %d then %d", c.name, asked, threads.busy)}
		r.pipeline_thread, r.pipeline_keys = nil, nil
		free(threads)
	}
}
