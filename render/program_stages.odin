package mirai_render

import "core:fmt"
import "core:strings"
import "mirai:asset"
import "mirai:render/abi"
import "mirai:rhi"

// The raster stages of Surface programs (`//! per surface program`): a stage
// of the engine compiled for one program, <stem>__<program>[_<variant>],
// draws the materials of that program, and the stage itself those without
// one. The pipeline of a program is that of the stage with the fragment stage
// of the program, made with the renderer for every program of its shaders
// (programs_listed). One whose stages changed since (an edit in the editor)
// is asked for ahead of time when the program first gets rows in the scene
// (programs_ask), or when a draw first needs it (pipeline_thread.odin); until
// it is made, the stage itself draws those materials as their rows. The
// resolve of the visibility target draws the pixels of one program
// (resolve_programs_draw); a draw of the clusters of an instance, the clusters
// of the materials of one program (instance_programs_draw).

PROGRAM_GRAPHICS_CAPACITY :: 4096 // pipelines of raster stages of programs at once, a power of two: past them a program draws as its rows
PROGRAM_MISSES :: 32 // programs drawn as what their stages were not compiled for, kept until the shaders are loaded again

// A Surface program a draw needed a stage of that the shaders in use do not
// have: it was not compiled for what the draw shows it as (abi.Program_Use).
// The draw takes the stage without the program, as before its pipeline is
// made, and Stats.problem says how to have it.
Program_Miss :: struct {program:u32,uses:abi.Program_Uses}

// What frames drew Surface programs as without their stages since the shaders
// were loaded: the editor generates those of its previews then.
renderer_programs_missing :: proc(r: ^Renderer) -> []Program_Miss {return r.program_misses[:r.program_miss_count]}

// A stage of a program the shaders in use lack: what it is for is kept, once,
// with the problem of the frame.
@(private)
program_missing :: proc(r: ^Renderer, stage: string, program: u32) {
	renderer_programs(r)
	uses: abi.Program_Uses
	for each in r.programs.surface_stages {if each.name == stage {uses = each.uses}}
	p := program_of_id(r, program)
	if uses == {} || p == nil {return}
	// Compiled for what it is drawn as, the program lacks the stage that
	// writes the layers of materials, which a generation leaves out while no
	// material of the project has any (shaders.Options.unlayered).
	dot := strings.index_byte(stage, '.')
	layers := dot > 0 && strings.has_suffix(stage[:dot], "_layers")
	if p.uses & uses != {} && !layers {return}
	for miss in r.program_misses[:r.program_miss_count] {if miss.program == program && miss.uses == uses {return}}
	if r.program_miss_count < PROGRAM_MISSES {
		r.program_misses[r.program_miss_count] = {program, uses}
		r.program_miss_count += 1
	}
	if p.uses & uses != {} {
		r.program_problem = fmt.bprintf(r.program_problem_buffer[:], "the program %s draws a material with layers, which no material of the project had when its shaders were generated: its stage %s was not compiled, and it draws as its material until they are generated again", p.name, stage)
		return
	}
	names := abi.PROGRAM_USE_NAMES
	first: abi.Program_Use
	listed := strings.builder_from_bytes(r.program_problem_names[:])
	for use in uses {
		if strings.builder_len(listed) == 0 {first = use} else {strings.write_string(&listed, " or ")}
		strings.write_string(&listed, names[use])
	}
	r.program_problem = fmt.bprintf(r.program_problem_buffer[:], "the program %s is drawn as %s, which no asset of the project draws it as: its stage %s was not compiled, and it draws as its material until it is. Declare `//! use %s` in its source (%s), or give it a material that draws it so", p.name, strings.to_string(listed), stage, names[first], p.source)
}

// The shaders were loaded again: what they lack is looked for anew.
@(private)
program_misses_clear :: proc(r: ^Renderer) {
	r.program_miss_count, r.program_problem = 0, ""
}

@(private)
Program_Graphics :: struct {
	target:   ^rhi.Pipeline, // where the renderer keeps the pipeline of the stage itself; nil: a free entry
	program:  u32,
	pipeline: rhi.Pipeline, // 0: not made yet, or the shaders in use have no stage of the program
	code:     ^rhi.Shader_Code, // the fragment stage of the program it is made with
}

