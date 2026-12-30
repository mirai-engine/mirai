package mirai_render

import "core:reflect"
import "core:slice"
import "core:strings"
import "mirai:rhi"
import "mirai:std/base"

// The pipelines the runs of a project bound, by what they are made of and not
// by any device: the stage, the tracer of its slot, the Surface program
// drawn with it and the constants of its variant, by name, and the stages of
// extensions by their Stage_Pipeline_Desc. renderer_init makes those of the
// list first, behind the loading screen; then asks the threads for the
// stages of extensions and the features left for later the list holds,
// ahead of the frames, and last for the generic pipelines (every constant
// off) of the stages the frames reach only through pipeline_of that no run
// bound: the costliest to compile, and never bound once the variants are
// made (pipeline_deferrable). Without a list it starts as it always did. A
// key that names what the shaders in use lack is skipped, and the list is
// text:
//
//	mirai pipeline keys 3
//	<day> <stage> <any|software|hardware> <program|-> [constant ...]
//
// day: the unix day a run last bound it; a key none bound for
// PIPELINE_KEY_DAYS goes when the list is written again.

PIPELINE_KEYS_HEADER :: "mirai pipeline keys 3"
PIPELINE_KEYS_MAX :: 1024        // keys of a list at most; past them, those bound longest ago go
PIPELINE_KEYS_BYTES :: 256 << 10 // of the text of a list at most
PIPELINE_KEY_NAME :: 96          // bytes of a stage, program or constant name at most
PIPELINE_KEY_DAYS :: 60          // days a key stays without a run that binds it

// A key of the text of a list, its names in the text.
@(private)
Pipeline_Key_Text :: struct {
	day:            i64,
	line:           string, // all of it after the day: what tells it from another
	stage, rays:    string,
	program:        string, // "-": none
	constants:      [rhi.MAX_SHADER_CONSTANTS]string,
	constant_count: int,
	extension:      Pipeline_Extension_Text, // of one whose stage is "extension"
}

// A pipeline of a stage of an extension (stage_pipeline), by the fields of
// its Stage_Pipeline_Desc: the line
//
//	<day> extension <Frame_Stage> <shader> <fragment|-> <program|-> <Blend_Mode> <targets> <0|1> <Cull_Mode> <0|1>
//
// targets: the bits of its Decal_Targets; the flags, whether it distorts and whether it writes depth.
@(private)
Pipeline_Extension_Text :: struct {
	frame_stage, shader, fragment, program, blend, cull: string,
	targets:    u8,
	distortion, depth: bool,
}

PIPELINE_KEY_EXTENSION :: "extension"
EXTENSION_KEYS :: 256 // stages of extensions a renderer keeps the key of, the first it is asked for

// A key of a list with what the shaders in use name by it.
@(private)
Pipeline_Key :: struct {
	id:        Pipeline_Id,
	rays:      Pipeline_Rays, // of its slot: Any for r.pipelines (pipeline_slot)
	program:   u32,           // 0: the stage itself
	constants: rhi.Shader_Constants,
}

@(private = "file")
PIPELINE_RAYS_NAMES :: [Pipeline_Rays]string{.Any = "any", .Software = "software", .Hardware = "hardware"}

@(private = "file")
pipeline_key_name_valid :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > PIPELINE_KEY_NAME {return false}
	for c in transmute([]u8)name {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_') {return false}
	}
	return true
}

