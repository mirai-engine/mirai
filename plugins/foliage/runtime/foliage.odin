package foliage

import "base:runtime"
import "core:math/linalg"
import "core:slice"
import "mirai:asset"
import "mirai:core"
import volume "mirai:engine/volume"
import render "mirai:engine/render"
import scene "mirai:engine/scene"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/geom"
import mm "mirai:std/math"
import "mirai:std/jobs"
import pcg "plugins:pcg/runtime"
import physics "plugins:physics/runtime"

// The sink of what a Pcg_Graph places on the CPU (plugins/pcg): the Foliage
// on the same entity draws the cells its graph generated, without an entity
// per instance, as batches per cell, layer and part (engine/render
// batch_stage), and the physics gives each cell a static body with a shape per
// instance of a layer that collides (physics.odin). What a layer places is
// its look: a mesh, drawn as the Foliage says, or a prefab, drawn as its
// Mesh_Renderers say and swaying by the Foliage_Sway of its root. A layer
// with an impostor distance has a far form (far.odin), and the wind sways
// every layer in the vertex hook (wind.odin). A cell is built again when
// what its graph places there changes, or the band of one of its layers
// does, and the others keep their batches: its next version is prepared in
// blocks the renderer hides (Cell_Next), within the instances of each frame,
// and shown whole in one frame, in place of what the cell showed until then.
// The Foliage of the graphics
// settings thins the filler layers, dropping the last points of each cell
// (filler_kept), and scales the distances; a dense cell gives way to the far
// forms of its layers sooner (density_band). Taking an instance out or
// promoting it to an entity is the graph's (pcg.Pcg_Suppressed,
// foliage_promote).

@(component,far,description="Draws and collides what the Pcg_Graph of this entity places: a batch per cell and layer, impostors and crowns far away, swaying in the wind, and a static body per cell for the layers that collide.")
Foliage :: struct {
    wind:f32 `mirai:"min=0"`,    // how much the wind moves a layer that places a mesh; a prefab with a Foliage_Sway at its root sways by its own
    flutter:f32 `mirai:"min=0"`, // how much the wind flutters its leaves on top, by the red and the green of its vertex colors
    shadows:bool,                // a layer that places a mesh casts shadows; the parts of a prefab, as their Mesh_Renderer says
    rays:bool,                   // reflections and the indirect light see what it draws
    automatic:Foliage_Automatic_Set, // of shadows and rays, those that are on only for the layers large enough to count at the quality of the graphics settings
    preset:physics.Collision_Preset, // of the hulls of a mesh that collides; a prefab collides as its colliders say
}

Foliage_Automatic :: enum u8 {Shadows,Rays}
Foliage_Automatic_Set :: bit_set[Foliage_Automatic;u8]

FOLIAGE_DEFAULT :: Foliage{wind=1,shadows=true,rays=true,automatic={.Shadows,.Rays}}

// Metres of the diagonal of a layer, at its widest scale, from which it casts
// shadows and is in the rays where the Foliage leaves them automatic: what is
// smaller costs draws and instances of the ray scene and changes no pixel
// anyone notices.
FOLIAGE_COUNTS :: [render.Foliage_Quality][Foliage_Automatic]f32{
    .Off={.Shadows=1,.Rays=4},.Low={.Shadows=1,.Rays=4},.Medium={.Shadows=0.5,.Rays=2},.High={.Shadows=0.25,.Rays=1},.Ultra={.Shadows=0,.Rays=0.5},
}

// Whether what a look places, of a diagonal at its widest scale, does what a
// Foliage has on: always, or by its size where it is automatic.
foliage_counts :: proc "contextless" (f:Foliage,what:Foliage_Automatic,on:bool,diagonal:f32,quality:render.Foliage_Quality) -> bool {
    counts:=FOLIAGE_COUNTS
    return on && (what not_in f.automatic || diagonal>=counts[clamp(quality,.Off,.Ultra)][what])
}

// What the Foliage of the graphics settings draws of the foliage: the share
// of the points of the filler layers each cell keeps, and of the candidates
// of the Micro layers (the collision is the same at any of them), and of the
// distances of every layer. Off keeps no filler point but those authored, and
// scatters no Micro layer at all (foliage_micro).
FOLIAGE_DETAIL :: [render.Foliage_Quality][2]f32{.Off={0,0.6},.Low={0.4,0.6},.Medium={0.8,0.8},.High={1,1},.Ultra={1,1.25}}

// How a cell full of a layer gives way to its far form sooner than one where
// it stands alone, behind which nothing hides: its distances times
// band_scale of its band, DENSITY_BANDS of them from all of the distance
// (band 0, sparse) to DENSITY_LOD_MIN of it (full), chosen once when the
// cell is built.
DENSITY_BANDS :: 4
DENSITY_LOD_MIN :: f32(0.7)

// How a layer of the source of a graph is drawn and collides: by the layer
// (its distances, whether it is filler or collides) and by what it places.
Look :: struct {
    layer:u32,           // the id of its layer
    asset:base.Asset_Id, // a .mesh, or a prefab
    prefab:bool,
    scale:[2]f32,        // of the layer: across, lowest and highest
    height:[2]f32,       // along y, times the scale across
    fade_distance,cull_distance,impostor_distance:f32,
    wind,flutter:f32,
    casts_shadow,ray_visible:bool,
    collides,filler:bool,
    span:f32,     // of the points of its cell, the indices its stable ids run over (filler_kept); 0 for a grammar
    expected:f32, // instances of it a cell full of it holds (density_band); 0 for a grammar
}

// The looks of the layers of a source, in its order: by the Foliage for a
// mesh, by the Foliage_Sway of its root for a prefab that has one.
looks_make :: proc(out:^[dynamic]Look,s:^pcg.Pcg_Source,f:Foliage,assets:^host.Assets) -> bool {
    clear(out)
    if reserve(out,len(s.layers))!=nil {return false}
    share:=pcg.generated_share(s)
    area:=f64(s.info.cell_size)*f64(s.info.cell_size)
    // The density the points of a Scatter layer are scattered at: of its dither group together.
    unit :: proc "contextless" (s:^pcg.Pcg_Source,l:^pcg.Pcg_Layer) -> f64 {
        if l.dither_group==0 {return f64(l.density)}
        sum:=f64(0)
        for &other in s.layers {if other.kind==.Scatter && other.tier==l.tier && other.dither_group==l.dither_group {sum+=f64(other.density)}}
        return sum
    }
    for &l in s.layers {
        look:=Look{layer=l.id,asset=l.asset,scale=l.scale,height=l.height,fade_distance=l.fade_distance,cull_distance=l.cull_distance,impostor_distance=l.impostor_distance}
        look.wind,look.flutter,look.casts_shadow,look.ray_visible=f.wind,f.flutter,f.shadows,f.rays
        look.collides,look.filler=l.collides,l.filler
        switch l.kind {
        case .Scatter:
            look.span,look.expected=f32(unit(s,&l)*area*f64(share)),f32(f64(l.density)*area*f64(share))
        case .Cascade:
            if parent,_:=pcg.source_layer(s,l.parent_layer);parent!=nil {
                look.span=f32(unit(s,parent)*area*f64(share))*pcg.CASCADE_CHILDREN_MAX
                look.expected=f32(f64(parent.density)*area*f64(share)*f64(l.density))
            }
        case .Grammar, .Authored:
        }
        if assets!=nil && l.asset!={} {
            if file,found:=asset.registry_find(&assets.registry,l.asset);found && file.kind==asset.KIND_PREFAB {
                look.prefab=true
                if document:=host.assets_scene(assets,l.asset);document!=nil {
                    if sway,swaying:=prefab_sway(document,&assets.types);swaying {look.wind,look.flutter=sway.wind,sway.flutter}
                }
            }
        }
        append(out,look)
    }
    // Authored points can sit outside the layer's scatter scale range; expand
    // the look's scale/height bounds so culling reach covers them.
    for &cell in s.cells {
        for pt in cell.points {
            if _,idx:=pcg.source_layer(s,pt.layer);idx>=0 {
                look:=&out[idx]
                horiz:=max(pt.scale.x,pt.scale.z)
                look.scale[1]=max(look.scale[1],horiz)
                if horiz>0 {look.height[1]=max(look.height[1],pt.scale.y/horiz)}
            }
        }
    }
    return true
}

// The ids of the layers of looks with their index, by id, into ids.
looks_ids :: proc(looks:[]Look,ids:^[dynamic][2]u32) -> bool {
    if resize(ids,len(looks))!=nil {return false}
    for look,i in looks {ids[i]={look.layer,u32(i)}}
    slice.sort_by(ids[:],proc(a,b:[2]u32) -> bool {return a[0]<b[0]})
    return true
}

// The index of the look of a layer id, through ids (looks_ids); -1 for none.
look_index :: proc "contextless" (ids:[][2]u32,layer:u32) -> int {
    low,high:=0,len(ids)
    for low<high {mid:=(low+high)/2;if ids[mid][0]<layer {low=mid+1} else {high=mid}}
    return low<len(ids) && ids[low][0]==layer?int(ids[low][1]):-1
}

// Whether a cell draws an instance of a layer at a detail that keeps thin
// of the points of its filler: the first of its points, so a lower detail
// takes the last ones away and keeps the others where they were.
filler_kept :: proc "contextless" (look:Look,id:u64,thin:f32) -> bool {
    if pcg.point_authored(id) || !look.filler || thin>=1 || !(look.span>0) {return true}
    return f32(u32(id))<look.span*max(thin,0)
}

// The band of the distances of a layer in a cell where count of its
// instances stand, of expected in a cell full of it.
density_band :: proc "contextless" (count:int,expected:f32) -> u8 {
    if !(expected>0) {return 0}
    fill:=clamp(f32(count)/expected,0,1)
    return u8(fill*f32(DENSITY_BANDS-1)+0.5)
}

// The share of its distances a band keeps.
band_scale :: proc "contextless" (band:u8) -> f32 {
    return 1-f32(min(band,DENSITY_BANDS-1))*(1-DENSITY_LOD_MIN)/f32(DENSITY_BANDS-1)
}

