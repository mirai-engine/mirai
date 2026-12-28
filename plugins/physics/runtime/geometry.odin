package physics

import "base:runtime"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "core:strings"
import "mirai:asset"
import "mirai:core"
import "mirai:host"
import render "mirai:engine/render"
import volume "mirai:engine/volume"
import sim "plugins:physics/runtime/sim"
import "mirai:std/base"
import "mirai:std/geom"
import mm "mirai:std/math"

collision_edge_active :: proc "contextless" (normal,a,b,opposite:[3]f32) -> bool {
    return sim.mesh_edge_active(normal,a,b,opposite)
}

@(private)
mesh_geometry_equal :: proc(a,b:sim.Mesh) -> bool {
    return sliced_equal(a.vertices,b.vertices) && sliced_equal(a.triangles,b.triangles) && sliced_equal(a.flags,b.flags)
}

// Whether the shape of a Mesh, Heightfield or Volume collider is what it would make now, where it would put it.
@(private)
collider_geometry_unchanged :: proc(s:^Sync,l:^Link,e:core.Entity,collider:Collider,scale:[3]f32,relative:=mm.TRANSFORM_IDENTITY) -> bool {
    static,_:=collider_static(s,e)
    w:=&s.state.world
    origin:=collider.center*scale
    #partial switch collider.kind {
    case .Mesh:
        actual:=sim.mesh_geometry(w,l.mesh)
        built,_:=mesh_cached(s,static.mesh,static.shape,scale)
        if actual==nil || built==nil || !mesh_geometry_equal(actual^,built^) {return false}
    case .Heightfield:
        actual:=sim.heightfield_geometry(w,l.heightfield)
        field,found:=host.assets_heightfield(s.app.assets,static.mesh)
        if actual==nil || !found || actual.columns!=field.columns || actual.rows!=field.rows || actual.cell!=field.cell*scale || !sliced_equal(actual.heights,field.heights) || !sliced_equal(actual.disabled_borders,field.disabled_borders) || !sliced_equal(actual.holes,field.holes) {return false}
        if !sliced_equal(actual.surfaces,heightfield_surfaces(field)) || !sliced_equal(actual.cell_surfaces,field.surfaces) {return false}
        origin+=field.origin*scale
    case .Volume:
        actual:=sim.volume_geometry(w,l.volume)
        grid,found:=s.meshes.volumes[static.mesh]
        if actual==nil || !found || actual.cells!=grid.cells || actual.cell!=grid.cell*scale || !sliced_equal(actual.directory,grid.directory) || !sliced_equal(actual.blocks,grid.blocks) {return false}
    case:
        return false
    }
    return !pose_differs(sim.shape_local_transform(w,l.shape),{relative.position+mm.quat_rotate(relative.rotation,origin),relative.rotation})
}

// The surfaces of the simulation are the materials of the cells: the material is what a hit names.
@(private)
heightfield_surfaces :: proc "contextless" (field:host.Assets_Heightfield) -> []sim.Surface {
    return transmute([]sim.Surface)field.materials
}
#assert(size_of(sim.Surface)==size_of(base.Asset_Id))

// The convex radius of a collider at the scale of its entity: the smallest axis of the scale shrinks it.
@(private)
collider_round :: proc "contextless" (collider:Collider,scale:[3]f32) -> f32 {
    return collider.convex_radius*min(abs(scale.x),abs(scale.y),abs(scale.z))
}

// Whether a scale mirrors: an odd number of negative axes turns a surface inside out.
@(private)
inside_out :: proc "contextless" (scale:[3]f32) -> bool {return ((scale.x<0)!=(scale.y<0))!=(scale.z<0)}

// Whether the rounding of a collider leaves its shape a core: below the smallest half extent of a box and the
// radius and half height of a cylinder at the scale of the entity. A hull finds out when it is built.
@(private)
collider_round_fits :: proc "contextless" (collider:Collider,scale:[3]f32) -> bool {
    round:=collider_round(collider,scale)
    if !(round>=0 && round<max(f32)) {return false}
    if round==0 {return true}
    smallest:=max(f32)
    size:=collider.size*linalg.abs(scale)
    #partial switch collider.kind {
    case .Box:
        smallest=min(size.x,size.y,size.z)
    case .Cylinder:
        smallest=min(collider.size.x*max(abs(scale.x),abs(scale.z)),size.y)
    }
    // A shape without size is refused as such, not for its rounding.
    return !(smallest>0) || round<smallest
}

// What colliders are made from, shared by every world of the application:
// the collision a mesh file gives each kind of collider (Hull or Mesh, and
// the convex pieces of an Auto one that moves), read once, and the trees of
// Mesh colliders at each scale. The libraries whose owned bodies collide as
// meshes (foliage) ask it too (owned_hulls). Files and their trees are
// prepared in jobs. Generated geometry and primitives are available
// immediately, with a supplied tree when their maker built one.
// Plain shared data: no world holds it, so a rollback or a copy reads the
// same results through the content generation recorded for the tick.
@(storage,life="host",shared,replay_driver="cache")
Collider_Meshes :: struct {
    entries:map[Collider_Mesh_Key]^Collider_Mesh,
    files:map[Mesh_File_Key]^Mesh_File,
    volumes:map[base.Asset_Id]Collider_Volume, // the distances of Volume colliders (collider_volume_give)
    built:u64,
    structure:u64,
}

@(private)
Collider_Mesh_Key :: struct {
    mesh:base.Asset_Id,
    shape:host.Shape,
    scale:[3]f32,
}

@(private)
Collider_Mesh :: struct {
    scale:[3]f32,
    size,time:i64, // of the file of the mesh when it was read
    generated:bool,
    from:^Mesh_File, // of a mesh file: what its job builds from
    load:host.Content_Job,
    built:sim.Mesh,
    allocator:mem.Allocator,
}

