package mirai_render

import "mirai:rhi"

// Core stages log their RHI accesses. Extension nodes use pass_resource instead.
USES_CHECKED :: ODIN_OPTIMIZATION_MODE == .Minimal || ODIN_OPTIMIZATION_MODE == .None

@(private)
uses_check_begin :: proc(p: ^Pass) {
	when USES_CHECKED {
		p.r.use_log.count, p.r.use_log.overflow = 0, false
		rhi.cmd_access_log(p.cmd, &p.r.use_log)
	}
}

@(private)
Use_Check :: struct {
	r:    ^Renderer,
	pass: ^Plan_Pass,
	ok:   bool,
	sizes: ^Binding_Sizes,
}

@(private)
Binding_Sizes :: struct {
	current, previous: [Render_Resource]u64,
}

// Visit the bindings directly. A full set of extension histories and glass layers
// must never truncate the set of targets checked.
@(private)
uses_check_end :: proc(p: ^Pass, pass: ^Plan_Pass) -> bool {
	when !USES_CHECKED {return true}
	rhi.cmd_access_log(p.cmd, nil)
	r := p.r
	if r.use_log.overflow {
		set_error(r, "stage %v exceeded the access log capacity of %d", pass.stage, rhi.ACCESS_LOG_CAPACITY)
		return false
	}
	// A fused Post moves its declared texture read into the display draw.
	if pass.stage == .Output && p.post_source != .None {
		output := pass^
		if output.use_count >= len(output.uses) {
			set_error(r, "no room for the Post texture in Output")
			return false
		}
		output.uses[output.use_count] = {resource = p.post_source}
		output.use_count += 1
		return view_bindings(r, p.view, p.t, p.current, &output, nil)
	}
	return view_bindings(r, p.view, p.t, p.current, pass, nil)
}

// Validation and the traffic report use the same mapping from physical objects to the plan.
@(private)
view_bindings :: proc(r: ^Renderer, view: ^View_State, t: ^Targets, current: int, pass: ^Plan_Pass, sizes: ^Binding_Sizes) -> bool {
	previous := 1 - current
	check :: proc(c: ^Use_Check, handle: $T, resource: Render_Resource, owner := Render_Stage.Custom, previous := false, alias := Render_Resource.None) {
		if handle == 0 || !c.ok {return}
		if sizes := c.sizes; sizes != nil {
			if resource == .None {return}
			bytes: u64
			when T == rhi.Texture {
				bytes = rhi.texture_desc_bytes(rhi.texture_desc(c.r.device, handle))
			} else {
				bytes = rhi.buffer_size(c.r.device, handle)
			}
			if previous {sizes.previous[resource] += bytes} else {sizes.current[resource] += bytes}
			return
		}
		log, pass := &c.r.use_log, c.pass
		for entry in log.entries[:log.count] {
			when T == rhi.Texture {
				if entry.texture != handle {continue}
			} else {
				if entry.buffer != handle {continue}
			}
			if resource == .None {
				if owner == pass.stage || (owner == .Geometry && pass.stage == .Nested) {return}
				set_error(c.r, "stage %v reaches a target of the %v stage", pass.stage, owner)
			} else {
				for use in pass.uses[:pass.use_count] {
					if (use.resource == resource || !entry.write && use.resource == alias) && use.previous == previous && (use.access == .Write || !entry.write) {return}
				}
				set_error(c.r, "stage %v %s %v%s, which it does not declare", pass.stage, "writes" if entry.write else "reads", resource, " of the frame before" if previous else "")
			}
			c.ok = false
			return
		}
	}
	c := Use_Check{r, pass, true, sizes}
	check(&c, t.depth, .Depth, alias = .Opaque_Depth if t.opaque_depth == t.depth else .None)
	check(&c, t.normal, .Normal)
	check(&c, t.motion, .Motion)
	// The view index selects the ray of a negative depth.
	if t.depth_copy != 0 && t.opaque_depth == t.depth_copy {
		check(&c, t.depth_copy, .Opaque_Depth)
		check(&c, t.views, .Opaque_Depth)
	}
	check(&c, t.rest, .Visibility)
	if sizes == nil {
		check(&c, t.aux_depth, .Depth, alias = .Opaque_Depth if t.opaque_depth == t.aux_depth else .None)
	} else if t.opaque_depth == t.aux_depth {
		check(&c, t.aux_depth, .Opaque_Depth)
	}
	check(&c, t.hiz[current], .Hiz)
	check(&c, t.hiz[previous], .Hiz, previous = true)
	check(&c, t.highlight, .Highlight)
	check(&c, t.highlight_depth, .Highlight)
	check(&c, t.shadow_atlas.depth, .Shadow_Atlas)
	check(&c, t.subsurface[0], .Direct)
	check(&c, t.subsurface[1], .Direct)
	check(&c, t.direct_marks, .Change)
	check(&c, t.gi_given, .Gi)
	check(&c, t.display, .Display)
	check(&c, t.reactive, .Reactive)
	check(&c, taa_output(t, current), .Taa)
	if t.taa[1] != 0 {check(&c, t.taa[previous], .Taa, previous = true)}
	if t.taa_frames[1] != 0 {
		check(&c, t.taa_frames[current], .Taa)
		check(&c, t.taa_frames[previous], .Taa, previous = true)
	}
	check(&c, t.ldr, .Ldr)
	check(&c, t.generated, .Generated)
	if r.ddgi.valid {
		check(&c, r.ddgi.probes, .Probes)
		check(&c, r.ddgi.irradiance, .Probes)
		check(&c, r.ddgi.distance, .Probes)
	}
	check(&c, t.glass_zbuffer, .Glass)
	check(&c, t.water_zbuffer, .Glass)
	check(&c, t.water_points_z, .Glass)
	if view != nil {
		check(&c, view.glass_dispatch, .Glass_Dispatch)
		check(&c, view.exposure, .Exposure)
		check(&c, view.exposure_histogram, .Meter)
		for b in view.exposure_readback {check(&c, b, .None, .Output)}
		check(&c, view.wide, .None, .Output)
		for layer in t.ui_layers {check(&c, layer, .None, .Output)}

		for &entry in view.extension_textures {
			if entry.resource == .None {continue}
			check(&c, entry.textures[current if entry.history else 0], entry.resource)
			if entry.history {check(&c, entry.textures[previous], entry.resource, previous = true)}
		}
	}
	for desc, id in TRANSIENT_TARGETS {check(&c, transient_slot(t, id)^, desc.resource)}
	for texture in ([]rhi.Texture{t.scene_copy, t.distortion}) {check(&c, texture, .None, .Transparency)}
	for texture in ([]rhi.Texture{t.highlight_filtered, t.ui_blur[0], t.ui_blur[1]}) {check(&c, texture, .None, .Output)}
	return c.ok
}