// The batches of the cells of each Foliage, kept by world: each world
// publishes its own and takes them with it when it is freed.
@(storage,life="world_host")
Foliage_Resident :: struct {
    app:^host.App,
    world:core.World_Id, // the world it publishes in
    owners:[dynamic]Resident_Owner,
    prefabs:[dynamic]Resident_Prefab,
    store:^Foliage_Kinds,           // the far forms of every world, which this one takes from
    kinds:[dynamic]^Resident_Kind, // the far forms of the assets layers show, held
    crowns:[dynamic]Shared_Crown, // the crowns of cells, which the Foliage that show one source share
    winds:[dynamic]Wind_Zone,     // the zones of wind cells that cast swaying shadows stand in
    winds_dirty:bool, // a cell or sway group left its zone
    zones:volume.Index,           // of the Wind zones, which the cells take their wind by
    zones_hash:u64,               // of where the zones are, not of their values
    zones_revision:u64,           // counts the changes of where the zones are
    epoch:u64,     // of the batches of the renderer (render.batches_epoch)
    structure:u64, // of the assets, when the meshes of the batches were resolved
    wind:volume.Gpu_Wind, // what the frame gives the shaders of the wind (foliage_wind.slang), in the world: each view takes it relative to its origin
    trample:Foliage_Trample,
    impostors:Impostor_Draw,
    instances_left,kinds_left:int, // of this frame: the instances it may still build and the far forms it may make
    detail:[2]f32, // what the cells were built with (FOLIAGE_DETAIL): the share of the points of the filler layers, and of the distances
    quality:render.Foliage_Quality, // and the one it is of
    work:Build_Work,
    stats:Foliage_Resident_Stats,
    sways:core.Entity_Map(Resident_Sway), // the mesh entities that sway (Foliage_Sway), by entity
    sway_groups:Sway_Groups,              // the batches they share
    sway_seen:Sway_Seen,
    sway_epoch,sway_structure,sway_zones:u64, // the batches_epoch, assets structure and zones_revision they were drawn at
    sway_outlines:Sway_Outlines,
}
// What the foliage of a world built: the times an owner was, the versions of
// cells shown, the blocks prepared and the instances of them, of every part
// and crown; the impostors with them, the bytes of both sent to the
// renderer, the instances of blocks a version kept as they were, the
// versions let go before they showed, those of them the renderer or the
// memory refused, and the most frames one took to show.
Foliage_Resident_Stats :: struct {builds,cells,batches,instances,impostors,bytes,kept,cancelled,refused,frames:u64}
Resident_Owner :: struct {
    entity:core.Entity,
    source:base.Asset_Id, // of its graph
    foliage:Foliage,      // the values it was built with
    epoch:u64,            // of the entry of Pcg_Data its looks were made from
    loads:u32,
    revision,wants:u32,   // of its generated graph when its cells were matched with it
    count:int,            // of the cells of that graph then
    transform:mm.Transform, // the frame of its cells (pcg.graph_frame)
    sources:u64,  // the revision of the streaming sources its bands were chosen by
    zones:u64,    // the revision of the zones of wind its cells were keyed by
    marked:u64,   // the hash of the marks of its instances then (Marked_Owner)
    cells:[dynamic]Resident_Cell, // in the order of their coordinates, those its graph generated
    looks:[dynamic]Look,          // by index of the layer in its source
    ids:[dynamic][2]u32,          // looks_ids of looks
    types:[dynamic]Type_Draw,     // by look
    reaches:[dynamic]f32,         // distinct mesh reaches in metres
    parts:[dynamic]Part_Draw,
    kinds:[dynamic]Kind_Key,      // by look: the far form it shows; none for a layer without one
    sways:bool,                   // one of its layers casts swaying shadows (Batch_Desc.sway)
    slot:u32,                     // of no other owner: where the rows of its looks start (Impostor_Draw.bases)
    built:bool,   // its looks and cells are those of its source, transform and graph
    pending:bool, // some of its cells wait for the budget of a frame, or for memory
    waits:bool,   // its cells wait for the far forms of its layers: each frame asks for those alone (kinds_wait)
    verify:bool,  // the assets changed without saying which: what its looks resolve to is compared with print
    print:u64,    // of what its looks resolved to (types_draw): the meshes, materials and placements of their parts
    far_only:bool, // of a section that is not loaded (scene.Far_Kept): only the far forms of its layers
}
// Only looks with surviving points, in source order. A staged version uses the
// previous mesh choice for hysteresis until it is shown.
Cell_Layer :: struct {look:u8,band:u8,near,was:bool}
#assert(pcg.LAYERS_MAX<=256)

// The batches of a cell its graph generated, at a revision, while the graph
// keeps it.
Resident_Cell :: struct {
    coord:[2]i32,
    revision:u32,  // of the generated cell it was built from
    zone:i32,      // the zone of wind it sways in (wind_zone_at), at `at`
    at:[3]f32,     // the middle of its instances in the world
    marked:u64,    // the hash of the marks of its instances (marked_cell)
    built:bool,
    stale:bool,    // it waits for the budget of a frame to be built again
    layers:[dynamic]Cell_Layer,
    far:bool,           // past CELL_CROWN_REACH times the reach of its meshes: rays meet one crown of the cell
    crown:base.Asset_Id, // that crown, generated; none while its crowns are those of its instances
    batches:[dynamic]Resident_Batch,
    picks:[dynamic]u64,
    impostors:u32,     // its block of Impostor_Draw.blocks, plus one; 0: none
    impostors_key:u64, // the print of what that block holds
    next:Cell_Next,
    refused:u32, // versions of it refused in a row since one showed (cell_next_refuse)
    wait:u32,    // frames it still gives its turn to the other cells before its next version is prepared again
}
// A batch of a cell: a block of the instances of a layer, a part of it (0
// for a mesh) and a role.
Resident_Batch :: struct {
    layer:u32,
    part:u32,
    role:Batch_Role,
    first:u32,   // of the instances of its layer the cell draws, in their order, the one its first is
    picks:[2]u32, // start and end in the cell ids, shared by all parts of the block
    hidden:bool, // prepared and not shown yet (render.batch_stage)
    key:u64,     // the print of what it draws and how (batch_print): a version that draws the same keeps it
    handle:render.Batch_Handle,
}

// The next version of a cell while it is prepared: its blocks, which the
// renderer hides, a few a frame within the instances of the frame, and the
// batches the cell shows that it keeps as they are. Nothing of it shows
// until every block is ready, and then all of it does in one frame
// (cell_show); what the cell showed stays until then, and stays if what the
// version is prepared from changes first (cell_next_cancel), or if the
// renderer or the memory refuse any of it (cell_next_refuse).
Cell_Next :: struct {
    batches:[dynamic]Resident_Batch,
    picks:[dynamic]u64,
    layers:[dynamic]Cell_Layer,
    impostors:[dynamic]Impostor_Instance, // of its looks with a far form, in the world
    impostors_key:u64,
    crown:base.Asset_Id,
    zone:i32,       // the zone of wind it sways in, at `at`: those of the cell once it shows
    at:[3]f32,
    revision:u32,   // of the generated cell it is prepared from; of the version refused while the cell waits
    marked:u64,     // and the hash of its marks
    far:bool,       // cell crown mode of this version, applied to held in cell_show
    preparing:bool, // some of it is prepared
    whole:bool,     // all of it is: it waits for the renderer to hold its blocks
    frames:u64,     // it has been prepared for
}

// What a batch of a cell is for: its mesh as the layer shows it, or the
// crown rays meet far away.
Batch_Role :: distinct u32
ROLE_MESH :: Batch_Role(0)
ROLE_CROWN :: Batch_Role(1)
ROLE_CELL_CROWN :: Batch_Role(2) // of no layer: the crown of the whole cell

// The crown of a cell of a source, in the frame of its graph: every Foliage
// that shows the source with the same instances there traces the same mesh,
// placed by its own transform (a world of sections that reference one scene
// many times).
Shared_Crown :: struct {
    source:base.Asset_Id,
    coord:[2]i32,
    key:u64, // crown_key of what it is made of
    mesh:base.Asset_Id,
    users:int,
}

// Lets go of a cell crown: the last cell that traces it takes its mesh.
@(private)
crown_release :: proc(resident:^Foliage_Resident,mesh:base.Asset_Id) {
    if mesh=={} {return}
    for &c,i in resident.crowns {
        if c.mesh!=mesh {continue}
        c.users-=1
        if c.users>0 {return}
        if resident.app!=nil && resident.app.assets!=nil {host.assets_mesh_release(resident.app.assets,mesh)}
        unordered_remove(&resident.crowns,i)
        return
    }
}
// The parts of a prefab some layer shows, read once while the assets keep it.
Resident_Prefab :: struct {
    id:base.Asset_Id,
    parts:[dynamic]Prefab_Part,
    read:bool,
}

// How a look is drawn: its parts, each a batch per cell, and its far form.
Type_Draw :: struct {
    first,count:int, // of Resident_Owner.parts
    error:f32,       // the most of a transform its instances leave out (part_instance)
    far:bool,        // its mesh gives way to its impostor and its crown
    kind:int,        // its far form, of Foliage_Resident.kinds; KIND_WAITING (-1) while it is made or for none, KIND_REFUSED past IMPOSTOR_BYTES_MAX
    reach:int,       // index in Resident_Owner.reaches for a look with a far form
}
Part_Draw :: struct {
    desc:render.Batch_Desc,
    placement:mm.Mat4,
    identity:bool,
}

// All layers with the same reach share the source transform and box distance.
Reach_Band :: struct {
    sources:scene.Sources_Near,
    coord:[2]i32,
    near:f32,
    valid:bool,
}

// What building the cells reuses.
Build_Work :: struct {
    instances:[dynamic]render.Batch_Instance,
    colors:[dynamic]u32,  // of each of instances, what it shows of its own (render.batch_color)
    order:[dynamic]u32,   // the instances of the cell it draws by look, in their order
    firsts:[dynamic]u32,  // where those of the look of each index start in order, and their end
    counts:[dynamic]u32,  // by look: its instances in the cell before the detail thins them
    cursor:[dynamic]u32,
    looks:[dynamic]i32,   // of each instance of the cell, the look it is drawn as; -1 for none
    // The cell whose next version the instances of a frame cut short: order,
    // firsts and counts stay those of its instances, and no other cell
    // starts, until all of it is prepared.
    open:bool,
    look:int,  // index in the occupied layers of the staged version
    at:u32,    // the first instance of that block, of those of the look
    form:int,  // and the form of it prepared next: its parts, then its impostors, then its crown
    spent:int, // instances it cost so far
    block_print:u64, // print of the open block, computed once when form == 0
    cells:[dynamic]Resident_Cell,
    builds:[dynamic]scene.Resident_Order, // the cells to build, by index, nearest first
    cell_size:f32,
    bands:[dynamic]Reach_Band, // by Type_Draw.reach
    cell_band:scene.Sources_Near,         // the sources as far as the crowns of instances reach
    cell_far:bool,                        // whether any layer has a far form that can form a cell crown
    crowns:[dynamic]Crown_Triangles,      // by look: those of its far form, while a cell crown is made
    // The crown of the open cell while it is made, over frames: the
    // instances that give it, how many of them the grid took, and its key.
    crown:Crown_Grid,
    crown_placed:[dynamic]pcg.Placed,
    crown_at:int,
    crown_key:u64,
    crowning:bool,
}

