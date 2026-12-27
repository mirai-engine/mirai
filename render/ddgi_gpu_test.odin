package mirai_render

import "core:math"
import "core:testing"
import "mirai:render/abi"
import "mirai:rhi"

@(private = "file")
at :: proc(position, scale: Vec3) -> Mat4 {
	m := Mat4(1)
	m[0, 0], m[1, 1], m[2, 2] = scale.x, scale.y, scale.z
	m[0, 3], m[1, 3], m[2, 3] = position.x, position.y, position.z
	return m
}

@(private = "file")
unit_cube :: proc(r: ^Renderer) -> (Mesh_Handle, bool) {
	vertices: [24]Mesh_Vertex
	indices: [36]u32
	for face in 0 ..< 6 {
		n, u, v: Vec3
		axis, side := face / 2, f32(1 - 2 * (face % 2))
		n[axis], u[(axis + 1) % 3], v[(axis + 2) % 3] = side, side, 1
		for corner, i in ([4]Vec3{n - u - v, n + u - v, n + u + v, n - u + v}) {
			vertices[face * 4 + i] = {position = corner * 0.5, normal = n, color = {1, 1, 1}, tangent = {u.x, u.y, u.z, 1}}
		}
		for q, i in ([6]u32{0, 1, 2, 0, 2, 3}) {indices[face * 6 + i] = u32(face * 4) + q}
	}
	return mesh_add(r, vertices[:], indices[:])
}