// The keys of the text of a list, into out, their names in text: "" when it
// is one, else what is wrong with it, and out holds none of it.
@(private)
pipeline_keys_parse :: proc(text: string, out: ^[dynamic]Pipeline_Key_Text) -> (problem: string) {
	start := len(out)
	defer if problem != "" {base.truncate(out, start)}
	if len(text) > PIPELINE_KEYS_BYTES {return "the list of pipeline keys is larger than it can be"}
	rest := text
	header, _ := strings.split_lines_iterator(&rest)
	if strings.trim_right(header, "\r") != PIPELINE_KEYS_HEADER {return "the list of pipeline keys is not of this version (its first line is not " + PIPELINE_KEYS_HEADER + ")"}
	for line in strings.split_lines_iterator(&rest) {
		line := strings.trim_right(line, "\r")
		if line == "" {continue}
		if len(out) - start >= PIPELINE_KEYS_MAX {return "the list of pipeline keys holds more keys than it can"}
		key: Pipeline_Key_Text
		space := strings.index_byte(line, ' ')
		if space <= 0 || space > 8 {return "a pipeline key has no day"}
		for c in transmute([]u8)line[:space] {
			if c < '0' || c > '9' {return "a pipeline key has no day"}
			key.day = key.day * 10 + i64(c - '0')
		}
		key.line = line[space + 1:]
		fields: [3 + rhi.MAX_SHADER_CONSTANTS]string
		count := 0
		rest := key.line
		for field in strings.split_iterator(&rest, " ") {
			if count == len(fields) {return "a pipeline key has more fields than one can"}
			if field != "-" && !pipeline_key_name_valid(field) {return "a pipeline key names what cannot be a stage, tracer, program or constant"}
			fields[count] = field
			count += 1
		}
		if fields[0] == PIPELINE_KEY_EXTENSION {
			e := &key.extension
			if count != 10 {return "a pipeline key of an extension does not have its ten fields"}
			e.frame_stage, e.shader, e.fragment, e.program, e.blend, e.cull = fields[1], fields[2], fields[3], fields[4], fields[5], fields[8]
			targets := 0
			for c in transmute([]u8)fields[6] {
				if c < '0' || c > '9' || targets > 255 {return "a pipeline key of an extension has no decal targets"}
				targets = targets * 10 + int(c - '0')
			}
			if targets > 255 || fields[7] != "0" && fields[7] != "1" || fields[9] != "0" && fields[9] != "1" || e.frame_stage == "-" || e.shader == "-" || e.blend == "-" {return "a pipeline key of an extension names what cannot be one"}
			e.targets, e.distortion, e.depth = u8(targets), fields[7] == "1", fields[9] == "1"
			key.stage = PIPELINE_KEY_EXTENSION
			append(out, key)
			continue
		}
		if count < 3 {return "a pipeline key lacks its stage, tracer or program"}
		key.stage, key.rays, key.program = fields[0], fields[1], fields[2]
		key.constant_count = count - 3
		copy(key.constants[:], fields[3:count])
		rays := false
		names := PIPELINE_RAYS_NAMES
		for name in names {rays ||= key.rays == name}
		if !rays || key.stage == "-" {return "a pipeline key names a stage or tracer that cannot be one"}
		for name in key.constants[:key.constant_count] {if name == "-" {return "a pipeline key names a constant that cannot be one"}}
		append(out, key)
	}
	return ""
}

// What is wrong with the text of a list of pipeline keys; "" when it is one.
pipeline_keys_problem :: proc(text: string) -> string {
	parsed := make([dynamic]Pipeline_Key_Text, context.temp_allocator)
	return pipeline_keys_parse(text, &parsed)
}

// The code whose constants the variants of the base item of a stage are
// named by: the fragment stage of a graphics one, the shader of a compute one.
@(private = "file")
pipeline_key_code :: proc(r: ^Renderer, item: Pipeline_Make) -> ^rhi.Shader_Code {
	return &r.shader_codes[item.shaders[1]]
}

// The rays of the slot of an item (pipeline_slot): Any for one in r.pipelines.
@(private)
pipeline_item_rays :: proc(r: ^Renderer, item: Pipeline_Make) -> Pipeline_Rays {
	return .Any if item.target == &r.pipelines[item.id] else item.rays
}

// The item of list a key of a stage with the rays of its slot is made from:
// the stage without the constants of a variant.
@(private)
pipeline_key_item :: proc(r: ^Renderer, list: ^Pipeline_List, id: Pipeline_Id, rays: Pipeline_Rays) -> (Pipeline_Make, bool) {
	for item in list.items[:list.count] {
		if item.id == id && item.constants == {} && item.target != nil && pipeline_item_rays(r, item) == rays {return item, true}
	}
	return {}, false
}