build_work_destroy :: proc(w:^Build_Work) {
    delete(w.instances);delete(w.colors);delete(w.order);delete(w.firsts);delete(w.counts);delete(w.cursor);delete(w.looks)
    delete(w.cells);delete(w.builds);delete(w.bands);delete(w.crowns);delete(w.crown_placed)
    w^={}
}

@(private)
resident_cell_free :: proc(resident:^Foliage_Resident,cell:^Resident_Cell) {
    cell_next_cancel(resident,cell)
    delete(cell.next.picks);delete(cell.next.batches);delete(cell.next.layers);delete(cell.next.impostors)
    cell.next={}
    resident.winds_dirty||=cell.built
    if resident.app!=nil {for b in cell.batches {render.batch_remove(resident.app.renderer,b.handle)}}
    crown_release(resident,cell.crown)
    cell.crown={}
    impostors_free(&resident.impostors,&cell.impostors)
    cell.impostors_key=0
    delete(cell.picks);cell.picks=nil
    delete(cell.batches);delete(cell.layers)
    cell.batches,cell.layers=nil,nil
    cell.built=false
    cell.refused,cell.wait=0,0
}

@(private)
resident_owner_free :: proc(resident:^Foliage_Resident,owner:^Resident_Owner) {
    for &cell in owner.cells {resident_cell_free(resident,&cell)}
    delete(owner.cells);delete(owner.looks);delete(owner.ids);delete(owner.types);delete(owner.parts);delete(owner.kinds)
    delete(owner.reaches);owner.reaches=nil
    owner.cells,owner.looks,owner.ids,owner.types,owner.parts,owner.kinds=nil,nil,nil,nil,nil,nil
}

// What the renderer forgot with its batches and every mesh (meshes_clear):
// the cells, with the crowns they share, and the far forms made of those
// meshes, all made again. A batch it forgot is not found again.
@(private)
resident_forget :: proc(resident:^Foliage_Resident) {
    for &owner in resident.owners {
        for &cell in owner.cells {resident_cell_free(resident,&cell)}
        clear(&owner.cells)
        clear(&owner.kinds)
        owner.built,owner.waits=false,false
    }
    for len(resident.kinds)>0 {
        resident.kinds[0].stale=true
        kind_release(resident,0)
    }
    clear(&resident.winds)
    impostor_draw_clear(&resident.impostors)
}

// Lets go of the far forms no Foliage shows any longer, or of all of them.
@(private)
resident_sweep :: proc(resident:^Foliage_Resident,all:=false) {
    released:=false
    for i:=len(resident.kinds)-1;i>=0;i-=1 {
        // One of an asset that changed is used no longer: those that showed it took a new one.
        used:=false
        if !all && !resident.kinds[i].stale {for owner in resident.owners {for key in owner.kinds {used||=key==resident.kinds[i].key}}}
        if used {continue}
        kind_release(resident,i)
        released=true
    }
    if released {kinds_reindex(resident)}
}

@(private)
winds_sweep :: proc(resident:^Foliage_Resident) {
    resident.winds_dirty=false
    for i:=len(resident.winds)-1;i>=0;i-=1 {
        used:=false
        for &owner in resident.owners {if wind_zone_used(resident.winds[i].zone,&owner) {used=true;break}}
        used||=sway_zone_used(resident,resident.winds[i].zone)
        if !used {unordered_remove(&resident.winds,i)}
    }
}

// The far form each look of every owner shows, found again by its key:
// releasing a kind moves the last one into its place.
@(private)
kinds_reindex :: proc(resident:^Foliage_Resident) {
    for &owner in resident.owners {
        for &draw,i in owner.types {
            if draw.kind<0 {continue}
            draw.kind=-1
            if i<len(owner.kinds) {
                for kind,k in resident.kinds {if kind.key==owner.kinds[i] && !kind.stale {draw.kind=k;break}}
            }
            if draw.kind<0 {draw.far=false}
        }
    }
}

foliage_resident_free :: proc(resident:^Foliage_Resident) {
    for &owner in resident.owners {resident_owner_free(resident,&owner)}
    clear(&resident.owners)
    resident_sweep(resident,true)
    sways_free(resident)
    if resident.app!=nil {
        for name in ([]string{IMPOSTOR_BUFFER,IMPOSTOR_VISIBLE,IMPOSTOR_DRAW}) {render.buffer_release(resident.app.renderer,resident.world,name)}
    }
    for &prefab in resident.prefabs {delete(prefab.parts)}
    delete(resident.owners);delete(resident.prefabs);delete(resident.kinds);delete(resident.winds);delete(resident.crowns)
    impostor_draw_destroy(&resident.impostors)
    trample_free(resident)
    volume.index_destroy(&resident.zones)
    build_work_destroy(&resident.work)
    resident^={}
}

@(private)
memory_problem :: proc(problems:^core.Problems,e:core.Entity,what:string) {
    core.report(problems,e,"foliage.memory","out of memory for %s; it is tried again: free memory, or give the graph fewer layers or a lower density",what)
}

@(private)
bytes_of :: proc "contextless" (values:[]$T) -> []u8 {return transmute([]u8)runtime.Raw_Slice{raw_data(values),len(values)*size_of(T)}}

// Groups the instances of a cell by look: work.order holds the indices of
// those it draws, those of the look of index i from work.firsts[i] to
// work.firsts[i+1], each look in the order they were placed, without what the
// detail thins of the filler (filler_kept); work.counts holds how many of
// each look stand before that. Those of a layer without a look are left out.
// middle is that of all of them, carried by frame; 0 without any.
placed_group :: proc(looks:[]Look,ids:[][2]u32,placed:[]pcg.Placed,frame:mm.Transform,thin:f32,work:^Build_Work,picks:^[dynamic]u64,layers:^[dynamic]Cell_Layer) -> (middle:[3]f32,ok:bool) {
    n:=len(looks)
    if resize(&work.firsts,n+1)!=nil || resize(&work.counts,n)!=nil || resize(&work.looks,len(placed))!=nil {return}
    slice.zero(work.firsts[:])
    slice.zero(work.counts[:])
    sum:[3]f64
    for p,k in placed {
        at:=mm.transform_point(frame,p.position)
        sum+={f64(at.x),f64(at.y),f64(at.z)}
        i:=look_index(ids,p.layer)
        work.looks[k]=-1
        if i<0 {continue}
        work.counts[i]+=1
        if !filler_kept(looks[i],p.id,thin) {continue}
        work.looks[k]=i32(i)
        work.firsts[i+1]+=1
    }
    if len(placed)>0 {
        sum/=f64(len(placed))
        middle={f32(sum.x),f32(sum.y),f32(sum.z)}
    }
    clear(layers)
    for i in 0..<n {
        if work.firsts[i+1]>0 {
            band:=density_band(int(work.counts[i]),looks[i].expected)
            if _,err:=append(layers,Cell_Layer{look=u8(i),band=band});err!=nil {return}
        }
        work.firsts[i+1]+=work.firsts[i]
    }
    if resize(&work.order,int(work.firsts[n]))!=nil || resize(&work.cursor,n)!=nil || resize(picks,len(work.order))!=nil {return}
    copy(work.cursor[:],work.firsts[:n])
    for i,k in work.looks {
        if i<0 {continue}
        work.order[work.cursor[i]]=u32(k)
        picks^[work.cursor[i]]=placed[k].id
        work.cursor[i]+=1
    }
    return middle,true
}

// An instance as a batch draws it, carried by the frame of its graph.
batch_instance_of :: proc "contextless" (p:pcg.Placed,frame:mm.Transform) -> render.Batch_Instance {
    return render.batch_instance(mm.transform_point(frame,p.position),frame.rotation*p.rotation,p.scale*frame.scale)
}

