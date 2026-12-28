package terrain

import "base:runtime"
import "core:math/linalg"
import "core:slice"
import "core:time"
import "mirai:asset"
import "mirai:core"
import render "mirai:engine/render"
import scene "mirai:engine/scene"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/jobs"
import mm "mirai:std/math"
import "mirai:std/spatial"

@(component,far)
Terrain :: struct {
    source:base.Asset_Id `mirai:"kind=.terrain"`,
    revision:u32 `mirai:"readonly,hidden"`, // of its source, as edits leave it: what the undo of the editor gives back with an edit
    solid:bool,
    ground:base.Entity_Id, // of a Volume: the Id of the Heightfield terrain it joins, which leaves the cells under its box to it; 0: none
}
TERRAIN_DEFAULT :: Terrain{solid=true}

@(component,life="runtime")
Terrain_Chunk :: struct {
    owner:core.Entity `mirai:"transient"`,
    coord:[3]i32 `mirai:"transient"`, // of its first chunk
    revision:u32 `mirai:"transient"`,
    lod:Chunk_Lod `mirai:"transient"`, // the level its mesh shows, and of its sides
    depth:u8 `mirai:"transient"`,      // 0: a chunk; above, a node of the quadtree that covers 2^depth chunks a side
    joined:bool `mirai:"transient"`,   // built from a join: a Heightfield chunk with cells a Volume takes, a Volume chunk in its band, or a chunk on a side another terrain shares; neither displaced nor replaced by a preview
}

// What a terrain collides with, apart from what it shows: a node of a
// Heightfield, with the heights a Collider_Field of the physics names
// (collision.odin), or of a Volume, with the triangles it names
// (volume_collision.odin).
@(component,life="runtime")
Terrain_Collider :: struct {
    owner:core.Entity `mirai:"transient"`,
    node:u32 `mirai:"transient"`,     // of the quadtree of its terrain: a chunk, or a node above them
    revision:u32 `mirai:"transient"`, // the change of its node its heights or triangles were read at
    exact:bool `mirai:"transient"`,   // a Heightfield: every sample of a chunk; else the coarse grid over its region
}

@(storage,life="setting")
Terrain_Settings :: struct {
    sources:u32 `mirai:"advanced"`,
    chunks:u32 `mirai:"advanced"`, // pieces the terrains show, chunks and nodes of their quadtrees: past it, the farthest show coarser nodes
    samples:u32 `mirai:"advanced"`,
    requests:u32 `mirai:"advanced"`, // edits, layer changes and saves a tick can ask for, and digs it reports; past it they are dropped and reported
    collision_distance:f32 `mirai:"unit=m"`, // a terrain collides only within it of a simulation source (scene.Simulation_Sources) and under its bodies; whatever it is, only what Physics_Settings has room for collides; 0: everywhere, or of Volumes with more to collide with than that room, what fits around the simulation sources (volumes_reach); below 0: everywhere
    resident_distance:f32 `mirai:"unit=m"`,  // chunks farther from every streaming source (scene.Streaming_Sources) let go of their mesh and pages, and nodes of the quadtree show in their place; a terrain collides with its chunks around its simulation sources and its bodies, and with nodes over the rest; 0: every chunk stays while the pages of every source fit in samples, else those that fit around a source (resident_reach); below 0: every chunk stays
    displacement_distance:f32 `mirai:"unit=m"`, // Heightfield chunks at level 0 within it of the view raise the heights of the textures of their layers (Terrain_Layer.displacement); 0: none
    displacement_detail:u32 `mirai:"max=4,advanced"`, // times a cell of a displaced chunk splits in two along each side; 0: until it is DISPLACEMENT_CELL wide (displacement_detail_of)
}
TERRAIN_SETTINGS_DEFAULT :: Terrain_Settings{sources=16,chunks=4096,samples=8*1024*1024,requests=256,displacement_distance=32}

@(storage)
Terrain_Data :: struct {
    entries:[dynamic]Data_Source,
    settings:Terrain_Settings,
    epoch:u32 `mirai:"transient"`,
    ready:bool,
    samples:u32 `mirai:"transient"`,
    registry:u64 `mirai:"transient"`, // the revision of the registry of the assets when the stamps were last compared
    stats:Terrain_Data_Stats `mirai:"transient"`,
    pages_taken:u64 `mirai:"transient"`, // the jobs of pages taken, read or not (pages_stamp)
    room:int `mirai:"transient"`,        // bytes the free slots of work hold for their next build (work_release)
    // The jobs that read these sources, which go with them when the World is
    // swapped; what changes or frees the sources waits for them first. Behind
    // pointers, as loads: what a job writes is not read with the storage
    // until work_take takes it.
    work:[]^Work_Slot `mirai:"transient"`,
    memo:^Page_Memo `mirai:"transient"`, // what they decoded last, which copies of this data and what shows it share
    jobs:^jobs.Job_System, // that runs them; nil: each runs where it is made
    unread:[dynamic]base.Asset_Id `mirai:"transient"`, // sources a load could not read: none waits for them until the registry changes
    // The resident that builds for these sources, which a copy names too, and
    // its serial then: the World of a copy shows what it built (resident_sync).
    link:^Resident_Link,
    link_serial:u64 `mirai:"transient"`,
    // Where the call of terrain_update that runs counts what it waits for and
    // takes, and of it the calls of its phase; nil outside it.
    counts:^Terrain_Resident_Stats,
    phase:^Terrain_Phase_Stats,
}

// An immutable terrain source and its prepared coarse grid and bounds.
Source_Load :: struct {
    using input:host.Content_File,
    entry:Data_Source,
    room:int, // samples its pages may take: the job reads them all when they fit, ahead of sources_hold
    ok:bool,
    timing:Work_Timing,
}
Terrain_Data_Stats :: struct {loads,edits,saves,pages_read,pages_left:u64}
Data_Source :: struct {
    id:base.Asset_Id,
    stamp:File_Stamp, // of the file the source was read from
    source:Source,
    change:u32,     // advances with each change of the source: an edit, a layer, a reading of its file
    versions:[]u32, // of each chunk: the change it last took
    quad:Quad,
    nodes:[]u32,     // of each node of the quadtree above the chunks: the last change of a chunk it covers
    roots:[]u64, // bits from the first Volume root: a possible surface or an edit
    edits:[]u64, // fingerprints of the changes affecting each piece, independent of page residency
    borders:[]u32, // and of those a terrain beside it reads, by zone of each chunk on a side (border_first)
    content:u64, // the same changes over the whole source
    whole_cost:int, // source_whole_cost as it was loaded
    dirty:[]bool,    // by chunk and node
    pending:[dynamic]u32,
    leaving:[PAGES_LEAVING][2][3]int `mirai:"transient"`, // regions of samples something stopped reading: their pages may go (pages_leave)
    leaving_count:int `mirai:"transient"`,
    whole:bool `mirai:"transient"`, // pages came that no piece asked for, as those of the World it was copied from: the next look is at all of it
    held:bool `mirai:"transient"`,  // every page is in memory and none leaves (sources_hold)
    ground:Ground_Marks, // where the ground it gives changed since terrain_update last announced it
    allocator:runtime.Allocator, // of versions, nodes, edits, borders and dirty
}

// Where the editor brushes a source, in its space: the chunks of its terrains
// within radius of center over x and z show as chunks, not as the nodes over
// them, so that what a stroke changes shows on them. Radius 0: nowhere.
// While a stroke is held, low and high hold over x and z what it changed so
// far, which is not in Terrain_Data until it is confirmed.
@(storage)
Terrain_Focus :: struct {source:base.Asset_Id,center:[3]f32,radius:f32,stroke:bool,low,high:[2]f32}

