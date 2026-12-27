package foliage

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "mirai:core"
import render "mirai:engine/render"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/geom"
import "mirai:std/jobs"
import mm "mirai:std/math"
import pcg "plugins:pcg/runtime"

// The far form of a layer with an impostor distance: past it its mesh gives
// way to an octahedral impostor, which the Lit stage draws (the fade of
// the mesh and the appearance of the impostor share the pattern of the
// batches, so the instance stays whole), and the rays meet its crown instead
// of its leaves. Both are made once per asset a layer shows (its mesh or its
// prefab) and frame size, when a layer of any world first shows it, and made
// again when it changes, as any cooking: the frames by the render of the
// thumbnails (render.impostor_capture), the crown from the triangles of the
// mesh (crown_build). A cell decides by its distance to the streaming sources
// which of the two the rays meet: its mesh within the distance where the
// mesh is gone, its crown past it.

IMPOSTOR_GRID :: 8         // frames a side of the atlas of an impostor
IMPOSTOR_FRAME_MIN :: 32   // pixels a side of a frame, at least
IMPOSTOR_FRAME_MAX :: 64   // and at most: an atlas of 512 pixels a side
// Bytes the atlases of the far forms of all worlds hold at most: past them a
// layer makes no far form, and its mesh fades and is culled at its own
// distances. On a GPU of 8 GB atlases of 2048 pixels took gigabytes.
IMPOSTOR_BYTES_MAX :: u64(64)<<20
// Pixels a unit of tangent across the view for which the frames are as sharp
// as the mesh where it gives way to them: 1440 lines over 60 degrees.
IMPOSTOR_FOCAL :: f32(1250)
// What a layer leaves automatic gives way to its impostor where its largest frames are as sharp as it.
#assert(pcg.IMPOSTOR_DIAGONALS==IMPOSTOR_FOCAL/IMPOSTOR_FRAME_MAX)
IMPOSTOR_BLEND :: f32(0.1) // of the impostor distance: how far past it the mesh fades out while the impostor shows
IMPOSTOR_BUFFER :: "foliage impostors"
IMPOSTOR_VISIBLE :: "foliage impostors visible"
IMPOSTOR_DRAW :: "foliage impostors draw"
IMPOSTOR_WAITING :: "foliage impostors waiting"
IMPOSTOR_SLOTS_MIN :: 4096 // instances the buffer holds at least
IMPOSTOR_NONE :: 0xFFFFFFFF // the row of a place of the buffer that holds no instance
KIND_WAITING :: -1 // kind_ensure: the far form is not made yet
KIND_REFUSED :: -2 // kind_ensure: the atlases hold IMPOSTOR_BYTES_MAX; the layer has no far form

// What a far form is made of: the asset a layer shows, and the pixels a side
// of each of its frames.
Kind_Key :: struct {
    id:base.Asset_Id,
    frame:u32,
}

// The far forms the worlds of the application show.
@(storage,life="host")
Foliage_Kinds :: struct {
    app:^host.App,
    kinds:[dynamic]^Resident_Kind,
}

// What a layer shows far away, kept by the asset it shows and held by each
// world that shows it.
Resident_Kind :: struct {
    key:Kind_Key,
    holds:int,                                  // the worlds that show it
    stale:bool,                                 // of an asset that changed: no other world takes it
    made:bool,                                  // its impostor and its crown were asked for
    color,normal,surface:render.Texture_Handle, // its frames; none when they could not be made
    sphere:[4]f32,                              // centre and radius of its frames, in the space of the layer
    low,high:[3]f32,                            // the box of its mesh, which the batches of its mesh fade by
    albedo:[3]f32,                              // the mean base color of its frames, linear: what rays see of its crown
    transmission:[3]f32,                        // the color of the light its leaves let through
    crown:base.Asset_Id,                        // the mesh rays meet far away; none without dense voxels
    crown_positions:[][3]f32,                   // its triangles, which the crown of a cell is made of
    crown_indices:[]u32,
    bake:^Kind_Bake,                            // what a job makes of it; nil once the renderer has it
}

// Whether the mesh of a layer gives way to an impostor before it is gone.
type_far :: proc "contextless" (t:Look) -> bool {
    return t.impostor_distance>0 && (t.cull_distance<=0 || t.impostor_distance<t.cull_distance)
}

// Of the cull distance of a layer: where it starts to fade out when its fade
// distance leaves it no band to fade across (fade_start).
FADE_START :: f32(0.65)

// Where what is gone `cull` metres from the eye starts to fade out: at its
// fade distance when that is before it, or FADE_START of the way to it, as a
// fade distance of 0 or past the cull distance would cut it whole at once.
// What is never gone (cull 0) keeps its fade distance.
fade_start :: proc "contextless" (fade,cull:f32) -> f32 {
    if cull>0 && !(fade>0 && fade<cull) {return FADE_START*cull}
    return fade
}

