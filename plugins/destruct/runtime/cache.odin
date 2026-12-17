package destruct

import "base:intrinsics"
import "base:runtime"
import "core:math/linalg"
import "mirai:asset"
import "mirai:core"
import "mirai:host"
import physics "plugins:physics/runtime"
import render "mirai:engine/render"
import "mirai:std/base"
import "mirai:std/geom"
import "mirai:std/jobs"

// What the application derives from the destructibles of a world: the cut of
// each mesh into pieces, the geometry and the generated mesh of every piece,
// and the bodies each broken one is drawn on. None of it is the state of the
// world, so none is copied: it is rebuilt from the components and from the
// simulation, and each world keeps its own. Fracture replay needs the prepared
// pieces and scratch to apply the journal again and remirror a restored body.
@(storage,life="world_host",replay_driver)
Destruct_Cache :: struct {
    epoch:u32,                // of the simulation the entries were made for
    ready:bool,
    pass:u32,
    entries:core.Entity_Map(Entry), // by destructible
    seen:[Watched]core.Seen,  // of what a destructible is made of, and of the groups: what changed is looked at again
    role:core.Network_Role,   // the destructibles were looked at for
    infos:[]physics.Piece_Info,   // the pieces of the destructible being looked at
    visual_of:[]i32,          // by piece id: its visual in the entry of its destructible, -1 none
    marks:[]u32,              // by body slot: equal to mark for the bodies already taken in the pass under way
    body_of:[]i32,            // by body slot: index of its body in the entry being mirrored
    firsts:[]i32,             // one piece of each body of a destructible
    mark:u32,
    bodies:[dynamic]Body_Draw, // the bodies a mirror makes, before they replace those of the entry
    impacts:[dynamic]physics.Break_Event, // replayed impacts of one tick of a destructible, applied together
    slicer:geom.Slicer,
    bounded:geom.Mesh_Buffer,
    halves:[2]geom.Mesh_Buffer,
}

@(private)
Watched :: enum u8 {Destructible,Rigid_Body,Collider,Mesh_Renderer,Groups}

// A body of a broken destructible and the pieces drawn on it.
@(private)
Body_Draw :: struct {
    body:physics.Body_Handle,
    entity:core.Entity,   // the destructible for group 0, the Destructible_Group of one that came off, NONE for debris
    group:u32,
    first,count:i32,      // its pieces in Entry.drawn
    debris:bool,
    center:[3]f32,        // of mass of its pieces, in the frame of the body: where its entity stands
    volume:f32,           // m3 of its pieces
    previous,current:physics.Body_Pose, // at the tick before posed, and at posed: what a frame between them draws
    posed:u64,            // tick of current; max: none yet
    expire:u64,           // tick at which debris disappears; max: never
    fade:[2]f32,          // 1 shown, 0 gone, at the ticks of previous and current
}

DEBRIS_FADE_SECONDS :: 0.5 // debris fades out over the last of its lifetime

// The pieces a mesh is cut into. A job writes it while counter is pending;
// after that it is kept, so making the destructible again costs no new cut.
@(private)
Prepared :: struct {
    key:Prepared_Key,
    source:geom.Mesh_Buffer, // the mesh in the frame of the entity, at its size; empty once cut
    sites:[dynamic][3]f32,
    fracture:geom.Fracture,
    desc:geom.Site_Desc,
    error:geom.Fracture_Error,
    interior:u32,
    anchors:[dynamic]bool,
    connection_strength:[dynamic]f32,
    counter:jobs.Counter,
}

// What a cut depends on.
@(private)
Prepared_Key :: struct {
    pieces:u32,
    seed:u64,
    pattern:Destruct_Pattern,
    mesh:base.Asset_Id,
    fracture:base.Asset_Id,
    shape:host.Shape,
    scale:[3]f32,
    interior:u32,
}