Edit_Request :: struct {owner:core.Entity,brush:Brush} // owner none: the terrain the brush touches; the brush is in the world
Save_Request :: struct {owner:core.Entity,path:[512]u8 `mirai:"text"`}
Layer_Request :: struct {owner:core.Entity,change:Layer_Change}
@(storage,queue)
Terrain_Requests :: struct {edits:core.Queue(Edit_Request),saves:core.Queue(Save_Request),layers:core.Queue(Layer_Request)}

// Asks for an edit of a terrain with a brush in the world, on the next tick:
// the same call carves, adds, raises, flattens or paints a Heightfield or a
// Volume. owner: the terrain to edit; none: the one the brush touches. What
// is wrong with the brush comes back and nothing is asked (edit_error_fix
// says how to fix it); a brush the terrain under it lacks is a problem of
// that terrain when the edit is applied. What it took out comes in
// Terrain_Digs.
dig :: proc(requests:^Terrain_Requests,brush:Brush,owner:=core.NONE) -> Edit_Error {
    if brush.alpha!=nil {return .Alpha}
    if error:=brush_check(brush);error!=.None {return error}
    core.offer(&requests.edits,Edit_Request{owner,brush})
    return .None
}
// Sets layer index of the source of a terrain, or adds one with index equal
// to its count. An index below 0 or from LAYERS_MAX is refused.
request_layer :: proc(requests:^Terrain_Requests,owner:core.Entity,index:int,layer:Terrain_Layer) {
    if index<0 || index>=LAYERS_MAX {core.refuse(&requests.layers);return}
    core.offer(&requests.layers,Layer_Request{owner,{index=u32(index),layer=layer}})
}
// Takes layer index away from the source of a terrain; what it covered goes
// to the others. An index below 0 or from LAYERS_MAX is refused.
request_layer_remove :: proc(requests:^Terrain_Requests,owner:core.Entity,index:int) {
    if index<0 || index>=LAYERS_MAX {core.refuse(&requests.layers);return}
    core.offer(&requests.layers,Layer_Request{owner,{index=u32(index),remove=true}})
}
request_save :: proc(requests:^Terrain_Requests,owner:core.Entity,path:string="") {
    if len(path)>=512 {core.refuse(&requests.saves);return}
    request:=Save_Request{owner=owner}
    asset.text_set(request.path[:],path)
    core.offer(&requests.saves,request)
}

// The room of the requests of a tick, and what did not fit in it.
@(step="input fixed",loops="game editor",stage="begin")
terrain_requests_serve :: proc(requests:^Terrain_Requests,settings:Terrain_Settings,problems:^core.Problems) {
    capacity,setting:=int(settings.requests),"Terrain_Settings.requests"
    core.queue_serve(&requests.edits,capacity,problems,"terrain.requests","terrain edits",setting)
    core.queue_serve(&requests.layers,capacity,problems,"terrain.requests","terrain layer changes",setting,"a layer change names a layer from 0 to below LAYERS_MAX")
    core.queue_serve(&requests.saves,capacity,problems,"terrain.requests","terrain saves",setting,"a save names a path shorter than 512 bytes")
}

// The metres of the world in one of a terrain whose axes it scales by scale
// (each above 0), for a brush of kind on a source of a kind: across x and z,
// which a disc over them needs equal, and up y, which a shape of Add and
// Carve and any brush of a Volume, which measure in three dimensions, need
// equal to them too. Scale when they are not; across and up are then still
// those of x and y.
brush_scale :: proc "contextless" (scale:[3]f32,source:Source_Kind,kind:Brush_Kind) -> (across,up:f32,error:Edit_Error) {
    equal :: proc "contextless" (a,b:f32) -> bool {return abs(a-b)<=max(a,b)*SCALE_TOLERANCE}
    across,up=max(scale.x,1e-6),max(scale.y,1e-6)
    solid:=source==.Volume || kind==.Add || kind==.Carve
    if !(scale.x>0 && scale.y>0 && scale.z>0) || !equal(scale.x,scale.z) || solid && !equal(scale.x,scale.y) {error=.Scale}
    return
}
// How far apart two scales of a terrain may be, as a part of the larger, to be one.
SCALE_TOLERANCE :: f32(1e-4)

// A brush of the world as the terrain at place, of a source of kind, reads
// it, and the other way: lengths across by its scale across, the metres
// Raise, Lower and Noise move the surface and the steps of a Terrace by its
// scale up (brush_scale, whose error it returns).
brush_local :: proc(brush:Brush,place:mm.Transform,kind:Source_Kind) -> (Brush,Edit_Error) {
    across,up,error:=brush_scale(linalg.abs(place.scale),kind,brush.kind)
    return brush_placed(brush,linalg.inverse(mm.transform_matrix(place)),mm.quat_inverse(place.rotation),1/across,1/up),error
}
brush_world :: proc(brush:Brush,place:mm.Transform,kind:Source_Kind) -> (Brush,Edit_Error) {
    across,up,error:=brush_scale(linalg.abs(place.scale),kind,brush.kind)
    return brush_placed(brush,mm.transform_matrix(place),place.rotation,across,up),error
}
@(private)
brush_placed :: proc(brush:Brush,to:matrix[4,4]f32,rotation:quaternion128,across,up:f32) -> (moved:Brush) {
    moved=brush
    c,d:=brush.center,brush.delta
    moved.center=(to*[4]f32{c.x,c.y,c.z,1}).xyz
    moved.delta=(to*[4]f32{d.x,d.y,d.z,0}).xyz
    // That of Paint is a weight.
    if brush.kind!=.Paint {moved.target=(to*[4]f32{c.x,brush.target,c.z,1}).y}
    moved.rotation=rotation*(brush.rotation==0?1:brush.rotation)
    moved.radius*=across
    moved.extent*=across
    moved.blend*=across
    moved.scale*=across
    moved.interval*=up
    #partial switch brush.kind {
    case .Raise,.Lower,.Noise: moved.amount*=up
    }
    return
}

// What an edit of a world that plays took out of a terrain: what stopped
// being solid in a Volume, or what a Heightfield lowered. terrain keeps
// nothing of it: a game gives it back as it likes (an inventory, points,
// dust, pieces that fly out).
Terrain_Dig :: struct {
    owner:core.Entity,
    source:base.Asset_Id,
    center:[3]f32 `mirai:"unit=m"`,      // in the world: the middle of what it took
    radius:f32 `mirai:"unit=m"`,         // from center to about the farthest of it
    volume:f32,                          // cubic metres
    layers:[LAYERS_MAX]f32,              // cubic metres of each layer; without layers, all of it is the first
    materials:[LAYERS_MAX]base.Asset_Id, // of those layers; without layers, the material of the source
}

// What digs and replays took out, in order since the reader last ran.
@(storage)
Terrain_Digs :: struct {using queue:core.Events(Terrain_Dig)}

// The dig of the last edit of the source of entry, if it took something out.
@(private)
dig_push :: proc(digs:^Terrain_Digs,owner:core.Entity,entry:^Data_Source,worlds:^core.Table(core.World_Transform,$A)) {
    s:=&entry.source
    d:=s.dug
    if !(d.volume>0) {return}
    place:=mm.TRANSFORM_IDENTITY
    if world,found:=core.get(worlds,owner);found {place=world.transform}
    scale:=max(abs(place.scale.x),abs(place.scale.y),abs(place.scale.z))
    dig:=Terrain_Dig{owner=owner,source=entry.id,volume=d.volume,layers=d.layers}
    dig.center=mm.transform_point(place,d.sum/d.volume)
    dig.radius=(linalg.length(d.high-d.low)*0.5+s.cell)*scale
    for i in 0..<int(s.layer_count) {dig.materials[i]=s.layers[i].material}
    core.push(&digs.queue,dig)
}

