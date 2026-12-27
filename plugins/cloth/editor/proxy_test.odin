package cloth_editor

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import "mirai:editor"
import "mirai:editor/api"
import "mirai:editor/history"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"
import "mirai:std/serial"
import cloth "plugins:cloth/runtime"

// A grid of cells over the unit square of XY at height z, facing +Z, or -Z when flipped. Its top
// row, y = 0.5, is pinned in the red of its colors, and its upper half follows joint 1.
@(private = "file")
grid :: proc(source: ^[dynamic]asset.Vertex, skin: ^[dynamic]asset.Skin_Vertex, indices: ^[dynamic]u32, cells: int, z: f32, flipped: bool) {
	base := u32(len(source))
	side := u32(cells + 1)
	for r in 0 ..= cells {
		for c in 0 ..= cells {
			at := [3]f32{f32(c) / f32(cells) - 0.5, 0.5 - f32(r) / f32(cells), z}
			append(source, asset.Vertex{position = at, normal = mm.normal_pack({0, 0, -1 if flipped else 1}), uv = {at.x + 0.5, 0.5 - at.y}, color = 0xffffff00 if r == 0 else 0xffffffff})
			influence: asset.Skin_Vertex
			influence.joints[0], influence.weights[0] = 1 if at.y > 0 else 0, 255
			append(skin, influence)
		}
	}
	for r in 0 ..< u32(cells) {
		for c in 0 ..< u32(cells) {
			i := base + r * side + c
			if flipped {
				append(indices, i, i + 1, i + side, i + 1, i + side + 1, i + side)
			} else {
				append(indices, i, i + side, i + 1, i + 1, i + side, i + side + 1)
			}
		}
	}
}