// Where the mesh of a layer starts to fade out and where it is gone: those of
// the layer (fade_start), or with a far form, the impostor distance and
// IMPOSTOR_BLEND past it.
mesh_distances :: proc "contextless" (t:Look,far:bool) -> (fade,cull:f32) {
    if !far {return fade_start(t.fade_distance,t.cull_distance),t.cull_distance}
    fade,cull=t.impostor_distance,t.impostor_distance*(1+IMPOSTOR_BLEND)
    if t.cull_distance>0 {cull=min(cull,t.cull_distance)}
    return
}

// The pixels a side of the frames of a layer whose parts span a box of that
// diagonal at scale 1: those its largest instance spans where its mesh gives
// way to them, in a power of two. By the scale across alone: the height
// stretches the frames along y, and counting it too made the frames of small
// plants of a tall height several times what they show.
impostor_frame :: proc "contextless" (t:Look,diagonal:f32) -> u32 {
    across:=diagonal*t.scale[1]
    pixels:=across/max(t.impostor_distance,1e-3)*IMPOSTOR_FOCAL
    frame:=u32(IMPOSTOR_FRAME_MIN)
    for frame<IMPOSTOR_FRAME_MAX && f32(frame)<pixels {frame*=2}
    return frame
}

// The pixels a side of the frames of a layer of those parts (impostor_frame).
kind_frame :: proc(renderer:^render.Renderer,t:Look,parts:[]Part_Draw) -> u32 {return impostor_frame(t,parts_diagonal(renderer,parts))}

// The diagonal of the box of the parts of a layer at scale 1; 0 for none the renderer has.
@(private)
parts_diagonal :: proc(renderer:^render.Renderer,parts:[]Part_Draw) -> f32 {
    low,high:=[3]f32{max(f32),max(f32),max(f32)},[3]f32{min(f32),min(f32),min(f32)}
    for part in parts {
        a,b,known:=render.mesh_bounds(renderer,part.desc.mesh)
        if !known {continue}
        a,b=box_placed(part.placement,a,b)
        low,high=linalg.min(low,a),linalg.max(high,b)
    }
    return linalg.length(high-low) if low.x<=high.x else 0
}

// Bytes of the atlases of the frames of a far form: color, normal and surface,
// four bytes a texel, and their levels.
impostor_atlas_bytes :: proc "contextless" (frame:u32) -> u64 {
    side:=u64(IMPOSTOR_GRID)*u64(frame)
    return side*side*4*3*4/3
}

// Bytes the atlases of the far forms made hold: those of every world, or of
// this one without a store.
impostor_resident_bytes :: proc(resident:^Foliage_Resident) -> (bytes:u64) {
    kinds:=resident.store.kinds[:] if resident.store!=nil else resident.kinds[:]
    for kind in kinds {bytes+=impostor_atlas_bytes(kind.key.frame)}
    return
}

kind_find :: proc(resident:^Foliage_Resident,key:Kind_Key) -> ^Resident_Kind {
    for kind in resident.kinds {if kind.key==key && !kind.stale {return kind}}
    return nil
}

// The kind of an asset, made the first time a layer of a world shows it: a load
// transaction that draws its frames and takes its triangles in a frame, and
// fills out the frames, builds their levels and the crown in a job, given to
// the renderer in a later frame. KINDS_A_FRAME of those steps a frame; -1
// while it waits for one, for its job, or, not made yet, until what its
// parts show is settled (render.mesh_renderer_settled): its frames are
// drawn once, as it will stay. KIND_REFUSED (never made) when its atlases
// would take the far forms past IMPOSTOR_BYTES_MAX.
kind_ensure :: proc(resident:^Foliage_Resident,assets:^host.Assets,renderer:^render.Renderer,job_system:^jobs.Job_System,allocator:runtime.Allocator,key:Kind_Key,parts:[]Part_Draw,settled:bool,problems:^core.Problems,e:core.Entity) -> int {
    for kind,i in resident.kinds {
        if kind.key!=key || kind.stale {continue}
        if kind.bake==nil {return i}
        if jobs.pending(&kind.bake.counter) || resident.kinds_left<=0 {return -1}
        resident.kinds_left-=1
        if !kind_finish(assets,renderer,allocator,kind) {memory_problem(problems,e,"the crown of the far form of a type: its cells cast no shadow from afar")}
        return i
    }
    // Another world made it: this one holds it too.
    if resident.store!=nil {
        for kind in resident.store.kinds {
            if kind.key!=key || kind.stale {continue}
            if _,error:=append(&resident.kinds,kind);error!=nil {memory_problem(problems,e,"the far form of a type");return -1}
            kind.holds+=1
            return kind.bake==nil?len(resident.kinds)-1:-1
        }
    }
    if impostor_resident_bytes(resident)+impostor_atlas_bytes(key.frame)>IMPOSTOR_BYTES_MAX {return KIND_REFUSED}
    if resident.kinds_left<=0 || !settled {return -1}
    // Drawing its frames is the work of a frame: no cell is built with it.
    resident.kinds_left-=1
    resident.instances_left=0
    heap:=runtime.heap_allocator()
    kind,error:=new(Resident_Kind,heap)
    if error!=nil {memory_problem(problems,e,"the far form of a type");return -1}
    kind.key,kind.holds=key,1
    if _,error=append(&resident.kinds,kind);error!=nil {
        free(kind,heap)
        memory_problem(problems,e,"the far form of a type")
        return -1
    }
    shared:=true
    if resident.store!=nil {_,error=append(&resident.store.kinds,kind);shared=error==nil}
    if !shared || !kind_make(kind,assets,renderer,job_system,parts) {
        kind_release(resident,len(resident.kinds)-1)
        memory_problem(problems,e,"the far form of a type")
        return -1
    }
    return kind.bake==nil?len(resident.kinds)-1:-1
}