// The entry of a stage and a program in the open table, or the free one
// where it goes; nil when the table is full.
@(private)
program_graphics_entry :: proc(r: ^Renderer, target: ^rhi.Pipeline, program: u32) -> (entry: ^Program_Graphics, found: bool) {
	at := (u64(uintptr(target)) >> 3 ~ u64(program) * 0x9E3779B97F4A7C15) * 0xFF51AFD7ED558CCD >> 32
	for _ in 0 ..< PROGRAM_GRAPHICS_CAPACITY {
		entry = &r.program_graphics[at & (PROGRAM_GRAPHICS_CAPACITY - 1)]
		if entry.target == target && entry.program == program {return entry, true}
		if entry.target == nil {return entry, false}
		at += 1
	}
	return nil, false
}

// The pipeline that draws the materials of a Surface program for the stage
// whose pipeline is target^; target^ until it is made, or while the shaders
// in use have no stage of that program. now: a draw that is read back at once
// (a thumbnail) waits for it. early: asked ahead of time, before a draw needs
// it. spare: the draw takes another pipeline of the program without it, which
// shows the same (program_spared). A draw that is neither goes without it,
// its materials as their rows, which counts (pipeline_asked).
@(private)
program_graphics :: proc(r: ^Renderer, target: ^rhi.Pipeline, program: u32, now := false, early := false, spare := false) -> rhi.Pipeline {
	if program == 0 || program == GPU_NONE {return target^}
	entry, found := program_graphics_entry(r, target, program)
	if entry == nil {return target^}
	if !found {
		entry^ = {target = target, program = program}
		if desc, ok := pipeline_desc_of(r, target); ok && desc.fragment != nil {
			if entry.code = program_stage(r, desc.fragment, program); entry.code != nil {
				desc.fragment, desc.name = entry.code, entry.code.name
				if !pipeline_make(r, &entry.pipeline, graphics = desc, now = now, early = early, spare = spare) {entry^ = {}}
			}
		}
	} else if entry.pipeline == 0 && entry.code != nil && !early && !spare {
		pipeline_asked(r, &entry.pipeline, needed = true)
		if now {renderer_pipelines_wait(r, &entry.pipeline)}
	}
	return entry.pipeline if entry.pipeline != 0 else target^
}

// Whether the pipeline of a Surface program for the stage whose pipeline is
// target^ is made, which it asks for as a draw does: the stage itself, which
// a draw takes until then, is not that of the program.
@(private)
program_graphics_made :: proc(r: ^Renderer, target: ^rhi.Pipeline, program: u32) -> bool {
	if target == nil || program == 0 || program == GPU_NONE {return false}
	program_graphics(r, target, program)
	entry, found := program_graphics_entry(r, target, program)
	return found && entry.pipeline != 0
}

// The pipeline of a Surface program for the stage of `spared`, a variant of
// the stage of `base` with constants that only spare work: that of base while
// the one of spared is made, which a frame asks for as it asks for any other
// (pipeline_of, `optional`).
@(private)
program_spared :: proc(r: ^Renderer, base, spared: ^rhi.Pipeline, program: u32) -> rhi.Pipeline {
	if spared == base {return program_graphics(r, base, program)}
	if program == 0 || program == GPU_NONE {return spared^}
	if made := program_graphics(r, spared, program, spare = true); made != spared^ {return made}
	return program_graphics(r, base, program)
}