@(private)
Mesh_File_Key :: struct {
    mesh:base.Asset_Id,
    kind:host.Collision, // Hull or Mesh
    decomposed:bool,     // of a Hull: the pieces of asset.mesh_collision_pieces
}

// The collision of a mesh file for a kind of collider, as assets_collision and
// assets_collision_hulls give it, unscaled; decomposed, the convex pieces of
// asset.mesh_collision_pieces instead.
@(private)
Mesh_File :: struct {
    size,time:i64, // of the file when it was asked for
    kind:host.Collision,
    decomposed:bool,
    cache:string, // App.collision_cache, of a decomposed one
    source:host.Assets_Source,
    load:host.Content_Job,
    stored:asset.Stored_Collision, // what the file stores of the colliders of its source
    found:bool, // geometry holds what assets_collision gives
    geometry:geom.Mesh_Buffer,
    pieces:bool, // a Hull: piece_points and piece_sizes hold the convex pieces of assets_collision_hulls, or of asset.mesh_collision_pieces when decomposed
    piece_points:[dynamic]geom.Vec3,
    piece_sizes:[dynamic]u32,
}

@(private)
collider_meshes_prune :: proc(meshes:^Collider_Meshes,app:^host.App) {
    assets:=app.assets
    structure:=assets!=nil?assets.structure:0
    if meshes.structure==structure {return}
    prune:=host.profile_part(app,"physics mesh pruning")
    defer base.profile_end(prune)
    meshes.structure=structure
    gone:=make([dynamic]Collider_Mesh_Key,context.temp_allocator)
    for key,entry in meshes.entries {
        if entry.generated && !host.assets_mesh_generated(assets,key.mesh) {append(&gone,key)}
    }
    for key in gone {
        if !host.content_available(app,&meshes.entries[key].load) {meshes.structure=0;continue}
        collider_mesh_free(meshes.entries[key])
        delete_key(&meshes.entries,key)
    }
    clear(&gone)
    for mesh in meshes.volumes {if !host.assets_mesh_generated(assets,mesh) {append(&gone,Collider_Mesh_Key{mesh=mesh})}}
    for key in gone {
        collider_volume_free(&meshes.volumes[key.mesh])
        delete_key(&meshes.volumes,key.mesh)
    }
}

// Frees the meshes, once the jobs under way end. The generated world has no destructor for a storage, so
// whoever owns the application calls it.
collider_meshes_free :: proc(meshes:^Collider_Meshes) {
    for _,entry in meshes.entries {collider_mesh_free(entry)}
    for _,file in meshes.files {mesh_file_free(file)}
    for _,&volume in meshes.volumes {collider_volume_free(&volume)}
    delete(meshes.entries)
    delete(meshes.files)
    delete(meshes.volumes)
    meshes^={}
}

@(private="file")
collider_mesh_free :: proc(entry:^Collider_Mesh) {
    host.content_cancel(&entry.load)
    sim.mesh_release(&entry.built,entry.allocator)
    free(entry,runtime.heap_allocator())
}

@(private="file")
mesh_file_free :: proc(file:^Mesh_File) {
    host.content_cancel(&file.load)
    host.assets_source_free(&file.source)
    delete(file.cache,runtime.heap_allocator())
    geom.mesh_buffer_destroy(&file.geometry)
    delete(file.piece_points)
    delete(file.piece_sizes)
    free(file,runtime.heap_allocator())
}

// The size and time of the file of a mesh asset; false for one that is not a file: a generated mesh, a
// primitive or an id the registry does not have.
@(private)
mesh_file_version :: proc(app:^host.App,mesh:base.Asset_Id) -> (size,time:i64,ok:bool) {
    if app==nil {return}
    stamp:=host.file_stamp(app.assets,mesh)
    return stamp.size,stamp.time,stamp.found
}

// While the local clock is stopped for the opening view, let collision files
// and trees arrive without advancing the simulation or applying its requests.
@(step="late",loops="game",stage="end",after="transforms_propagate")
physics_opening :: proc(
    input:^core.Frame_Input,network:core.Ref(core.Network),app:^host.App,meshes:^Collider_Meshes,state:^Physics_State,
    colliders:^core.Table(Collider,.Read),statics:^core.Table(render.Mesh_Renderer,.Read),worlds:^core.Table(core.World_Transform,.Read),
    rigids:^core.Table(Rigid_Body,.Read),parents:^core.Table(core.Parent,.Read),characters:^core.Table(Character,.Read),
) {
    if !input.awaiting_view || network.role!=.Standalone || app.assets==nil {return}
    s:=Sync{app=app,meshes=meshes,colliders=colliders,statics=statics,rigids=rigids,parents=parents,characters=characters}
    seen:=collider_versions(&s)+core.version(worlds)+core.layout(worlds)+app.assets.structure+app.assets.revision
    if state.prepared==seen {return}
    for row in 0..<core.count(colliders) {
        collider:=core.at(colliders,row)
        if collider.kind!=.Auto && collider.kind!=.Hull && collider.kind!=.Mesh {continue}
        e:=core.entity_at(colliders,row)
        static,has:=core.get(statics,e)
        if !has || static.mesh=={} || core.has(characters,e) {continue}
        pose,placed:=core.get(worlds,e)
        if !placed {continue}
        if collider.kind==.Auto {
            rigid,body:=core.get(rigids,e)
            if !body {rigid,body=core.get(rigids,compound_owner(&s,e))}
            kind,waiting:=auto_kind(&s,e,body && rigid.type!=.Static)
            if waiting {s.waiting=true;continue}
            collider.kind=kind
        }
        if collider_geometry_waits(&s,e,collider,pose.scale) {s.waiting=true}
    }
    if s.waiting {input.preparing=true} else {state.prepared=seen}
    host.load_report(app,.Physics,s.waiting)
}