// The geometry of a piece: a view of the cut it came from, or its own after a cut, and the mesh made
// of it once for the renderer.
@(private)
Visual :: struct {
    piece:i32,            // physics.Piece_Info.id; -1 for a half no piece took yet
    center:[3]f32,        // of the piece it was made for: a slot that holds another piece is made again
    volume:f32,
    source:i32,           // piece of the fracture; -1 for a half of a cut
    geometry:geom.Mesh_Buffer,
    mesh:base.Asset_Id,   // generated the first time the piece is drawn; zero before, or without geometry
    halves:[2]i32,        // visuals of the halves in front of and behind the plane it was cut by; -1 before
    plane:geom.Plane,     // of that cut, once both halves have their geometry; zero before
}

@(private)
Entry :: struct {
    prepared:^Prepared,
    visuals:[dynamic]Visual,
    bodies:[dynamic]Body_Draw,                      // of the broken destructible, as the last mirror found them
    drawn:[dynamic]i32,                             // the visual of each piece on them, body after body
    generated:[asset.MESH_MAX_SLOTS]base.Asset_Id,  // material of each slot of the meshes of the pieces
    slots:u32,                                      // material slots of those meshes; the last is the interior
    event:physics.Break_Event,                       // the strongest applied in event_tick: what Fracture tells
    event_tick:u64,
    pass:u32,                                       // the last tick that looked at it
    mirrored:bool,                                  // its bodies were taken from this entry
    restated:bool,                                  // a state replaced its pieces: its bodies are looked at again
}

// Frees the memory of the cache and the meshes it made.
cache_destroy :: proc(assets:^host.Assets,job_system:^jobs.Job_System,cache:^Destruct_Cache) {
    cache_reset(assets,job_system,cache)
    destruct_cache_free(cache)
}

@(private)
scratch_free :: proc(cache:^Destruct_Cache) {
    delete(cache.infos);delete(cache.visual_of);delete(cache.marks);delete(cache.body_of);delete(cache.firsts)
    cache.infos,cache.visual_of,cache.marks,cache.body_of,cache.firsts=nil,nil,nil,nil,nil
}

// Frees the memory of the cache when the application ends: its meshes go with the assets.
destruct_cache_free :: proc(cache:^Destruct_Cache) {
    for &entry in cache.entries.values {entry_free(&entry)}
    core.entity_map_destroy(&cache.entries);delete(cache.bodies);delete(cache.impacts)
    scratch_free(cache)
    geom.slicer_destroy(&cache.slicer)
    geom.mesh_buffer_destroy(&cache.bounded)
    for &half in cache.halves {geom.mesh_buffer_destroy(&half)}
    cache^={}
}

// What the cache derived for a World that is freed goes with it.
@(step="release")
destruct_release :: proc(cache:^Destruct_Cache,assets:^host.Assets,job_system:^jobs.Job_System) {
    if cache!=nil {cache_reset(assets,job_system,cache)}
}

// Releases what the cache derived, for a simulation that was replaced: every destructible is looked at again.
@(private)
cache_reset :: proc(assets:^host.Assets,job_system:^jobs.Job_System,cache:^Destruct_Cache) {
    for &entry in cache.entries.values {entry_release(assets,job_system,&entry)}
    core.entity_map_clear(&cache.entries)
    cache.seen={}
}

