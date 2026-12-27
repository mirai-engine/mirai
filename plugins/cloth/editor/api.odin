package cloth_editor

import "core:fmt"
import "core:strings"
import "mirai:asset"
import "mirai:editor"
import "mirai:editor/api"
import "mirai:host"
import "mirai:platform"
import "mirai:std/base"
import cloth "plugins:cloth/runtime"

@(storage)
Cloth_Api :: struct {
	provider: editor.Api_Provider,
}

CLOTH_API_DEFAULT :: Cloth_Api{provider = {register = register}}

Proxy_Generate_Params :: struct {
	mesh:        [editor.API_PATH_BYTES]u8 `mirai:"text,label=The .mesh the entity with the Cloth draws, by its path under the assets folder or its id"`,
	edge_length: f32 `mirai:"optional,min=0,max=10,unit=m,label=The side of the triangles of the proxy: the detail the cloth folds with. 0: by the surface of the mesh, for as many triangles as a cloth has room for"`,
	name:        [128]u8 `mirai:"text,optional,label=The name of the new .mesh, beside the mesh; that of the mesh and Cloth when empty"`,
}

Proxy_Generate_Result :: struct {
	proxy:            base.Asset_Id `mirai:"label=What Cloth.proxy takes"`,
	path:             string `mirai:"label=Under the assets folder"`,
	vertices:         u32,
	triangles:        u32,
	source_triangles: u32 `mirai:"label=Of the finest level of the mesh"`,
	single_sheet:     bool `mirai:"label=The mesh is a thin shell with two sides, and the proxy is its outer sheet alone"`,
	skinned:          bool `mirai:"label=The proxy holds the influences of the skin of the mesh"`,
	edge_length:      f32 `mirai:"unit=m,label=The mean of the edges of its triangles"`,
}

@(private)
register :: proc(s: ^editor.Session) {
	editor.api_method_register(s, {
		params = type_info_of(Proxy_Generate_Params),
		result = type_info_of(Proxy_Generate_Result),
		name = "cloth.proxy.generate",
		summary = "Writes the simulation mesh of a cloth as a new .mesh beside the mesh an entity draws, for Cloth.proxy: its outer sheet alone when the mesh is a thin shell with two sides, in triangles of edge_length whose vertices keep the vertex colors and the skin of the mesh.",
		run = proxy_generate,
	})
}