kind_ready :: proc "contextless" (kind:^Resident_Kind) -> bool {return kind!=nil && kind.color!=0 && kind.normal!=0 && kind.surface!=0}

// The box of a box of its own space under a transform.
@(private)
box_placed :: proc "contextless" (placement:mm.Mat4,low,high:[3]f32) -> (a,b:[3]f32) {
    a,b={max(f32),max(f32),max(f32)},{min(f32),min(f32),min(f32)}
    for corner in 0..<8 {
        p:=[3]f32{corner&1!=0?high.x:low.x,corner&2!=0?high.y:low.y,corner&4!=0?high.z:low.z}
        q:=(placement*[4]f32{p.x,p.y,p.z,1}).xyz
        a,b=linalg.min(a,q),linalg.max(b,q)
    }
    return
}

// What a job makes of a kind, apart from the main thread: its frames filled
// out and their levels, and its crown from the triangles of its meshes, with
// the geometry the renderer takes of it.
Kind_Bake :: struct {
    images:render.Impostor_Images,
    captured:bool,
    max_size:int, // render.texture_max_size when its frames were drawn
    color,normal,surface:render.Texture_Data,
    albedo,transmission:[3]f32,
    built:bool,
    positions:[dynamic][3]f32, // the triangles of its meshes, in the space of the layer
    indices:[dynamic]u32,
    crown:geom.Mesh_Buffer,
    crowned:bool,
    limits:host.Assets_Limits, // of the assets when its frames were drawn
    made:host.Mesh_Render_Geometry,
    meshed:bool,
    counter:jobs.Counter,
}

@(private)
kind_make :: proc(kind:^Resident_Kind,assets:^host.Assets,renderer:^render.Renderer,job_system:^jobs.Job_System,parts:[]Part_Draw) -> (enough:bool) {
    kind.made=true
    if len(parts)==0 {return true}
    pieces:=make([dynamic]render.Impostor_Part,0,len(parts),context.temp_allocator)
    low,high:=[3]f32{max(f32),max(f32),max(f32)},[3]f32{min(f32),min(f32),min(f32)}
    for part in parts {
        a,b,known:=render.mesh_bounds(renderer,part.desc.mesh)
        if !known {return true}
        a,b=box_placed(part.placement,a,b)
        low,high=linalg.min(low,a),linalg.max(high,b)
        append(&pieces,render.Impostor_Part{mesh=part.desc.mesh,placement=part.placement,material=part.desc.material,slot_materials=part.desc.slot_materials})
    }
    kind.low,kind.high=low,high
    heap:=runtime.heap_allocator()
    bake,error:=new(Kind_Bake,heap)
    if error!=nil {return false}
    bake.positions=make([dynamic][3]f32,heap)
    bake.indices=make([dynamic]u32,heap)
    geom.mesh_buffer_init(&bake.crown,heap)
    host.assets_render_geometry_init(&bake.made,heap)
    if assets!=nil {bake.limits=host.assets_limits(assets)}
    images,captured:=render.impostor_capture(renderer,pieces[:],IMPOSTOR_GRID,kind.key.frame,heap)
    bake.images=images
    bake.captured=captured
    if bake.captured {
        kind.sphere={bake.images.center.x,bake.images.center.y,bake.images.center.z,bake.images.radius}
    }
    bake.max_size=render.texture_max_size(renderer)
    for part in parts {
        first:=len(bake.positions)
        if !render.mesh_triangles(renderer,part.desc.mesh,&bake.positions,&bake.indices) {
            clear(&bake.positions);clear(&bake.indices)
            break
        }
        if part.identity {continue}
        for &p in bake.positions[first:] {p=(part.placement*[4]f32{p.x,p.y,p.z,1}).xyz}
    }
    kind.bake=bake
    if jobs.worker_count(job_system)>1 {jobs.run(job_system,jobs.OWNER,.Background,kind_bake,bake,&bake.counter)} else {kind_bake(bake,jobs.OWNER)}
    return true
}