// Scratch for the pieces and the bodies a simulation holds, reserved once for each size of it.
@(private)
cache_make :: proc(cache:^Destruct_Cache,room:physics.Breakable_Room) -> bool {
    pieces,bodies:=max(room.pieces,1),max(room.bodies,1)
    if cache.ready && len(cache.infos)==pieces && len(cache.marks)==bodies {return true}
    scratch_free(cache)
    infos,infos_error:=make([]physics.Piece_Info,pieces)
    visual_of,visual_error:=make([]i32,pieces)
    marks,marks_error:=make([]u32,bodies)
    body_of,body_error:=make([]i32,bodies)
    firsts,firsts_error:=make([]i32,pieces)
    if infos_error!=nil || visual_error!=nil || marks_error!=nil || body_error!=nil || firsts_error!=nil || reserve(&cache.bodies,bodies)!=nil || reserve(&cache.impacts,max(room.events,1))!=nil {
        delete(infos);delete(visual_of);delete(marks);delete(body_of);delete(firsts)
        return false
    }
    for &at in visual_of {at=-1}
    cache.infos,cache.visual_of,cache.marks,cache.body_of,cache.firsts=infos,visual_of,marks,body_of,firsts
    cache.mark=0
    if !cache.ready {
        geom.slicer_init(&cache.slicer)
        geom.mesh_buffer_init(&cache.bounded)
        for &half in cache.halves {geom.mesh_buffer_init(&half)}
        cache.ready=true
    }
    return true
}

@(private)
entry_find :: proc(cache:^Destruct_Cache,e:core.Entity) -> ^Entry {
    return cache==nil?nil:core.entity_map_get(&cache.entries,e)
}

// The entry of a destructible; a new one for one that has none. nil without memory for it.
@(private)
entry_take :: proc(cache:^Destruct_Cache,e:core.Entity) -> ^Entry {
    if entry:=core.entity_map_get(&cache.entries,e);entry!=nil {return entry}
    entry,_:=core.entity_map_put(&cache.entries,e,Entry{})
    return entry
}

// Ends the geometry of the pieces and the meshes made of it.
@(private)
visuals_release :: proc(assets:^host.Assets,entry:^Entry) {
    for &visual in entry.visuals {
        if visual.mesh!={} && assets!=nil {host.assets_mesh_release(assets,visual.mesh)}
        geom.mesh_buffer_destroy(&visual.geometry)
    }
    clear(&entry.visuals);clear(&entry.drawn);clear(&entry.bodies)
}

@(private)
prepared_release :: proc(job_system:^jobs.Job_System,entry:^Entry) {
    p:=entry.prepared
    if p==nil {return}
    jobs.wait(job_system,jobs.OWNER,&p.counter)
    geom.mesh_buffer_destroy(&p.source)
    delete(p.sites)
    geom.fracture_destroy(&p.fracture)
    delete(p.anchors);delete(p.connection_strength)
    free(p)
    entry.prepared=nil
}

// Ends an entry: its geometry, its meshes and its cut. Taking it out of the cache is the caller's.
@(private)
entry_release :: proc(assets:^host.Assets,job_system:^jobs.Job_System,entry:^Entry) {
    visuals_release(assets,entry)
    prepared_release(job_system,entry)
    entry_free(entry)
}

// The memory of an entry whose meshes went with the assets and whose cut was released.
@(private)
entry_free :: proc(entry:^Entry) {
    for &visual in entry.visuals {geom.mesh_buffer_destroy(&visual.geometry)}
    delete(entry.visuals);delete(entry.bodies);delete(entry.drawn)
    entry^={}
}

// The material slots of the meshes of the pieces: those of the mesh of the
// entity, each with the material the entity shows in it (render.slot_material),
// and one more, the last, for the faces the fracture opens.
@(private)
slots_of :: proc(assets:^host.Assets,d:Destructible,static:render.Mesh_Renderer,given:render.Material_Slots) -> (slots,interior:u32,generated:[asset.MESH_MAX_SLOTS]base.Asset_Id) {
    slots=1
    found:^host.Assets_Mesh
    if static.mesh!={} && assets!=nil {
        if found=host.assets_mesh(assets,static.mesh);found!=nil && found.slot_count>0 {slots=found.slot_count}
    }
    for slot in 0..<int(slots) {generated[slot]=render.slot_material(static,given,found,slot)}
    interior=min(slots,asset.MESH_MAX_SLOTS-1)
    generated[interior]=d.interior!={}?d.interior:generated[0]
    return
}