// Publishes the batches of the cells of each Foliage of the world: those of
// a cell again when what its graph places there changes, its marks or the
// band of one of its layers, all of a Foliage when its frame, its values or
// its source change, and all when the renderer forgets its batches or a mesh
// or prefab they show changes. The rows their materials derive stay while
// the batches live (render_sync keeps them), so a stable frame changes
// nothing. The cells are those the graph generated, which it keeps near the
// streaming sources; in which band each layer of them is is chosen again
// when the sources move; the Foliage of the graphics settings scales the
// distances and thins the filler (FOLIAGE_DETAIL).
@(step="late",loops="game editor",stage="end")
foliage_render :: proc(
    resident:^Foliage_Resident,data:core.Ref(pcg.Pcg_Data),generated:core.Ref(pcg.Pcg_Generated),grounds:core.Ref(pcg.Pcg_Ground),marks:core.Ref(Foliage_Marks),
    foliages:^core.Table(Foliage,.Read),graphs:^core.Table(pcg.Pcg_Graph,.Read),worlds:^core.Table(core.World_Transform,.Read),kept:^core.Table(scene.Far_Kept,.Read),
    sources:core.Ref(scene.Streaming_Sources),graphics:render.Graphics_Settings,id:core.World_Id,app:^host.App,kinds:^Foliage_Kinds,problems:^core.Problems,
) {
    if resident==nil || data.ptr==nil || app.renderer==nil || app.assets==nil {return}
    a:=app.assets
    context.allocator=app.allocator
    resident.app,resident.world,resident.store=app,id,kinds
    if kinds!=nil {kinds.app=app}
    changed:=false
    details:=FOLIAGE_DETAIL
    resident.quality=clamp(graphics.foliage,.Off,.Ultra)
    if detail:=details[resident.quality];detail!=resident.detail {
        resident.detail=detail
        for &owner in resident.owners {owner.built=false}
    }
    if resident.epoch!=render.batches_epoch(app.renderer) {
        resident_forget(resident)
        resident.epoch=render.batches_epoch(app.renderer)
    }
    if resident.structure!=a.structure {
        changes,complete:=host.assets_structure_changes(a,resident.structure)
        all:=false
        // A change that names no asset, or more than the log holds, does not
        // say what changed: each owner resolves its looks again and is built
        // again only if they resolve to something else (owner_publish).
        verify:=!complete
        for change in changes {
            if change.id=={} {verify=true;continue}
            all||=structure_touches(resident,change.id)
        }
        resident.structure=a.structure
        if all {
            // A mesh, material or prefab they show changed: every cell is
            // built again, and what is made of them, as any cooking.
            for &prefab in resident.prefabs {delete(prefab.parts)}
            clear(&resident.prefabs)
            for &owner in resident.owners {
                for &cell in owner.cells {resident_cell_free(resident,&cell)}
                clear(&owner.kinds)
                owner.built,owner.waits,owner.verify=false,false,false
            }
            for kind in resident.kinds {kind.stale=true}
            resident_sweep(resident)
        } else if verify {
            for &prefab in resident.prefabs {delete(prefab.parts)}
            clear(&resident.prefabs)
            for &owner in resident.owners {owner.verify=true}
        }
    }
    // Owners whose entity left, or whose graph shows another source, take their batches with them.
    for i:=len(resident.owners)-1;i>=0;i-=1 {
        owner:=&resident.owners[i]
        graph,graphed:=core.get(graphs,owner.entity)
        if core.has(foliages,owner.entity) && graphed && graph.source==owner.source {continue}
        resident_owner_free(resident,owner)
        unordered_remove(&resident.owners,i)
        changed=true
    }
    // A load is spread over frames: so many instances and far forms a frame.
    resident.instances_left,resident.kinds_left=INSTANCES_A_FRAME,KINDS_A_FRAME
    for row in 0..<core.count(foliages) {
        e:=core.entity_at(foliages,row)
        f:=core.at(foliages,row)
        graph,graphed:=core.get(graphs,e)
        if !graphed {
            core.report(problems,e,"foliage.graph","this Foliage draws nothing: its entity has no Pcg_Graph; give it one, whose layers place what it draws")
            continue
        }
        entry:=pcg.data_find(data.ptr,graph.source)
        world,placed:=core.get(worlds,e)
        gen:=pcg.generated_graph(generated.ptr,e)
        if entry==nil || !placed || gen==nil || len(entry.source.compiled)!=len(entry.source.layers) {
            // A ready version waiting on the GPU still owns its hidden blocks.
            for &held in resident.owners {
                if held.entity!=e || !held.pending {continue}
                for &cell in held.cells {cell_next_cancel(resident,&cell)}
                held.pending,held.count=false,-1 // match the cells again when the graph returns
                break
            }
            continue
        }
        owner:^Resident_Owner
        for &held in resident.owners {if held.entity==e {owner=&held;break}}
        if owner==nil {
            // The first slot no other owner holds.
            slot:=u32(0)
            for {
                taken:=false
                for &held in resident.owners {taken||=held.slot==slot}
                if !taken {break}
                slot+=1
            }
            if slot>0xFFFF {
                core.report(problems,e,"foliage.owners","this Foliage is not drawn: a world draws at most 65536 Foliage at once; join the layers of the same place into one source")
                continue
            }
            if _,err:=append(&resident.owners,Resident_Owner{entity=e,source=graph.source,slot=slot});err!=nil {
                memory_problem(problems,e,"this Foliage, which is not drawn")
                continue
            }
            owner=&resident.owners[len(resident.owners)-1]
        }
        frame:=pcg.graph_frame(graph,world.transform)
        streamed:=sources.ptr!=nil?sources.ptr.revision:0
        far_only:=kept!=nil && core.has(kept,e)
        marking:=marked_owner(marks.ptr,e)
        marked:=marking.row!=nil?marking.hash:0
        if owner.far_only!=far_only {owner.built=false}
        if !owner_due(owner,entry,gen,f,frame,streamed,marked,resident.zones_revision) {continue}
        if resident.instances_left<=0 && owner.built && !owner.waits && !owner.verify {continue}
        owner.far_only=far_only
        changed|=owner_publish(resident,owner,f,entry,gen,frame,marking,sources.ptr,id,app,problems,pcg.ground_owner(grounds.ptr,e))
    }
    if changed {
        resident_sweep(resident)
        impostor_rows_build(resident)
    }
    if changed || resident.winds_dirty {winds_sweep(resident)}
}

// Whether an owner has anything to do this frame: it is not built, or what it
// was built from changed, or some of its cells wait for the budget of a frame,
// for the far forms of its layers or for the assets to be compared. An owner
// built from what is there now does nothing, whatever an asset it does not
// show does.
owner_due :: proc "contextless" (owner:^Resident_Owner,entry:^pcg.Pcg_Data_Entry,gen:^pcg.Generated_Graph,f:Foliage,frame:mm.Transform,streamed,marked,zones:u64) -> bool {
    if !owner.built || owner.pending || owner.waits || owner.verify {return true}
    if owner.epoch!=entry.epoch || owner.loads!=entry.loads || owner.foliage!=f || owner.transform!=frame {return true}
    if owner.revision!=gen.revision || owner.wants!=gen.wants || owner.count!=len(gen.cells) {return true}
    return owner.sources!=streamed || owner.marked!=marked || owner.zones!=zones && owner.sways
}

// Whether a change of the assets names one an owner shows: the asset of a
// look, a prefab it read or a mesh of one of its parts.
@(private)
structure_touches :: proc(resident:^Foliage_Resident,id:base.Asset_Id) -> bool {
    for &prefab in resident.prefabs {
        if prefab.id==id {return true}
        for part in prefab.parts {if part.renderer.mesh==id {return true}}
    }
    for &owner in resident.owners {for look in owner.looks {if look.asset==id {return true}}}
    return false
}

// Whether what a part shows is as it will stay, which the frames of a far
// form are drawn from once (render.mesh_renderer_settled): its mesh loaded
// and each material it shows settled. What will never load is as it will
// stay too: a mesh that failed, a material the assets do not know or that
// failed. Until the assets change, waiting for those is waiting forever.
piece_settled :: proc(a:^host.Assets,static:render.Mesh_Renderer,slots:render.Material_Slots) -> bool {
    if a==nil || a.renderer==nil {return true}
    mesh:=static.mesh!={}?host.assets_mesh(a,static.mesh):host.assets_shape(a,static.shape)
    if mesh==nil || mesh.failed {return true}
    if mesh.handle==host.ASSETS_MESH_NONE {return false}
    for slot in 0..<max(int(mesh.slot_count),1) {
        material:=render.slot_material(static,slots,mesh,slot)
        if ref,known:=a.index[material];material=={} || !known || ref.kind!=.Material {continue}
        if !host.assets_material_settled(a,material) {return false}
    }
    return true
}

// Whether every part of a look is settled (piece_settled).
@(private)
look_settled :: proc(resident:^Foliage_Resident,a:^host.Assets,look:Look) -> bool {
    if look.asset=={} {return true}
    if !look.prefab {return piece_settled(a,{mesh=look.asset},{})}
    prefab:=resident_prefab(resident,a,look.asset)
    if prefab==nil {return true}
    for part in prefab.parts {if !piece_settled(a,part.renderer,part.slots) {return false}}
    return true
}

// Whether the cells of an owner still wait for the far forms of its layers:
// each that waits is asked for again (kind_ensure) with what its parts show
// settled or not, without its looks and parts made again, which for many
// layers of prefabs is the work of a frame. False once every one is made (or
// what it was asked with is gone): its looks are made again with them.
@(private)
kinds_wait :: proc(resident:^Foliage_Resident,owner:^Resident_Owner,app:^host.App,problems:^core.Problems) -> bool {
    if len(owner.kinds)!=len(owner.types) || len(owner.looks)!=len(owner.types) {return false}
    waiting:=false
    for draw,i in owner.types {
        look:=owner.looks[i]
        if !type_far(look) || draw.count<=0 || draw.kind!=KIND_WAITING {continue}
        if draw.first+draw.count>len(owner.parts) {return false}
        settled:=look_settled(resident,app.assets,look)
        parts:=owner.parts[draw.first:][:draw.count]
        if kind_ensure(resident,app.assets,app.renderer,&app.jobs,app.allocator,owner.kinds[i],parts,settled,problems,owner.entity)==KIND_WAITING {waiting=true}
    }
    return waiting
}

// The parts of a prefab, read once while the assets keep it; nil without memory.
@(private)
resident_prefab :: proc(resident:^Foliage_Resident,a:^host.Assets,id:base.Asset_Id) -> ^Resident_Prefab {
    for &prefab in resident.prefabs {if prefab.id==id {return &prefab}}
    if _,err:=append(&resident.prefabs,Resident_Prefab{id=id});err!=nil {return nil}
    prefab:=&resident.prefabs[len(resident.prefabs)-1]
    if file:=host.assets_scene(a,id);file!=nil {prefab.read,_=prefab_parts(file,&a.types,&prefab.parts)}
    return prefab
}

@(private)
mesh_reach :: proc(owner:^Resident_Owner,reach:f32) -> int {
    for held,i in owner.reaches {if held==reach {return i}}
    if _,err:=append(&owner.reaches,reach);err!=nil {return -1}
    return len(owner.reaches)-1
}