// A job: the frames of a kind filled out and built into levels, their mean
// color and the light they let through, and its crown.
@(private)
kind_bake :: proc(bake:^Kind_Bake,worker:int) {
    context.allocator=runtime.heap_allocator()
    if bake.captured {
        bake.albedo=frames_albedo(bake.images.color)
        bake.transmission=render.impostor_transmission(bake.images.surface,bake.images.transmitted)
        render.impostor_dilate(&bake.images)
        side:=int(bake.images.grid*bake.images.frame)
        color,color_built:=render.texture_build({pixels=bake.images.color,width=side,height=side,srgb=true,alpha_coverage=0.5},bake.max_size)
        normal,normal_built:=render.texture_build({pixels=bake.images.normal,width=side,height=side,normal_map=true},bake.max_size)
        surface,surface_built:=render.texture_build({pixels=bake.images.surface,width=side,height=side},bake.max_size)
        bake.color=color
        bake.normal=normal
        bake.surface=surface
        bake.built=color_built && normal_built && surface_built
    }
    bake.crowned=len(bake.indices)>0 && crown_build(bake.positions[:],bake.indices[:],&bake.crown)
    bake.meshed=bake.crowned && host.assets_render_geometry_make(geom.mesh_buffer_view(&bake.crown),nil,0,&bake.made,bake.limits)
}

// The mean base color of the covered texels of frames (sRGB, RGBA8), linear;
// mid grey where none is covered.
frames_albedo :: proc "contextless" (color:[]u8) -> [3]f32 {
    sum:[3]f64
    count:f64
    for i:=0;i+3<len(color);i+=4 {
        if color[i+3]==0 {continue}
        for c in 0..<3 {
            s:=f64(color[i+c])/255
            sum[c]+=s<=0.04045?s/12.92:math.pow((s+0.055)/1.055,2.4)
        }
        count+=1
    }
    if count==0 {return {0.5,0.5,0.5}}
    return {f32(sum[0]/count),f32(sum[1]/count),f32(sum[2]/count)}
}

// Gives the renderer what the job of a kind made.
@(private)
kind_finish :: proc(assets:^host.Assets,renderer:^render.Renderer,allocator:runtime.Allocator,kind:^Resident_Kind) -> (enough:bool) {
    enough=true
    bake:=kind.bake
    if bake.built {
        kind.color,_=render.texture_add_built(renderer,bake.color,"foliage impostor color")
        kind.normal,_=render.texture_add_built(renderer,bake.normal,"foliage impostor normal")
        kind.surface,_=render.texture_add_built(renderer,bake.surface,"foliage impostor surface")
        kind.albedo,kind.transmission=bake.albedo,bake.transmission
        if kind.color==0 || kind.normal==0 || kind.surface==0 {
            for texture in ([]render.Texture_Handle{kind.color,kind.normal,kind.surface}) {if texture!=0 {render.texture_remove(renderer,texture)}}
            kind.color,kind.normal,kind.surface=0,0,0
        }
    }
    if bake.meshed && assets!=nil {
        shape:=&bake.crown
        kind.crown,_=host.assets_mesh_publish(assets,&bake.made,"far foliage crown")
        positions,positions_error:=make([][3]f32,len(shape.positions),allocator)
        indices,indices_error:=make([]u32,len(shape.indices),allocator)
        if positions_error!=nil || indices_error!=nil {
            delete(positions,allocator);delete(indices,allocator)
            enough=false
        } else {
            for p,i in shape.positions {positions[i]=p}
            copy(indices,shape.indices[:])
            kind.crown_positions,kind.crown_indices=positions,indices
        }
    }
    kind_bake_free(kind)
    return
}

@(private)
kind_bake_free :: proc(kind:^Resident_Kind) {
    bake:=kind.bake
    if bake==nil {return}
    heap:=runtime.heap_allocator()
    render.impostor_images_destroy(&bake.images,heap)
    render.texture_data_destroy(&bake.color,heap)
    render.texture_data_destroy(&bake.normal,heap)
    render.texture_data_destroy(&bake.surface,heap)
    delete(bake.positions);delete(bake.indices)
    geom.mesh_buffer_destroy(&bake.crown)
    host.assets_render_geometry_destroy(&bake.made)
    free(bake,heap)
    kind.bake=nil
}