// Starts cutting the mesh of a destructible into pieces. The geometry is
// read here; the cut runs as a job, which a thread of the application takes or
// whoever waits for its counter runs. False when there is no geometry to cut.
@(private)
prepare_start :: proc(assets:^host.Assets,job_system:^jobs.Job_System,entry:^Entry,d:Destructible,static:render.Mesh_Renderer,scale:[3]f32,interior:u32) -> bool {
    p:=entry.prepared
    if p==nil {
        allocated,error:=new(Prepared)
        if error!=nil {return false}
        p=allocated
        geom.mesh_buffer_init(&p.source)
        p.sites=make([dynamic][3]f32)
        geom.fracture_init(&p.fracture)
        p.anchors=make([dynamic]bool)
        p.connection_strength=make([dynamic]f32)
        entry.prepared=p
    } else {
        // The job of what it was cut from before may still be writing.
        jobs.wait(job_system,jobs.OWNER,&p.counter)
    }
    p.key,p.error={},.None
    clear(&p.anchors);clear(&p.connection_strength)
    geom.mesh_buffer_clear(&p.source)
    if d.fracture!={} {
        if !prepare_authored(assets,p,d,static,scale,interior) {p.error=.Invalid_Mesh;return false}
        return true
    }
    if !host.assets_geometry(assets,static.mesh,static.shape,&p.source,true) {p.error=.Invalid_Mesh;return false}
    for &position in p.source.positions {position*=scale}
    for &normal in p.source.normals {normal=linalg.normalize0(normal/scale)}
    lo,hi:=geom.mesh_bounds(p.source.positions[:])
    if resize(&p.sites,int(d.pieces))!=nil {p.error=.Invalid_Mesh;return false}
    p.desc={pattern=geom.Site_Pattern(d.pattern),seed=d.seed,lo=lo,hi=hi,center=0.5*(lo+hi)}
    p.interior=interior
    p.key={pieces=d.pieces,seed=d.seed,pattern=d.pattern,mesh=static.mesh,shape=static.shape,scale=scale,interior=interior}
    jobs.run(job_system,jobs.OWNER,.Background,prepare_job,p,&p.counter)
    // Without other threads nobody would cut them while the ticks go on.
    if jobs.worker_count(job_system)==1 {jobs.wait(job_system,jobs.OWNER,&p.counter)}
    return true
}

@(private)
prepare_job :: proc(p:^Prepared,worker:int) {
    geom.sites_generate(p.sites[:],p.desc)
    p.error=geom.mesh_fracture(&p.fracture,geom.mesh_buffer_view(&p.source),p.sites[:],{interior_material=p.interior})
    geom.mesh_buffer_clear(&p.source)
}

@(private)
prepared_pending :: proc(p:^Prepared) -> bool {return jobs.pending(&p.counter)}

// The visual of a piece of a destructible, by its id, and its index; nil when it has none.
@(private)
visual_find :: proc(cache:^Destruct_Cache,entry:^Entry,piece:i32) -> (^Visual,i32) {
    if piece<0 || int(piece)>=len(cache.visual_of) {return nil,-1}
    at:=cache.visual_of[piece]
    if at<0 || int(at)>=len(entry.visuals) || entry.visuals[at].piece!=piece {return nil,-1}
    return &entry.visuals[at],at
}

@(private)
visual_mesh :: proc(entry:^Entry,visual:^Visual) -> (result:geom.Mesh) {
    if visual.source>=0 && entry.prepared!=nil {
        if int(visual.source)>=len(entry.prepared.fracture.pieces) {return}
        return geom.fracture_piece_mesh(&entry.prepared.fracture,int(visual.source))
    }
    return geom.mesh_buffer_view(&visual.geometry)
}