// The looks of the layers of the source of an owner, and how each is drawn:
// the batch description of each of its parts and its far form, made the
// first time a layer shows its asset.
@(private)
types_draw :: proc(resident:^Foliage_Resident,owner:^Resident_Owner,f:Foliage,entry:^pcg.Pcg_Data_Entry,assets:^host.Assets,renderer:^render.Renderer,job_system:^jobs.Job_System,allocator:runtime.Allocator,problems:^core.Problems) -> bool {
    clear(&owner.types);clear(&owner.parts);clear(&owner.kinds);clear(&owner.reaches)
    owner.sways=false
    owner.print=0
    if !looks_make(&owner.looks,&entry.source,f,assets) || !looks_ids(owner.looks[:],&owner.ids) {return false}
    name,other:[base.ASSET_ID_TEXT]u8
    distance:=resident.detail[1]
    print:=base.HASH_SEED
    for &look in owner.looks {
        draw:=Type_Draw{first=len(owner.parts),kind=-1}
        pieces:[]Prefab_Part
        single:=[1]Prefab_Part{{renderer={mesh=look.asset,shadows=look.casts_shadow},placement=1}}
        switch {
        case look.asset=={}:
        case !look.prefab: pieces=single[:]
        case:
            prefab:=resident_prefab(resident,assets,look.asset)
            if prefab==nil {
                memory_problem(problems,owner.entity,"the prefab of a layer of this Foliage, which is not drawn")
                owner.verify=true // its looks are made again in the next frame
                break
            }
            if !prefab.read || len(prefab.parts)==0 {
                core.report(problems,owner.entity,"foliage.prefab","layer %d of source %s places prefab %s, which is not loaded or has no Mesh_Renderer under a single root; give the layer a prefab with meshes, or a mesh",look.layer,host.assets_name(assets,entry.id,&name),host.assets_name(assets,look.asset,&other))
            }
            pieces=prefab.parts[:]
            look.casts_shadow=false
            for piece in pieces {look.casts_shadow||=piece.renderer.shadows}
        }
        settled:=true
        fade,cull:=mesh_distances(look,false)
        fade,cull=fade*distance,cull*distance
        for piece in pieces {
            settled&&=piece_settled(assets,piece.renderer,piece.slots)
            desc,ok:=render.batch_desc(assets,piece.renderer,slots=piece.slots)
            if !ok {
                core.report(problems,owner.entity,"foliage.mesh","layer %d of source %s places mesh %s, which is not loaded; give the layer a .mesh or a prefab of the assets",look.layer,host.assets_name(assets,entry.id,&name),host.assets_name(assets,piece.renderer.mesh,&other))
                continue
            }
            desc.flags={}
            if piece.renderer.shadows {desc.flags+={.Casts_Shadow}}
            if look.ray_visible {desc.flags+={.Ray_Visible}}
            desc.fade_distance,desc.cull_distance=fade,cull
            desc.object_id=u64(owner.entity)
            part:=Part_Draw{desc=desc,placement=piece.placement,identity=piece.placement==1}
            low,high,known:=render.mesh_bounds(renderer,desc.mesh)
            // Metres from where its largest instance stands to its farthest point.
            size:=linalg.length(linalg.max(linalg.abs(low),linalg.abs(high)))*look.scale[1]*max(look.height[1],1)
            // The hook bends every part where bodies trampled it (y), sways it
            // in the wind (x) and flutters its leaves (z); the views cull it by
            // boxes that hold how far all move it, and the maps near the eye by
            // how far it sways.
            part.desc.vertex=hook_vertex(look)
            if known {
                part.desc.reach=hook_reach(look,max(high.y,0)*look.scale[1]*max(look.height[1],1))
                part.desc.sway=shadow_sway(look,high.y,size) if piece.renderer.shadows else 0
            }
            append(&owner.parts,part)
            print=part_print(print,assets,part,low,high)
        }
        draw.count=len(owner.parts)-draw.first
        // What is too small to count at this quality leaves the shadows and the rays.
        diagonal:=parts_diagonal(renderer,owner.parts[draw.first:])*look.scale[1]*max(look.height[1],1)
        look.ray_visible=foliage_counts(f,.Rays,look.ray_visible,diagonal,resident.quality)
        if !look.prefab {look.casts_shadow=foliage_counts(f,.Shadows,look.casts_shadow,diagonal,resident.quality)}
        for &part in owner.parts[draw.first:] {
            if !look.ray_visible {part.desc.flags-={.Ray_Visible}}
            if !look.casts_shadow {
                part.desc.flags-={.Casts_Shadow}
                part.desc.sway=0
            }
            owner.sways||=part.desc.sway>0
        }
        print=base.hash64(bytes_of([]Look{look}),print~u64(draw.count))
        key:Kind_Key
        if type_far(look) && draw.count>0 {
            parts:=owner.parts[draw.first:][:draw.count]
            key={look.asset,kind_frame(renderer,look,parts)}
            draw.kind=kind_ensure(resident,assets,renderer,job_system,allocator,key,parts,settled,problems,owner.entity)
            if draw.kind>=0 && kind_ready(resident.kinds[draw.kind]) {
                draw.far=true
                fade,cull=mesh_distances(look,true)
                fade,cull=fade*distance,cull*distance
                draw.reach=mesh_reach(owner,cull)
                if draw.reach<0 {return false}
                for &part in owner.parts[draw.first:][:draw.count] {part.desc.fade_distance,part.desc.cull_distance=fade,cull}
            }
        }
        append(&owner.kinds,key)
        append(&owner.types,draw)
    }
    owner.print=print
    return true
}

// The print of a part as a look resolves it (Resident_Owner.print): its mesh
// and the box of it, its placement, the rows of its materials and their
// values. What derives its far form or its batches, so two prints differ
// where an asset it shows changed.
@(private)
part_print :: proc(print:u64,a:^host.Assets,part:Part_Draw,low,high:[3]f32) -> u64 {
    d:=part.desc
    h:=mix(print,d.mesh)
    h=mix(h,d.material)
    h=mix(h,d.slot_materials)
    h=mix(h,d.flags)
    h=mix(h,d.vertex)
    h=mix(h,part.placement)
    h=mix(h,[2][3]f32{low,high})
    if a!=nil {
        if d.material!=0 {h=mix(h,host.assets_material_values(a,u32(d.material)))}
        for row in d.slot_materials {if row!=0 {h=mix(h,host.assets_material_values(a,row-1))}}
    }
    return h
}

@(private)
mix :: proc(h:u64,value:$T) -> u64 {
    value:=value
    return base.hash64(([^]u8)(&value)[:size_of(T)],h)
}

// The print of a block of the instances of a layer: each as it is placed in
// its graph, in their order, and what it shows of its own.
@(private)
block_print :: proc(placed:[]pcg.Placed,block:[]u32,marks:[]Marked) -> (print:u64) {
    for at in block {
        p:=placed[at]
        print=mix(print,[11]f32{p.position.x,p.position.y,p.position.z,real(p.rotation),imag(p.rotation),jmag(p.rotation),kmag(p.rotation),p.scale.x,p.scale.y,p.scale.z,transmute(f32)marked_color(marks,p.id)})
    }
    return
}

// The print of a batch (Resident_Batch.key): the block it draws
// (block_print), every value it is drawn with, where the part it draws sits
// under each instance and the frame of its graph.
@(private)
batch_print :: proc(block:u64,d:render.Batch_Desc,placement:mm.Mat4,frame:mm.Transform) -> u64 {
    h:=mix(block,d.mesh)
    h=mix(h,d.pose)
    h=mix(h,d.material)
    h=mix(h,d.slot_materials)
    h=mix(h,d.tint)
    h=mix(h,[3]u32{d.layers,u32(transmute(u8)d.flags),d.wind})
    h=mix(h,[4]f32{d.fade_distance,d.cull_distance,d.reach,d.sway})
    h=mix(h,d.vertex)
    h=mix(h,[2]u64{d.object_id,u64(d.kind)})
    h=mix(h,linalg.matrix_flatten(d.basis))
    h=mix(h,placement)
    return mix(h,[10]f32{frame.position.x,frame.position.y,frame.position.z,real(frame.rotation),imag(frame.rotation),jmag(frame.rotation),kmag(frame.rotation),frame.scale.x,frame.scale.y,frame.scale.z})
}

// The box of a cell in the frame of its graph, as residency measures it.
@(private)
cell_box :: proc "contextless" (cell_size:f32,coord:[2]i32) -> (low,high:[3]f32) {
    corner:=pcg.cell_corner(cell_size,coord)
    return {corner.x,-pcg.POSITION_MAX,corner.z},{corner.x+cell_size,pcg.POSITION_MAX,corner.z+cell_size}
}

@(private)
coord_before :: proc "contextless" (a,b:[2]i32) -> bool {return a.y<b.y || a.y==b.y && a.x<b.x}

@(private)
layer_near :: proc "contextless" (work:^Build_Work,owner:^Resident_Owner,coord:[2]i32,layer:Cell_Layer,was:bool) -> bool {
    if owner.far_only {return false}
    draw:=&owner.types[layer.look]
    if !draw.far {return true}
    band:=&work.bands[draw.reach]
    if !band.valid || band.coord!=coord {
        low,high:=cell_box(work.cell_size,coord)
        band.near=scene.box_near(&band.sources,low,high)
        band.coord,band.valid=coord,true
    }
    return scene.resident(band.near/band_scale(layer.band),was)
}

@(private)
cell_far :: proc "contextless" (work:^Build_Work,held:^Resident_Cell,has_far:bool) -> bool {
    if !has_far || !work.cell_far {return false}
    low,high:=cell_box(work.cell_size,held.coord)
    return !scene.resident(scene.box_near(&work.cell_band,low,high),held.built && !held.far)
}

@(private)
layers_changed :: proc "contextless" (work:^Build_Work,owner:^Resident_Owner,held:^Resident_Cell,layers:[]Cell_Layer,far,preparing:bool) -> bool {
    has_far:=false
    for layer in layers {
        if int(layer.look)>=len(owner.types) {return true}
        has_far||=owner.types[layer.look].far
        if layer.near!=layer_near(work,owner,held.coord,layer,preparing?layer.was:layer.near) {return true}
    }
    return far!=cell_far(work,held,has_far)
}