// The meshes of the pieces of the terrains of a world: each world keeps its
// own. Each terrain keeps a mesh per chunk and node of the quadtree of its
// source (Resident_Source), at the levels its views ask for; the data of a
// source is one for every terrain that shows it.
@(storage,life="world_host",replay_driver)
Terrain_Resident :: struct {
    loads:[dynamic]^Source_Load,
    hold_room:int, // samples left for the pages of a source to come, while the World holds all of its own (sources_hold)
    writes:[dynamic]Terrain_Write,
    geometry:map[base.Asset_Id]^Ground_Geometry,
    cover_changed:bool,
    epoch:u32,
    assets:^host.Assets,
    sources:[dynamic]Resident_Source,
    owners:[dynamic]Resident_Owner,
    ready:bool,
    pass:u32,
    gc_shapes:[4]core.Shape, // of the transforms, the chunks, the ids and the terrains at the last prune
    gc_parents:core.Seen,
    shown:[2]core.Seen, // Terrain and Material_Values after the owners last showed their chunks
    stats:Terrain_Resident_Stats,
    lod_views:[LOD_VIEWS][3]f32, // where the views were at the last evaluation of levels
    lod_lenses:[LOD_VIEWS]mm.Mat4, // clip from camera-relative world space for far Volumes
    lod_view_count:int,
    looked:bool, // at least one view had a viewport over a terrain at the last evaluation
    entering:bool, // this call evaluated the first view, or one that jumped
    wait:bool,     // this call waits for what is urgent: out of Play, at the first view and as a view jumps
    lod_stamp:[2]u64, // the count of owners, marks
    lod_simulation,lod_sources:[scene.SOURCES_MAX]scene.Source, // the simulation and the streaming sources at the last evaluation
    lod_simulation_count,lod_source_count:int,
    lod_seen:core.Seen,    // the transforms
    marks:u64,        // advances when what the levels or the unloaded ground are chosen from changes: a page another terrain reads, a source, an owner, a chunk that empties, fills or goes (levels_follow)
    lod_distances:[2]f32, // collision and resident of Terrain_Settings then, the resident one as settings_reach gives it
    volumes_reach:f32,    // of this call: how far from a simulation source Volumes collide when the settings leave it to them; 0: everywhere
    focus:Terrain_Focus,  // then
    room:Collider_Room,
    cut:bool,               // what the owners show is to be chosen again: the cuts or what is built changed
    order:[dynamic]Pending_Piece, // the pieces of every source a call schedules, by what comes first
    turn:bool,              // a piece waits for others to give back pages: those after it take none in this call
    splits:[dynamic]Split,  // the nodes an evaluation looks at: the order of the budget and of the colliders
    places:[dynamic]Lod_Place, // of each owner: what resident_lod sees it from, empty outside it, whose sources may go after it
    placed:int,             // the owners there were when their sides were found (owners_sides); -1: one of them went
    around:spatial.Dynamic_Tree, // the boxes of those that may meet another, by owner
    lod_pass:u32,           // the evaluations of levels so far: the one that last looked at a node (Owner_Node.visit)
    stack:[dynamic]u32,     // the nodes an owner's walk is still to look at
    moves:[dynamic]Volume_Move, // what takes the Volumes to what the simulation wants of them, in the call that chose it (volume_cover)
    rest:[dynamic]Volume_Move, // those of them not of this call, by what comes first
    targets:[dynamic]u32,   // the nodes one of them builds
    built:[dynamic]Volume_Built, // what was built ahead for the moves to come (volume_keep)
    opening:bool,           // no terrain collides yet in the World: this call waits for all that will (volume_cover)
    looks,left:bool,        // this call looks at what to build ahead; the last look found no job for all of it (volume_looks)
    resting:[dynamic][3]f32, // where those of the sections that are loaded and off wait to be on
    bodies:[dynamic][3]f32, // where the bodies that move and the characters are, in the world, at the last call
    border:Piece_Border,    // of a node, while its pages are looked for
    picking:bool,           // chunks keep their triangles on the CPU: while the world does not play, for the picking of the editor
    group:u64,              // the groups pieces_show has gathered so far
    members:[dynamic]Draw_Member,   // of the group it gathers
    grounds_full:bool,      // the entities that collide are taken again from the World (grounds_recover)
    covered:u32,            // the call that last chose what collides (grounds_update): the marks of its Ground_Pieces are of it
    grounds_seen:[2]core.Seen, // Terrain_Collider and Collider_Field as grounds_update left them: written by someone else since, the same
    ground_heights:[dynamic]f32, // of the coarse ground of a node, while it goes to the assets
    ground_holes:[dynamic]u8,    // and the cells it leaves out
    link:^Resident_Link,    // what the data it builds for names it by (resident_sync)
    shares:^Piece_Shares,   // of the meshes and textures it shows with residents it adopted from or that adopted from it; nil: none
}
// stale: results of jobs whose chunk changed while they ran; starved: nodes
// under the simulation left without the collider Physics_Settings had no
// slot for.
// visited: the nodes the last evaluation of levels looked at.
Terrain_Resident_Stats :: struct {
    built,reused,released,stale,starved,evicted:u64,meshes,visited:u32,
    fixed,visual:Terrain_Phase_Stats, // the calls of the fixed phase, which the simulation reads, and of the others
    builds,levels,pages,loads,grounds:Terrain_Job_Stats, // the jobs taken: the builds of pieces, the cluster levels of those shown before them, the pages read, the sources read, the ground of chunks read
    pending:Terrain_Pending,
}
// What the calls of terrain_update of a phase did. Times are of the clock of
// the main thread and only told: nothing is chosen from them.
Terrain_Phase_Stats :: struct {
    calls:u64,
    chosen:u64,   // calls that chose again what each terrain wants and shows (resident_lod)
    rounds:u64,   // urgent rounds that took a build
    urgent:u64,   // builds made and taken by the same call: roots, the ground the simulation needs
    waited:u64,   // jobs a call stood waiting for: those builds, what collides under the simulation or changed, what reads a source that changes, a source that loads
    wait_ns:u64,  // how long, blocked or running the job itself: never the sum of what the threads ran
    pages:u64,    // regions of pages a call read itself, for a build that could not wait
    taken:u64,    // builds that only show, taken once their jobs ended
    left:u64,     // of those, the times one stayed for a later call: PUBLISH_VERTICES, PUBLISH_TIME
    meshes:u64,   // meshes published to the assets
    vertices,indices:u64, // of them
    draws:u64,    // instances made of the pieces that show (visual_draws)
    colliders:u64, // colliders given to the nodes that collide
    exact,coarse:u64, // heights given to that ground: every sample of a chunk, the coarse grid over a node
}
// What the jobs of a kind cost, counted when a call takes them. Each ran on a
// thread of its own: the times add up over jobs that ran at once, and are the
// wait of no call (Terrain_Phase_Stats.wait_ns).
Terrain_Job_Stats :: struct {
    count:u64,
    queued_ns:u64,  // from asked for to begun: a thread for it
    ran_ns:u64,
    held_ns:u64,    // from ended to taken: the call of its phase, the bound of a call
    longest_ns:u64, // the longest of them ran
}
// The pieces that waited when the last call that started jobs ended, by what
// for: each waits for one thing.
Terrain_Pending :: struct {
    working:u32, // the job that builds it
    staged:u32,  // built: the pieces beside it that show with it (pieces_show)
    pages:u32,   // its pages, read in jobs
    blocked:u32, // room for its pages in Terrain_Settings.samples: in no call until a page comes or goes, or in none (piece_blocked)
    slots:u32,   // a free slot: half stay for what cannot wait, and background builds share the workers (work_slot)
    turn:u32,    // a piece of a Volume, until the jobs that run leave room for the blocks it reads
}
Resident_Chunk :: struct {
    mesh:base.Asset_Id,
    revision:u32,
    edits:u32,              // data_edits at publication, independent of page arrivals
    built,wanted:Chunk_Key, // what the mesh shows, and what the owners ask for
    distance:f32,           // to the nearest view of its owners, at the last evaluation
    reach:f32,              // its distance over the resident distance of the nearest viewer: resident up to 1
    resident:bool,          // a piece an owner wants, or a root of a streamed source: wanted with a mesh
    visible:bool,           // an owner shows it
    urgent:bool,            // it covers where nothing shows (resident_cut): first of all, and what a call that waits (Terrain_Resident.wait) waits for
    covers:bool,            // a node that would cover where nothing shows: before any chunk
    shown:bool,             // what it built is published: a mesh, or none for an empty chunk
    bare:bool,              // its mesh shows without its levels (piece_levels): built in a call that waited for it, it is built again with them
    working:bool,           // a job builds it
    maps:Piece_Maps,        // the textures of the maps of its mesh (surface.odin)
    shape:Piece_Shape,
    next:Staged_Piece,      // a build published to the assets that waits to show (pieces_show)
    dirty:bool,             // in Resident_Source.pending
    listed:bool,            // in Resident_Source.staged
    group:u64,              // Terrain_Resident.group when pieces_show last looked at it
    surface:u32,            // data_version when the directory of its Volume was last looked at there; 0: not yet
    empty:bool,             // it held no surface then (piece_empty)
    waits:u64,              // coming_stamp while jobs read every page it lacks, until one of them ends (pages_wake); pages_stamp when the budget had no room for them, or budget_stamp when they would never fit: looked at again once it changes (terrain_schedule)
}
// What a node collides with, whatever piece shows there: of a Heightfield
// its entity and the heights it takes (collision.odin); of a Volume its
// entity and its triangles, or the triangles built for a move that waits
// (volume_collision.odin).
Ground_Piece :: struct {
    entity:core.Entity, // none: it does not collide
    mesh:base.Asset_Id, // its heights alone (host.assets_heightfield_generate), or its triangles alone (host.assets_collision_generate)
    revision:u32,       // data_edits of its node when they were read
    join:u64,           // wanted then
    wanted:u64,         // a key of what it reads past its samples (ground_key, volume_ground_key), in the last call that looked at it
    exact:bool,         // a Heightfield: every sample of a chunk; else the coarse grid over its region
    empty:bool,         // a Volume: its region held no triangle at revision and join
    built:u32,          // a Volume: its place in Terrain_Resident.built, plus one; 0: none
    failed:u32,         // a Volume: the call (Terrain_Resident.pass) in which its job could not build it
    seen:u32,           // the last call (Terrain_Resident.pass) that looked at it: marks are of that call
    marks:bit_set[Cover_Mark;u8],
}
// A build of a piece published to the assets, until it shows with the
// neighbors whose shared edges change with it.
Staged_Piece :: struct {mesh:base.Asset_Id,maps:Piece_Maps,shape:Piece_Shape,revision:u32,built:Chunk_Key,ready:bool,shared:bool,bare:bool} // shared: maps are those the piece shows; bare: as Resident_Chunk.bare
// A piece is built again when its level, its border or what it joins changes.
// border: a hash of the levels of the border of a node (Piece_Border).
Chunk_Key :: struct {
    lod:Chunk_Lod,
    preview:bool, // temporary coverage until the chunks arrive, without cluster levels
    border:u64,
    tiles:u64,    // page-sized tiles of source samples in a Heightfield node
    join:u64,     // what it builds from its joins (join_cut_key, Terrain_Join.hash), 0 none
}
Resident_Source :: struct {
    id:base.Asset_Id,
    owner:core.Entity,       // the terrain whose pieces these are
    quad:Quad,
    chunks:Slots(Resident_Chunk) `mirai:"generated"`, // by node: the chunks, then the nodes of the quadtree
    grounds:Slots(Ground_Piece) `mirai:"generated"`,  // by node: what it collides with there
    collides:bool,           // a Volume: grounds may hold an entity or triangles (volumes_sweep)
    deep:[]bool,             // by chunk: it shows well within the reach of a viewer
    changed:[dynamic]u32,    // nodes published or let go since the owner last showed them
    pending:[dynamic]u32,    // nodes whose mesh may show something else than what is wanted
    staged:[dynamic]u32,     // nodes whose next build waits to show
    near:f32,                // the nearest of its roots (piece_near), at the last evaluation
    override:render.Material_Values, // of its layers
    override_info:Source_Info,         // the layers it was made from
    override_assets:[2]u64,            // and the revision and structure of the assets
    table:base.Asset_Id,               // the texture of the table of its layers (layers_table) in override
    table_pixels:[4*LAYERS_TEXELS*LAYERS_MAX]u8, // what it holds
    join:Terrain_Join,
}
Resident_Owner :: struct {
    drawing:bool,
    anchor:mm.Vec3,
    draw_at:mm.Mat4,
    entity:core.Entity,
    source:base.Asset_Id,
    quad:Quad,
    kind:Source_Kind,
    nodes:Slots(Owner_Node),   // by node: what this terrain wants and shows of it
    changed:[dynamic]u32, // nodes it began or stopped showing since it last published
    visit:[dynamic]u32,   // the nodes the last evaluation looked at, by index: those the walk from its roots reached, with what holds a state
    kept:[dynamic]u32,
    sides:[SIDES]Owner_Side, // the terrains beside it (adjacency.odin)
    place:Owner_Place, // what they were found from
    entry_at,source_at:u32, // where its source was last among those of the data and of the resident (owner_entry, owner_source)
    material:base.Asset_Id,          // its chunks without holes show, piece_material
    tint:render.Material_Values,     // the color and the light of its entity, which its chunks take
    override:render.Material_Values, // of its layers: what its chunks show over them
    look:u64,                        // of the materials its pieces show, when they were last drawn (visual_assets_changed); 0: not yet
    solid:bool,
    held:bool, // of a section that is loaded and off: what it collides with comes in turns before it is on
    far:bool,  // of a section that is not loaded (scene.Far_Kept): its far form alone, without colliders
    started:bool, // the first visual cut is known
    full:bool, // shows every chunk again, not only the changed ones
}
// A node as one terrain sees it. The pieces it wants (cut) cover its source
// once: the roots, and the children of each node it opens. What it shows
// (visible) follows them as they are built: a region keeps what it showed
// until all that replaces it is.
Owner_Node :: struct {
    distance,reach:f32, // from its views and viewers, as Resident_Chunk
    resident:bool,      // a chunk it needs as a chunk: near its viewers, or every one of a terrain that does not stream (resident_needed)
    want:bool,          // a node that would open: a chunk under it is resident
    preview:bool,       // part of the first visible cut while the chunks arrive
    open:bool,          // its children are wanted in its place
    initial:bool,       // open in the first cut
    cut:bool,           // wanted as a piece
    visible:bool,       // shown
    blocked:bool,       // an ancestor has no mesh yet to close with
    covering:bool,      // it or a node above it is shown
    covered:bool,       // what it covers is shown
    can:bool,           // what it covers can show as wanted
    entity:core.Entity, // editor picking entity shared by pieces with this origin
    pass:u32,           // of the call that last showed it: once a call
    draw:u32,           // one more than its place in Terrain_Visual.draws, if it draws (visual_drawn)
    visit:u32,          // of the evaluation of levels that last looked at it (Terrain_Resident.lod_pass)
}
// Something an owner may open, or a chunk that may collide, in order.
@(private)
Split :: struct {near,far:f32,depth:i32,owner,node:u32}