// A new visual, -1 without memory for it.
@(private)
visual_add :: proc(entry:^Entry) -> i32 {
    if _,err:=append(&entry.visuals,Visual{piece=-1,source=-1,halves={-1,-1}});err!=nil {return -1}
    geom.mesh_buffer_init(&entry.visuals[len(entry.visuals)-1].geometry)
    return i32(len(entry.visuals)-1)
}

// Gives a visual to a piece: its id finds it from then on.
@(private)
visual_take :: proc(cache:^Destruct_Cache,assets:^host.Assets,entry:^Entry,at:i32,piece:physics.Piece_Info) {
    visual:=&entry.visuals[at]
    if visual.center!=piece.center || visual.volume!=piece.volume {
        // The slot holds another piece than the one its mesh was made for.
        if mesh:=visual_mesh_drop(visual);mesh!={} && assets!=nil {host.assets_mesh_release(assets,mesh)}
    }
    visual.piece,visual.center,visual.volume=piece.id,piece.center,piece.volume
    cache.visual_of[piece.id]=at
}

// The mesh a visual drops when its geometry changes: the caller releases it.
@(private)
visual_mesh_drop :: proc(visual:^Visual) -> base.Asset_Id {
    dropped:=visual.mesh
    visual.mesh={}
    return dropped
}

// Notes the geometry of a piece of the cut: kept when the slot still holds the piece it was made for.
// False without memory to note it.
@(private)
visual_source :: proc(cache:^Destruct_Cache,assets:^host.Assets,entry:^Entry,piece:physics.Piece_Info) -> bool {
    visual,at:=visual_find(cache,entry,piece.id)
    if visual!=nil && visual.center==piece.center && visual.volume==piece.volume && visual.source==piece.source {return true}
    if visual==nil {
        at=visual_add(entry)
        if at<0 {return false}
        visual=&entry.visuals[at]
    }
    if mesh:=visual_mesh_drop(visual);mesh!={} && assets!=nil {host.assets_mesh_release(assets,mesh)}
    geom.mesh_buffer_clear(&visual.geometry)
    // Its halves keep their slots for the next cut of it.
    visual.source,visual.plane=piece.source,{}
    visual_take(cache,assets,entry,at,piece)
    return true
}

// visual_source for the pieces of the cut of an entity, which is told when one found no memory.
@(private)
visuals_source :: proc(cache:^Destruct_Cache,assets:^host.Assets,problems:^core.Problems,e:core.Entity,entry:^Entry,pieces:[]physics.Piece_Info) {
    noted:=true
    for piece in pieces {
        if piece.source>=0 && !visual_source(cache,assets,entry,piece) {noted=false}
    }
    if !noted {core.report(problems,e,"destruct.memory","out of memory for the geometry of the pieces of its Destructible: they collide, and are not drawn; free memory")}
}

// The geometry of a half: the piece it was cut from is cut once by that plane, and both halves are kept,
// so the other half finds its geometry made. False when the piece it came from has none, or without memory.
@(private)
visual_cut :: proc(cache:^Destruct_Cache,assets:^host.Assets,entry:^Entry,piece:physics.Piece_Info) -> bool {
    if visual,_:=visual_find(cache,entry,piece.id);visual!=nil && visual.center==piece.center && visual.volume==piece.volume {return true}
    _,parent:=visual_find(cache,entry,piece.parent)
    if parent<0 {return false}
    plane:=geom.Plane{piece.cut_normal,piece.cut_offset}
    // The plane a parent was cut by is zero until a cut of it made both halves.
    if entry.visuals[parent].plane!=plane {
        for side in 0..<2 {
            if entry.visuals[parent].halves[side]>=0 {continue}
            half:=visual_add(entry)
            if half<0 {return false}
            entry.visuals[parent].halves[side]=half
        }
        halves:=entry.visuals[parent].halves
        source:=visual_mesh(entry,&entry.visuals[parent])
        if entry.visuals[parent].source>=0 {
            visual_hull(&cache.bounded,source) or_return
            source=geom.mesh_buffer_view(&cache.bounded)
        }
        _,error:=geom.mesh_slice(&cache.slicer,source,plane,&cache.halves[0],&cache.halves[1],
                                 {cap_material=entry.slots-1})
        cut:=error==.None
        for half,side in halves {
            v:=&entry.visuals[half]
            if mesh:=visual_mesh_drop(v);mesh!={} && assets!=nil {host.assets_mesh_release(assets,mesh)}
            // Its geometry changes: a cut of it made before no longer holds.
            v.piece,v.source,v.plane=-1,-1,{}
            if !cut || !visual_hull(&v.geometry,geom.mesh_buffer_view(&cache.halves[side])) {
                geom.mesh_buffer_clear(&v.geometry)
                cut=false
            }
        }
        entry.visuals[parent].plane=cut?plane:{}
    }
    at:=entry.visuals[parent].halves[piece.front?0:1]
    if len(entry.visuals[at].geometry.indices)==0 {return false}
    visual_take(cache,assets,entry,at,piece)
    return true
}