// The collision a mesh file gives a kind of collider, read in a job the first
// time and again when its file changes. waiting: the job has not ended; nil
// without waiting when it is no file or cannot be read.
@(private)
mesh_file :: proc(s:^Sync,mesh:base.Asset_Id,kind:host.Collision,decomposed:=false) -> (file:^Mesh_File,waiting:bool) {
    return mesh_file_of(s.meshes,s.app,mesh,kind,decomposed)
}

// mesh_file for whoever steps without a Sync.
@(private)
mesh_file_of :: proc(meshes:^Collider_Meshes,app:^host.App,mesh:base.Asset_Id,kind:host.Collision,decomposed:bool) -> (file:^Mesh_File,waiting:bool) {
    if meshes==nil || app==nil {return}
    size,time,is_file:=mesh_file_version(app,mesh)
    if !is_file {return}
    key:=Mesh_File_Key{mesh,kind,decomposed}
    known,replaced:=meshes.files[key]
    if replaced {
        if !host.content_available(app,&known.load) {return nil,true}
        if known.size==size && known.time==time {return known,false}
        // A tree may still be built from it.
        for _,entry in meshes.entries {
            if entry.from==known && !host.content_available(app,&entry.load) {return nil,true}
        }
        mesh_file_free(known)
        delete_key(&meshes.files,key)
    }
    made,error:=new(Mesh_File,runtime.heap_allocator())
    if error!=nil {return}
    made.size,made.time,made.kind,made.decomposed=size,time,kind,decomposed
    if decomposed {
        cloned:runtime.Allocator_Error
        if made.cache,cloned=strings.clone(app.collision_cache,runtime.heap_allocator());cloned!=nil {
            free(made,runtime.heap_allocator())
            return
        }
    }
    if _,error=map_insert(&meshes.files,key,made);error!=nil {
        mesh_file_free(made)
        return
    }
    if !host.content_submit(app,&made.load,mesh_file_read,made,inputs={{mesh,&made.source}},replaces=replaced) {
        delete_key(&meshes.files,key)
        mesh_file_free(made)
        return
    }
    if !host.content_available(app,&made.load) {return nil,true}
    return made,false
}

// A job: reads the collision of a mesh file.
@(private="file")
mesh_file_read :: proc(file:^Mesh_File,worker:int) {
    context.allocator=runtime.heap_allocator()
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    opened:asset.Asset
    if host.assets_source_open(&file.source,&opened)!=.None {return}
    defer asset.asset_close(&opened)
    if view,error:=asset.mesh_view(&opened,&types);error==.None {file.stored=asset.mesh_collision_stored(view)}
    geom.mesh_buffer_init(&file.geometry)
    if file.decomposed {
        file.piece_points=make([dynamic]geom.Vec3)
        file.piece_sizes=make([dynamic]u32)
        file.pieces=asset.mesh_collision_pieces(&opened,&types,file.cache,&file.piece_points,&file.piece_sizes)
        return
    }
    _,file.found=host.assets_collision_file(&opened,&types,file.kind,&file.geometry)
    // A Hull keeps only the points its hull is made of: any scale maps the
    // hull of the points to the hull of the scaled points, and the tick that
    // builds it at a scale goes through fewer.
    if file.kind==.Hull && file.found {
        // Without memory for it, every point stays.
        if hull,error:=geom.hull_build(file.geometry.positions[:],{},context.temp_allocator);error==.None && !geom.hull_is_flat(hull) {
            if kept,no_memory:=make([dynamic]geom.Vec3,0,len(hull.sources));no_memory==nil {
                for source in hull.sources {append(&kept,file.geometry.positions[source])}
                delete(file.geometry.positions)
                file.geometry.positions=kept
            }
        }
    }
    if file.kind==.Hull {
        file.piece_points=make([dynamic]geom.Vec3)
        file.piece_sizes=make([dynamic]u32)
        file.pieces=host.assets_collision_hulls_file(&opened,&types,&file.piece_points,&file.piece_sizes)
    }
}

// Appends the geometry a collider of one kind is made of, as host.assets_collision gives it: of a mesh
// file, what its job read. False when there is none, or its file is still being read.
@(private)
collision_geometry :: proc(s:^Sync,mesh:base.Asset_Id,shape:host.Shape,kind:host.Collision,buffer:^geom.Mesh_Buffer) -> bool {
    file,waiting:=mesh_file(s,mesh,kind)
    if waiting {return false}
    if file==nil {
        _,found:=host.assets_collision(s.app.assets,mesh,shape,kind,buffer)
        return found
    }
    if !file.found {return false}
    first:=u32(len(buffer.positions))
    if append(&buffer.positions,..file.geometry.positions[:])!=len(file.geometry.positions) || reserve(&buffer.indices,len(buffer.indices)+len(file.geometry.indices))!=nil {return false}
    for index in file.geometry.indices {append(&buffer.indices,first+index)}
    return true
}

// Appends the convex pieces of a Hull collider, as host.assets_collision_hulls gives them, or decomposed,
// as asset.mesh_collision_pieces does: of a mesh file, what its job read. False when it has none, or
// its file is still being read.
@(private)
collision_hulls :: proc(s:^Sync,mesh:base.Asset_Id,shape:host.Shape,points:^[dynamic]geom.Vec3,sizes:^[dynamic]u32,decomposed:=false) -> bool {
    file,waiting:=mesh_file(s,mesh,.Hull,decomposed)
    if waiting {return false}
    if file==nil {return host.assets_collision_hulls(s.app.assets,mesh,shape,points,sizes)}
    if !file.pieces {return false}
    return append(points,..file.piece_points[:])==len(file.piece_points) && append(sizes,..file.piece_sizes[:])==len(file.piece_sizes)
}