// A closed slab of the unit square, `thickness` thick: two sheets and the rim between them, the
// rim with vertices of its own as the hard edge of a model has them.
@(private = "file")
slab :: proc(cells: int, thickness: f32) -> (source: cloth.Proxy_Source) {
	vertices := make([dynamic]asset.Vertex, context.temp_allocator)
	skin := make([dynamic]asset.Skin_Vertex, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	grid(&vertices, &skin, &indices, cells, thickness / 2, false)
	grid(&vertices, &skin, &indices, cells, -thickness / 2, true)
	corners := [5][2]f32{{-0.5, 0.5}, {0.5, 0.5}, {0.5, -0.5}, {-0.5, -0.5}, {-0.5, 0.5}}
	for edge in 0 ..< 4 {
		from, to := corners[edge], corners[edge + 1]
		outward := linalg.normalize([3]f32{to.y - from.y, from.x - to.x, 0})
		for k in 0 ..< cells {
			a := linalg.lerp(from, to, f32(k) / f32(cells))
			b := linalg.lerp(from, to, f32(k + 1) / f32(cells))
			first := u32(len(vertices))
			for corner in ([4][3]f32{{a.x, a.y, thickness / 2}, {b.x, b.y, thickness / 2}, {b.x, b.y, -thickness / 2}, {a.x, a.y, -thickness / 2}}) {
				append(&vertices, asset.Vertex{position = corner, normal = mm.normal_pack(outward), color = 0xffffff00 if corner.y > 0.4999 else 0xffffffff})
				influence: asset.Skin_Vertex
				influence.joints[0], influence.weights[0] = 1 if corner.y > 0 else 0, 255
				append(&skin, influence)
			}
			append(&indices, first, first + 1, first + 2, first, first + 2, first + 3)
		}
	}
	return {vertices = vertices[:], skin = skin[:], indices = indices[:]}
}

// What a proxy is as a surface: its area, how its triangles face, and how many edges have one
// triangle (its border) or more than two (no sheet).
@(private = "file")
Surface :: struct {
	area:            f32,
	facing:          [3]f32, // the mean of the normals of its triangles, by area
	border, crowded: int,
	bounds:          [2][3]f32,
}

@(private = "file")
surface :: proc(mesh: cloth.Proxy_Mesh) -> (s: Surface) {
	edges := make(map[[2]u32]int, len(mesh.indices), context.temp_allocator)
	s.bounds = {{max(f32), max(f32), max(f32)}, {-max(f32), -max(f32), -max(f32)}}
	for t := 0; t + 2 < len(mesh.indices); t += 3 {
		corners := [3]u32{mesh.indices[t], mesh.indices[t + 1], mesh.indices[t + 2]}
		a, b, c := mesh.vertices[corners[0]].position, mesh.vertices[corners[1]].position, mesh.vertices[corners[2]].position
		face := linalg.cross(b - a, c - a)
		s.area += 0.5 * linalg.length(face)
		s.facing += 0.5 * face
		for k in 0 ..< 3 {
			from, to := corners[k], corners[(k + 1) % 3]
			edges[{min(from, to), max(from, to)}] += 1
		}
	}
	for v in mesh.vertices {
		s.bounds[0], s.bounds[1] = linalg.min(s.bounds[0], v.position), linalg.max(s.bounds[1], v.position)
	}
	for _, count in edges {
		if count == 1 {s.border += 1} else if count > 2 {s.crowded += 1}
	}
	s.facing /= max(s.area, 1e-12)
	return
}

// The proxy of a closed slab 4 mm thick is its outer sheet alone, in triangles of the edge asked
// for, each vertex one of the mesh with the color that pins it and the skin it had.
@(test)
proxy_of_a_closed_double_sided_slab_is_its_outer_sheet_at_the_edge_length_asked :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	source := slab(32, 0.004)
	testing.expect_value(t, len(source.indices) / 3, 2 * 2048 + 4 * 64)
	for edge in ([2]f32{0.1, 0.05}) {
		mesh, error := cloth.proxy_build(source, edge)
		if !testing.expect_value(t, error, cloth.Proxy_Error.None) {return}
		testing.expect(t, mesh.sheet, "a slab 4 mm thick is no thin shell")
		s := surface(mesh)
		wanted := 1 / (math.SQRT_THREE / 4 * edge * edge)
		triangles := f32(len(mesh.indices) / 3)
		testing.expectf(t, triangles <= wanted + 1 && triangles > 0.6 * wanted, "edge %.2f: %v triangles, and a square metre holds %.0f", edge, triangles, wanted)
		testing.expectf(t, mesh.edge_length > 0.8 * edge && mesh.edge_length < 1.5 * edge, "edge %.2f: its edges are %.3f m in the mean", edge, mesh.edge_length)
		// One sheet: the whole square, facing out, with a border and no edge of three triangles.
		testing.expectf(t, abs(s.area - 1) < 0.02, "edge %.2f: its area is %.4f m^2", edge, s.area)
		testing.expectf(t, s.facing.z > 0.999, "edge %.2f: it faces %v", edge, s.facing)
		testing.expect(t, s.border > 0 && s.crowded == 0, "it is no sheet with a border")
		testing.expect(t, s.bounds[0].x < -0.499 && s.bounds[1].x > 0.499 && s.bounds[0].y < -0.499 && s.bounds[1].y > 0.499, "it does not reach the corners of the slab")
		testing.expect_value(t, len(mesh.skin), len(mesh.vertices))
		pinned := 0
		for v, i in mesh.vertices {
			testing.expectf(t, abs(v.position.z - 0.002) < 1e-6, "a vertex at z %.4f is not of the outer sheet", v.position.z)
			testing.expect(t, mm.normal_unpack(v.normal).z > 0.99)
			top := v.position.y > 0.4999
			pinned += int(top)
			testing.expect_value(t, v.color, u32(0xffffff00) if top else 0xffffffff)
			testing.expect(t, mesh.skin[i].weights[0] == 255 && mesh.skin[i].joints[0] == (1 if v.position.y > 0 else 0), "a vertex lost the skin it had")
		}
		testing.expectf(t, pinned >= 2, "%d vertices of the pinned row are left", pinned)
		for index in mesh.indices {testing.expect(t, int(index) < len(mesh.vertices))}
	}
}