// The keys of the texts of lists the shaders in use make, in allocator:
// listed false when no text is a list, and the renderer starts without one.
// A text that is no list counts as none, and the problem of the last says why.
// extensions: the stages of extensions of the keys, their names in texts.
@(private)
pipeline_keys_resolve :: proc(r: ^Renderer, texts: []string, allocator := context.allocator, extensions: ^[dynamic]Stage_Pipeline_Desc = nil) -> (keys: [dynamic]Pipeline_Key, listed: bool, problem: string) {
	keys = make([dynamic]Pipeline_Key, allocator)
	parsed := make([dynamic]Pipeline_Key_Text, context.temp_allocator)
	for text in texts {
		if text == "" {continue}
		if problem = pipeline_keys_parse(text, &parsed); problem == "" {listed = true}
	}
	if !listed {return}
	list: Pipeline_List
	pipelines_list(r, &list)
	resolve: for &text in parsed {
		if text.stage == PIPELINE_KEY_EXTENSION {
			e := text.extension
			stage, staged := reflect.enum_from_name(Frame_Stage, e.frame_stage)
			blend, blended := reflect.enum_from_name(rhi.Blend_Mode, e.blend)
			cull, culled := reflect.enum_from_name(rhi.Cull_Mode, e.cull)
			if extensions == nil || !staged || !blended || !culled {continue}
			desc := Stage_Pipeline_Desc{stage = stage, shader = e.shader, name = e.shader, blend = blend, cull = cull, targets = transmute(Decal_Targets)e.targets, distortion = e.distortion, depth = e.depth}
			if e.fragment != "-" {desc.fragment = e.fragment}
			if e.program != "-" {
				for program in renderer_programs(r) {
					if program.domain == .Surface && program.name == e.program {desc.program = program.id}
				}
				if desc.program == 0 {continue}
			}
			append(extensions, desc)
			continue
		}
		key: Pipeline_Key
		id, known := reflect.enum_from_name(Pipeline_Id, text.stage)
		if !known {continue}
		key.id = id
		names := PIPELINE_RAYS_NAMES
		for name, rays in names {if text.rays == name {key.rays = rays}}
		item := pipeline_key_item(r, &list, key.id, key.rays) or_continue
		code := pipeline_key_code(r, item)
		for name in text.constants[:text.constant_count] {
			at := -1
			for constant, index in code.constants {if constant == name {at = index}}
			if at < 0 || at >= rhi.MAX_SHADER_CONSTANTS {continue resolve}
			key.constants += {at}
		}
		if text.program != "-" {
			for program in renderer_programs(r) {
				if program.domain == .Surface && program.name == text.program {key.program = program.id}
			}
			if key.program == 0 || !item.graphics && key.id != .Vis_Shade {continue}
		}
		if !slice.contains(keys[:], key) {append(&keys, key)}
	}
	return
}

// Whether keys hold a stage or variant, by itself or as what a program is
// drawn for.
@(private)
pipeline_stage_listed :: proc(keys: []Pipeline_Key, id: Pipeline_Id, rays: Pipeline_Rays, constants: rhi.Shader_Constants) -> bool {
	for key in keys {if key.id == id && key.rays == rays && key.constants == constants {return true}}
	return false
}

// The stages frames reach through pipeline_of alone, which waits for one not
// made yet: with a list, renderer_init leaves their
// generic pipeline to the threads, behind what frames go without, unless a
// run bound it. A stage a pass binds straight from r.pipelines is made with
// the renderer.
@(private)
pipeline_deferrable :: proc "contextless" (id: Pipeline_Id) -> bool {
	#partial switch id {
	case .Translucent, .Translucent_Lit, .Direct_Samples, .Contact_Ao, .Contact, .Subsurface,
	     .Overlay_Alpha, .Overlay_Additive, .Overlay_Multiply, .Ground_Bake, .Ddgi_Trace, .Ddgi_Light:
		return true
	}
	return false
}