// The batches of one Foliage: those of its cells that changed, or whose
// layers changed band, or of all of them, the nearest first within the
// budget of the frame, each a version shown whole (cell_build); a cell its
// graph no longer generates lets go of its batches and its impostors.
@(private)
owner_publish :: proc(resident:^Foliage_Resident,owner:^Resident_Owner,f:Foliage,entry:^pcg.Pcg_Data_Entry,gen:^pcg.Generated_Graph,transform:mm.Transform,marking:Marked_Owner,sources:^scene.Streaming_Sources,id:core.World_Id,app:^host.App,problems:^core.Problems,ground:pcg.Pcg_Ground_Owner={}) -> (types_changed:bool) {
    inputs:=owner.epoch!=entry.epoch || owner.loads!=entry.loads || owner.foliage!=f
    // While the far forms of its layers are being made, only they are asked
    // for: its looks are made again once all of them are.
    if owner.waits && !inputs && !owner.verify && kinds_wait(resident,owner,app,problems) {return false}
    all:=!owner.built || inputs || owner.transform!=transform
    // Its looks are made again when what they are made of may have changed;
    // cells that only wait for the budget of a frame keep them.
    types_changed=!owner.built || inputs || owner.waits
    verify:=owner.verify
    same_graph:=owner.revision==gen.revision && owner.wants==gen.wants && owner.count==len(gen.cells)
    owner.epoch,owner.loads,owner.foliage,owner.transform,owner.source=entry.epoch,entry.loads,f,transform,entry.id
    owner.revision,owner.wants,owner.count=gen.revision,gen.wants,len(gen.cells)
    owner.marked=marking.row!=nil?marking.hash:0
    owner.sources=sources!=nil?sources.revision:0
    rezone:=owner.zones!=resident.zones_revision && owner.sways
    owner.zones=resident.zones_revision
    work:=&resident.work
    work.cell_size=entry.source.info.cell_size
    owner.pending,owner.waits,owner.verify=false,false,false
    if all || types_changed || verify {
        // The next versions of its cells were prepared from the looks it had.
        for &cell in owner.cells {cell_next_cancel(resident,&cell)}
    }
    if types_changed || verify {
        print:=owner.print
        typed:=types_draw(resident,owner,f,entry,app.assets,app.renderer,&app.jobs,app.allocator,problems)
        if !typed || owner.print!=print {types_changed=true}
        if typed && verify && !all && owner.print!=print {
            // What it shows changed: the far forms of its layers are made
            // again, and every cell is built again.
            for key in owner.kinds {
                if key.id=={} {continue}
                for kind in resident.kinds {if kind.key==key {kind.stale=true}}
            }
            all=true
            typed=types_draw(resident,owner,f,entry,app.assets,app.renderer,&app.jobs,app.allocator,problems)
        }
        if !typed {
            memory_problem(problems,owner.entity,"the layers of this Foliage")
            owner.pending,owner.built=true,false
            return
        }
    }
    matched:=!all && same_graph
    // Its cells wait for the far forms of its layers.
    for draw,i in owner.types {
        if type_far(owner.looks[i]) && draw.count>0 && draw.kind==KIND_WAITING {
            owner.waits=true
            if all {owner.built=false}
            return
        }
    }
    placed:=mm.transform_matrix(transform)
    // Room for its cells and their order before any of them changes: without
    // it they keep what they show, and are matched with the graph again; the
    // one being prepared gives its turn to the cells of the other Foliage.
    if resize(&work.bands,len(owner.reaches))!=nil || reserve(&work.cells,len(gen.cells))!=nil || reserve(&work.builds,max(len(gen.cells),len(owner.cells)))!=nil {
        memory_problem(problems,owner.entity,"the cells of this Foliage, which keep what they show")
        for &cell in owner.cells {
            if !cell.next.whole {cell_next_cancel(resident,&cell)}
            cell.stale||=all
        }
        owner.count,owner.pending=-1,true
        return
    }
    crown_reach:=f32(0)
    for reach,i in owner.reaches {
        work.bands[i].sources=scene.sources_near(sources,placed,reach)
        work.bands[i].valid=false
        crown_reach=max(crown_reach,reach*CELL_CROWN_REACH)
    }
    work.cell_band={}
    work.cell_far=crown_reach>0
    if work.cell_far {work.cell_band=scene.sources_near(sources,placed,crown_reach)}
    if !matched {
        // The cells the graph built and those held, both in the order of their coordinates.
        clear(&work.cells)
        j:=0
        for &cell in gen.cells {
            if !cell.built {continue}
            for j<len(owner.cells) && coord_before(owner.cells[j].coord,cell.coord) {resident_cell_free(resident,&owner.cells[j]);j+=1}
            held:=Resident_Cell{coord=cell.coord}
            if j<len(owner.cells) && owner.cells[j].coord==cell.coord {held=owner.cells[j];j+=1}
            append(&work.cells,held)
        }
        for ;j<len(owner.cells);j+=1 {resident_cell_free(resident,&owner.cells[j])}
        owner.cells,work.cells=work.cells,owner.cells
        clear(&work.cells)
    }
    clear(&work.builds)
    for &held,k in owner.cells {
        cell:=pcg.generated_cell(gen,held.coord)
        if cell==nil {cell_next_cancel(resident,&held);continue}
        banded:=!all && held.built && layers_changed(work,owner,&held,held.layers[:],held.far,false)
        next_banded:=held.next.preparing && layers_changed(work,owner,&held,held.next.layers[:],held.next.far,true)
        _,marked_hash:=marked_cell(marking,held.coord)
        // Where the zones of wind changed, a cell whose zone is another sways in that one.
        rezoned:=rezone && (held.built && wind_zone_at(resident,held.at)!=held.zone || held.next.preparing && wind_zone_at(resident,held.next.at)!=held.next.zone)
        // What a version refused was prepared from changed: the next one does not wait.
        if held.wait>0 && (all || (held.built && banded) || rezoned || held.next.revision!=cell.revision || held.next.marked!=marked_hash) {held.wait=0}
        // What its next version is prepared from changed: that one is let go, and the cell keeps what it shows.
        if held.next.preparing && (next_banded || rezoned || held.next.revision!=cell.revision || held.next.marked!=marked_hash) {cell_next_cancel(resident,&held)}
        if all || banded || rezoned || held.stale || !held.built || held.revision!=cell.revision || held.marked!=marked_hash {
            held.stale=true
            near,_:=pcg.ground_wants(ground,held.coord)
            append(&work.builds,scene.Resident_Order{near=near,index=u32(k)})
        }
    }
    slice.sort_by(work.builds[:],proc(a,b:scene.Resident_Order) -> bool {return a.near<b.near || a.near==b.near && a.index<b.index})
    for order in work.builds {
        held:=&owner.cells[order.index]
        marks,marked_hash:=marked_cell(marking,held.coord)
        if !cell_build(resident,owner,held,pcg.generated_cell(gen,held.coord),marks,marked_hash,id,app,problems) {owner.pending=true}
    }
    owner.built=true
    resident.stats.builds+=1
    name:[base.ASSET_ID_TEXT]u8
    for draw,i in owner.types {
        if draw.error<=PREFAB_ERROR {continue}
        look:=&owner.looks[i]
        core.report(problems,owner.entity,"foliage.prefab_transform","the parts of prefab %s of layer %d are drawn with up to %d%% of their transform left out: an instance of a batch holds a scale along each of its axes, without shear or mirror; give the parts of the prefab, and the Foliage entity, no scale under a rotation of their parents and no negative scale",host.assets_name(app.assets,look.asset,&name),look.layer,int(draw.error*100+0.5))
    }
    return
}

// What a frame builds of the foliage at most: instances of the cells, of
// every part and form of them (at least CELL_COST_MIN a cell), the nearest
// first, and far forms of the assets layers show (each draws its impostor).
// The rest waits for the frames that follow; the cells of a Foliage wait for
// the far forms of its layers. A block that starts within them is prepared
// whole: a frame sends the renderer under INSTANCES_A_FRAME+BLOCK_INSTANCES
// instances, 32 bytes each with what they show of their own. An instance
// prepared costs the frame 0.3 microseconds, and 0.9 where rays are traced
// by software, for the tree of its block (an engine built for development,
// on a Ryzen 7 9700X): about 4 and 11 ms a frame, where a cell of 300 000
// took one frame of 310 ms. The impostors of a version are copied to the
// buffer of the world in the frame it shows, all of those of its cell, as
// they cannot show in part: 6 to 30 nanoseconds and 32 bytes each (the most
// where the buffer grows), 0.4 ms for 20 000 and 1.3 to 5.9 ms and 6.1 MiB
// for 200 000, in a frame that had instances left.
INSTANCES_A_FRAME :: 1 << 13
CELL_COST_MIN :: 128 // instances a cell costs at least: the batches it publishes
KINDS_A_FRAME :: 1
// Instances a batch of a cell holds at most: a layer of more is drawn in
// blocks of them, each form of a block (a part of its mesh, its impostors,
// its crown) prepared whole.
BLOCK_INSTANCES :: 1 << 12
POINTS_READ_COST :: 8 // points grouped, or compared with what a block shows, that cost as an instance prepared
IMPOSTORS_SHOWN_COST :: 8 // impostors of a version that shows, copied to the buffer of the world, that cost as one
CROWN_VERTICES_COST :: 16 // vertices of the crowns of instances, placed in the crown of their cell, that cost as one

// How much of the transform of a part may be left out before it is a problem.
PREFAB_ERROR :: f32(0.01)

// Frames a cell waits, at least and at most, before a version of it that was
// refused is prepared again (cell_next_refuse): 0.13 and 4.3 s at 60 frames
// a second. A version that took longer than the most waits as long as it took.
REFUSED_WAIT :: 8
REFUSED_WAIT_MAX :: 256

// Brings a cell to what its graph places there now: its next version is
// prepared as far as the instances of the frame go, and shown once the
// renderer holds every block of it. False while it is not shown: a cell
// whose version was refused gives its turn to the others while it waits.
@(private)
cell_build :: proc(resident:^Foliage_Resident,owner:^Resident_Owner,held:^Resident_Cell,cell:^pcg.Generated_Cell,marks:[]Marked,marked:u64,id:core.World_Id,app:^host.App,problems:^core.Problems) -> (shown:bool) {
    if held.wait>0 {
        held.wait-=1
        return false
    }
    if held.next.preparing {held.next.frames+=1}
    if !held.next.whole {cell_prepare(resident,owner,held,cell.placed[:],cell.revision,marks,marked,id,app,problems) or_return}
    return cell_show(resident,owner,held,app,problems)
}