// Many boxes that move in the same frames, apart from each other: a probe
// traces again only the rays that cross one, and what it keeps of the others is
// what tracing them all again finds.
@(test)
ddgi_many_movers_retrace_only_the_rays_that_cross_them :: proc(t: ^testing.T) {
	Case :: struct {
		name:  string,
		side:  int, // movers along each side of a square
		apart: f32, // metres between them
		share: f64, // of the rays of the updated probes traced again, at most
	}
	MOVING :: 60
	for c in ([]Case{{"16 movers", 4, 16, 0.35}, {"64 movers", 8, 8, 0.45}, {"64 movers far apart", 8, 60, 0.15}}) {
		f: Fixture
		settings := DEFAULT_SETTINGS
		settings.taa = false
		if !fixture_init(t, &f, 96, 64, settings) {return}
		defer fixture_destroy(&f)
		r, g, h := f.renderer, &f.renderer.ddgi, &f.renderer.probe_hits
		cube, added := unit_cube(r)
		if !testing.expect(t, added) {return}
		place :: proc(c: Case, i, frame: int) -> Mat4 {
			half := f32(c.side - 1) * 0.5
			angle := f32(frame) * 0.05 + f32(i)
			return at({(f32(i % c.side) - half) * c.apart + math.cos(angle), 1.7, (f32(i / c.side) - half) * c.apart + math.sin(angle)}, {1.6, 1.6, 1.6})
		}
		count := c.side * c.side
		instances := make([]Instance_Desc, count + 1, context.temp_allocator)
		indices := make([]u32, count, context.temp_allocator)
		transforms := make([]Mat4, count, context.temp_allocator)
		for i in 0 ..< count {
			instances[i] = {object_id = u64(i + 1), mesh = cube, transform = place(c, i, 0), tint = {0.7, 0.5, 0.3}}
			indices[i] = u32(i)
		}
		instances[count] = {object_id = 1000, mesh = cube, transform = at({0, -0.13, 0}, {600, 0.2, 600}), tint = {0.8, 0.8, 0.8}}
		lamps := [2]Light_Desc{
			{position = {-6, 4.3, 2}, color = {1, 1, 1}, intensity = 40, range = 12, indirect = 1, scattering = 1},
			{position = {7, 4.3, -3}, color = {1, 0.8, 0.6}, intensity = 40, range = 12, indirect = 1, scattering = 1},
		}
		sun := Sun_Desc{direction = {0.3, 1, 0.2}, color = {1, 1, 1}, illuminance = 3, enabled = true, indirect = 1, scattering = 1}
		if !testing.expect(t, scene_given(r, instances, lamps[:], sun, {sky = {0.2, 0.3, 0.5}}), r.error) {return}
		camera := Camera{position = {0, 6, 14}, forward = {0, -5, -14}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 500, exposure = UNIT_EXPOSURE}
		for _ in 0 ..< 160 {if !testing.expect(t, renderer_frame(r, {camera = camera}), r.error) {return}}

		probes, traced, everywhere, relit: u64
		for frame in 1 ..= MOVING {
			for &transform, i in transforms {transform = place(c, i, frame)}
			testing.expect(t, scene_move(r, indices, transforms))
			seen_before, lit_before := g.seen_everywhere, g.lit_everywhere
			if !testing.expect(t, renderer_frame(r, {camera = camera}), r.error) {return}
			everywhere += u64(g.seen_everywhere != seen_before)
			relit += u64(g.lit_everywhere != lit_before)
			rhi.device_wait_idle(f.device)
			chosen: [1]u32
			traced_now: [1]u32
			testing.expect(t, rhi.buffer_read_slice(f.device, g.chosen, 0, chosen[:]) && rhi.buffer_read_slice(f.device, g.chosen, ddgi_counts_offset(g), traced_now[:]))
			probes, traced = probes + u64(chosen[0]), traced + u64(traced_now[0])
		}
		held := make([]Gpu_Probe, g.total, context.temp_allocator)
		testing.expect(t, rhi.buffer_read_slice(f.device, g.probes, 0, held))
		stale := 0
		for p in held {if p.frames.x != 0 && (p.hits.x < g.seen_everywhere || p.hits.z < h.lost) {stale += 1}}
		share := f64(traced) / f64(max(probes * u64(g.rays_per_probe), 1))
		testing.expectf(t, share < c.share, "%s: %.1f%% of the rays traced again", c.name, share * 100)
		testing.expectf(t, everywhere == 0 && relit == 0 && stale == 0, "%s: %d frames changed everywhere, %d relit, %d probes keep nothing", c.name, everywhere, relit, stale)

		// Every probe checked against the changes, then every ray traced again.
		found: [2][]f32
		offsets: [2][]Gpu_Probe
		owners: [2][]Probe_Slot
		for k in 0 ..< 2 {
			if k == 0 {scene_relit(&r.scene)} else {scene_changed(&r.scene)}
			for _ in 0 ..< 320 {if !testing.expect(t, renderer_frame(r, {camera = camera}), r.error) {return}}
			rhi.device_wait_idle(f.device)
			found[k] = make([]f32, int(h.count * h.rays) * abi.PROBE_HIT_WORDS)
			owners[k] = make([]Probe_Slot, h.count)
			offsets[k] = make([]Gpu_Probe, g.total)
			testing.expect(t, rhi.buffer_read_slice(f.device, h.records, 0, found[k]) && rhi.buffer_read_slice(f.device, h.slots, 0, owners[k]) && rhi.buffer_read_slice(f.device, g.probes, 0, offsets[k]))
		}
		defer for k in 0 ..< 2 {delete(found[k]); delete(owners[k]); delete(offsets[k])}
		compared, wrong := 0, 0
		for slot, i in owners[0] {
			if slot.owner == 0 || slot.owner != owners[1][i].owner {continue}
			a, b := offsets[0][slot.owner - 1], offsets[1][slot.owner - 1]
			if a.offset.xyz != b.offset.xyz || a.cell.xyz != b.cell.xyz {continue}
			if a.hits.y < g.lit_everywhere - 320 || b.hits.x < g.seen_everywhere {continue}
			for ray in 0 ..< int(h.rays) {
				at := (i * int(h.rays) + ray) * abi.PROBE_HIT_WORDS
				compared += 1
				if transmute(u32)found[0][at + 1] >> 24 & 3 != transmute(u32)found[1][at + 1] >> 24 & 3 || abs(found[0][at] - found[1][at]) > 1e-3 * max(abs(found[1][at]), 1) {wrong += 1}
			}
		}
		testing.expectf(t, compared > int(h.count * h.rays) / 2 && wrong == 0, "%s: %d of %d kept rays differ from tracing them again", c.name, wrong, compared)
		testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
	}
}