// What the registry of the assets records of the file of a source: it
// differs once the file changes, on disk or in the memory of the registry
// (an edit, undo, its write, a change outside the editor).
File_Stamp :: host.File_Stamp

terrain_stamp :: host.file_stamp

terrain_file :: proc(a:^host.Assets,id:base.Asset_Id,allocator:=context.temp_allocator) -> (path:string,found:bool) {
    file:=asset.registry_find(&a.registry,id) or_return
    return asset.registry_file_path(&a.registry,file.path,allocator),true
}

// Reads the source of a terrain as the registry of the assets holds it: what
// its memory holds until the file is written, or the file. A paged source keeps
// its compressed blocks when Play copies it from the editor.
terrain_read :: proc(s:^Source,a:^host.Assets,id:base.Asset_Id,allocator:=context.allocator,paged:=false) -> bool {
    if paged {
        record,found:=asset.registry_find(&a.registry,id)
        if !found || record.kind!=TERRAIN_KIND {return false}
        if _,held:=asset.registry_memory_find(&a.registry,record.path);!held {
            path:=asset.registry_file_path(&a.registry,record.path,context.temp_allocator)
            front:asset.Asset
            if asset.asset_load(&front,path,a.allocator)!=.None {return false}
            defer asset.asset_close(&front)
            loaded,ok:=source_read(s,&front,&a.types,allocator,path,coarse=true)
            return ok && loaded==id
        }
    }
    file:asset.Asset
    if host.assets_file(a,id,TERRAIN_KIND,&file)!=.None {return false}
    defer asset.asset_close(&file)
    loaded,ok:=source_read(s,&file,&a.types,allocator,coarse=paged)
    return ok && loaded==id
}
terrain_source :: proc(data:core.Ref(Terrain_Data),id:base.Asset_Id) -> ^Source {
    for &entry in data.entries {if entry.id==id {return &entry.source}}
    return nil
}