// The pipelines of every Surface program of the shaders for the stages of
// list of the rays wanted a renderer makes, into builds: those of the stages
// of the engine the program was compiled for, of its points and of its
// vertices. What a program was not compiled for is not asked for: a draw
// that needs it says so (program_missing). only: of those programs alone.
// False when builds has no memory: what is in builds is listed, and nothing
// else (pipeline_unlisted).
@(private)
programs_listed :: proc(r: ^Renderer, list: ^Pipeline_List, wanted: bit_set[Pipeline_Rays], builds: ^[dynamic]Pipeline_Build, only: ^[POINTS_PROGRAM_WORDS]u64 = nil) -> bool {
	info := rhi.device_info(r.device)
	for program in renderer_programs(r) {
		if program.domain != .Surface || only != nil && !program_bit_has(only, program.id) {continue}
		for item in list.items[:list.count] {
			// Not those that count the cost of what a frame draws, which a request asks for.
			if !item.graphics || !item.required && !item.clip || item.target == nil || item.rays not_in wanted || !pipeline_possible(info, item) {continue}
			code := program_stage(r, item.desc.fragment, program.id, report = false)
			if code == nil {continue}
			entry, found := program_graphics_entry(r, item.target, program.id)
			if entry == nil || found {continue}
			entry^ = {target = item.target, program = program.id, code = code}
			desc := item.desc
			desc.fragment, desc.name = code, code.name
			if _, error := append(builds, Pipeline_Build{target = &entry.pipeline, graphics = desc, cost = pipeline_cost(desc, {})}); error != nil {
				entry^ = {}
				return false
			}
		}
		if program.id >= POINTS_PROGRAM_CAPACITY {continue}
		// The stages of a frame that counts the cost come when one asks for them.
		computes := [4]^Program_Computes{&r.points.stages, &r.vertex_stages, &r.raster_stages[.View], &r.raster_stages[.Shadow]}
		stems := [4]string{"surface_points", "surface_vertices", "raster_vertices", "raster_vertices"}
		variants := RASTER_PROGRAM_VARIANTS
		suffixes := [4]string{"", "", variants[.View], variants[.Shadow]}
		for table, i in computes {
			if table.asked[program.id] {continue}
			name: [192]u8
			code := program_shader(r, program_compute_name(name[:], stems[i], program.name, suffixes[i]))
			if code == nil {continue}
			compute := rhi.Compute_Pipeline_Desc{shader = code, name = code.name}
			if _, error := append(builds, Pipeline_Build{target = &table.pipelines[program.id], compute = compute, cost = pipeline_cost({}, compute)}); error != nil {return false}
			table.asked[program.id], table.codes[program.id] = true, code
		}
	}
	return true
}

// The stages the materials of a row are drawn with on the camera: count of ids.
@(private)
row_stages :: proc "contextless" (row: Gpu_Material_Row) -> (ids: [3]Pipeline_Id, count: int) {
	switch {
	case alpha_blended(row.alpha_mode) && row.transmission > 0: return {.Glass_Layer, .Glass_Filter, .Glass_Overflow}, 3
	case alpha_blended(row.alpha_mode):                         return {0 = .Translucent}, 1
	case row.alpha_mode == u32(asset.Alpha_Mode.Decal):         return {0 = .Decal, 1 = .Decal_Emissive}, 2
	}
	return {.Resolve, .Resolve_Plain, .Resolve_Layers}, 3
}

// The Surface programs of the rows of the scene that a feature left for later
// draws: those whose pipelines are asked for with it (feature_ask). The
// program of a row that comes later is asked for then (programs_ask).
@(private)
feature_programs :: proc(r: ^Renderer, feature: Render_Feature) -> (programs: [POINTS_PROGRAM_WORDS]u64) {
	for row in r.scene.materials {
		if row.program_id == 0 || row.program_id == GPU_NONE {continue}
		ids, count := row_stages(row)
		if of, optional := pipeline_feature(ids[0]); count > 0 && optional && of == feature {program_bit_set(&programs, row.program_id)}
	}
	return
}

// When a program first gets rows in the scene, with pipelines_async: the
// pipelines its rows are drawn with on the camera and evaluated with on the
// rays, asked for ahead of time, behind what frames go without. Those of a
// feature left for later come with it, or now while the threads make it.
@(private)
programs_ask :: proc(r: ^Renderer) {
	s := &r.scene
	s.programs_arrived = false
	if !r.pipelines_async || r.ui_only {return}
	for row in s.materials {
		if row.program_id == 0 || row.program_id == GPU_NONE {continue}
		ids, count := row_stages(row)
		for id in ids[:count] {
			target := pipeline_of(r, id)
			feature, optional := pipeline_feature(id)
			if target^ != 0 || optional && feature in r.features_making {program_graphics(r, target, row.program_id, early = true)}
		}
		for program in renderer_programs(r) {
			if program.id == row.program_id && program.domain == .Surface {points_pipeline(r, program, early = true)}
		}
	}
}

// With the GPU idle: when the shaders they were made from, or the pipelines
// of the stages themselves, go.
@(private)
program_graphics_destroy :: proc(r: ^Renderer) {
	for entry in r.program_graphics {if entry.pipeline != 0 {rhi.pipeline_destroy(r.device, entry.pipeline)}}
	r.program_graphics = {}
}