kind_free :: proc(app:^host.App,kind:^Resident_Kind) {
    if kind.bake!=nil {
        if app!=nil && jobs.pending(&kind.bake.counter) {jobs.wait(&app.jobs,jobs.OWNER,&kind.bake.counter)}
        kind_bake_free(kind)
    }
    if app!=nil {
        for texture in ([]render.Texture_Handle{kind.color,kind.normal,kind.surface}) {if texture!=0 {render.texture_remove(app.renderer,texture)}}
        if kind.crown!={} && app.assets!=nil {host.assets_mesh_release(app.assets,kind.crown)}
    }
    if app!=nil {delete(kind.crown_positions,app.allocator);delete(kind.crown_indices,app.allocator)}
    kind^={key=kind.key}
}

// A world lets go of one of its kinds: the last one frees it.
kind_release :: proc(resident:^Foliage_Resident,at:int) {
    kind:=resident.kinds[at]
    unordered_remove(&resident.kinds,at)
    kind.holds-=1
    if kind.holds>0 {return}
    if resident.store!=nil {
        for held,i in resident.store.kinds {if held==kind {unordered_remove(&resident.store.kinds,i);break}}
    }
    kind_free(resident.app,kind)
    free(kind,runtime.heap_allocator())
}

foliage_kinds_free :: proc(store:^Foliage_Kinds) {
    for kind in store.kinds {
        kind_free(store.app,kind)
        free(kind,runtime.heap_allocator())
    }
    delete(store.kinds)
    store^={}
}

// What the shaders read (foliage_impostor.slang): an instance relative to
// the anchor of all of them, and its row: the slot of its Foliage
// (Resident_Owner.slot) in the high half, in the low the index of its look
// times DENSITY_BANDS plus the density band of its cell.
Impostor_Instance :: struct {
    position:[3]f32,
    rotation:u32,
    scale:[4]u16,
    row:u32,
    color:u32, // its tint and wetness (render.batch_color)
}
#assert(size_of(Impostor_Instance)==32)

Impostor_Row :: struct {
    sphere:[4]f32,
    low,high:[4]f32,     // w: where the mesh fades out, and where it is gone
    frames:[4]u32,       // the textures of color, of normal and of surface; frames a side | pixels a side of a frame << 16
    far:[4]f32,          // where the impostor fades out, and where it is gone (0: never); z: the sway of its layer (sway_amount)
    transmission:[4]f32, // the color of the light its leaves let through
}

// A run of the instances of the buffer that a cell holds.
Impostor_Block :: struct {
    first,count,capacity:u32,
    used:bool,
}

// The impostors of the world, in the buffer of the world by blocks, one a
// cell: a cell that changes writes its block alone, and the buffer keeps
// what it held until the next draw takes the change. Each view culls them on
// the GPU (foliage_impostor_cull.comp) and draws those it sees.
Impostor_Draw :: struct {
    instances:[dynamic]Impostor_Instance, // what the buffer holds; IMPOSTOR_NONE rows where no block is
    blocks:[dynamic]Impostor_Block,
    writes:[dynamic][2]u32, // first and count of the instances the buffer is to take
    rows:[dynamic]Impostor_Row,
    bases:[dynamic]u32,     // the first row of each slot of a Foliage
    anchor:[3]f32,          // a multiple of render.ORIGIN_STEP the positions are from
    count:int,              // instances its blocks hold
    capacity:u64,           // bytes of the buffer
    whole:bool,             // the buffer takes all of them again before any is drawn: it was made again, or a change had no memory to be listed
}

impostor_draw_destroy :: proc(d:^Impostor_Draw) {
    delete(d.instances);delete(d.blocks);delete(d.writes);delete(d.rows);delete(d.bases)
    d^={}
}

// Forgets every block: the cells that held them are gone.
impostor_draw_clear :: proc(d:^Impostor_Draw) {
    clear(&d.instances);clear(&d.blocks);clear(&d.writes)
    d.count=0
}