// The height of the surface of a Heightfield source at a local point x,z,
// over the triangles its collider has. ok is false for another kind, outside
// the source, or where its page is not in memory: there no chunk is resident.
terrain_height :: proc(data:core.Ref(Terrain_Data),id:base.Asset_Id,x,z:f32) -> (height:f32,ok:bool) {
    s:=terrain_source(data,id)
    if s==nil {return}
    return source_height_held(s,x,z)
}

// The change of the data of every source of a world: it advances with each
// edit, layer, reading of a file and page that comes into memory.
terrain_data_change :: proc(data:core.Ref(Terrain_Data)) -> (change:u64) {
    for &entry in data.entries {change+=u64(entry.change)}
    return change+u64(data.epoch)<<32
}

// The change of the data of a source: it advances with each edit, layer and
// reading of its file. 0 for a source that is not loaded.
terrain_change :: proc(data:core.Ref(Terrain_Data),id:base.Asset_Id) -> u32 {
    for &entry in data.entries {if entry.id==id {return entry.change}}
    return 0
}

@(private)
data_find :: proc(data:^Terrain_Data,id:base.Asset_Id) -> ^Data_Source {
    for &entry in data.entries {if entry.id==id {return &entry}}
    return nil
}
@(private)
data_entry_free :: proc(entry:^Data_Source) {
    source_destroy(&entry.source)
    allocator:=entry.allocator if entry.allocator.procedure!=nil else context.allocator
    delete(entry.versions,allocator);delete(entry.nodes,allocator);delete(entry.roots,allocator);delete(entry.edits,allocator);delete(entry.borders,allocator);delete(entry.dirty,allocator);delete(entry.pending)
    entry^={}
}
terrain_data_free :: proc(data:^Terrain_Data) {
    work_wait(data)
    delete(data.unread)
    for &entry in data.entries {data_entry_free(&entry)}
    delete(data.entries)
    work_free(data)
    link_let_go(data.link)
    data^={}
}
// The sources of a World whose entities were all replaced, as loading a scene
// does: read again from the assets. The epoch tells the resident meshes.
terrain_data_reset :: proc(data:^Terrain_Data) {
    epoch:=data.epoch+1;if epoch==0 {epoch=1}
    terrain_data_free(data)
    data.epoch=epoch
}
// The copy holds the pages src holds, so it lets go of what its jobs made of
// others; a collision job with copies of its own goes on (work_views_own).
terrain_data_copy :: proc(dst,src:^Terrain_Data) -> bool {
    if dst==src {return true}
    for slot in dst.work {
        if slot.kind==.None || slot.kind==.Solid && slot.private {continue}
        work_await(dst,dst.jobs,&slot.counter)
        work_release(dst,slot)
    }
    dst.ready=false
    if resize(&dst.unread,len(src.unread))!=nil {return false}
    copy(dst.unread[:],src.unread[:])
    if !data_match(dst,src) {return false}
    dst.samples=0
    for &entry,i in src.entries {
        target:=&dst.entries[i]
        if !entry_copy(target,&entry) {return false}
        target.held=entry.held
        dst.samples+=u32(source_cost(&target.source))
    }
    epoch:=max(dst.epoch,src.epoch)+1;if epoch==0 {epoch=1}
    for slot in dst.work {slot.epoch=epoch}
    dst.settings,dst.ready,dst.stats,dst.epoch,dst.registry=src.settings,src.ready,src.stats,epoch,src.registry
    // What the resident of src built for it is what the copy shows.
    if dst.link!=src.link {
        link_hold(src.link)
        link_let_go(dst.link)
        dst.link=src.link
    }
    dst.link_serial=src.link_serial
    if dst.memo==nil {dst.memo=page_memo_hold(src.memo)}
    return true
}

// Gives dst an entry for each source of src, at the place src has it: the
// one it held of the same id, wherever it was. Those src lacks go, once
// their jobs end; the rest go on, for no job knows the place of its source.
@(private)
data_match :: proc(dst,src:^Terrain_Data) -> bool {
    if reserve(&dst.entries,max(len(src.entries),int(src.settings.sources)))!=nil {return false}
    for i:=len(dst.entries)-1;i>=0;i-=1 {
        entry:=&dst.entries[i]
        if entry.id!={} && data_find(src,entry.id)!=nil {continue}
        work_drop(dst,entry.id)
        data_entry_free(entry)
        unordered_remove(&dst.entries,i)
    }
    for &entry,i in src.entries {
        at:=i
        for at<len(dst.entries) && dst.entries[at].id!=entry.id {at+=1}
        if at==len(dst.entries) && append(&dst.entries,Data_Source{})!=1 {return false}
        if at!=i {slice.swap(dst.entries[:],at,i)}
    }
    return true
}