// A thin shell whose front and back sheets meet through a beveled rim (two 60-degree steps)
// still splits cleanly into its single outer sheet rather than wrapping around the rim.
@(test)
proxy_of_a_beveled_thin_shell_still_extracts_its_outer_sheet :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	N :: 12
	HALF_T :: f32(0.003) // 6 mm thick slab
	BEVEL :: f32(0.004)  // mid-rim pushed slightly past the edge so each step turns ~60 deg
	verts := make([dynamic]asset.Vertex, context.temp_allocator)
	idx := make([dynamic]u32, context.temp_allocator)
	add_v :: proc(vs: ^[dynamic]asset.Vertex, p: [3]f32) -> u32 {
		id := u32(len(vs))
		append(vs, asset.Vertex{position = p, color = 0xffffffff})
		return id
	}
	// Front (z = +HALF_T) and back (z = -HALF_T) grids
	front := make([]u32, (N + 1) * (N + 1), context.temp_allocator)
	back := make([]u32, (N + 1) * (N + 1), context.temp_allocator)
	for r in 0 ..= N {
		for c in 0 ..= N {
			x := -0.5 + f32(c) / f32(N)
			y := -0.5 + f32(r) / f32(N)
			front[r * (N + 1) + c] = add_v(&verts, {x, y, HALF_T})
			back[r * (N + 1) + c] = add_v(&verts, {x, y, -HALF_T})
		}
	}
	for r in 0 ..< N {
		for c in 0 ..< N {
			a, b, d, e := front[r * (N + 1) + c], front[r * (N + 1) + c + 1], front[(r + 1) * (N + 1) + c], front[(r + 1) * (N + 1) + c + 1]
			append(&idx, a, b, e, a, e, d)
			ba, bb, bd, be := back[r * (N + 1) + c], back[r * (N + 1) + c + 1], back[(r + 1) * (N + 1) + c], back[(r + 1) * (N + 1) + c + 1]
			append(&idx, ba, be, bb, ba, bd, be)
		}
	}
	// Two-step beveled rim along the bottom edge (y = -0.5 -> -0.5 - BEVEL -> -0.5)
	mid := make([]u32, N + 1, context.temp_allocator)
	for c in 0 ..= N {
		x := -0.5 + f32(c) / f32(N)
		mid[c] = add_v(&verts, {x, -0.5 - BEVEL, 0})
	}
	for c in 0 ..< N {
		// Front (+Z) -> mid (turns ~53 deg) -> back (-Z) (turns ~53 deg)
		append(&idx, front[c], mid[c], mid[c + 1], front[c], mid[c + 1], front[c + 1])
		append(&idx, mid[c], back[c], back[c + 1], mid[c], back[c + 1], mid[c + 1])
	}
	mesh, error := cloth.proxy_build({vertices = verts[:], indices = idx[:]}, 0.1)
	if !testing.expect_value(t, error, cloth.Proxy_Error.None) {return}
	testing.expect(t, mesh.sheet, "beveled thin shell must still extract its outer sheet")
	s := surface(mesh)
	testing.expectf(t, abs(s.area - 1) < 0.05 && s.facing.z > 0.99, "area=%.3f facing=%v", s.area, s.facing)
}