// Gives the block of a cell (block: its index plus one, 0 for none) the
// instances given, placed in the world: in its own room while they fit, else
// in a free block or a new one at the end, and the old one goes. False
// without memory, with the block as it was.
impostors_set :: proc(d:^Impostor_Draw,block:^u32,given:[]Impostor_Instance) -> bool {
    n:=u32(len(given))
    // Room for what the buffer is to take, of the block that goes and of the one that comes, before either changes.
    if reserve(&d.writes,len(d.writes)+2)!=nil {return false}
    if n==0 {
        impostors_free(d,block)
        return true
    }
    if len(d.instances)==0 {
        p:=given[0].position
        d.anchor={f32(i64(p.x/render.ORIGIN_STEP))*render.ORIGIN_STEP,f32(i64(p.y/render.ORIGIN_STEP))*render.ORIGIN_STEP,f32(i64(p.z/render.ORIGIN_STEP))*render.ORIGIN_STEP}
    }
    at:=-1
    if block^>0 && n<=d.blocks[block^-1].capacity {at=int(block^-1)}
    if at<0 {
        for b,i in d.blocks {
            if !b.used && b.capacity>=n && b.capacity<=2*n {at=i;break}
        }
        if at<0 {
            first:=len(d.instances)
            if resize(&d.instances,first+int(n))!=nil {return false}
            if _,error:=append(&d.blocks,Impostor_Block{first=u32(first),capacity=n});error!=nil {
                base.truncate(&d.instances,first)
                return false
            }
            at=len(d.blocks)-1
        }
        d.blocks[at].used,d.blocks[at].count=true,0
        impostors_free(d,block)
    }
    append(&d.writes,[2]u32{d.blocks[at].first,max(n,d.blocks[at].count)})
    b:=&d.blocks[at]
    for g,k in given {
        d.instances[b.first+u32(k)]=g
        d.instances[b.first+u32(k)].position=g.position-d.anchor
    }
    for k in n..<b.count {d.instances[b.first+k].row=IMPOSTOR_NONE}
    d.count+=int(n)-int(b.count)
    b.count=n
    block^=u32(at+1)
    return true
}

// Lets go of the block of a cell: what it held is drawn no more, and the
// free blocks at the end give their room back. Without memory to list what
// the buffer is to take, it takes all of it again.
impostors_free :: proc(d:^Impostor_Draw,block:^u32) {
    if block^==0 {return}
    b:=&d.blocks[block^-1]
    block^=0
    for k in 0..<b.count {d.instances[b.first+k].row=IMPOSTOR_NONE}
    if b.count>0 {
        if _,error:=append(&d.writes,[2]u32{b.first,b.count});error!=nil {d.whole=true}
    }
    d.count-=int(b.count)
    b.count,b.used=0,false
    for len(d.blocks)>0 && !d.blocks[len(d.blocks)-1].used {
        last:=pop(&d.blocks)
        base.truncate(&d.instances,int(last.first))
    }
}

// The row of a look of a Foliage in a density band: its frames and the
// distances that fade them in and out, scaled as the meshes are
// (Foliage_Resident.detail), those of its mesh by the band (band_scale).
// Zero, and never drawn, for a look without them.
impostor_row :: proc(resident:^Foliage_Resident,t:^Look,key:Kind_Key,band:u8) -> (row:Impostor_Row) {
    if !type_far(t^) {return}
    kind:=kind_find(resident,key)
    if !kind_ready(kind) {return}
    distance:=resident.detail[1]
    fade,cull:=mesh_distances(t^,true)
    scale:=distance*band_scale(band)
    row.sphere=kind.sphere
    row.low={kind.low.x,kind.low.y,kind.low.z,fade*scale}
    row.high={kind.high.x,kind.high.y,kind.high.z,cull*scale}
    row.frames={render.texture_index(kind.color),render.texture_index(kind.normal),render.texture_index(kind.surface),IMPOSTOR_GRID | key.frame<<16}
    row.far={fade_start(t.fade_distance,t.cull_distance)*distance,t.cull_distance*distance,sway_amount(t^),0}
    row.transmission={kind.transmission.x,kind.transmission.y,kind.transmission.z,0}
    return
}

// The rows of the looks of every Foliage, DENSITY_BANDS of each, those of
// each Foliage from the base of its slot.
impostor_rows_build :: proc(resident:^Foliage_Resident) {
    d:=&resident.impostors
    clear(&d.rows);clear(&d.bases)
    for &owner in resident.owners {
        if int(owner.slot)>=len(d.bases) && resize(&d.bases,int(owner.slot)+1)!=nil {return}
        d.bases[owner.slot]=u32(len(d.rows))
        for &t,i in owner.looks {
            for band in 0..<u8(DENSITY_BANDS) {append(&d.rows,impostor_row(resident,&t,i<len(owner.kinds)?owner.kinds[i]:{},band))}
        }
    }
}