// What an Auto collider of an entity is made as, by what its mesh stores of the colliders of its source and
// whether its body moves: Mesh for a collision mesh it stores, Hull for the shapes it stores (one piece
// each), else Mesh for its own triangles while it stays still and, while it moves, Auto: the convex pieces
// of a decomposition of them (collision_hulls decomposed). A generated mesh or a primitive that moves is a
// Hull: of its pieces, or of all its points. waiting: the file of its mesh is still being read.
@(private)
auto_kind :: proc(s:^Sync,e:core.Entity,moving:bool) -> (kind:Collider_Kind,waiting:bool) {
    static,has_mesh:=collider_static(s,e)
    if !has_mesh {return .Hull,false}
    file:^Mesh_File
    if file,waiting=mesh_file(s,static.mesh,.Hull);waiting {return}
    stored:=file!=nil?file.stored:asset.Stored_Collision.None
    if file==nil && static.mesh!={} {
        // The pieces a generated mesh was given are its shapes.
        points:=make([dynamic]geom.Vec3,context.temp_allocator)
        sizes:=make([dynamic]u32,context.temp_allocator)
        if host.assets_collision_hulls(s.app.assets,static.mesh,static.shape,&points,&sizes) {stored=.Shapes}
    }
    switch {
    case stored==.Mesh:  return .Mesh,false
    case stored==.Shapes:return .Hull,false
    case !moving:        return .Mesh,false
    case file!=nil:      return .Auto,false
    }
    return .Hull,false
}

// Whether a Hull, Mesh or Auto collider of an entity waits for what a job reads or builds of its mesh
// file or scaled tree. The body is made, or made again, in a later
// tick. It asks for what is missing. An Auto one is as auto_kind resolved it: still Auto, the convex
// pieces of its mesh.
@(private)
collider_geometry_waits :: proc(s:^Sync,e:core.Entity,collider:Collider,scale:[3]f32) -> bool {
    if collider.kind!=.Hull && collider.kind!=.Mesh && collider.kind!=.Auto || !core.has(s.colliders,e) {return false}
    static,has_mesh:=collider_static(s,e)
    if !has_mesh || static.mesh=={} {return false}
    file,waiting:=mesh_file(s,static.mesh,collider.kind==.Mesh?.Mesh:.Hull,collider.kind==.Auto)
    if waiting || collider.kind!=.Mesh {return waiting}
    if file!=nil && !file.found || file==nil && !host.assets_mesh_generated(s.app.assets,static.mesh) {return false}
    _,waiting=mesh_cached(s,static.mesh,static.shape,scale)
    return waiting
}

// A scaled collision tree. Only file geometry can wait for adoption.
@(private)
mesh_cached :: proc(s:^Sync,mesh:base.Asset_Id,shape:host.Shape,scale:[3]f32) -> (built:^sim.Mesh,waiting:bool) {
    meshes:=s.meshes
    file:^Mesh_File
    size,time,is_file:=mesh_file_version(s.app,mesh)
    generated:=host.assets_mesh_generated(s.app.assets,mesh)
    if mesh!={} {
        if s.app.assets==nil || !generated && !is_file {return}
        if is_file {
            file,waiting=mesh_file(s,mesh,.Mesh)
            if waiting || file==nil || !file.found {return}
        }
    }
    key:=Collider_Mesh_Key{mesh,mesh=={}?shape:host.Shape.None,scale}
    replaced:=false
    if known,found:=meshes.entries[key];found {
        if !host.content_available(s.app,&known.load) {return nil,true}
        if known.size==size && known.time==time {return known.built.triangles!=nil?&known.built:nil,false}
        replaced=true
        collider_mesh_free(known)
        delete_key(&meshes.entries,key)
    }
    entry,error:=new(Collider_Mesh,runtime.heap_allocator())
    if error!=nil {return}
    entry^={scale=scale,size=size,time=time,generated=generated,from=file,allocator=context.allocator}
    if _,error=map_insert(&meshes.entries,key,entry);error!=nil {
        free(entry,runtime.heap_allocator())
        return
    }
    building:=host.load_phase_begin(s.app,.Collision,host.LOAD_NO_ZONE)
    defer host.load_phase_end(s.app,building,1)
    meshes.built+=1
    if file!=nil {
        entry.allocator=runtime.heap_allocator()
        if !host.content_submit(s.app,&entry.load,collider_mesh_build,entry,replaces=replaced) {
            delete_key(&meshes.entries,key)
            collider_mesh_free(entry)
            return
        }
        if !host.content_available(s.app,&entry.load) {return nil,true}
    } else {
        // A shape may have been pruned since this tick ran. Rebuild it
        // from the same in-memory geometry as on the original tick.
        buffer:geom.Mesh_Buffer
        geom.mesh_buffer_init(&buffer,context.temp_allocator)
        _,found:=host.assets_collision(s.app.assets,mesh,shape,.Mesh,&buffer)
        for &position in buffer.positions {position*=scale}
        disabled:=host.assets_mesh_disabled_edges(s.app.assets,mesh)
        // Kept empty when it cannot be built: it is not tried again for every entity that shows it.
        if !found || !sim.mesh_build(&entry.built,{buffer.positions[:],buffer.indices[:],disabled,inside_out(scale)},entry.allocator) {entry.built={}}
    }
    return entry.built.triangles!=nil?&entry.built:nil,false
}

@(private="file")
collider_mesh_build :: proc(entry:^Collider_Mesh,worker:int) {
    context.allocator=runtime.heap_allocator()
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
    from:=&entry.from.geometry
    collider_tree_build(&entry.built,from.positions[:],from.indices[:],nil,entry.scale)
}