terrain_data_swap :: proc(a,b:^Terrain_Data) {
    if a==b {return}
    epoch:=max(a.epoch,b.epoch)+1;if epoch==0 {epoch=1}
    slice.ptr_swap_non_overlapping(a,b,size_of(Terrain_Data))
    a.epoch,b.epoch=epoch,epoch
}
// The chunks and nodes of the quadtree of the source of entry.
// A Heightfield its file did not give its coarse data to (one made
// in memory) measures it reading every page once.
@(private)
data_chunks_allocate :: proc(entry:^Data_Source,allocator:runtime.Allocator,js:^jobs.Job_System=nil,worker:=jobs.OWNER) -> bool {
    entry.allocator=allocator
    entry.quad=quad_of(&entry.source)
    chunks,total:=entry.quad.first[1],quad_total(&entry.quad)
    error:runtime.Allocator_Error
    entry.versions,error=make([]u32,chunks,allocator)
    if error!=nil {return false}
    entry.nodes,error=make([]u32,total-chunks,allocator)
    if error!=nil {return false}
    entry.edits,error=make([]u64,total,allocator)
    if error!=nil {return false}
    entry.borders,error=make([]u32,border_first(&entry.source,entry.source.kind==.Volume?SIDES:4),allocator)
    if error!=nil {return false}
    entry.dirty,error=make([]bool,total,allocator)
    if error!=nil {return false}
    entry.pending,error=make([dynamic]u32,0,total,allocator)
    if error!=nil {return false}
    entry.whole_cost=source_whole_cost(&entry.source)
    for &version in entry.versions {version=entry.change}
    for &version in entry.nodes {version=entry.change}
    s:=&entry.source
    // A source read again in another shape has no edits either.
    borders_seed(entry,u64(s.samples.x)|u64(s.samples.y)<<20|u64(s.samples.z)<<40)
    if s.kind==.Volume {
        first:=entry.quad.first[entry.quad.depth]
        entry.roots,error=make([]u64,base.bits_words(total-first),allocator)
        if error!=nil {return false}
        for i in first..<total {
            low,high:=piece_pages_region(s,&entry.quad,i)
            if volume_region_sign(s,low,high,true)==0 {base.bits_set(entry.roots,i-first)}
        }
    }
    data_ground_mark(entry,{},{int(s.samples.x)-1,int(s.samples.y)-1,int(s.samples.z)-1})
    return entry.source.kind!=.Heightfield || coarse_ready(&entry.source) || source_coarse_build(&entry.source,js,worker)
}

@(private)
entry_copy :: proc(target,entry:^Data_Source) -> bool {
    if !data_source_copy(&target.source,&entry.source) || !data_chunks_copy(target,entry) {return false}
    dst,src:=&target.source,&entry.source
    if resize(&dst.scratch,len(src.scratch))!=nil {return false}
    copy(dst.scratch[:],src.scratch[:])
    dst.dug=src.dug
    target.ground,target.content,target.whole_cost=entry.ground,entry.content,entry.whole_cost
    target.id,target.stamp,target.change=entry.id,entry.stamp,entry.change
    target.whole=true
    return true
}

// One immutable source per file version. Only the adopted generation can
// install it. Its compressed blocks are shared by every snapshot and view.
@(private)
data_load_begin :: proc(resident:^Terrain_Resident,app:^host.App,id:base.Asset_Id,replaces:=false,ahead:=false) -> ^Source_Load {
    load:=host.content_file(app,&resident.loads,id,TERRAIN_KIND,source_load_job,replaces=replaces,ahead=ahead)
    if load!=nil && load.ticket.start!=nil {load.room=resident.hold_room}
    return load
}

// A job: the source of a load, its coarse grid and its chunks, in memory of its own.
@(private)
source_load_job :: proc(load:^Source_Load,worker:int) {
    context.allocator=runtime.heap_allocator()
    load.timing.asked=time.tick_now()
    types:asset.Types
    asset.types_init(&types,context.allocator)
    defer asset.types_destroy(&types)
    work_timing_begin(&load.timing)
    defer work_timing_end(&load.timing)
    zone:=work_zone(load.ticket.system,worker,"terrain source read")
    front:asset.Asset
    defer host.assets_source_free(&load.file)
    opened:=host.assets_source_open(&load.file,&front)==.None
    defer if opened {asset.asset_close(&front)}
    id:base.Asset_Id
    read:=false
    if opened {id,read=source_read(&load.entry.source,&front,&types,context.allocator,load.file.path,coarse=true)}
    base.profile_end(zone)
    if !read || id!=load.id {return}
    load.entry.id,load.entry.stamp,load.entry.change=load.id,load.stamp,1
    zone=work_zone(load.ticket.system,worker,"terrain source pieces")
    load.ok=data_chunks_allocate(&load.entry,context.allocator,load.ticket.system,worker)
    // What cannot be read here is read, and told, where the World takes it.
    s:=&load.entry.source
    if load.ok && load.entry.whole_cost<=load.room {_=source_region_read(s,{},s.field.size-1)}
    base.profile_end(zone)
}

@(private)
data_load_end :: proc(data:^Terrain_Data,load:^Source_Load,a:^host.Assets,problems:^core.Problems,terrains:^core.Table(Terrain)) -> (entry:^Data_Source) {
    if data.counts!=nil {work_timing_count(&data.counts.loads,load.timing)}
    e:=source_owner(terrains,load.id)
    switch {
    case !load.ok: source_unread(problems,e,a,load.id)
    case len(data.entries)>=int(data.settings.sources):
        name:[base.ASSET_ID_TEXT]u8
        core.report(problems,e,"terrain.sources_full","terrain source %s is not loaded: %d sources are, as many as Terrain_Settings.sources allows; raise it, or share fewer sources among more terrains",host.assets_name(a,load.id,&name),data.settings.sources)
    case !data_fits(data,nil,source_cost(&load.entry.source),problems,e,a,load.id):
    case:
        copy:Data_Source
        if !entry_copy(&copy,&load.entry) {data_entry_free(&copy);source_memory(problems,e,a,load.id);break}
        if _,err:=append(&data.entries,copy);err!=nil {data_entry_free(&copy);source_memory(problems,e,a,load.id);break}
        data.samples+=u32(source_cost(&load.entry.source))
        data.stats.loads+=1
        entry=&data.entries[len(data.entries)-1]
    }
    if entry==nil {
        if data.unread==nil {data.unread=make([dynamic]base.Asset_Id,runtime.heap_allocator())}
        append(&data.unread,load.id)
        return
    }
    for shared,index in terrains.values[:core.count(terrains)] {if shared.source==entry.id && shared.revision!=entry.source.revision {core.edit_at(terrains,index).revision=entry.source.revision}}
    return
}

@(private)
data_load_free :: proc(load:^Source_Load) {
    host.content_file_free(&load.input)
    data_entry_free(&load.entry)
    free(load,runtime.heap_allocator())
}

// The version of what node i of entry shows: of its chunk, or of the last
// changed chunk under it.
@(private)
data_version :: #force_inline proc "contextless" (entry:^Data_Source,i:int) -> u32 {
    chunks:=len(entry.versions)
    return i<chunks?entry.versions[i]:entry.nodes[i-chunks]
}

// The collision revision follows the content of edits independently of page residency.
@(private)
data_edits :: #force_inline proc "contextless" (entry:^Data_Source,i:int) -> u32 {return i<len(entry.edits)?u32(entry.edits[i]):0}