// With the GPU idle and the jobs of the pipeline thread dropped, before the
// renderer takes the stages of programs of another generation, next, with
// the stages of the engine as they are: the pipelines of programs whose
// stages changed go, and those whose stages are the same stay, with the code
// of next. Those asked for and not made are asked for again. A program edited
// in the editor makes again only the pipelines of its own stages.
// The ids of programs are their places in the catalog, so a program added or
// removed moves those after it: moved gives each id of the catalog in use the
// one its program has in next (program_ids_moved), and a pipeline kept goes
// under it.
@(private)
program_stages_publish :: proc(r: ^Renderer, next: []rhi.Shader_Code, moved: []u32) {
	same :: program_code_same
	kept := make([dynamic]Program_Graphics, context.temp_allocator)
	for entry in r.program_graphics {
		if entry.target == nil {continue}
		to := program_id_moved(moved, entry.program)
		if code := same(next, entry.code); code != nil && entry.pipeline != 0 && to != 0 {
			append(&kept, Program_Graphics{entry.target, to, entry.pipeline, code})
		} else if entry.pipeline != 0 {rhi.pipeline_destroy(r.device, entry.pipeline)}
	}
	r.program_graphics = {}
	for entry in kept {
		if slot, _ := program_graphics_entry(r, entry.target, entry.program); slot != nil {slot^ = entry}
	}
	program_computes_publish(r, &r.points.stages, next, moved)
	ground_stale(r)
	program_computes_publish(r, &r.vertex_stages, next, moved)
	for &table in r.raster_stages {program_computes_publish(r, &table, next, moved)}
	sky_bakes_publish(r, next, moved)
	for &entry in r.stage_pipelines {
		if !entry.asked || entry.program == 0 {continue}
		// Its key holds the id of its program: it stays only under the same id.
		if code := same(next, entry.code); code != nil && entry.pipeline != 0 && program_id_moved(moved, entry.program) == entry.program {
			entry.code = code
			continue
		}
		if entry.pipeline != 0 {rhi.pipeline_destroy(r.device, entry.pipeline)}
		entry = {}
	}
}

// For each id of current, the id its program has in next, by name and
// domain; 0 for a program next does not have. Without memory, none: every
// pipeline of a program goes.
@(private)
program_ids_moved :: proc(current, next: []Program, allocator := context.allocator) -> []u32 {
	last: u32
	for program in current {last = max(last, program.id)}
	moved, error := make([]u32, last + 1, allocator)
	if error != nil {return nil}
	for program in current {
		for other in next {
			if other.name == program.name && other.domain == program.domain {moved[program.id] = other.id; break}
		}
	}
	return moved
}

@(private)
program_id_moved :: proc "contextless" (moved: []u32, id: u32) -> u32 {
	return moved[id] if int(id) < len(moved) else 0
}

// The code of next with the name of code, when it is the same code; nil otherwise.
@(private)
program_code_same :: proc(codes: []rhi.Shader_Code, code: ^rhi.Shader_Code) -> ^rhi.Shader_Code {
	if code == nil {return nil}
	for &other in codes {if other.name == code.name {return &other if shader_code_matches(other, code^) else nil}}
	return nil
}

// The description of a graphics pipeline of the renderer, by where it keeps
// it: a stage, or a stage with constants (pipeline_of).
@(private = "file")
pipeline_desc_of :: proc(r: ^Renderer, target: ^rhi.Pipeline) -> (rhi.Graphics_Pipeline_Desc, bool) {
	list := new(Pipeline_List, context.temp_allocator)
	pipelines_list(r, list)
	v := variant_of(r, target)
	for item in list.items[:list.count] {
		if !item.graphics {continue}
		if item.target == target {return item.desc, true}
		if v != nil && item.id == v.id && item.target == &r.pipelines[v.id] {
			desc, _ := pipeline_desc(r, item, v.constants)
			return desc, true
		}
	}
	return {}, false
}

// The code of a stage of the engine or of an extension compiled for a Surface
// program, from that of the stage itself: <stem>__<program>[_<variant>]<suffix>,
// for the split of its name into a stem and a variant the shaders in use
// have. nil without a program or without such a stage, which report keeps
// as a problem of the frame (program_missing).
@(private)
program_stage :: proc(r: ^Renderer, stage: ^rhi.Shader_Code, program: u32, report := true) -> ^rhi.Shader_Code {
	if program == 0 || program == GPU_NONE || stage == nil {return nil}
	program_name := ""
	for candidate in renderer_programs(r) {if candidate.id == program && candidate.domain == .Surface {program_name = candidate.name}}
	dot := strings.index_byte(stage.name, '.')
	if dot < 0 || program_name == "" {return nil}
	name, suffix := stage.name[:dot], stage.name[dot:]
	buffer: [256]u8
	for cut := len(name); cut > 0; cut -= 1 {
		if cut < len(name) && name[cut] != '_' {continue}
		wanted := fmt.bprintf(buffer[:], "%s__%s%s%s", name[:cut], program_name, name[cut:], suffix)
		if code := program_shader(r, wanted); code != nil {return code}
		if code := extension_shader(r, wanted); code != nil {return code}
	}
	if report {program_missing(r, stage.name, program)}
	return nil
}