// The tree of the triangles of a Mesh collider, as the physics builds it and
// whoever makes one ahead holds it (collider_tree_build).
Collider_Tree :: sim.Mesh

// The tree of the triangles of a Mesh collider at a scale, as the physics
// builds it, for whoever makes the collision of a generated mesh ahead of the
// tick that names it (a job of the terrain): on any thread, in memory of the
// heap. False, with built empty, for triangles that make none.
collider_tree_build :: proc(built:^Collider_Tree,positions:[]geom.Vec3,indices:[]u32,disabled_edges:[]u8,scale:[3]f32) -> bool {
    context.allocator=runtime.heap_allocator()
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
    scaled:=make([]geom.Vec3,len(positions),context.temp_allocator)
    if len(scaled)!=len(positions) {built^={};return false}
    for position,at in positions {scaled[at]=position*scale}
    if !sim.mesh_build(built,{scaled,indices,disabled_edges,inside_out(scale)},runtime.heap_allocator()) {built^={};return false}
    return true
}

// Lets go of a tree collider_tree_build made that no collider took.
collider_tree_free :: proc(built:^Collider_Tree) {sim.mesh_release(built,runtime.heap_allocator())}

// Gives the tree collider_tree_build made of the triangles of a generated
// mesh at a scale: a Mesh collider that names the mesh at that scale takes it
// in the tick that asks, and builds none. The meshes own it from here on,
// until the mesh is released. False, with the tree let go, for a mesh that is
// not generated, one that has a tree at that scale already, or without memory.
collider_tree_give :: proc(meshes:^Collider_Meshes,assets:^host.Assets,mesh:base.Asset_Id,scale:[3]f32,built:^Collider_Tree) -> bool {
    defer if built.triangles!=nil {collider_tree_free(built)}
    key:=Collider_Mesh_Key{mesh,.None,scale}
    if meshes==nil || built.triangles==nil || !host.assets_mesh_generated(assets,mesh) || key in meshes.entries {return false}
    heap:=runtime.heap_allocator()
    entry,error:=new(Collider_Mesh,heap)
    if error!=nil {return false}
    entry^={scale=scale,generated=true,built=built^,allocator=heap}
    if _,error=map_insert(&meshes.entries,key,entry);error!=nil {
        entry.built={}
        free(entry,heap)
        return false
    }
    built^={}
    return true
}

// The distances a Volume collider is, as the physics keeps them and whoever makes them ahead of the tick that
// names them holds them: the ground of a terrain.
Collider_Volume :: sim.Sdf_Grid
Collider_Volume_Desc :: sim.Sdf_Desc

// Builds one on any thread, in memory of the heap. False for a description that is not valid or without
// memory; with no blocks where the surface crosses no cell: nothing collides there.
collider_volume_build :: proc(built:^Collider_Volume,desc:Collider_Volume_Desc) -> bool {
    return sim.sdf_build(built,desc,runtime.heap_allocator())
}

// Lets go of one that no collider took.
collider_volume_free :: proc(built:^Collider_Volume) {sim.sdf_release(built,runtime.heap_allocator())}

// Gives the distances to the physics under an id of their own, a generated mesh that nothing draws: a Volume
// collider whose Collider_Field names it takes them at its scale, and copies none. They never change: what
// digs into them gives others. The meshes own them from here on, until the mesh is released. False, with
// built as it was, without blocks or memory.
collider_volume_give :: proc(meshes:^Collider_Meshes,assets:^host.Assets,built:^Collider_Volume,label:="") -> (id:base.Asset_Id,ok:bool) {
    if meshes==nil || len(built.blocks)==0 || reserve(&meshes.volumes,len(meshes.volumes)+1)!=nil {return}
    id=host.assets_collision_generate(assets,built.aabb.min,built.aabb.max,label) or_return
    meshes.volumes[id]=built^
    built^={}
    return id,true
}

// What a slot of geometry of the simulation was made from. Colliders made from the same (kind, mesh or
// shape, scale (hull_signs of it for a hull) and rounding, of the same file) share the slot: the simulation counts the shapes that use
// it and frees it with the last one. Plain data in Physics_State, copied with the simulation.
@(private)
Geometry_Source :: struct {
    generation:u32, // of the slot it was made in; another generation: the slot holds something else
    kind:Collider_Kind,
    shape:host.Shape,
    mesh:base.Asset_Id,
    scale:[3]f32,
    round:f32,
    size,time:i64, // of the file of the mesh, as Collider_Mesh; zero for a generated one
    piece:u32, // of a hull made of convex pieces, from 1; 0 for the whole collider
}

@(private)
geometry_source_same :: proc "contextless" (a,b:Geometry_Source) -> bool {
    return a.kind==b.kind && a.shape==b.shape && a.mesh==b.mesh && a.scale==b.scale && a.round==b.round && a.size==b.size && a.time==b.time && a.piece==b.piece
}

// What the geometry of a collider is made from. False when the file of its mesh is unknown: then it is not
// shared.
@(private)
geometry_source_of :: proc(assets:^host.Assets,kind:Collider_Kind,static:render.Mesh_Renderer,scale:[3]f32,round:f32) -> (source:Geometry_Source,ok:bool) {
    source={kind=kind,shape=static.mesh=={}?static.shape:.None,mesh=static.mesh,scale=scale,round=round}
    if static.mesh!={} && !host.assets_mesh_generated(assets,static.mesh) {
        if assets==nil {return}
        file,found:=asset.registry_find(&assets.registry,static.mesh)
        if !found {return}
        source.size,source.time=file.size,file.time
    }
    return source,true
}