// The impostors of the world in each view: what changed
// goes to the buffer, and a quad of each in the band of its layer that the
// view sees, in two phases as the scene is drawn: a dispatch keeps those the
// depth pyramids of the view do not hide and one draw makes them, the
// pyramid takes them, and a second dispatch and draw those of the first
// that only the pyramid of the frame before hid (foliage_impostor_cull.comp).
@(private)
foliage_impostors_record :: proc(pass:^render.Pass,user:rawptr) {
    resident:=cast(^Foliage_Resident)user
    d:=&resident.impostors
    if pass.world!=render.world_key(resident.world) || d.count==0 || len(d.rows)==0 || len(d.bases)==0 {return}
    draw:=render.pass_opaque_pipeline(pass,"foliage_impostor","foliage impostors")
    cull:=render.pass_stage_pipeline(pass,{stage=.Simulate,shader="foliage_impostor_cull",name="foliage impostor cull"})
    if draw==0 || cull==0 {return}
    held:=u64(len(d.instances))
    slots:=d.capacity/size_of(Impostor_Instance)
    if slots<held || slots>4*held && slots>IMPOSTOR_SLOTS_MIN {
        slots=IMPOSTOR_SLOTS_MIN
        for slots<held {slots*=2}
        d.capacity=slots*size_of(Impostor_Instance)
    }
    instances:=render.Buffer_Desc{name=IMPOSTOR_BUFFER,size=d.capacity}
    visible:=render.Buffer_Desc{name=IMPOSTOR_VISIBLE,size=slots*4}
    args:=render.Buffer_Desc{name=IMPOSTOR_DRAW,size=32}
    waiting:=render.Buffer_Desc{name=IMPOSTOR_WAITING,size=16+slots*4}
    ok,made:=render.pass_buffer(pass,0,instances)
    if !ok {return}
    d.whole||=made
    if d.whole {
        // All of them, which what was listed is part of; nothing is drawn until they fit in the memory of a frame.
        clear(&d.writes)
        if !render.pass_buffer_write(pass,instances,0,&d.instances[0],int(held)*size_of(Impostor_Instance)) {return}
        d.whole=false
    }
    // What does not fit in the memory of the frame waits for the next one.
    kept:=0
    for w in d.writes {
        if u64(w[0])>=held {continue}
        count:=min(w[1],u32(held)-w[0])
        if count==0 {continue}
        if render.pass_buffer_write(pass,instances,u64(w[0])*size_of(Impostor_Instance),&d.instances[w[0]],int(count)*size_of(Impostor_Instance)) {continue}
        d.writes[kept]=w
        kept+=1
    }
    base.truncate(&d.writes,kept)
    // Two draws of 6 vertices, and none waiting: a dispatch of no groups.
    start:=[8]u32{6,0,0,0,6,0,0,0}
    none:=[4]u32{0,1,1,0}
    seen,_:=render.pass_buffer(pass,1,visible)
    counted,_:=render.pass_buffer(pass,2,args)
    waits,_:=render.pass_buffer(pass,7,waiting)
    if !seen || !counted || !waits || !render.pass_buffer_write(pass,args,0,&start,size_of(start)) || !render.pass_buffer_write(pass,waiting,0,&none,size_of(none)) {return}
    rows,uploaded:=render.pass_rows_upload(pass,raw_data(d.rows),len(d.rows)*size_of(Impostor_Row))
    bases,based:=render.pass_rows_upload(pass,raw_data(d.bases),len(d.bases)*size_of(u32))
    if !uploaded || !based {return}
    anchor:=render.origin_point(d.anchor,pass.origin)
    v:=Impostor_View{cull=cull,draw=draw,instances=instances,visible=visible,args=args,waiting=waiting,rows=rows,bases=bases}
    v.params.anchor,v.params.count.x={anchor.x,anchor.y,anchor.z,0},u32(held)
    // What waits is tested against the pyramid with the first ones in it,
    // which the frame after tests against too.
    waited:=impostors_phase(pass,&v,false)
    if render.pass_depth_pyramid_build(pass) && waited {impostors_phase(pass,&v,true)}
}

// What a view culls and draws its impostors with.
@(private)
Impostor_View :: struct {
    cull,draw:render.Pipeline,
    instances,visible,args,waiting:render.Buffer_Desc,
    rows,bases:render.Pass_Rows,
    params:struct {anchor:[4]f32,count:[4]u32}, // foliage_impostor.slang Impostor_Params
}

