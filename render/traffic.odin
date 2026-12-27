package mirai_render

import "mirai:rhi"

// Logical traffic of the last frame. Count each declared view resource once per
// access at its full allocated size, including all its targets and levels.
// This omits scene data, private scratch, multiple samples and overdraw. A pass
// can use only part of its inputs. Caches and compression change physical traffic.
Pass_Traffic :: struct {
	name:          string, // the stage as its zone names it (STAGE_ZONES), or the custom pass; valid while the pipeline is
	stage:         Render_Stage,
	read, written: u64,
}

// What the views of the last frame read and write by pass, summed over the
// views by name, into out; count: the passes, views: the views counted.
renderer_traffic :: proc(r: ^Renderer, out: []Pass_Traffic) -> (count, views: int) {
	frame := r.frame - 1 // the frame drawn last: drawing one ends it with r.frame past it
	add :: proc(r: ^Renderer, view: ^View_State, out: []Pass_Traffic, count: ^int) {
		plan := plan_find(r, view.pipeline)
		if plan == nil {return}
		at := int((view.frames + 1) % 2) // the copy of the histories the last frame wrote
		gi := view.targets.gi_given if plan.gi_given else view.targets.contact
		sizes: Binding_Sizes
		view_bindings(r, view, &view.targets, at, nil, &sizes)
		zones := STAGE_ZONES
		for index in plan.order[:plan.order_count] {
			pass := &plan.passes[index]
			if pass.late && !view.resources_generate {continue}
			if pass.stage == .Resolve && view.targets.taa_frames[1] == 0 {continue}
			name := zones[pass.stage] if pass.stage != .Custom else string(pass.name[:pass.name_size])
			read, written := pass_traffic(r, view, plan, pass, at, gi, &sizes)
			place := -1
			for &kept, i in out[:count^] {if kept.name == name && kept.stage == pass.stage {place = i; break}}
			if place < 0 {
				if count^ >= len(out) {continue}
				place = count^
				out[place] = {name = name, stage = pass.stage}
				count^ += 1
			}
			out[place].read += read
			out[place].written += written
		}
	}
	if r.main.last_frame == frame && r.main.pipeline != 0 {add(r, &r.main, out, &count); views += 1}
	for &view in r.views[:r.view_count] {
		if view.last_frame == frame && view.pipeline != 0 {add(r, &view, out, &count); views += 1}
	}
	for &view in r.texture_views {
		if view.last_frame == frame && view.pipeline != 0 && view.texture != 0 {add(r, &view, out, &count); views += 1}
	}
	return
}

// The bytes a pass of a view reads and writes by what it declares.
@(private)
pass_traffic :: proc(r: ^Renderer, view: ^View_State, plan: ^Render_Plan, pass: ^Plan_Pass, at: int, gi: rhi.Texture, sizes: ^Binding_Sizes) -> (read, written: u64) {
	for use in pass.uses[:pass.use_count] {
		bytes := sizes.previous[use.resource] if use.previous else sizes.current[use.resource]
		if pass.stage == .Custom {
			// A provider binds one public object, not the stage's entire set of targets.
			texture, buffer := view_resource(r, view, plan, use.resource, 1 - at if use.previous else at, gi)
			bytes = 0
			if texture != 0 {bytes = rhi.texture_desc_bytes(rhi.texture_desc(r.device, texture))} else if buffer != 0 {bytes = rhi.buffer_size(r.device, buffer)}
		} else if use.resource == .Opaque_Depth && view.targets.opaque_depth == view.targets.depth {
			// The shader reads the same attachment the depth test used.
			// Charge it once per access even when a stage declares both names.
			bytes = sizes.current[.Depth]
			for peer in pass.uses[:pass.use_count] {
				if peer.resource == .Depth && peer.access == use.access && !peer.previous {bytes = 0; break}
			}
		}
		if use.access == .Read {read += bytes} else {written += bytes}
	}
	return
}