// A live slot made from the same source: hulls, then meshes (a flat hull is one), heightfields and volumes, in the
// order of Physics_State.geometry.
@(private)
geometry_shared :: proc(state:^Physics_State,source:Geometry_Source) -> (geometry:sim.Geometry,ok:bool) {
    w:=&state.world
    hulls,meshes,fields:=len(w.hulls),len(w.meshes),len(w.heightfields)
    for &known,at in state.sources {
        if known.generation==0 || !geometry_source_same(known,source) {continue}
        switch {
        case at<hulls:
            if w.hulls[at].generation!=known.generation {continue}
            return sim.Hull_Handle(base.handle_make(u32(at),known.generation)),true
        case at<hulls+meshes:
            if w.meshes[at-hulls].generation!=known.generation {continue}
            return sim.Mesh_Handle(base.handle_make(u32(at-hulls),known.generation)),true
        case at<hulls+meshes+fields:
            if w.heightfields[at-hulls-meshes].generation!=known.generation {continue}
            return sim.Heightfield_Handle(base.handle_make(u32(at-hulls-meshes),known.generation)),true
        case:
            if w.volumes[at-hulls-meshes-fields].generation!=known.generation {continue}
            return sim.Volume_Handle(base.handle_make(u32(at-hulls-meshes-fields),known.generation)),true
        }
    }
    return
}

// Writes down what a slot was made from. Without memory the slot is only not shared.
@(private)
geometry_remember :: proc(state:^Physics_State,geometry:sim.Geometry,source:Geometry_Source) {
    w:=&state.world
    total:=len(w.hulls)+len(w.meshes)+len(w.heightfields)+len(w.volumes)
    if len(state.sources)!=total && (resize(&state.sources,total)!=nil || resize(&state.source_stamps,base.chunks_of(total))!=nil) {return}
    at:=-1
    handle:base.Handle
    #partial switch g in geometry {
    case sim.Hull_Handle:        handle=base.Handle(g);at=int(base.handle_index(handle))
    case sim.Mesh_Handle:        handle=base.Handle(g);at=len(w.hulls)+int(base.handle_index(handle))
    case sim.Heightfield_Handle: handle=base.Handle(g);at=len(w.hulls)+len(w.meshes)+int(base.handle_index(handle))
    case sim.Volume_Handle:      handle=base.Handle(g);at=len(w.hulls)+len(w.meshes)+len(w.heightfields)+int(base.handle_index(handle))
    }
    if handle=={} || at<0 || at>=total {return}
    known:=source
    known.generation=base.handle_generation(handle)
    state.sources[at]=known
    slot_stamp(state,state.source_stamps[:],at)
}

// The scale a hull of a collider is made at: the signs of the scale of its entity, whose sizes its shapes
// take along their own axes (Shape_Desc.scale). The colliders of a mesh at every scale share its hulls.
@(private)
hull_signs :: proc "contextless" (scale:[3]f32) -> [3]f32 {
    return {scale.x<0?-1:1,scale.y<0?-1:1,scale.z<0?-1:1}
}

// Collision geometry of the Mesh_Renderer copied into the simulation: a mesh, heightfield or volume at the scale,
// a hull as hull_geometry makes it. A collider made from what another one already has takes its slot.
@(private)
collider_geometry :: proc(s:^Sync,l:^Link,kind:Collider_Kind,e:core.Entity,scale:[3]f32,round:f32) -> (geometry:sim.Geometry,origin:[3]f32,failure:Shape_Failure) {
    static,has_mesh:=collider_static(s,e)
    if !has_mesh {return {},{},.No_Mesh}
    source,shareable:=geometry_source_of(s.app.assets,kind,static,scale,round)
    if kind==.Hull {
        buffer:geom.Mesh_Buffer
        geom.mesh_buffer_init(&buffer,context.temp_allocator)
        if !collision_geometry(s,static.mesh,static.shape,.Hull,&buffer) {return {},{},.Mesh_Unreadable}
        geometry,failure=hull_geometry(s.state,buffer.positions[:],source,shareable,scale,round)
        l.hull,l.mesh=hull_parts(geometry)
        return
    }
    if kind==.Heightfield {
        field,found:=host.assets_heightfield(s.app.assets,static.mesh)
        if !found {return {},{},.No_Heightfield}
        if scale.x<0 || scale.y<0 || scale.z<0 {return {},{},.Mirrored_Heightfield}
        origin=field.origin*scale
        for value in origin {if value-value!=0 {return {},{},.No_Heightfield}}
    }
    if shareable {
        if shared,found:=geometry_shared(s.state,source);found {
            #partial switch g in shared {
            case sim.Mesh_Handle:        l.mesh=g
            case sim.Heightfield_Handle: l.heightfield=g
            case sim.Volume_Handle:      l.volume=g
            }
            return shared,origin,.None
        }
    }
    geometry,failure=collider_geometry_make(s,l,kind,static,scale)
    if failure==.None && shareable {geometry_remember(s.state,geometry,source)}
    return geometry,origin,failure
}

// The geometry of a hull of points, given in the frame of the mesh and shared through source: made at
// hull_signs of the scale and rounded by `round` (unscaled), its shapes taking the sizes along their axes;
// flat, which leaves no volume to scale, the mesh of its polygon at the scale itself. A geometry of the
// source at the signs of another scale that is a mesh tells that the hull is flat.
@(private)
hull_geometry :: proc(state:^Physics_State,points:[]geom.Vec3,source:Geometry_Source,shareable:bool,scale:[3]f32,round:f32) -> (geometry:sim.Geometry,failure:Shape_Failure) {
    w:=&state.world
    source:=source
    placed:=make([]geom.Vec3,len(points),context.temp_allocator)
    for at in ([2][3]f32{hull_signs(scale),scale}) {
        source.scale=at
        if shareable {
            if shared,found:=geometry_shared(state,source);found {
                if _,flat:=shared.(sim.Mesh_Handle);!flat || at==scale {return shared,.None}
                continue
            }
        }
        for point,i in points {placed[i]=point*at}
        if geometry,failure=hull_make(w,placed,round);failure!=.None {return}
        mesh,flat:=geometry.(sim.Mesh_Handle)
        if !flat || at==scale {
            if shareable {geometry_remember(state,geometry,source)}
            return geometry,.None
        }
        sim.mesh_destroy(w,mesh)
    }
    return {},.Hull
}