// Into builds, what keys hold that the stages of list do not make with
// the renderer: the variants of stages and the pipelines of programs, each
// with the stage it is drawn for (the frames take that stage to find the
// pipeline of the program). Not those of features left for later, which
// come with them. False without memory: what is in builds is listed
// (pipeline_unlisted).
@(private)
pipeline_keys_listed :: proc(r: ^Renderer, list: ^Pipeline_List, builds: ^[dynamic]Pipeline_Build, wanted: bit_set[Pipeline_Rays], keys: []Pipeline_Key) -> bool {
	info := rhi.device_info(r.device)
	for key in keys {
		if key.constants == {} && key.program == 0 || pipeline_later(r, key.id) {continue}
		item := pipeline_key_item(r, list, key.id, key.rays) or_continue
		if item.rays not_in wanted || !pipeline_possible(info, item) {continue}
		target := item.target if key.constants == {} else pipeline_slot(r, key.id, key.rays, key.constants)
		if target == nil {continue}
		graphics, compute := pipeline_desc(r, item, key.constants)
		if v := variant_of(r, target); (key.program == 0 || item.graphics) && v != nil && v.state == .None && target^ == 0 && !pipeline_asked(r, target) {
			if _, error := append(builds, Pipeline_Build{target, graphics, compute, pipeline_cost(graphics, compute)}); error != nil {return false}
			v.state = .Asked
		}
		if key.program == 0 {continue}
		entry, found := program_graphics_entry(r, target, key.program)
		code := program_stage(r, graphics.fragment if item.graphics else compute.shader, key.program, report = false)
		if entry == nil || found || code == nil {continue}
		entry^ = {target = target, program = key.program, code = code}
		if item.graphics {
			graphics.fragment, graphics.name = code, code.name
			graphics.vertex = program_vertex(r, graphics.vertex)
		} else {
			compute.shader, compute.name = code, code.name
		}
		build := Pipeline_Build{&entry.pipeline, graphics, compute, pipeline_cost(graphics, compute)}
		if _, error := append(builds, build); error != nil {
			entry^ = {}
			return false
		}
	}
	return true
}

// The key of the pipeline kept in target, a stage or a variant; false for
// one kept elsewhere.
@(private = "file")
pipeline_key_of :: proc(r: ^Renderer, target: ^rhi.Pipeline) -> (key: Pipeline_Key, ok: bool) {
	if at := uintptr(target) - uintptr(&r.pipelines); at < size_of(r.pipelines) {
		return {id = Pipeline_Id(int(min(Pipeline_Id)) + int(at / size_of(rhi.Pipeline)))}, true
	}
	if v := variant_of(r, target); v != nil {return {id = v.id, rays = v.rays, constants = v.constants}, true}
	return {}, false
}

// A key as a line of a list, less its day, into b; false when a name it
// takes cannot be one.
@(private = "file")
pipeline_key_write :: proc(r: ^Renderer, list: ^Pipeline_List, b: ^strings.Builder, key: Pipeline_Key) -> bool {
	item := pipeline_key_item(r, list, key.id, key.rays) or_return
	program := "-"
	if key.program != 0 {
		p := program_of_id(r, key.program)
		if p == nil || !pipeline_key_name_valid(p.name) {return false}
		program = p.name
	}
	names := PIPELINE_RAYS_NAMES
	strings.write_string(b, reflect.enum_string(key.id))
	strings.write_byte(b, ' ')
	strings.write_string(b, names[key.rays])
	strings.write_byte(b, ' ')
	strings.write_string(b, program)
	code := pipeline_key_code(r, item)
	for at in key.constants {
		if at >= len(code.constants) || !pipeline_key_name_valid(code.constants[at]) {return false}
		strings.write_byte(b, ' ')
		strings.write_string(b, code.constants[at])
	}
	return true
}

// The key of a stage of an extension, kept from when stage_pipeline first
// made its row in r.stage_pipelines: written while that row holds it.
@(private)
Extension_Key :: struct {
	row:            int, // in r.stage_pipelines
	key:            u64, // of the row
	stage:          Frame_Stage,
	blend:          rhi.Blend_Mode,
	cull:           rhi.Cull_Mode,
	targets:        Decal_Targets,
	distortion:     bool,
	depth:          bool,
	program:        u32,
	shader:         [PIPELINE_KEY_NAME]u8,
	fragment:       [PIPELINE_KEY_NAME]u8,
	shader_length:  u8,
	fragment_length: u8,
}