// Prepares the next version of a cell from where the frame before left it:
// per look, a block of its points at a time, in each of its forms: each part
// of its mesh while it is near, the impostors of a look with a far form, and
// past its mesh its crown; then the crown of the cell. The density band of each look is chosen
// when it starts, once. A block the cell shows as the version draws it stays
// as it is. Room for all it holds is taken when it starts, so that only the
// renderer, or the crown of the cell, can refuse it once its blocks are
// prepared; refused, none of it shows (cell_next_refuse). False while some of
// it is left for the frames that follow.
@(private)
cell_prepare :: proc(resident:^Foliage_Resident,owner:^Resident_Owner,held:^Resident_Cell,placed:[]pcg.Placed,revision:u32,marks:[]Marked,marked:u64,id:core.World_Id,app:^host.App,problems:^core.Problems) -> (whole:bool) {
    work:=&resident.work
    next:=&held.next
    if resident.instances_left<=0 {return false}
    transform:=owner.transform
    if !next.preparing {
        // The instances of another cell are grouped: this one waits for all of that one.
        if work.open {return false}
        next.revision,next.marked,next.preparing,next.frames=revision,marked,true,1
        // Its instances by look, the scratch of a block, its zone of wind, and every batch and impostor of the version.
        middle,roomy:=placed_group(owner.looks[:],owner.ids[:],placed,transform,resident.detail[0],work,&next.picks,&next.layers)
        roomy&&=reserve(&work.instances,BLOCK_INSTANCES)==nil && reserve(&work.colors,BLOCK_INSTANCES)==nil && (!owner.sways || reserve(&resident.winds,len(resident.winds)+1)==nil)
        if roomy {
            batches,impostors,shown:=1,0,0
            has_far:=false
            // Merge occupied looks with those on screen for hysteresis.
            for &layer in next.layers {
                i:=int(layer.look)
                draw:=&owner.types[i]
                count:=int(work.firsts[i+1]-work.firsts[i])
                batches+=(count+BLOCK_INSTANCES-1)/BLOCK_INSTANCES*max(draw.count,1)
                if draw.far && draw.kind>=0 {impostors+=count}
                for shown<len(held.layers) && held.layers[shown].look<layer.look {shown+=1}
                layer.was=shown<len(held.layers) && held.layers[shown].look==layer.look && held.layers[shown].near
                layer.near=layer_near(work,owner,held.coord,layer,layer.was)
                has_far||=draw.far
            }
            next.far=cell_far(work,held,has_far)
            roomy=reserve(&next.batches,batches)==nil && reserve(&next.impostors,impostors)==nil
        }
        if !roomy {
            memory_problem(problems,owner.entity,"a cell of this Foliage, which keeps what it showed")
            return cell_next_refuse(resident,held)
        }
        // Its zone of wind is the one at the middle of its instances.
        next.at=len(placed)>0?middle:held.at
        next.zone=wind_zone_at(resident,next.at)
        work.open,work.crowning,work.look,work.at,work.form,work.spent=true,false,0,0,0,0
        cell_cost(resident,len(placed)/POINTS_READ_COST)
    }
    owner_matrix:=mm.transform_matrix(transform)
    for ;work.look<len(next.layers);work.look,work.at=work.look+1,0 {
        layer:=next.layers[work.look]
        i:=int(layer.look)
        draw,look:=&owner.types[i],&owner.looks[i]
        order:=work.order[work.firsts[i]:work.firsts[i+1]]
        // Of a section that is not loaded, only what has a far form, and only that form.
        if owner.far_only && !draw.far {continue}
        near:=layer.near
        parts:=owner.parts[draw.first:][:near?draw.count:0]
        kind:=draw.far && draw.kind>=0?resident.kinds[draw.kind]:nil
        // Past its mesh, rays meet its crown in place of its leaves; past
        // the crowns of its instances, the crown of the cell.
        crown:render.Batch_Desc
        crowned:=kind!=nil && !near && (look.casts_shadow || look.ray_visible) && kind.crown!={} && !next.far
        if crowned {
            crown,crowned=render.batch_desc(app.assets,{mesh=kind.crown})
            crown.flags=crown_flags(look)
            crown.tint,crown.kind=kind.albedo,.Impostor
            crown.fade_distance,crown.cull_distance=crown_distances(look,resident.detail[1])
            crown.object_id=u64(owner.entity)
        }
        forms:=len(parts)+(kind!=nil?1:0)+(crowned?1:0)
        scale:=band_scale(layer.band)
        row:=owner.slot<<16 | u32(i*DENSITY_BANDS)+u32(layer.band)
        for ;int(work.at)<len(order);work.at,work.form=work.at+BLOCK_INSTANCES,0 {
            block:=order[work.at:][:min(BLOCK_INSTANCES,len(order)-int(work.at))]
            start:=work.firsts[i]+work.at
            picks:=[2]u32{start,start+u32(len(block))}
            for ;work.form<forms;work.form+=1 {
                if resident.instances_left<=0 {return false}
                if work.form==0 {
                    work.block_print=block_print(placed,block,marks)
                    cell_cost(resident,len(block)/POINTS_READ_COST)
                }
                print:=work.block_print
                clear(&work.instances)
                clear(&work.colors)
                switch k:=work.form;{
                case k<len(parts):
                    part:=&parts[k]
                    desc:=part.desc
                    desc.kind=.Foliage
                    // A dense cell gives way to the far form sooner.
                    if draw.far {desc.fade_distance,desc.cull_distance=desc.fade_distance*scale,desc.cull_distance*scale}
                    // What casts swaying shadows sways with the wind of the zone of the cell.
                    if desc.sway>0 {desc.wind=wind_zone_take(resident,next.zone,next.at)}
                    batch:=Resident_Batch{layer=look.layer,part=u32(k),role=ROLE_MESH,first=work.at,picks=picks,key=batch_print(print,desc,part.placement,transform)}
                    if batch_keep(resident,held,batch,len(block)) {continue}
                    for at in block {
                        p:=placed[at]
                        append(&work.colors,marked_color(marks,p.id))
                        if part.identity {append(&work.instances,batch_instance_of(p,transform));continue}
                        instance,error:=part_instance(p,owner_matrix,part.placement)
                        draw.error=max(draw.error,error)
                        append(&work.instances,instance)
                    }
                    batch_prepare(resident,owner,held,batch,desc,id,app,problems) or_return
                case k==len(parts) && kind!=nil:
                    for at in block {
                        b:=batch_instance_of(placed[at],transform)
                        append(&next.impostors,Impostor_Instance{position=b.position,rotation=b.rotation,scale=b.scale,row=row,color=marked_color(marks,placed[at].id)})
                    }
                    next.impostors_key=mix(mix(mix(next.impostors_key,print),row),[10]f32{transform.position.x,transform.position.y,transform.position.z,real(transform.rotation),imag(transform.rotation),jmag(transform.rotation),kmag(transform.rotation),transform.scale.x,transform.scale.y,transform.scale.z})
                    cell_cost(resident,len(block))
                    resident.stats.impostors+=u64(len(block))
                    resident.stats.bytes+=u64(len(block)*size_of(Impostor_Instance))
                case:
                    batch:=Resident_Batch{layer=look.layer,role=ROLE_CROWN,first=work.at,picks=picks,key=batch_print(print,crown,1,transform)}
                    if batch_keep(resident,held,batch,len(block)) {continue}
                    for at in block {append(&work.instances,batch_instance_of(placed[at],transform))}
                    batch_prepare(resident,owner,held,batch,crown,id,app,problems) or_return
                }
            }
        }
    }
    cell_crown_prepare(resident,owner,held,placed,id,app,problems) or_return
    resident.instances_left-=max(CELL_COST_MIN-work.spent,0)
    work.open=false
    next.whole=true
    return true
}

@(private)
cell_cost :: proc "contextless" (resident:^Foliage_Resident,instances:int) {
    resident.instances_left-=instances
    resident.work.spent+=instances
}

// Whether a cell shows a batch as its next version draws it, of so many
// instances: the version keeps it as it is, and nothing is sent again.
@(private)
batch_keep :: proc(resident:^Foliage_Resident,held:^Resident_Cell,batch:Resident_Batch,instances:int) -> bool {
    for b in held.batches {
        if b.layer!=batch.layer || b.part!=batch.part || b.role!=batch.role || b.first!=batch.first || b.key!=batch.key {continue}
        kept:=b
        kept.picks=batch.picks
        if _,error:=append(&held.next.batches,kept);error!=nil {return false}
        resident.stats.kept+=u64(instances)
        return true
    }
    return false
}

// Prepares a block of the next version of a cell, of the instances of the
// work with their colors, hidden until the version shows. False for one the
// renderer refuses, which is a problem: the version is refused with it.
@(private)
batch_prepare :: proc(resident:^Foliage_Resident,owner:^Resident_Owner,held:^Resident_Cell,batch:Resident_Batch,desc:render.Batch_Desc,id:core.World_Id,app:^host.App,problems:^core.Problems) -> (prepared:bool) {
    work:=&resident.work
    count:=len(work.instances)
    if count==0 {return true}
    cell_cost(resident,count)
    // Colors only for a batch where some instance has a look of its own.
    colors:[]u32
    for color in work.colors {if color!=render.BATCH_COLOR_PLAIN {colors=work.colors[:];break}}
    handle,error:=render.batch_stage(app.renderer,id,desc,work.instances[:],colors)
    if error!="" {
        batch_problem(problems,owner,held,batch,error)
        return cell_next_refuse(resident,held)
    }
    batch:=batch
    batch.handle,batch.hidden=handle,true
    if _,failed:=append(&held.next.batches,batch);failed!=nil {
        render.batch_remove(app.renderer,handle)
        memory_problem(problems,owner.entity,"a batch of a cell of this Foliage, which keeps what it showed")
        return cell_next_refuse(resident,held)
    }
    resident.stats.batches+=1
    resident.stats.instances+=u64(count)
    resident.stats.bytes+=u64(count*size_of(render.Batch_Instance)+len(colors)*size_of(u32))
    return true
}

// A block of the next version of a cell that the renderer does not take.
@(private)
batch_problem :: proc(problems:^core.Problems,owner:^Resident_Owner,held:^Resident_Cell,batch:Resident_Batch,error:string) {
    if batch.role==ROLE_CELL_CROWN {
        core.report(problems,owner.entity,"foliage.batch","foliage cell %v keeps what it showed and is prepared again later: the crown of what its graph places now is not traced: %s",held.coord,error)
    } else {
        core.report(problems,owner.entity,"foliage.batch","foliage cell %v keeps what it showed and is prepared again later: layer %d of what its graph places now is not drawn: %s",held.coord,batch.layer,error)
    }
}

// Shows the next version of a cell once the renderer holds every block of
// it: all of them in this frame, in which the batches the cell showed that
// the version does not keep go, and its impostors and its crown become those
// of the version. False while a block is not ready, or while impostors
// that changed wait for a frame with instances left. A block the renderer
// lost, or impostors without memory, refuse the version (cell_next_refuse):
// the cell keeps what it shows, all of it.
@(private)
cell_show :: proc(resident:^Foliage_Resident,owner:^Resident_Owner,held:^Resident_Cell,app:^host.App,problems:^core.Problems) -> (shown:bool) {
    next:=&held.next
    for b in next.batches {
        if !b.hidden {continue}
        switch render.batch_status(app.renderer,b.handle,initial=!held.built) {
        case .Pending: return false
        case .Failed:
            batch_problem(problems,owner,held,b,"the renderer lost a block of it (renderer_stats().problem says what it holds)")
            return cell_next_refuse(resident,held)
        case .Ready:
        }
    }
    if next.impostors_key!=held.impostors_key {
        // Its impostors go to the buffer of the world whole, as a block is
        // prepared: in a frame that has instances left, which they cost.
        if resident.instances_left<=0 {return false}
        if !impostors_set(&resident.impostors,&held.impostors,next.impostors[:]) {
            memory_problem(problems,owner.entity,"the impostors of a cell of this Foliage, which keeps what it showed")
            return cell_next_refuse(resident,held)
        }
        held.impostors_key=next.impostors_key
        resident.instances_left-=len(next.impostors)/IMPOSTORS_SHOWN_COST
    }
    for &b in next.batches {
        if !b.hidden {continue}
        render.batch_publish(app.renderer,b.handle,initial=!held.built)
        b.hidden=false
    }
    for b in held.batches {
        kept:=false
        for n in next.batches {kept||=n.handle==b.handle}
        if !kept {render.batch_remove(app.renderer,b.handle)}
    }
    held.batches,next.batches=next.batches,held.batches
    held.picks,next.picks=next.picks,held.picks
    held.layers,next.layers=next.layers,held.layers
    resident.winds_dirty||=held.built && held.zone!=next.zone
    held.far=next.far
    crown_release(resident,held.crown)
    held.crown=next.crown
    held.revision,held.marked,held.built,held.stale=next.revision,next.marked,true,false
    held.zone,held.at=next.zone,next.at
    held.refused=0
    resident.stats.cells+=1
    resident.stats.frames=max(resident.stats.frames,next.frames)
    cell_next_reset(next)
    return true
}