// A hull or the mesh of a flat one, as hull_geometry gives it, apart.
@(private)
hull_parts :: proc "contextless" (geometry:sim.Geometry) -> (hull:sim.Hull_Handle,mesh:sim.Mesh_Handle) {
    #partial switch g in geometry {
    case sim.Hull_Handle: hull=g
    case sim.Mesh_Handle: mesh=g
    }
    return
}

@(private) CONE_SIDES :: 12
#assert(2*CONE_SIDES<=COLLIDER_HULL_VERTICES)

// The one piece of a cone zone, as the points of its hull in the frame of the entity: its two ends, CONE_SIDES
// points around each and one at a tip. The scale the hull takes along each axis leaves it round, as volume does.
@(private)
cone_piece :: proc(zone:volume.Volume,scale:[3]f32,points:^[dynamic]geom.Vec3,sizes:^[dynamic]u32) {
    size:=linalg.abs(scale)
    across:=[2]f32{size.x>0?max(size.x,size.z)/size.x:1,size.z>0?max(size.x,size.z)/size.z:1}
    first:=len(points)
    for radius,end in zone.extents.xz {
        y:=end==0?-zone.extents.y:zone.extents.y
        for k in 0..<(radius>0?CONE_SIDES:1) {
            s,c:=mm.sincos_det(f32(k)*2*mm.PI/CONE_SIDES)
            append(points,geom.Vec3{radius*c*across.x,y,radius*s*across.y})
        }
    }
    append(sizes,u32(len(points)-first))
}

// What a shape of a hull collider is made of: its hull, or the mesh of a flat one.
@(private)
hull_or_mesh :: proc "contextless" (hull:sim.Hull_Handle,mesh:sim.Mesh_Handle) -> sim.Geometry {
    if hull!={} {return hull}
    return mesh
}

// Makes the hulls of a Hull collider whose mesh has several convex pieces, or of the sensor of an outline or a
// cone (zone_collider), as hull_geometry does (a flat piece is the mesh of its polygon): the first in l.hull or
// l.mesh, the others in a run of Physics_State.pieces, each of a mesh shared as a whole collider is;
// decomposed, the pieces of collision_hulls decomposed (an Auto collider that moves). pieces is false when
// the mesh has fewer than two: the collider is then one hull of all its points. On a failure the caller
// releases what was made.
@(private)
collider_pieces_make :: proc(s:^Sync,l:^Link,e:core.Entity,scale:[3]f32,round:f32,decomposed:=false) -> (pieces:bool,failure:Shape_Failure) {
    points:=make([dynamic]geom.Vec3,context.temp_allocator)
    sizes:=make([dynamic]u32,context.temp_allocator)
    static,has_mesh:=collider_static(s,e)
    source:Geometry_Source
    shareable:=false
    // A Hull without a Collider is the sensor of an outline or a cone zone (zone_collider).
    if !core.has(s.colliders,e) {
        zone,_:=core.get(s.volumes,e)
        if zone.shape==.Cone {
            cone_piece(zone,scale,&points,&sizes)
        } else if !zone_pieces(volume.spline_outline(s.splines,e),zone.extents.y,&points,&sizes) {return true,.Hull}
    } else {
        if !has_mesh || !collision_hulls(s,static.mesh,static.shape,&points,&sizes,decomposed) || len(sizes)<2 {return}
        source,shareable=geometry_source_of(s.app.assets,decomposed?.Auto:.Hull,static,scale,round)
    }
    run,taken:=pieces_take(s.state,len(sizes)-1)
    if !taken {return true,.Geometry_Budget}
    l.pieces=run
    from:=0
    for size,at in sizes {
        if int(size)>len(points)-from {return true,.Hull}
        piece:=points[from:][:size]
        from+=int(size)
        source.piece=u32(at+1)
        made:sim.Geometry
        if made,failure=hull_geometry(s.state,piece,source,shareable,scale,round);failure!=.None {return true,failure}
        if at==0 {
            l.hull,l.mesh=hull_parts(made)
        } else {
            entry:=&s.state.pieces[run.first+u32(at)-1]
            entry.hull,entry.mesh=hull_parts(made)
        }
    }
    return true,.None
}

// A free run of count entries of Physics_State.pieces, made at the end when none is.
@(private)
pieces_take :: proc(state:^Physics_State,count:int) -> (run:Piece_Run,ok:bool) {
    if count<=0 {return {},true}
    free:=0
    for piece,at in state.pieces {
        if piece!={} {free=0;continue}
        free+=1
        if free==count {return {u32(at+1-count),u32(count)},true}
    }
    first:=len(state.pieces)-free
    if first+count>int(max(u32)) || resize(&state.pieces,first+count)!=nil {return}
    return {u32(first),u32(count)},true
}

// The pieces after the first of a link; none when its run is not one of the state.
@(private)
pieces_of :: proc "contextless" (state:^Physics_State,l:^Link) -> []Piece {
    first,count:=int(l.pieces.first),int(l.pieces.count)
    if count==0 || first>len(state.pieces)-count {return nil}
    return state.pieces[first:][:count]
}