// Keeps the key of a stage of an extension whose row was made: not past
// EXTENSION_KEYS, nor one whose names cannot be those of a key.
@(private)
extension_key_keep :: proc(r: ^Renderer, row: ^Stage_Pipeline, desc: Stage_Pipeline_Desc) {
	if r.extension_key_count == EXTENSION_KEYS || !pipeline_key_name_valid(desc.shader) || desc.fragment != "" && !pipeline_key_name_valid(desc.fragment) {return}
	e := &r.extension_keys[r.extension_key_count]
	e^ = {row = int((uintptr(row) - uintptr(&r.stage_pipelines[0])) / size_of(Stage_Pipeline)), key = row.key, stage = desc.stage, blend = desc.blend, cull = desc.cull, targets = desc.targets,
		distortion = desc.distortion && desc.stage == .Blend, depth = desc.depth && desc.stage == .Blend, program = desc.program if desc.program != GPU_NONE else 0}
	e.shader_length = u8(copy(e.shader[:], desc.shader))
	e.fragment_length = u8(copy(e.fragment[:], desc.fragment))
	r.extension_key_count += 1
}

// A key of a stage of an extension as a line of a list, less its day, into
// b; false for one whose program is gone.
@(private = "file")
extension_key_write :: proc(r: ^Renderer, b: ^strings.Builder, e: ^Extension_Key) -> bool {
	program := "-"
	if e.program != 0 {
		p := program_of_id(r, e.program)
		if p == nil || !pipeline_key_name_valid(p.name) {return false}
		program = p.name
	}
	fragment := string(e.fragment[:e.fragment_length])
	strings.write_string(b, PIPELINE_KEY_EXTENSION)
	for field in ([]string{reflect.enum_string(e.stage), string(e.shader[:e.shader_length]), fragment if fragment != "" else "-", program, reflect.enum_string(e.blend)}) {
		strings.write_byte(b, ' ')
		strings.write_string(b, field)
	}
	strings.write_byte(b, ' ')
	strings.write_uint(b, uint(transmute(u8)e.targets))
	strings.write_string(b, " 1 " if e.distortion else " 0 ")
	strings.write_string(b, reflect.enum_string(e.cull))
	strings.write_string(b, " 1" if e.depth else " 0")
	return true
}

// The keys of the pipelines of r a list of the device bound, as lines less
// their day, in allocator.
@(private)
pipeline_keys_bound :: proc(r: ^Renderer, allocator := context.allocator) -> [dynamic]string {
	lines := make([dynamic]string, allocator)
	if r.device == nil || r.ui_only {return lines}
	list: Pipeline_List
	pipelines_list(r, &list)
	add :: proc(r: ^Renderer, list: ^Pipeline_List, lines: ^[dynamic]string, key: Pipeline_Key, pipeline: rhi.Pipeline) {
		if pipeline == 0 || rhi.pipeline_bound(r.device, pipeline) == {} {return}
		b := strings.builder_make(lines.allocator)
		if pipeline_key_write(r, list, &b, key) {append(lines, strings.to_string(b))} else {strings.builder_destroy(&b)}
	}
	for pipeline, id in r.pipelines {add(r, &list, &lines, {id = id}, pipeline)}
	for v in r.variants[:r.variant_count] {add(r, &list, &lines, {id = v.id, rays = v.rays, constants = v.constants}, v.pipeline)}
	for entry in r.program_graphics {
		if entry.target == nil || entry.pipeline == 0 {continue}
		key := pipeline_key_of(r, entry.target) or_continue
		key.program = entry.program
		add(r, &list, &lines, key, entry.pipeline)
	}
	for &e in r.extension_keys[:r.extension_key_count] {
		row := &r.stage_pipelines[e.row]
		if !row.asked || row.key != e.key || row.pipeline == 0 || rhi.pipeline_bound(r.device, row.pipeline) == {} {continue}
		b := strings.builder_make(lines.allocator)
		if extension_key_write(r, &b, &e) {append(&lines, strings.to_string(b))} else {strings.builder_destroy(&b)}
	}
	return lines
}