// A phase of the cull of the impostors of a view and its draw: the first, or
// the late one of those it left waiting. waited: the first tested the
// pyramid of the frame before, and those it hid wait for the late one.
@(private)
impostors_phase :: proc(pass:^render.Pass,v:^Impostor_View,late:bool) -> (waited:bool) {
    render.pass_pipeline(pass,v.cull)
    render.pass_buffer(pass,0,v.instances)
    render.pass_buffer(pass,1,v.visible)
    render.pass_buffer(pass,2,v.args)
    render.pass_buffer(pass,7,v.waiting)
    render.pass_rows(pass,3,v.rows)
    render.pass_rows(pass,4,v.bases)
    levels,now:=render.pass_depth_pyramid(pass,5)
    levels_before,before:=render.pass_depth_pyramid(pass,6,previous=true)
    v.params.count[1],v.params.count[2],v.params.count[3]=late?1:0,max(levels,levels_before),(now?1:0)|(before?2:0)
    if !render.pass_params(pass,&v.params,size_of(v.params)) {return}
    if late {render.pass_dispatch_indirect(pass,v.waiting,0)} else {render.pass_dispatch(pass,(v.params.count.x+63)/64)}
    if !render.pass_opaque_begin(pass,late?"foliage impostors late":"foliage impostors") {return false}
    render.pass_pipeline(pass,v.draw)
    render.pass_buffer(pass,0,v.instances)
    render.pass_buffer(pass,1,v.visible)
    render.pass_rows(pass,3,v.rows)
    render.pass_rows(pass,4,v.bases)
    if render.pass_params(pass,&v.params,size_of(v.params)) {render.pass_draw_indirect(pass,v.args,late?16:0)}
    render.pass_end(pass)
    return before && !late
}

// Past CELL_CROWN_REACH times the reach of the meshes of its layers, a cell
// gives rays one crown for all the instances of its layers that rays meet far
// in place of a crown each: one entry of the structure of rays a cell, and
// a BLAS of the cell, coarse and opaque, made as the crown of a layer is
// (crown_build) of the crowns of its instances, in the space of its
// Foliage. Impostors still draw each instance.
CELL_CROWN_REACH :: f32(4)

// The crown of a cell, into out: of the crowns of the instances placed (in
// the space of their Foliage), each from the triangles of the crown of its
// layer, crowns[p.layer] (there: the index of its look); a layer without them
// gives none. False when there is nothing to cover.
cell_crown_build :: proc(placed:[]pcg.Placed,crowns:[]Crown_Triangles,out:^geom.Mesh_Buffer) -> bool {
    g:=CROWN_GRID_EMPTY
    if _,_,fits:=cell_crown_add(&g,placed,crowns,max(int));!fits || !crown_voxels(&g) {return false}
    if _,_,fits:=cell_crown_add(&g,placed,crowns,max(int));!fits {return false}
    built,_:=crown_surface(&g,out)
    return built
}

// Adds the crowns of the first of the instances placed to the grid of the
// crown of their cell, their boxes while it has no voxels and their areas
// once it does, until they come to `room` vertices: how many instances, and
// their vertices. One goes whatever the room. `fits` is false without
// memory for the vertices of one, which is not added.
cell_crown_add :: proc(g:^Crown_Grid,placed:[]pcg.Placed,crowns:[]Crown_Triangles,room:int) -> (added,vertices:int,fits:bool) {
    positions:=make([dynamic][3]f32,context.temp_allocator)
    for p in placed {
        if added>0 && vertices>=room {break}
        if int(p.layer)>=len(crowns) || len(crowns[p.layer].indices)==0 {added+=1;continue}
        c:=crowns[p.layer]
        if resize(&positions,len(c.positions))!=nil {return}
        added+=1
        for v,i in c.positions {positions[i]=p.position+mm.quat_rotate(p.rotation,v*p.scale)}
        vertices+=len(positions)
        if g.cell==0 {crown_bounds(g,positions[:],c.indices)} else {crown_area(g,positions[:],c.indices)}
    }
    return added,vertices,true
}

// The triangles of the crown of a layer, as its far form keeps them.
Crown_Triangles :: struct {
    positions:[][3]f32,
    indices:[]u32,
}

// What rays meet of the crown of a layer: it casts shadows if the layer does,
// and reflections and indirect light see it, in the mean color of its
// frames, if they see the layer.
crown_flags :: proc "contextless" (t:^Look) -> (flags:render.Batch_Flags) {
    flags={.Rays_Only}
    if t.casts_shadow {flags+={.Casts_Shadow}}
    if t.ray_visible {flags+={.Ray_Visible}}
    return
}

// How far a foliage crown still casts shadows: past it, distant crowns are
// too small in the farthest sun cascades to repay shadow list building.
CROWN_SHADOW_DISTANCE :: f32(200)

// Where the crown of a layer starts to fade out of the maps of the sun and
// where it is gone: its own cull distance scaled by detail, capped at
// CROWN_SHADOW_DISTANCE so unbounded layers stay out of the farthest sun
// cascades. Whole up to the start: a fade from the eye on thins every crown.
crown_distances :: proc "contextless" (t:^Look,distance_scale:f32) -> (fade,cull:f32) {
    cull=CROWN_SHADOW_DISTANCE
    if scaled:=t.cull_distance*distance_scale;t.cull_distance>0 && scaled>0 {cull=min(scaled,cull)}
    return fade_start(0,cull),cull
}