// The hull retains source vertices. At a seam use the corner whose triangle
// faces most like the new face, so caps keep their own material and normals.
@(private)
visual_hull :: proc(out:^geom.Mesh_Buffer,mesh:geom.Mesh) -> bool {
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
    hull:=physics.breakable_piece_hull(mesh.positions) or_return
    count:=3*(len(hull.face_vertices)-2*len(hull.faces))
    geom.mesh_buffer_clear(out)
    if reserve(&out.positions,count)!=nil || reserve(&out.indices,count)!=nil ||
       reserve(&out.normals,count)!=nil || reserve(&out.materials,count/3)!=nil ||
       len(mesh.uvs)>0 && reserve(&out.uvs,count)!=nil ||
       len(mesh.colors)>0 && reserve(&out.colors,count)!=nil {return false}
    for face,i in hull.faces {
        loop:=hull.face_vertices[face.first_vertex:][:face.vertex_count]
        normal:=hull.planes[i].normal
        for k in 1..<len(loop)-1 {
            for vertex,corner in ([3]u32{loop[0],loop[k],loop[k+1]}) {
                point:=hull.vertices[vertex]
                source,material:=hull.sources[vertex],u32(0)
                best:=min(f32)
                for index,at in mesh.indices {
                    if mesh.positions[index]!=point {continue}
                    tri:=mesh.indices[at-at%3:][:3]
                    a,b,c:=mesh.positions[tri[0]],mesh.positions[tri[1]],mesh.positions[tri[2]]
                    score:=linalg.dot(normal,linalg.normalize0(linalg.cross(b-a,c-a)))
                    if score<=best {continue}
                    best,source=score,index
                    if len(mesh.materials)>0 {material=mesh.materials[at/3]}
                }
                if corner==0 {append(&out.materials,material)}
                append(&out.indices,u32(len(out.positions)))
                append(&out.positions,point)
                append(&out.normals,len(mesh.normals)>0?mesh.normals[source]:normal)
                if len(mesh.uvs)>0 {append(&out.uvs,mesh.uvs[source])}
                if len(mesh.colors)>0 {append(&out.colors,mesh.colors[source])}
            }
        }
    }
    return true
}

// The mesh of a piece for the renderer, made the first time it is asked, without levels of detail: zero
// when the piece has no geometry or the mesh could not be made.
@(private)
visual_mesh_of :: proc(assets:^host.Assets,entry:^Entry,visual:^Visual) -> base.Asset_Id {
    if visual.mesh!={} || assets==nil {return visual.mesh}
    mesh:=visual_mesh(entry,visual)
    if len(mesh.indices)==0 {return {}}
    visual.mesh,_=host.assets_mesh_generate(assets,mesh,entry.generated[:entry.slots],options={no_lods=true,label="fractured piece"})
    return visual.mesh
}