@(private)
data_ready :: proc(data:^Terrain_Data,settings:Terrain_Settings,allocator:=context.allocator) -> bool {
    if data.ready {return true}
    settings:=settings
    if settings.sources==0 {settings.sources=TERRAIN_SETTINGS_DEFAULT.sources}
    if settings.chunks==0 {settings.chunks=TERRAIN_SETTINGS_DEFAULT.chunks}
    if settings.samples==0 {settings.samples=TERRAIN_SETTINGS_DEFAULT.samples}
    delete(data.entries)
    entries,error:=make([dynamic]Data_Source,0,int(settings.sources),allocator)
    if error!=nil {return false}
    data.settings,data.entries,data.ready=settings,entries,true
    return true
}
// Every chunk of the inclusive region of samples of change takes the next
// change of the source.
// The nodes above take it too.
@(private)
data_mark :: proc(entry:^Data_Source,change:Change,digest:u64=0) {
    // A corrected stroke may have the same revision as the one it replaces.
    bounds:=[2][3]int{change.low,change.high}
    fingerprint:=base.hash64(([^]byte)(&bounds)[:size_of(bounds)],digest)
    entry.content=base.hash_mix(entry.content,fingerprint)
    entry.change+=1
    if change.changed {
        data_ground_mark(entry,change.low,change.high)
        borders_mark(entry,change,fingerprint)
    }
    low,high:=chunk_range(&entry.source,change)
    for z in low.z..=high.z {for y in low.y..=high.y {for x in low.x..=high.x {
        if index:=chunk_index(&entry.source,{i32(x),i32(y),i32(z)});index>=0 {
            data_mark_chunk(entry,index)
            data_mark_nodes(entry,index)
            for at:=index;at>=0;at=quad_parent(&entry.quad,at) {entry.edits[at]=base.hash_mix(entry.edits[at],fingerprint)}
        }
    }}}
}
// A chunk takes the change of the source: a page that came into memory marks
// only the chunks, whose build reads it.
@(private)
data_mark_chunk :: #force_inline proc(entry:^Data_Source,index:int) {
    entry.versions[index]=entry.change
    if !entry.dirty[index] {entry.dirty[index]=true;append(&entry.pending,u32(index))}
}
@(private)
data_mark_nodes :: proc(entry:^Data_Source,index:int) {
    q:=&entry.quad
    chunks:=q.first[1]
    for at:=quad_parent(q,index);at>=0;at=quad_parent(q,at) {
        entry.nodes[at-chunks]=entry.change
        if at>=q.first[q.depth] {base.bits_set(entry.roots,at-q.first[q.depth])}
        if !entry.dirty[at] {entry.dirty[at]=true;append(&entry.pending,u32(at))}
    }
}
@(private)
data_mark_all :: proc(entry:^Data_Source) {
    s:=&entry.source
    data_mark(entry,{changed=true,high={int(s.samples.x)-1,int(s.samples.y)-1,int(s.samples.z)-1}},layers_check(s))
}
// The first terrain of a source: the entity a problem of the source is reported on.
@(private)
source_owner :: proc(terrains:^core.Table(Terrain,$A),id:base.Asset_Id) -> core.Entity {
    for value,row in terrains.values[:core.count(terrains)] {if value.source==id {return core.entity_at(terrains,row)}}
    return core.NONE
}

@(private)
source_unread :: proc(problems:^core.Problems,e:core.Entity,a:^host.Assets,id:base.Asset_Id) {
    name:[base.ASSET_ID_TEXT]u8
    core.report(problems,e,"terrain.source_unread","terrain source %s cannot be read: it is not in the assets, is not a .terrain or is damaged; set Terrain.source to a .terrain of the assets, or save the source again from the editor",host.assets_name(a,id,&name))
}

@(private)
source_memory :: proc(problems:^core.Problems,e:core.Entity,a:^host.Assets,id:base.Asset_Id) {
    name:[base.ASSET_ID_TEXT]u8
    core.report(problems,e,"terrain.memory","out of memory for terrain source %s or its chunks; it is tried again in the next frame: free memory, or make the source smaller",host.assets_name(a,id,&name))
}

// Whether a source of cost samples or vertices fits with the loaded ones,
// without replaced; else a problem of e says what it needs. The pieces it
// shows are kept within Terrain_Settings.chunks as it shows them.
@(private)
data_fits :: proc(data:^Terrain_Data,replaced:^Data_Source,cost:int,problems:^core.Problems,e:core.Entity,a:^host.Assets,id:base.Asset_Id) -> bool {
    samples:=int(data.samples)+cost
    if replaced!=nil {samples-=source_cost(&replaced.source)}
    if samples<=int(data.settings.samples) {return true}
    name:[base.ASSET_ID_TEXT]u8
    core.report(problems,e,"terrain.budget","terrain source %s does not fit: with the loaded ones it needs %d samples or vertices, and Terrain_Settings.samples allows %d; raise it, or make the source smaller",host.assets_name(a,id,&name),samples,data.settings.samples)
    return false
}

@(private)
data_load :: proc(data:^Terrain_Data,a:^host.Assets,id:base.Asset_Id,problems:^core.Problems,e:core.Entity) -> ^Data_Source {
    if len(data.entries)>=int(data.settings.sources) {
        name:[base.ASSET_ID_TEXT]u8
        core.report(problems,e,"terrain.sources_full","terrain source %s is not loaded: %d sources are, as many as Terrain_Settings.sources allows; raise it, or share fewer sources among more terrains",host.assets_name(a,id,&name),data.settings.sources)
        return nil
    }
    entry:=Data_Source{id=id,stamp=terrain_stamp(a,id),change=1}
    if !terrain_read(&entry.source,a,id,a.allocator,paged=true) {source_destroy(&entry.source);source_unread(problems,e,a,id);return nil}
    if !data_chunks_allocate(&entry,a.allocator,data.jobs) {data_entry_free(&entry);source_memory(problems,e,a,id);return nil}
    if !data_fits(data,nil,source_cost(&entry.source),problems,e,a,id) {data_entry_free(&entry);return nil}
    if _,err:=append(&data.entries,entry);err!=nil {data_entry_free(&entry);source_memory(problems,e,a,id);return nil}
    data.samples+=u32(source_cost(&entry.source))
    data.stats.loads+=1
    return &data.entries[len(data.entries)-1]
}
// Reads a source again; what fails keeps the one read before and is a
// problem of the first of terrains that shows it. The jobs that read it ended.
@(private)
data_reload :: proc(data:^Terrain_Data,entry:^Data_Source,a:^host.Assets,problems:^core.Problems,terrains:^core.Table(Terrain,$A),load:^Source_Load=nil) -> bool {
    entry.stamp=terrain_stamp(a,entry.id)
    if !entry.stamp.found {return false}
    owner:=source_owner(terrains,entry.id)
    next:Source
    if load!=nil {
        if !load.ok {source_unread(problems,owner,a,entry.id);return false}
        if !data_source_copy(&next,&load.entry.source) {source_destroy(&next);source_memory(problems,owner,a,entry.id);return false}
    } else if !terrain_read(&next,a,entry.id,a.allocator,paged=true) {source_destroy(&next);source_unread(problems,owner,a,entry.id);return false}
    shape_changed:=next.kind!=entry.source.kind || next.samples!=entry.source.samples || next.cell!=entry.source.cell || next.chunk_cells!=entry.source.chunk_cells
    // Comparing gives next only pages of the source it replaces: it fits as they did.
    if !data_fits(data,entry,source_cost(&next),problems,owner,a,entry.id) {source_destroy(&next);return false}
    change:Change
    if !shape_changed {
        ok:bool
        if change,ok=source_compare(&next,&entry.source);!ok {
            source_destroy(&next);source_memory(problems,owner,a,entry.id)
            // What the comparison took away from the source is read again.
            data_mark_all(entry)
            return false
        }
    }
    before:=source_cost(&entry.source)
    entry.whole,entry.held=true,false
    if shape_changed {
        replacement:=Data_Source{id=entry.id,stamp=entry.stamp,change=entry.change+1,source=next}
        if !data_chunks_allocate(&replacement,a.allocator,data.jobs) {data_entry_free(&replacement);source_memory(problems,owner,a,entry.id);return false}
        data_entry_free(entry);entry^=replacement
    } else {
        source_destroy(&entry.source);entry.source=next
        entry.whole_cost=source_whole_cost(&entry.source)
        if change.changed {data_mark(entry,change)}
    }
    data.samples=u32(int(data.samples)-before+source_cost(&entry.source))
    data.stats.loads+=1
    return true
}