// The list of the keys of previous, a list or "", with those of the
// pipelines of r bound today: a key bound today takes today, the others keep
// their day, and those no run bound for PIPELINE_KEY_DAYS go. previous that
// is no list counts as none. In allocator; the keys sorted, so a list
// written again without news is the same text. today: unix days.
renderer_pipeline_keys :: proc(r: ^Renderer, previous: string, today: i64, allocator := context.allocator) -> string {
	days := make(map[string]i64, context.temp_allocator)
	parsed := make([dynamic]Pipeline_Key_Text, context.temp_allocator)
	if pipeline_keys_parse(previous, &parsed) == "" {
		for key in parsed {
			if today - key.day > PIPELINE_KEY_DAYS {continue}
			days[key.line] = max(days[key.line] or_else 0, min(key.day, today))
		}
	}
	if r != nil {for line in pipeline_keys_bound(r, context.temp_allocator) {days[line] = today}}
	Line :: struct {key: string, day: i64}
	lines := make([dynamic]Line, 0, len(days), context.temp_allocator)
	for key, day in days {append(&lines, Line{key, day})}
	// Past the most a list holds, those bound longest ago go.
	if len(lines) > PIPELINE_KEYS_MAX {
		slice.sort_by(lines[:], proc(a, b: Line) -> bool {return a.day > b.day || a.day == b.day && a.key < b.key})
		resize(&lines, PIPELINE_KEYS_MAX)
	}
	slice.sort_by(lines[:], proc(a, b: Line) -> bool {return a.key < b.key})
	b := strings.builder_make(allocator)
	strings.write_string(&b, PIPELINE_KEYS_HEADER)
	strings.write_byte(&b, '\n')
	for line in lines {
		strings.write_i64(&b, line.day)
		strings.write_byte(&b, ' ')
		strings.write_string(&b, line.key)
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}

// What a start with a list asks of the threads ahead of the frames
// (pipeline_keys_ahead): asked by create_pipelines once each pipeline of the
// start is taken, so those threads compile on the cores the last of the
// start leave, else by renderer_init after the start.
@(private)
Start_Ahead :: struct {
	extensions: []Stage_Pipeline_Desc,
	tracer:     Pipeline_Rays,    // the one the start makes (tracer_wanted), taken for settled while it ends
	later:      Render_Features,  // Renderer.later before it was asked
	asked:      bool,
}

// Asks what a start leaves to the threads, with the tracer it makes, before
// tracer_settle says which traces: the jobs of the other one, after a refusal,
// leave a feature waiting for none (pipeline_ahead_settle).
@(private)
pipeline_ahead_ask :: proc(r: ^Renderer, ahead: ^Start_Ahead) {
	if ahead.asked {return}
	ahead.asked, ahead.later = true, r.later
	r.hardware_rt = ahead.tracer == .Hardware
	pipeline_keys_ahead(r, ahead.extensions)
}

// Settles the tracer after a start (tracer_settle), with what it asked ahead
// of the threads left for later as it was, so the tracer lacks none of it;
// then asks it now when the start asked nothing, or again for the tracer
// settled when it is not the one it was asked for. False as tracer_settle.
@(private)
pipeline_ahead_settle :: proc(r: ^Renderer, ahead: ^Start_Ahead) -> bool {
	left := r.later
	if ahead.asked {r.later = ahead.later}
	hardware, made := tracer_settle(r, r.settings, retry = false)
	if ahead.asked {r.later = left}
	if !made {return false}
	r.hardware_rt = hardware
	if !ahead.asked {
		pipeline_keys_ahead(r, ahead.extensions)
		return true
	}
	if hardware == (ahead.tracer == .Hardware) {return true}
	r.later = ahead.later
	r.features_ready, r.features_tried, r.features_making, r.features_short = {}, {}, {}, {}
	pipeline_keys_ahead(r, nil)
	return true
}

// After the start, of the threads ahead of the frames: the stages of
// extensions of the list, and the features left for later its keys hold
// but those of tools (Previews, Debug), with the variants the runs bound of
// them (feature_ask).
@(private)
pipeline_keys_ahead :: proc(r: ^Renderer, extensions: []Stage_Pipeline_Desc) {
	for desc in extensions {stage_pipeline_of(r, desc, early = true)}
	features: Render_Features
	for key in r.pipeline_keys {
		if feature, optional := pipeline_feature(key.id); optional && feature != .Previews && feature != .Debug {features += {feature}}
	}
	for feature in features {
		if feature in r.later && feature not_in r.features_tried && r.pipeline_thread != nil {feature_ask(r, feature, early = true)}
	}
}