@(private)
cell_next_reset :: proc(next:^Cell_Next) {
    clear(&next.picks);clear(&next.batches);clear(&next.layers);clear(&next.impostors)
    next^={picks=next.picks,batches=next.batches,layers=next.layers,impostors=next.impostors}
}

// Lets go of the next version of a cell before it shows: its hidden blocks
// leave the renderer, and the cell keeps what it shows.
@(private)
cell_next_cancel :: proc(resident:^Foliage_Resident,cell:^Resident_Cell) {
    next:=&cell.next
    if !next.preparing {return}
    if resident.app!=nil {for b in next.batches {if b.hidden {render.batch_remove(resident.app.renderer,b.handle)}}}
    resident.winds_dirty||=!cell.built || next.zone!=cell.zone
    crown_release(resident,next.crown)
    if !next.whole {resident.work.open=false}
    cell_next_reset(next)
    resident.stats.cancelled+=1
}

// Refuses the next version of a cell, which the renderer or the memory did
// not take all of: it is let go whole (cell_next_cancel), the cell keeps
// what it shows, and it waits before it is prepared again: as many frames as
// the version took, twice as many each time in a row, between REFUSED_WAIT
// and REFUSED_WAIT_MAX, and no fewer than it took. The cells after it take
// their turn meanwhile, so one that is always refused keeps the others
// waiting for at most half of the frames; what it is prepared from changing
// ends the wait (owner_publish). Always false.
@(private)
cell_next_refuse :: proc(resident:^Foliage_Resident,held:^Resident_Cell) -> bool {
    next:=&held.next
    frames,revision,marked:=next.frames,next.revision,next.marked
    cell_next_cancel(resident,held)
    next.revision,next.marked=revision,marked
    held.wait=u32(max(min(frames<<min(held.refused,8),REFUSED_WAIT_MAX),frames,REFUSED_WAIT))
    held.refused+=1
    resident.stats.refused+=1
    return false
}

// A pick names a point of the version on screen. Its graph may already
// have replaced that point. A crown of the whole cell has no point ids.
foliage_picked :: proc(resident:^Foliage_Resident,handle:render.Batch_Handle,index:int) -> (instance:pcg.Pcg_Instance,ok:bool) {
    if resident==nil || handle==0 || index<0 {return}
    for &owner in resident.owners {
        for &cell in owner.cells {
            for b in cell.batches {
                if b.handle!=handle {continue}
                ids:=cell.picks[b.picks.x:b.picks.y]
                if index>=len(ids) {return}
                return {owner.entity,cell.coord,ids[index]},true
            }
        }
    }
    return
}

// Asks to take an instance out of its graph and spawn in its place the
// prefab its layer places, as a scene entity with its own collider, look and
// wind: a tree that falls, what the editor edits by hand.
foliage_promote :: proc(requests:^pcg.Pcg_Promote_Requests,plant:pcg.Pcg_Instance) {pcg.pcg_promote(requests,plant)}

// The batches of the foliage of a world that is freed go with it, and what
// it made: far forms and the buffer of its impostors.
@(step="release")
foliage_release :: proc(resident:^Foliage_Resident,app:^host.App) {
    if resident==nil {return}
    context.allocator=app.allocator
    resident.app=app
    stats:=resident.stats
    foliage_resident_free(resident)
    resident.stats=stats
}

// What the crown of a cell is made of (cell_crown_build): each instance
// where it stands, and the crown of its look. Two cells with the same key
// make the same crown.
crown_key :: proc(placed:[]pcg.Placed,crowns:[]Crown_Triangles) -> u64 {
    key:u64
    for c,i in crowns {
        if len(c.indices)==0 {continue}
        key=base.hash64(bytes_of(c.positions),base.hash64(bytes_of(c.indices),key~u64(i)))
    }
    for p in placed {
        values:=[?]f32{transmute(f32)p.layer,p.position.x,p.position.y,p.position.z,real(p.rotation),imag(p.rotation),jmag(p.rotation),kmag(p.rotation),p.scale.x,p.scale.y,p.scale.z}
        key=base.hash64(bytes_of(values[:]),key)
    }
    return key
}

// The crown of a cell far away, of its next version: one batch of one
// instance whose mesh is the crown of the crowns of its instances that cast
// shadows (cell_crown_build), made within the instances of each frame and
// prepared with its blocks. Called with the instances of the cell grouped
// (cell_prepare). A cell whose crowns cover nothing has none. False while
// some of it is left for the frames that follow, and when it could not be
// made or prepared, which refuses the version (cell_next_refuse).
@(private)
cell_crown_prepare :: proc(resident:^Foliage_Resident,owner:^Resident_Owner,held:^Resident_Cell,shown:[]pcg.Placed,id:core.World_Id,app:^host.App,problems:^core.Problems) -> (whole:bool) {
    work:=&resident.work
    assets:=app.assets
    if !held.next.far || assets==nil {return true}
    refuse :: proc(resident:^Foliage_Resident,owner:^Resident_Owner,held:^Resident_Cell,problems:^core.Problems) -> bool {
        memory_problem(problems,owner.entity,"the crown of a cell of this Foliage, which keeps what it showed")
        return cell_next_refuse(resident,held)
    }
    if resize(&work.crowns,len(owner.types))!=nil {return refuse(resident,owner,held,problems)}
    // What rays meet of each of its looks, in the mean color of their instances.
    flags:render.Batch_Flags
    tint:[3]f32
    weight,fade,cull:f32
    for &c in work.crowns {c={}}
    for layer in held.next.layers {
        i:=int(layer.look)
        draw,look:=&owner.types[i],&owner.looks[i]
        if !draw.far || draw.kind<0 || !(look.casts_shadow || look.ray_visible) || layer.near {continue}
        kind:=resident.kinds[draw.kind]
        work.crowns[i]={kind.crown_positions,kind.crown_indices}
        if len(kind.crown_indices)==0 {continue}
        flags+=crown_flags(look)
        near,far:=crown_distances(look,resident.detail[1])
        fade,cull=max(fade,near),max(cull,far)
        count:=f32(work.firsts[i+1]-work.firsts[i])
        tint+=kind.albedo*count
        weight+=count
    }
    if flags=={} || weight<=0 {return true}
    placed:=&work.crown_placed
    if !work.crowning {
        // Each instance that gives the crown, with the index of its look for its layer.
        clear(placed)
        count:=0
        for layer in held.next.layers {
            i:=int(layer.look)
            if len(work.crowns[i].indices)>0 {count+=int(work.firsts[i+1]-work.firsts[i])}
        }
        if reserve(placed,count)!=nil {return refuse(resident,owner,held,problems)}
        for layer in held.next.layers {
            i:=int(layer.look)
            if len(work.crowns[i].indices)==0 {continue}
            for at in work.order[work.firsts[i]:work.firsts[i+1]] {
                p:=shown[at]
                p.layer=u32(i)
                append(placed,p)
            }
        }
        work.crown_key=crown_key(placed[:],work.crowns[:])
        work.crown,work.crown_at,work.crowning=CROWN_GRID_EMPTY,0,true
        cell_cost(resident,len(placed)/POINTS_READ_COST)
    }
    crown:base.Asset_Id
    for &c in resident.crowns {
        if c.source==owner.source && c.coord==held.coord && c.key==work.crown_key {
            c.users+=1
            crown=c.mesh
            break
        }
    }
    if crown=={} {
        // Their boxes, then with the voxels of the box of all their areas.
        for {
            for work.crown_at<len(placed) {
                if resident.instances_left<=0 {return false}
                added,vertices,fits:=cell_crown_add(&work.crown,placed[work.crown_at:],work.crowns[:],resident.instances_left*CROWN_VERTICES_COST)
                if !fits {return refuse(resident,owner,held,problems)}
                work.crown_at+=added
                cell_cost(resident,vertices/CROWN_VERTICES_COST)
            }
            if work.crown.cell!=0 {break}
            if !crown_voxels(&work.crown) {return true}
            work.crown_at=0
        }
        shape:geom.Mesh_Buffer
        geom.mesh_buffer_init(&shape,context.temp_allocator)
        built,ok:=crown_surface(&work.crown,&shape)
        if !ok {return refuse(resident,owner,held,problems)}
        if !built {return true}
        made:bool
        crown,made=host.assets_mesh_generate(assets,geom.mesh_buffer_view(&shape),options={no_lods=true,label="foliage crown"})
        if !made {
            core.report(problems,owner.entity,"foliage.crown","foliage cell %v keeps what it showed and is prepared again later: the assets have no room or no memory for the mesh of its crown, of %d triangles; fewer sections loaded at once avoid it",held.coord,len(shape.indices)/3)
            return cell_next_refuse(resident,held)
        }
        if _,failed:=append(&resident.crowns,Shared_Crown{owner.source,held.coord,work.crown_key,crown,1});failed!=nil {
            host.assets_mesh_release(assets,crown)
            return refuse(resident,owner,held,problems)
        }
    }
    held.next.crown=crown
    // Assets without a renderer hold no mesh a batch could trace.
    desc,ok:=render.batch_desc(assets,{mesh=crown})
    if !ok {return true}
    desc.flags=flags
    desc.tint,desc.kind=tint/weight,.Impostor
    desc.fade_distance,desc.cull_distance=fade,cull
    desc.object_id=u64(owner.entity)
    transform:=owner.transform
    batch:=Resident_Batch{layer=max(u32),role=ROLE_CELL_CROWN,key=batch_print(work.crown_key,desc,1,transform)}
    if batch_keep(resident,held,batch,1) {return true}
    clear(&work.instances)
    clear(&work.colors)
    append(&work.instances,render.batch_instance(transform.position,transform.rotation,transform.scale))
    return batch_prepare(resident,owner,held,batch,desc,id,app,problems)
}