// What is no thin shell keeps every side it has: a sheet with one side, two sheets too far
// apart, a box, and a tube thinner than the shell would be, whose sides have no outer one.
@(test)
proxy_of_a_mesh_that_is_no_thin_shell_is_the_whole_of_it :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	vertices := make([dynamic]asset.Vertex, context.temp_allocator)
	skin := make([dynamic]asset.Skin_Vertex, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	grid(&vertices, &skin, &indices, 16, 0, false)
	mesh, error := cloth.proxy_build({vertices = vertices[:], indices = indices[:]}, 0.2)
	if !testing.expect_value(t, error, cloth.Proxy_Error.None) {return}
	s := surface(mesh)
	testing.expect(t, !mesh.sheet && abs(s.area - 1) < 0.02 && s.crowded == 0 && len(mesh.skin) == 0)
	testing.expectf(t, len(mesh.indices) / 3 < 80, "a sheet of 512 triangles at an edge of 0.2 m keeps %d", len(mesh.indices) / 3)

	// Already coarser than asked: as it is.
	mesh, error = cloth.proxy_build({vertices = vertices[:], indices = indices[:]}, 0.01)
	testing.expect(t, error == .None && len(mesh.indices) == len(indices) && len(mesh.vertices) == len(vertices))

	apart := slab(8, 0.2)
	mesh, error = cloth.proxy_build(apart, 0.125)
	testing.expect(t, error == .None && !mesh.sheet, "two sheets 20 cm apart are a thin shell")
	testing.expect(t, abs(surface(mesh).area - 2.8) < 0.1)

	// A tube 1 cm across: every triangle has one behind it, and going round it comes back on the
	// other side.
	clear(&vertices); clear(&indices)
	RING :: 12
	for r in 0 ..= 20 {
		for k in 0 ..< RING {
			angle := math.TAU * f32(k) / RING
			append(&vertices, asset.Vertex{position = {0.005 * math.cos(angle), f32(r) * 0.05, 0.005 * math.sin(angle)}, color = 0xffffffff})
		}
	}
	for r in 0 ..< u32(20) {
		for k in 0 ..< u32(RING) {
			a, b := r * RING + k, r * RING + (k + 1) % RING
			append(&indices, a, a + RING, b, b, a + RING, b + RING)
		}
	}
	mesh, error = cloth.proxy_build({vertices = vertices[:], indices = indices[:]}, 0.002)
	testing.expect(t, error == .None && !mesh.sheet && len(mesh.indices) == len(indices), "a tube was taken for a thin shell")
}

@(test)
proxy_refuses_a_mesh_or_an_edge_no_proxy_can_be_made_of :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	nan := transmute(f32)u32(0x7fc00000)
	triangle := [3]asset.Vertex{{position = {0, 0, 0}}, {position = {1, 0, 0}}, {position = {0, 1, 0}}}
	off := triangle
	off[1].position.x = nan
	line := triangle
	line[2].position = {2, 0, 0}
	one: [1]asset.Skin_Vertex
	Case :: struct {source: cloth.Proxy_Source, edge: f32, want: cloth.Proxy_Error}
	for c in ([]Case{
		{{vertices = triangle[:], indices = {0, 1, 2}}, 0.001, .Invalid_Length},
		{{vertices = triangle[:], indices = {0, 1, 2}}, nan, .Invalid_Length},
		{{vertices = triangle[:], indices = {0, 1, 2}}, 1e6, .Invalid_Length},
		{{vertices = triangle[:], indices = {0, 1}}, 0.1, .Invalid_Mesh},
		{{vertices = triangle[:], indices = {0, 1, 3}}, 0.1, .Invalid_Mesh},
		{{vertices = triangle[:], skin = one[:], indices = {0, 1, 2}}, 0.1, .Invalid_Mesh},
		{{vertices = off[:], indices = {0, 1, 2}}, 0.1, .Invalid_Mesh},
		{{vertices = line[:], indices = {0, 1, 2}}, 0.1, .Invalid_Mesh},
		{{indices = {0, 1, 2}}, 0.1, .Invalid_Mesh},
	}) {
		_, error := cloth.proxy_build(c.source, c.edge)
		testing.expect_value(t, error, c.want)
	}
	mesh, error := cloth.proxy_build({vertices = triangle[:], indices = {0, 1, 2}}, 0.1)
	testing.expect(t, error == .None && len(mesh.indices) == 3 && len(mesh.vertices) == 3 && !mesh.sheet)
}

@(test_world)
Proxy_Test_World :: struct {
	using world: Test_World,
	ids:         core.Table(core.Id),
	names:       core.Table(core.Name),
	transforms:  core.Table(core.Transform),
	parents:     core.Table(core.Parent),
}

@(private = "file")
Proxy_Test :: struct {
	root:      string,
	assets:    host.Assets,
	app:       host.App,
	world:     Proxy_Test_World,
	session:   editor.Session,
	selection: history.Selection,
	edits:     history.Edits,
	viewport:  editor.Viewport,
	gui:       editor.Editor_Ui,
	document:  ^editor.Document,
	server:    api.Server,
	out:       serial.Writer,
}