// What differs between next, read again, and s, of the same shape: the
// region of samples. Pages of next in
// their blocks take the values s holds of the same block. ok is false
// without memory.
@(private)
source_compare :: proc(next,s:^Source) -> (change:Change,ok:bool) {
    last:=[3]int{int(next.samples.x)-1,int(next.samples.y)-1,int(next.samples.z)-1}
    change.low=last
    widen :: proc(change:^Change,low,high:[3]int) {
        if !change.changed {change.low,change.high=low,high} else {
            for axis in 0..<3 {change.low[axis]=min(change.low[axis],low[axis]);change.high[axis]=max(change.high[axis],high[axis])}
        }
        change.changed=true
    }
    low,high,differ:=grid_take(&next.field,&s.field,next.kind==.Heightfield)
    if differ {widen(&change,low,high)}
    if grid_none(&next.holes)!=grid_none(&s.holes) {
        widen(&change,{},{last.x,0,last.z})
    } else if low,high,differ=grid_take(&next.holes,&s.holes,false);differ {
        widen(&change,low,high+{1,0,1})
    }
    if grid_none(&next.paint)!=grid_none(&s.paint) {
        widen(&change,{},{last.x,0,last.z})
    } else if low,high,differ=grid_take(&next.paint,&s.paint,false);differ {
        widen(&change,low,high)
    }
    if layers_reshape(next.info,s.info) {
        widen(&change,{},last)
    } else if low,high,differ=grid_take(&next.weights,&s.weights,false);differ {
        widen(&change,low,high)
    }
    return change,true
}

// The meshes of the terrains of a World that is freed go with it.
@(step="release")
terrain_release :: proc(resident:^Terrain_Resident,allocator:runtime.Allocator) {
    if resident==nil {return}
    context.allocator=allocator
    stats:=resident.stats
    terrain_resident_free(resident)
    resident.stats=stats
}

terrain_resident_free :: proc(resident:^Terrain_Resident) {
    resident_pieces_free(resident)
    coverage_collect(resident,true)
    for load in resident.loads {data_load_free(load)}
    delete(resident.loads)
    for write in resident.writes {delete(write.bytes,resident.writes.allocator)}
    delete(resident.writes)
    if resident.link!=nil {
        resident.link.resident=nil
        link_let_go(resident.link)
    }
    shares_let_go(resident.shares)
    resident^={}
}
// Lets go of what a resident shows and of its lists; it then holds only its
// link and its shares.
@(private)
resident_pieces_free :: proc(resident:^Terrain_Resident) {
    if resident.assets!=nil {for built in resident.built {resident_mesh_release(resident,built.mesh)}}
    for &source in resident.sources {resident_source_free(resident,&source)}
    for &owner in resident.owners {resident_owner_free(&owner)}
    delete(resident.sources);delete(resident.owners);delete(resident.splits);delete(resident.order);delete(resident.places);delete(resident.stack);delete(resident.moves);delete(resident.rest);delete(resident.targets);delete(resident.built);delete(resident.bodies);delete(resident.resting);delete(resident.members);delete(resident.ground_heights);delete(resident.ground_holes)
    piece_border_destroy(&resident.border)
    spatial.dynamic_tree_destroy(&resident.around)
}
@(private)
resident_owner_free :: proc(owner:^Resident_Owner) {
    slots_free(&owner.nodes);delete(owner.changed);delete(owner.visit);delete(owner.kept)
}
@(private)
resident_source_free :: proc(resident:^Terrain_Resident,source:^Resident_Source) {
    cursor:=0
    for chunk,_ in slot_next(&source.chunks,&cursor) {
        if resident.assets==nil {continue}
        if chunk.mesh!={} {resident.stats.released+=1;resident.stats.meshes-=1}
        piece_release(resident,chunk)
        staged_release(resident,chunk)
    }
    cursor=0
    for ground,_ in slot_next(&source.grounds,&cursor) {resident_mesh_release(resident,ground.mesh)}
    resident_texture_release(resident,source.table)
    slots_free(&source.chunks);slots_free(&source.grounds);delete(source.deep);delete(source.changed);delete(source.pending);delete(source.staged)
    delete(source.join.cuts)
    source^={}
}
// The pieces of the source of entry for terrain e: what it shows of it,
// built at the levels it asks for. Made again when the quadtree changes.
@(private)
resident_source :: proc(resident:^Terrain_Resident,entry:^Data_Source,e:core.Entity,problems:^core.Problems) -> ^Resident_Source {
    found:=resident_source_find(resident,entry.id,e)
    count,chunks:=quad_total(&entry.quad),entry.quad.first[1]
    if found!=nil && found.quad==entry.quad && found.chunks.count==count {return found}
    next:=Resident_Source{id=entry.id,owner=e,quad=entry.quad}
    allocator:=resident.assets.allocator
    next.changed=make([dynamic]u32,allocator)
    next.pending=make([dynamic]u32,allocator)
    next.staged=make([dynamic]u32,allocator)
    error:runtime.Allocator_Error
    if entry.source.kind==.Heightfield {next.deep,error=make([]bool,chunks,allocator)}
    if error!=nil || !slots_init(&next.chunks,count,allocator) || !slots_init(&next.grounds,count,allocator) || found==nil && append(&resident.sources,Resident_Source{})!=1 {
        resident_source_free(resident,&next)
        source_memory(problems,e,resident.assets,entry.id)
        return nil
    }
    if found==nil {found=&resident.sources[len(resident.sources)-1]} else {resident_source_free(resident,found)}
    found^=next
    // Its owner shows the pieces of the new count from the start.
    for &owner in resident.owners {if owner.entity==e && owner.source==entry.id {owner.full=true}}
    resident.marks+=1
    return found
}

@(private)
resident_source_find :: proc(resident:^Terrain_Resident,id:base.Asset_Id,owner:core.Entity) -> ^Resident_Source {
    for &source in resident.sources {if source.id==id && source.owner==owner {return &source}}
    return nil
}

@(private)
source_pending :: #force_inline proc(source:^Resident_Source,index:int) {
    chunk:=slot_at(&source.chunks,index)
    if chunk!=nil && !chunk.dirty && append(&source.pending,u32(index))==1 {chunk.dirty=true}
}

// What changed of the data of each source, by chunk and node, goes to the
// pieces of every terrain that shows it.
@(private)
data_pending_spread :: proc(data:^Terrain_Data,resident:^Terrain_Resident) {
    for &entry in data.entries {
        if len(entry.pending)==0 {continue}
        // A dig may be the first request for a root with no resident slots.
        if entry.source.kind==.Volume {resident.marks+=1}
        for &source in resident.sources {
            if source.id!=entry.id || source.chunks.count!=len(entry.dirty) {continue}
            for index in entry.pending {
                if chunk:=slot_at(&source.chunks,index);chunk!=nil && (chunk.resident || chunk.shown || chunk.working) {source_pending(&source,int(index))}
            }
        }
        for index in entry.pending {entry.dirty[index]=false}
        clear(&entry.pending)
    }
}