// The finest level of a mesh file as proxy_build takes it, in the temporary allocator, with the
// influences of its vertices when it is skinned.
@(private)
proxy_source_read :: proc(view: asset.Mesh_View) -> (source: cloth.Proxy_Source, ok: bool) {
	if len(view.levels) == 0 {return}
	vertices := make([dynamic]asset.Vertex, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	if !asset.mesh_level_decode(view.geometry, 0, &vertices, &indices) || len(indices) == 0 {return}
	source = {vertices = vertices[:], indices = indices[:]}
	if len(view.joints) > 0 && len(view.skin) > 0 {
		skin := make([dynamic]asset.Skin_Vertex, 0, len(vertices), context.temp_allocator)
		level := view.levels[0]
		for c in view.clusters[level.first_cluster:][:level.cluster_count] {
			for local in 0 ..< asset.cluster_vertex_count(c) {
				if int(c.vertex_first + local) >= len(view.skin) {return {}, false}
				append(&skin, view.skin[c.vertex_first + local])
			}
		}
		source.skin = skin[:]
	}
	return source, true
}

@(private)
proxy_generate :: proc(s: ^editor.Session, call: ^api.Call) {
	p := api.call_params(call, Proxy_Generate_Params)
	if s.app == nil || s.app.assets == nil {
		api.call_fail(call, api.SERVER_ERROR, "Assets are unavailable")
		return
	}
	assets := s.app.assets
	if p.edge_length != 0 && !(p.edge_length >= cloth.PROXY_EDGE_MIN && p.edge_length <= cloth.PROXY_EDGE_MAX) {
		api.call_failf(call, api.INVALID_PARAMS, "edge_length: give the side of its triangles in metres, from %v to %v, or leave it out", cloth.PROXY_EDGE_MIN, cloth.PROXY_EDGE_MAX)
		return
	}
	name := base.text_get(p.name[:])
	if name != "" && !editor.asset_stem_valid(name) {
		api.call_failf(call, api.INVALID_PARAMS, "name: %q cannot name a file", name)
		return
	}
	source_id, found := editor.asset_named(s, call, base.text_get(p.mesh[:]), asset.KIND_MESH, ".mesh", "a mesh")
	if !found {return}
	entry, _ := asset.registry_find(&assets.registry, source_id)
	source_path := entry.path

	file: asset.Asset
	if host.assets_file(assets, source_id, asset.KIND_MESH, &file) != .None {
		api.call_failf(call, api.SERVER_ERROR, "%s could not be read", source_path)
		return
	}
	defer asset.asset_close(&file)
	view, failed := asset.mesh_view(&file, &assets.types)
	source, read := cloth.Proxy_Source{}, false
	if failed == .None && asset.mesh_check_indices(view) {source, read = proxy_source_read(view)}
	if !read {
		api.call_failf(call, api.SERVER_ERROR, "%s could not be read", source_path)
		return
	}
	built, error := cloth.proxy_build(source, p.edge_length)
	switch error {
	case .None:
	case .Invalid_Mesh, .Invalid_Length:
		api.call_failf(call, api.INVALID_PARAMS, "mesh: %s has no triangles a cloth can be made of", source_path)
		return
	case .Out_Of_Memory:
		api.call_fail(call, api.SERVER_ERROR, "There is not enough memory for the proxy")
		return
	}

	slash := strings.last_index_byte(source_path, '/')
	stem := source_path[slash + 1:]
	if dot := strings.last_index_byte(stem, '.'); dot > 0 {stem = stem[:dot]}
	prefix := name if name != "" else fmt.tprintf("%s Cloth", stem)
	relative, path: string
	for number := 1;; number += 1 {
		numbered := prefix if number == 1 else fmt.tprintf("%s %d", prefix, number)
		relative = fmt.tprintf("%s%s.mesh", source_path[:slash + 1], numbered)
		path = asset.registry_file_path(&assets.registry, relative, context.temp_allocator)
		if !editor.file_exists(s, path) {break}
	}

	seed := base.hash_combine(base.name_hash(path), platform.clock_ns())
	desc := asset.Mesh_Desc {
		id    = {seed, base.hash_combine(seed, base.name_hash("Mesh"))},
		slots = view.slots[:min(len(view.slots), 1)],
	}
	if len(built.skin) > 0 {desc.joints, desc.skeleton = view.joints, view.info.skeleton}
	if !asset.mesh_build({vertices = built.vertices, skin = built.skin, flags = {.Has_Colors}}, built.indices, &desc.geometry, context.temp_allocator) {
		api.call_fail(call, api.SERVER_ERROR, "The proxy could not be made")
		return
	}
	// The file is larger than the memory of a call.
	document: asset.Document
	if asset.mesh_document(&document, &assets.types, desc, s.app.allocator) != .None {
		api.call_fail(call, api.SERVER_ERROR, "The proxy could not be written")
		return
	}
	defer asset.document_destroy(&document)
	bytes, written := asset.document_bytes(&document, s.app.allocator)
	defer delete(bytes, s.app.allocator)
	if written != .None || !editor.file_write(s, path, bytes, "Generate cloth proxy") {
		api.call_fail(call, api.SERVER_ERROR, "The proxy could not be written")
		return
	}

	r := api.call_result(call, Proxy_Generate_Result)
	r.proxy = desc.id
	r.path = strings.clone(relative, call.allocator)
	r.vertices = u32(len(built.vertices))
	r.triangles = u32(len(built.indices) / 3)
	r.source_triangles = u32(len(source.indices) / 3)
	r.single_sheet = built.sheet
	r.skinned = len(built.skin) > 0
	r.edge_length = built.edge_length
}