// The Surface program of a material of the table; 0 for none.
material_program :: proc(r: ^Renderer, material: Material_Handle) -> u32 {
	materials := r.scene.materials[:]
	return materials[material].program_id if int(material) < len(materials) else 0
}

// The same, in a pass.
pass_material_program :: proc(s: ^Stage_Pass, material: Material_Handle) -> u32 {
	return material_program(s.pass.r, material)
}

// The Surface programs of what the clusters of a mesh show with a material
// (0: those of the mesh), each once and 0 for those without one, into
// `programs`: how many there are, past its length too. A stage draws them
// with the pipeline of each (pass_gbuffer_pipeline, Stage_Pipeline_Desc).
pass_mesh_programs :: proc(s: ^Stage_Pass, mesh: Mesh_Handle, material: Material_Handle, programs: []u32) -> (count: int) {
	add :: proc(programs: []u32, count: ^int, program: u32) {
		for held in programs[:min(count^, len(programs))] {if held == program {return}}
		if count^ < len(programs) {programs[count^] = program}
		count^ += 1
	}
	if material != 0 {
		add(programs, &count, pass_material_program(s, material))
		return
	}
	sc := &s.pass.r.scene
	if int(mesh) >= len(sc.meshes) {return}
	m := &sc.meshes[mesh]
	for packed in sc.indices[m.slot_word:][:m.slot_count] {
		add(programs, &count, pass_material_program(s, Material_Handle(instance_row(packed, GPU_NONE, nil))))
	}
	if m.slot_count == 0 {add(programs, &count, 0)}
	return
}

// Whether the shaders in use have, for the stage whose pipeline is in target,
// the stage of each Surface program of rows: one drawn without it shows its row.
@(private)
rows_programs_staged :: proc(r: ^Renderer, target: ^rhi.Pipeline, rows: []Gpu_Material_Row) -> bool {
	for row in rows {
		if row.program_id == 0 || row.program_id == GPU_NONE {continue}
		program_graphics(r, target, row.program_id, early = true)
		if entry, found := program_graphics_entry(r, target, row.program_id); found && entry.code == nil {return false}
	}
	return true
}

// Draws `vertices` of a table of materials (thumbnail.vert) for a stage whose
// pipeline is in target: once for its materials without a program, and once
// for each Surface program among them with the stage of the program. Each
// draw names its program to the vertex stage as its first instance, which
// a list outside a frame takes as well as one inside; the vertex stage
// collapses the triangles of the others. now: as program_graphics.
@(private)
rows_programs_draw :: proc(r: ^Renderer, cmd: ^rhi.Command_List, target: ^rhi.Pipeline, rows: []Gpu_Material_Row, vertices: u32, now := false) {
	draw :: proc(cmd: ^rhi.Command_List, program, vertices: u32) {rhi.cmd_draw(cmd, vertices, 1, 0, program)}
	plain := len(rows) == 0
	for row in rows {plain ||= row.program_id == 0}
	if plain {
		rhi.cmd_bind_pipeline(cmd, target^)
		draw(cmd, 0, vertices)
	}
	// The programs of the rows, in order of id, each once.
	last := u32(0)
	for {
		next := max(u32)
		for row in rows {if row.program_id > last && row.program_id < next {next = row.program_id}}
		if next == max(u32) {return}
		rhi.cmd_bind_pipeline(cmd, program_graphics(r, target, next, now))
		draw(cmd, next, vertices)
		last = next
	}
}