@(private = "file")
proxy_test_call :: proc(f: ^Proxy_Test, params: string) -> (api.Error, string) {
	base.arena_reset(&f.server.scratch)
	serial.writer_reset(&f.out)
	error, _ := api.method_execute(&f.server, api.method_find(&f.server, "cloth.proxy.generate"), params, &f.out)
	// As the editor does when the frame of a call ends.
	history.edits_flush(&f.edits, test_world_ref(&f.world), &f.selection)
	return error, strings.join(strings.fields(string(serial.writer_bytes(&f.out)), context.temp_allocator), "", context.temp_allocator)
}

// cloth.proxy.generate writes the proxy of a skinned, painted slab as a .mesh beside it, in one
// step of undo: a mesh of its own with the joints, the skeleton, the colors and the skin of the
// slab, that reads back as the single sheet the answer says.
@(test)
cloth_proxy_generate_writes_the_outer_sheet_of_a_slab_as_a_mesh_beside_it :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	f := new(Proxy_Test); defer free(f)
	f.root = base.test_folder(t, "cloth-proxy-generate")
	if f.root == "" {return}
	if !testing.expect(t, host.assets_init(&f.assets, {root = f.root, capacity = 8, error_capacity = 8})) {return}
	defer host.assets_destroy(&f.assets)
	f.app.assets, f.app.allocator = &f.assets, context.allocator
	defer host.app_content_destroy(&f.app)
	if !test_world_init(t, &f.world) {return}
	defer test_world_destroy(&f.world)
	f.document = new(editor.Document); defer free(f.document)
	f.session = editor.Session{app = &f.app, assets_root = f.root, mode = .Edit, headless = true, info = test_world_info(&f.world), edit_world = &f.world, selection = &f.selection, edits = &f.edits, viewport = &f.viewport, gui = &f.gui, document = f.document, id_state = 977}
	history.edits_rebase(&f.edits, test_world_ref(&f.world))
	defer {history.edits_free(&f.edits); delete(f.selection.entities)}
	if !testing.expect_value(t, api.server_init(&f.server, {max_connections = 1, max_methods = 4}), api.Init_Error.None) {return}
	defer api.server_destroy(&f.server)
	serial.writer_init(&f.out, 1 << 20)
	defer serial.writer_destroy(&f.out)
	defaults := new(Proxy_Generate_Params, context.temp_allocator)
	testing.expect_value(t, api.method_register(&f.server, {name = "cloth.proxy.generate", params = type_info_of(Proxy_Generate_Params), result = type_info_of(Proxy_Generate_Result), defaults = defaults, user = &f.session, handler = proc(call: ^api.Call) {proxy_generate((^editor.Session)(call.user), call)}}), api.Register_Error.None)

	source := slab(32, 0.004)
	joints := [2]asset.Rig_Joint{{node = 3, inverse_bind = 1}, {node = 8, inverse_bind = 1}}
	skeleton := base.Asset_Id{5150, 2}
	desc := asset.Mesh_Desc{id = {5150, 1}, joints = joints[:], skeleton = skeleton}
	if !testing.expect(t, asset.mesh_build({vertices = source.vertices, skin = source.skin, flags = {.Has_Colors}}, source.indices, &desc.geometry, context.temp_allocator)) {return}
	if !testing.expect_value(t, asset.mesh_save(fmt.tprintf("%s/cape.mesh", f.root), &f.assets.types, desc), asset.Error.None) {return}
	if !testing.expect(t, host.assets_scan(&f.assets)) {return}
	history.edits_rebase(&f.edits, test_world_ref(&f.world))

	result, text := proxy_test_call(f, `{"mesh":"cape.mesh","edge_length":0.1}`)
	if !testing.expectf(t, result.code == 0, "%s %s", result.message, result.data) {return}
	for want in ([]string{`"path":"capeCloth.mesh"`, `"single_sheet":true`, `"skinned":true`, `"source_triangles":4352`}) {
		testing.expectf(t, strings.contains(text, want), "%s in %s", want, text)
	}
	testing.expect_value(t, f.edits.cursor, 1)

	testing.expect(t, host.assets_scan(&f.assets))
	entry, found := asset.registry_find_path(&f.assets.registry, "cape Cloth.mesh")
	if !testing.expect(t, found && entry.kind == asset.KIND_MESH && entry.id != desc.id, "the proxy is no mesh of the assets") {return}
	testing.expectf(t, strings.contains(text, `"proxy":`), "the answer does not name the proxy: %s", text)
	file: asset.Asset
	if !testing.expect_value(t, host.assets_file(&f.assets, entry.id, asset.KIND_MESH, &file), asset.Error.None) {return}
	defer asset.asset_close(&file)
	view, failed := asset.mesh_view(&file, &f.assets.types)
	if !testing.expect(t, failed == .None && asset.mesh_check_indices(view)) {return}
	testing.expect(t, view.info.skeleton == skeleton && len(view.joints) == 2 && view.joints[1].node == 8, "the proxy lost the joints of the mesh")
	testing.expect(t, .Has_Colors in view.flags && len(view.levels) == 1)
	read, ok := proxy_source_read(view)
	if !testing.expect(t, ok && len(read.skin) == len(read.vertices)) {return}
	triangles := len(read.indices) / 3
	testing.expectf(t, triangles > 130 && triangles <= 232, "the proxy of a square metre at an edge of 0.1 m has %d triangles", triangles)
	testing.expect(t, strings.contains(text, fmt.tprintf(`"triangles":%d`, triangles)), text)
	pinned := 0
	area: f32
	for v, i in read.vertices {
		testing.expectf(t, abs(v.position.z - 0.002) < 1e-3, "a vertex of the proxy is at z %.4f", v.position.z)
		top := v.position.y > 0.499
		pinned += int(top)
		testing.expect_value(t, v.color & 0xff, u32(0) if top else 0xff)
		testing.expect(t, read.skin[i].weights[0] == 255 && read.skin[i].joints[0] == (1 if v.position.y > 0 else 0))
	}
	for k := 0; k + 2 < len(read.indices); k += 3 {
		a, b, c := read.vertices[read.indices[k]].position, read.vertices[read.indices[k + 1]].position, read.vertices[read.indices[k + 2]].position
		area += 0.5 * linalg.length(linalg.cross(b - a, c - a))
	}
	testing.expect(t, pinned >= 2 && abs(area - 1) < 0.02, "the proxy is not the sheet of the slab")

	// Again, with a name: another file, and the first stays.
	result, text = proxy_test_call(f, `{"mesh":"cape.mesh","edge_length":0.25,"name":"cape Cloth"}`)
	testing.expectf(t, result.code == 0 && strings.contains(text, `"path":"capeCloth2.mesh"`), "%s %s", result.message, text)
	// Without an edge length, the triangles a cloth has room for cover the sheet.
	result, text = proxy_test_call(f, `{"mesh":"cape.mesh","name":"budget"}`)
	if !testing.expectf(t, result.code == 0 && host.assets_scan(&f.assets), "%s %s", result.message, text) {return}
	budget, made := asset.registry_find_path(&f.assets.registry, "budget.mesh")
	testing.expect(t, made && budget.kind == asset.KIND_MESH)
	at := strings.index(text, `"triangles":`)
	count := 0
	for char in text[at + len(`"triangles":`):] {
		if char < '0' || char > '9' {break}
		count = count * 10 + int(char - '0')
	}
	testing.expectf(t, count > cloth.PROXY_TRIANGLES * 6 / 10 && count <= cloth.PROXY_TRIANGLES, "%d triangles without an edge length", count)
	for hostile in ([]string{`{"mesh":"cape.mesh","edge_length":0.001}`, `{"mesh":"nothing.mesh"}`, `{"mesh":"cape.mesh","name":"a/b"}`, `{"edge_length":0.1}`}) {
		result, text = proxy_test_call(f, hostile)
		testing.expectf(t, result.code != 0, "%s was taken: %s", hostile, text)
	}
}