// Makes the geometry of a Mesh, Heightfield or Volume collider in a slot of its own.
@(private)
collider_geometry_make :: proc(s:^Sync,l:^Link,kind:Collider_Kind,static:render.Mesh_Renderer,scale:[3]f32) -> (geometry:sim.Geometry,failure:Shape_Failure) {
    w:=&s.state.world
    made:bool
    if kind==.Heightfield {
        field,_:=host.assets_heightfield(s.app.assets,static.mesh)
        l.heightfield,made=sim.heightfield_create(w,{field.heights,field.columns,field.rows,field.cell*scale,field.disabled_borders,field.holes,heightfield_surfaces(field),field.surfaces})
        if !made {return {},.Geometry_Budget}
        return l.heightfield,.None
    }
    if kind==.Volume {
        grid,found:=&s.meshes.volumes[static.mesh]
        if !found {return {},.No_Volume}
        l.volume,made=sim.volume_create_held(w,grid,scale)
        if !made {return {},.Geometry_Budget}
        return l.volume,.None
    }
    if built,_:=mesh_cached(s,static.mesh,static.shape,scale);built!=nil {
        l.mesh,made=sim.mesh_create_held(w,built)
        if !made {return {},.Geometry_Budget}
        return l.mesh,.None
    }
    buffer:geom.Mesh_Buffer
    geom.mesh_buffer_init(&buffer,context.temp_allocator)
    if !collision_geometry(s,static.mesh,static.shape,.Mesh,&buffer) {return {},.Mesh_Unreadable}
    for &position in buffer.positions {position*=scale}
    l.mesh,made=sim.mesh_create(w,{buffer.positions[:],buffer.indices[:],host.assets_mesh_disabled_edges(s.app.assets,static.mesh),inside_out(scale)})
    if !made {return {},.Geometry_Budget}
    return l.mesh,.None
}

// The hull of points in a slot of its own, rounded by round; a flat one is a mesh of its polygon.
@(private)
hull_make :: proc(w:^sim.World,points:[]geom.Vec3,round:f32) -> (geometry:sim.Geometry,failure:Shape_Failure) {
    made:bool
    built,error:=geom.hull_build(points,{max_vertices=COLLIDER_HULL_VERTICES},context.temp_allocator)
    if error!=.None {return {},.Hull}
    if geom.hull_is_flat(built) {
        // A polygon has no volume: it collides as a mesh of its triangles, from both sides, and adds no mass.
        triangles:[6*(COLLIDER_HULL_VERTICES-2)]u32
        corners:=len(built.vertices)
        fan:=3*(corners-2)
        for i in 1..<corners-1 {
            triangles[3*(i-1)+1],triangles[3*(i-1)+2]=u32(i),u32(i+1)
            triangles[fan+3*(i-1)+1],triangles[fan+3*(i-1)+2]=u32(i+1),u32(i)
        }
        mesh:sim.Mesh_Handle
        mesh,made=sim.mesh_create(w,{vertices=built.vertices,indices=triangles[:2*fan]})
        if !made {return {},.Geometry_Budget}
        return mesh,.None
    }
    if len(built.vertices)>255 || len(built.faces)>255 || len(built.face_vertices)>255 {return {},.Hull}
    counts:[255]u8
    indices:[255]u8
    used:=0
    for face,at in built.faces {
        counts[at]=u8(face.vertex_count)
        for vertex in built.face_vertices[face.first_vertex:][:face.vertex_count] {
            indices[used]=u8(vertex)
            used+=1
        }
    }
    desc:=sim.Hull_Desc{built.vertices,counts[:len(built.faces)],indices[:used]}
    hull:sim.Hull_Handle
    hull,made=sim.hull_create(w,desc,round)
    if !made && round>0 {
        // Without the rounding it builds: the radius leaves it no core.
        if sharp,built_sharp:=sim.hull_create(w,desc);built_sharp {
            sim.hull_destroy(w,sharp)
            return {},.Convex_Radius
        }
    }
    if !made {return {},.Geometry_Budget}
    return hull,.None
}

// Releases geometry after its shape is gone: the slot goes with the last shape that uses it, and stays for
// the others.
@(private)
geometry_release :: proc(s:^Sync,l:^Link) {
    w:=&s.state.world
    if l.hull!={} {sim.hull_destroy(w,l.hull)}
    if l.mesh!={} {sim.mesh_destroy(w,l.mesh)}
    if l.heightfield!={} {sim.heightfield_destroy(w,l.heightfield)}
    if l.volume!={} {sim.volume_destroy(w,l.volume)}
    for &piece in pieces_of(s.state,l) {
        if piece.hull!={} {sim.hull_destroy(w,piece.hull)}
        if piece.mesh!={} {sim.mesh_destroy(w,piece.mesh)}
        piece={}
    }
    l.hull,l.mesh={},{}
    l.heightfield,l.volume={},{}
    l.pieces={}
}



// The convex pieces of the column over an outline (geom.polygon_convex_partition), each from half under the
// loop to half over it, as the points of their hulls in the frame of the entity. False for a loop that
// does not split.
@(private)
zone_pieces :: proc(outline:[]mm.Path_Point,half:f32,points:^[dynamic]geom.Vec3,sizes:^[dynamic]u32) -> bool {
    loop:=make([]geom.Vec2,len(outline),context.temp_allocator)
    for p,i in outline {loop[i]={p.position.x,p.position.z}}
    indices:=make([dynamic]u32,context.temp_allocator)
    counts:=make([dynamic]u32,context.temp_allocator)
    if geom.polygon_convex_partition(loop,{len(loop)},&indices,&counts)<=0 {return false}
    first:=0
    for count in counts {
        for index in indices[first:][:count] {
            p:=loop[index]
            append(points,geom.Vec3{p.x,-half,p.y},geom.Vec3{p.x,half,p.y})
        }
        append(sizes,2*count)
        first+=int(count)
    }
    return true
}