// Draws `count` vertices of the UI (ui.frag) from `first` of `vertices`,
// which went to the buffer from `base`, for a stage whose pipeline is in
// target: in runs of triangles in their order, each with the stage of the
// Surface program of the material its studio previews show
// (UI_MATERIAL_PREVIEW_BIT), so that what is drawn keeps its order. bound:
// the pipeline bound, which it leaves as the last it binds.
@(private)
ui_programs_draw :: proc(r: ^Renderer, cmd: ^rhi.Command_List, target: ^rhi.Pipeline, vertices: []Ui_Vertex, base, first, count: int, bound: ^rhi.Pipeline) {
	s := &r.scene
	program_of :: proc(s: ^Scene_State, vertex: Ui_Vertex) -> u32 {
		if vertex.material & UI_MATERIAL_PREVIEW_BIT == 0 {return 0}
		row := vertex.material &~ UI_MATERIAL_PREVIEW_BIT
		return s.materials[row].program_id if int(row) < len(s.materials) else 0
	}
	end := first + count
	run_first, run_program := first, u32(0)
	for at := first; at <= end; at += 3 {
		program := u32(0)
		if at < end && s.programmed_rows > 0 {program = program_of(s, vertices[at])}
		if at < end && (at == run_first || program == run_program) {
			run_program = program
			continue
		}
		if at > run_first {
			pipeline := program_graphics(r, target, run_program)
			if pipeline != bound^ {rhi.cmd_bind_pipeline(cmd, pipeline); bound^ = pipeline}
			rhi.cmd_draw(cmd, u32(at - run_first), 1, u32(base + run_first))
		}
		run_first, run_program = at, program
	}
}

// The Surface programs of the blended materials of an instance, each once in
// order of id, 0 for those without one: the draws of the passes of its blended
// triangles, whose vertices (gbuffer.vert, blended) collapse the clusters of
// the other materials.
@(private)
instance_blended_programs :: proc(s: ^Scene_State, instance: u32) -> (programs: [asset.MESH_MAX_SLOTS]u32, count: int) {
	inst := scene_row(s, instance)
	mesh := inst.meta.x & INSTANCE_MESH_MASK
	if int(mesh) >= len(s.meshes) {return}
	m := &s.meshes[mesh]
	if m.slot_count == 0 {return {}, 1}
	palette := instance_slots(s, inst.material_values)
	for packed in s.indices[m.slot_word:][:m.slot_count] {
		row := instance_row(packed, inst.meta.y, palette)
		if int(row) >= len(s.materials) || !alpha_blended(s.materials[row].alpha_mode) {continue}
		program := s.materials[row].program_id
		at := 0
		for at < count && programs[at] < program {at += 1}
		if at < count && programs[at] == program {continue}
		copy(programs[at + 1:count + 1], programs[at:count])
		programs[at] = program
		count += 1
	}
	return
}

// Draws the clusters of an instance for a pass whose stage has its pipeline
// in target: those of its materials without a program with that pipeline,
// and those of each Surface program of its materials with the stage of the
// program. Each draw names its program to gbuffer.vert, which collapses the
// clusters of the others. blended: only the program of a blended material is
// drawn with its stage (the highlight, whose stage reads the coverage of the
// others from their mask maps alone), as gbuffer.vert takes it.
@(private)
instance_programs_draw :: proc(r: ^Renderer, cmd: ^rhi.Command_List, target: ^rhi.Pipeline,
	instance: u32, level0: bool, blended := false, plain_constants: rhi.Transient = {}) {
	s := &r.scene
	inst := &s.instances[instance]
	mesh := inst.meta.x & INSTANCE_MESH_MASK
	if int(mesh) >= len(s.meshes) {return}
	m := &s.meshes[mesh]
	program_of :: proc(s: ^Scene_State, inst: ^Gpu_Instance, packed: u32, blended: bool) -> u32 {
		row := instance_row(packed, inst.meta.y, instance_slots(s, inst.material_values))
		if int(row) >= len(s.materials) {return 0}
		material := &s.materials[row]
		return 0 if blended && !alpha_blended(material.alpha_mode) else material.program_id
	}
	slots := s.indices[m.slot_word:][:m.slot_count]
	plain := len(slots) == 0
	for packed in slots {plain ||= program_of(s, inst, packed, blended) == 0}
	if plain {
		rhi.cmd_bind_pipeline(cmd, target^)
		instance_clusters_draw(r, cmd, instance, level0, 0, plain_constants)
	}
	// The programs of its materials, in order of id, each once.
	last := u32(0)
	for {
		next := max(u32)
		for packed in slots {
			if program := program_of(s, inst, packed, blended); program > last && program < next {next = program}
		}
		if next == max(u32) {return}
		rhi.cmd_bind_pipeline(cmd, program_graphics(r, target, next))
		instance_clusters_draw(r, cmd, instance, level0, next)
		last = next
	}
}
