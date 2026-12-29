package fog

import "core:math"
import "core:math/linalg"
import "core:slice"
import "mirai:core"
import scene "mirai:engine/scene"
import volume "mirai:engine/volume"
import render "mirai:engine/render"
import "mirai:host"
import mm "mirai:std/math"

// Volumetric fog: a medium where the Volume of its entity says, any shape
// with a border, that dims what is behind it and shows
// the light that crosses it, with the shafts that what stands in the way of
// the sun and the lights cuts in it. The haze over the whole world is the air
// of the sky (render.Air, its Mie), not a fog: a Fog_Volume without a bounded
// Volume is a problem and fills nothing. Each view lights a
// grid of cells along its frustum (froxels, render.media_grid), keeps their
// light over frames and lays it over the lit opaque scene; with glass in
// view, what lies behind its nearest layer before the glass and what lies in
// front over it. Past the grid the same media go on to the depth of each
// pixel and to the sky, in closed form, lit by the light around and by the
// sun that reaches them through the scene, which cells past the grid keep as
// the grid keeps its light. What it integrates is the media of the view
// (render.Render_Resource.Media): what is blended later, forward blends and particles, goes behind
// the same fog. Its cost follows the cells of the grid, whose size the
// Volumetric fog setting of the graphics gives in pixels of the render
// resolution, not how many lights there are.
// Other plugins add media of their own to a frame (Fog_Media): the water
// under a surface and the dry volumes that take it out. What of the sun reaches
// a point of a medium through them is what the bodies of media of the frame
// let through (render.frame_media), as for every surface.

CAPACITY :: 64 // volumes a view takes of those of the frame (fog_take)

@(component,description="A medium that dims what is behind it and shows the light that crosses it, with the shafts of the sun and the lights. Fills the Volume of its entity, any shape with a border, over what is below it or added to it, and can dim the sun and the light around in it, as in a cave. The haze of the whole world is the Mie of the air of the Sky.")
Fog_Volume :: struct {
    density:f32 `mirai:"min=0,unit=1/m"`,        // of the light that crosses a metre of it, about the share it stops
    color:[3]f32 `mirai:"color"`,                // of what it stops, the share it scatters; it absorbs the rest
    glow:[3]f32 `mirai:"min=0,unit=nit"`,        // the light it gives off on its own: where it is thick it shows this luminance, besides the light it scatters
    anisotropy:f32 `mirai:"min=-0.95,max=0.95"`, // above 0 it scatters forward, and a shaft glows more seen towards its light; below 0, back
    falloff:f32 `mirai:"min=0,unit=1/m"`,        // it thins with the height over the bottom of its Volume, where it has its density: by e every 1/falloff metres; none in a Plane, which has no bottom
    variable:bool,                               // its density varies from place to place, in wisps and banks that drift and change by themselves; density is their mean. A wisp_size or a drift of its own says so too (fog_wisps)
    wisp_size:f32 `mirai:"min=0,unit=m"`,        // about how big its largest wisps are; 0: none, unless it is variable
    drift:[3]f32 `mirai:"unit=m/s"`,             // how fast its wisps move, and where to
    start_distance:f32 `mirai:"min=0,unit=m"`,   // from the eye: nearer than this it holds no medium, so what lies near the camera is clear
    sun_scale:f32 `mirai:"min=0,max=4"`,         // what the light of the sun is times where media scatter it in this volume, water and its caustics too: 0 in a cave no shaft reaches; an Add zone dims it over what is below
    ambient_scale:f32 `mirai:"min=0"`,           // the same of the light around, of the sky and the probes; the lights and the glow stay
    zone:volume.Zone,
}

FOG_VOLUME_DEFAULT :: Fog_Volume{density=0.05,color={1,1,1},anisotropy=0.5,wisp_size=1.5,drift={0.5,0.05,0.2},sun_scale=1,ambient_scale=1,zone=volume.ZONE_DEFAULT}

// How big the largest wisps of a fog are, m; 0: its density is even. It varies when it is variable, or once
// its wisps have another size or drift than those a fog starts with.
fog_wisps :: proc "contextless" (fog:Fog_Volume) -> f32 {
    given:=fog.wisp_size>0 && (fog.wisp_size!=FOG_VOLUME_DEFAULT.wisp_size || fog.drift!={} && fog.drift!=FOG_VOLUME_DEFAULT.drift)
    if !fog.variable && !given {return 0}
    return fog.wisp_size>0?max(fog.wisp_size,WISP_SIZE_MIN):FOG_VOLUME_DEFAULT.wisp_size
}
@(private) WISP_SIZE_MIN :: f32(0.1)

// The wisps of a variable volume are WISP_OCTAVES layers of noise, each
// smaller than the one before (fog.slang FOG_WISP_SIZES). Each moves with
// the drift times its share in WISP_DRIFT and on its own by WISP_CHANGE wisp
// sizes a second: the layers slide over each other and the wisps change
// shape as they go, with no wind.
WISP_OCTAVES :: 3
@(private) WISP_SIZES :: [WISP_OCTAVES]f32{1,0.47,0.22}
@(private) WISP_DRIFT :: [WISP_OCTAVES]f32{1,1.2,1.45}
@(private) WISP_CHANGE :: [WISP_OCTAVES][3]f32{{0,0.015,0.01},{0.04,-0.02,-0.03},{-0.05,0.03,0.06}}

// fog.slang Fog_Volume.
@(private)
Gpu_Volume :: struct {
    volume:volume.Gpu_Volume,
    medium:[4]f32, // rgb what it scatters in a metre, a what it stops; of a variable one, the mean
    params:[4]f32, // x 1 over its wisp size (0: it does not vary), y anisotropy, z falloff, w the height of its base, of a dry one where its air starts
    carve:[4]f32,  // x priority, y CARVE_* bits, z the most of shade.rgb (over 0: its glass takes each colour by shade), w 0
    glow:[4]f32,   // rgb the luminance it gives off where it is thick, nits: for each metre of what it stops; w 0
    shade:[4]f32,  // rgb 1/m its glass takes of each colour of the light that crosses it on its way to the eye; w 0
    start:[4]f32,  // x metres from the eye where its medium begins (Fog_Volume.start_distance); y and z what the light of the sun and the light around are times in it; w 0
    cells:[WISP_OCTAVES][4]i32,  // xyz the cell of each layer of wisps, or the grid of a field (field_gpu)
    within:[WISP_OCTAVES][4]f32, // xyz where in that cell, or the corner and size of the cells of the field
}

// fog.slang FOG_CARVE_*.
@(private) CARVE_DRY :: 1
@(private) CARVE_CARVED :: 2
@(private) CARVE_SUN_ONLY :: 4
@(private) CARVE_GLASS :: 8

// A volume of the frame, in the world.
@(private)
Placed :: struct {
    gpu:Gpu_Volume,
    drift:[3]f32,   // of the wisps of a variable one, m/s
    priority:i32,   // of its zone, for a view without room for all
    bounds:mm.Aabb, // without end where it has none
    outline:i32,    // of an Outline, its points in Fog_Gpu.outlines
}

// Some of the volumes of a view: a bit for each (fog.slang fog_set_has).
@(private) Volume_Set :: [2]u32
#assert(CAPACITY==32*len(Volume_Set))
@(private)
set_add :: proc "contextless" (set:^Volume_Set,i:int) {set[i>>5]|=1<<u32(i&31)}

// The volumes of the frame a view takes, in the order they apply: of those
// its frustum meets (without one, of all), the media of the plugins, the
// last `media` of them, then the highest priorities and, of equal ones, the
// nearest to the eye. frustum and eye: relative to origin.
@(private)
fog_take :: proc "contextless" (volumes:[]Placed,media:int,frustum:^mm.Frustum,eye,origin:[3]f32,out:^[CAPACITY]i32) -> int {
    Rank :: struct {media:bool,priority:i32,distance:f32,at:i32}
    before :: proc "contextless" (a,b:Rank) -> bool {
        if a.media!=b.media {return a.media}
        if a.priority!=b.priority {return a.priority>b.priority}
        if a.distance!=b.distance {return a.distance<b.distance}
        return a.at>b.at
    }
    ranks:[CAPACITY]Rank
    count:=0
    for &v,i in volumes {
        box:=mm.Aabb{v.bounds.min-origin,v.bounds.max-origin}
        if frustum!=nil && !mm.frustum_overlaps_aabb(frustum^,box) {continue}
        outside:=linalg.max(linalg.max(box.min-eye,eye-box.max),[3]f32{})
        rank:=Rank{i>=len(volumes)-media,v.priority,linalg.length(outside),i32(i)}
        at:=count
        if count<CAPACITY {count+=1} else if !before(rank,ranks[CAPACITY-1]) {continue} else {at-=1}
        for at>0 && before(rank,ranks[at-1]) {
            ranks[at]=ranks[at-1]
            at-=1
        }
        ranks[at]=rank
    }
    for rank,i in ranks[:count] {
        at:=i
        for at>0 && out[at-1]>rank.at {
            out[at]=out[at-1]
            at-=1
        }
        out[at]=rank.at
    }
    return count
}

// The volumes a view takes for its shaders, whose places are relative to the
// origin the renderer draws from: built in the world, they move by it. The
// layers of the wisps of each, where they are at the time of the frame; and
// what the constants of the view say of them. clear: metres from the eye of
// the view the media with glass are clear to it.
@(private)
volumes_relative :: proc "contextless" (state:^Fog_Gpu,taken:[]i32,origin:[3]f32,params:^Gpu_Params,clear:f32=0) -> (volumes:[CAPACITY]Gpu_Volume) {
    params.grid.w=u32(len(taken))
    for at,i in taken {
        p:=&state.volumes[at]
        v:=p.gpu
        if v.volume.kind.x==u32(volume.Volume_Shape.Outline) {volume.gpu_volume_move(&v.volume,&state.outlines[p.outline],&params.outlines)}
        v.volume=volume.gpu_volume_relative(v.volume,origin)
        v.params.w=render.origin_point({0,v.params.w,0},origin).y
        if v.params.x>0 {
            for k in 0..<WISP_OCTAVES {
                v.cells[k],v.within[k]=wisp_lattice(p.drift,1/f64(v.params.x),k,origin,state.time)
            }
        }
        bits:=u32(v.carve.y)
        if bits&CARVE_DRY!=0 {set_add(&params.dry,i)}
        if bits&CARVE_GLASS!=0 {
            set_add(&params.glass,i)
            v.start.x=min(v.start.x,clear)
        }
        if v.start.yz!={1,1} {params.dims=1}
        volumes[i]=v
    }
    return
}
#assert(size_of(Gpu_Volume)==272)

// Where layer k of the wisps of a volume is at the origin of the render at a
// time, in cells of the layer: a place of the world p is in the layer at
// (p - its motion * time) / its cell. In f64 and apart from the whole cells,
// what a float would lose far from the centre of the world or after hours
// stays.
@(private)
wisp_lattice :: proc "contextless" (drift:[3]f32,wisp_size:f64,k:int,origin:[3]f32,time:f64) -> (cell:[4]i32,within:[4]f32) {
    sizes,shares,changes:=WISP_SIZES,WISP_DRIFT,WISP_CHANGE
    size:=wisp_size*f64(sizes[k])
    for axis in 0..<3 {
        motion:=f64(drift[axis])*f64(shares[k])+f64(changes[k][axis])*wisp_size
        at:=(f64(origin[axis])-motion*time)/size
        whole:=math.floor(at)
        cell[axis]=i32(i64(whole))
        within[axis]=f32(at-whole)
    }
    return
}

// A medium another plugin adds to a frame, before fog_render: what a shape
// fills of a box of the world, which adds to the volumes of the world. A dry
// one holds no medium: it takes out of itself the media that carve and have a
// lower priority.
Medium :: struct {
    box:mm.Transform,         // the box, whose sides are its scale
    shape:render.Media_Shape, // no Plane
    density:f32,       // 1/m, of the light that crosses a metre of it, about the share it stops
    color:[3]f32,      // of what it stops, the share it scatters; it absorbs the rest
    anisotropy:f32,
    priority:i32,
    dry:bool,
    air_floor:Maybe(f32), // of a dry one: the height its air starts at, under which water came back into it; nil: all of it is air
    carved:bool,       // dry ones of higher priority take it out
    sun_only:bool,     // the sun alone lights it, in shafts: the light around it is drawn by the plugin that adds it
    glass:bool,        // the glass of its surface takes what it stops of the view: it adds its light, dimmed on its way to the eye in it, and dims nothing behind it; the zones of the water of the frame (render.Media_Zone) change it where they are
    shade:[3]f32,      // with glass: 1/m that glass takes of each colour of the light that crosses it on its way to the eye
    start_distance:f32, // m from the eye, as Fog_Volume.start_distance; with glass, no farther than its surface is clear to the eye of each view (render.frame_eye_medium)
}

// fog.slang Fog_Params.
@(private)
Gpu_Params :: struct {
    grid:[4]u32, // columns, rows, slices, volumes
    kept:u32,    // the light of the frame before is there
    distance:f32,
    scale:f32,
    far:u32,     // slices past the grid
    reach:f32,   // metres along the view where the last of them begins
    side:u32,    // render.Glass_Side of the nearest layer of glass, where fog_apply lays the fog
    dims:u32,    // 1 when some volume scales the sun or the light around
    pad0:u32,
    dry:Volume_Set,
    glass:Volume_Set,  // those whose surface absorbs the background
    fields:Volume_Set, // those of a field
    pad1:[2]u32,
    outlines:volume.Gpu_Outlines, // of the volumes
}
#assert(size_of(Gpu_Params)==80+size_of(volume.Gpu_Outlines))

// What the passes of each view draw the fog of the frame with. The volumes are
// all of the frame, in the order they apply: each view takes the CAPACITY it
// sees best. Their room grows with the world and stays.
@(storage,life="host")
Fog_Gpu :: struct {
    pipelines:[Fog_Pipeline]render.Pipeline,
    volumes:[dynamic]Placed,
    media:int,  // of them, the last ones: those the plugins add
    outlines:[dynamic]volume.Gpu_Outlines, // of the volumes that are Outlines, one each
    order:[dynamic]Ordered,                // of the rows of the world, while they are gathered
    time:f64,   // seconds of the world the frame shows
    textures:[Fog_Texture]render.Render_Resource, // of this frame (render.resource_declare)
}

fog_gpu_free :: proc(state:^Fog_Gpu) {
    delete(state.volumes)
    delete(state.outlines)
    delete(state.order)
    state.volumes,state.outlines,state.order=nil,nil,nil
}

@(private)
fog_clear :: proc(state:^Fog_Gpu) {
    clear(&state.volumes)
    clear(&state.outlines)
    clear(&state.order)
    state.media=0
}

@(private)
Ordered :: struct {using hit:volume.Hit,entity:core.Entity}

// The textures the fog keeps in each view besides the media of the view:
// the farthest depth of each column and of those around it, the light of
// the cells, their medium, the word of each block of them (BLOCK_*) and the
// lists of those to light (LISTS), the noise of the wisps, the rays at a
// cell for each 2 x 2 x 1 of them, of the lights with shadows and of the
// sun, and the light around at the corners of each 2 x 2 x 1.
@(private)
Fog_Texture :: enum u8 {Far, Reach, Light, Medium, Blocks, Noise, Rays, Sun_Rays, Around}

@(private)
FOG_TEXTURE_NAMES :: [Fog_Texture]string{.Far="fog far",.Reach="fog reach",.Light="fog light",.Medium="fog medium",.Blocks="fog blocks",.Noise="fog noise",.Rays="fog rays",.Sun_Rays="fog sun rays",.Around="fog around"}

// The passes of each view: the farthest depth of each column and of those
// around it; then the passes of the cells, which give each block of cells
// only what it needs (fog_lit.slang): the noise of the wisps the first time,
// the medium of the cells and the words of their blocks, the blocks the eye
// sees through what lies before them, the rays at a cell for each 2 x 2 x 1,
// the sun past the grid, the light of the blocks no light with shadows
// reaches and of those one does; then integrating them along each column and
// laying them over the image.
@(private)
Fog_Pipeline :: enum u8 {Far, Reach, Noise, Medium, Blocks, Rays, Around, Far_Light, Lit, Lit_Cut, Integrate, Apply}

@(private)
FOG_PIPELINE_SHADERS :: [Fog_Pipeline]string{
    .Far="fog_far",.Reach="fog_reach",.Noise="fog_noise",.Medium="fog_medium",.Blocks="fog_blocks",
    .Rays="fog_rays",.Around="fog_around",.Far_Light="fog_far_light",.Lit="fog_lit",.Lit_Cut="fog_lit_cut",.Integrate="fog_integrate",.Apply="fog_apply",
}
@(private)
FOG_PIPELINE_NAMES :: [Fog_Pipeline]string{
    .Far="fog far",.Reach="fog reach",.Noise="fog noise",.Medium="fog medium",.Blocks="fog blocks",
    .Rays="fog rays",.Around="fog around",.Far_Light="fog far light",.Lit="fog lit",.Lit_Cut="fog lit cut",.Integrate="fog integrate",.Apply="fog apply",
}

// The cells of a block of the passes of the cells, along each axis
// (fog_cells.slang FOG_BLOCK).
@(private) BLOCK :: 4
// The columns of blocks a group of fog_blocks takes, along each axis (fog_blocks.comp FOG_SEEN_BLOCKS).
@(private) SEEN_BLOCKS :: 2
// A side of the noise of the wisps, texels (fog.slang FOG_NOISE_SIDE).
@(private) NOISE_SIDE :: 66

// The lists of blocks fog_lit_cut and fog_lit light (fog_cells.slang
// FOG_LIST_*), which fog_blocks fills in the blocks texture past the words
// of the slices beyond the grid, a list as many blocks as the grid has.
@(private) LISTS :: 2
// After them, the volumes that reach each block, half of a Volume_Set in each
// (fog_cells.slang fog_mask_at).
@(private) MASKS :: len(Volume_Set)

// fog_cells.slang FOG_DISPATCH_*: the groups of the dispatches of the lists,
// which fog_blocks counts up from these, and how many blocks each holds. One
// buffer of the world: each view fills and reads it in turn.
@(private)
Gpu_Dispatch :: struct {
    groups:[LISTS][3]u32,
    counts:[LISTS]u32,
}
@(private) DISPATCH_EMPTY :: Gpu_Dispatch{groups={{0,0,1},{0,0,1}}}
@(private) DISPATCH :: render.Buffer_Desc{name="fog dispatch",size=size_of(Gpu_Dispatch)}
#assert(offset_of(Gpu_Dispatch,counts)==6*size_of(u32)) // FOG_DISPATCH_COUNT

// The media other plugins add to the frame.
@(storage,queue)
Fog_Media :: struct {
    queue:core.Queue(Medium),
}

medium_add :: proc(media:^Fog_Media,medium:Medium) {core.push(&media.queue,medium)}

// The volumes of the world and, over them, the media of the frame into the frame; none with the fog of the
// graphics settings off.
@(step="render",loops="game editor",after="render_sync")
fog_render :: proc(
    state:^Fog_Gpu,volumes:^core.Table(Fog_Volume,.Read),places:^core.Table(volume.Volume,.Read),media:^Fog_Media,worlds:^core.Table(core.World_Transform,.Read),
    hidden:^core.Table(render.Hidden,.Read),parents:^core.Table(core.Parent,.Read),sections:^core.Table(scene.Scene_Reference,.Read),splines:^core.Table(volume.Spline,.Read),graphics:render.Graphics_Settings,app:^host.App,problems:^core.Problems,
    time:core.Time,frame:core.Frame_Time,
) {
    added:=core.take(&media.queue)
    if app.renderer==nil || !graphics.fog || core.count(volumes)==0 && len(added)==0 {
        fog_clear(state)
        return
    }
    fog_gather(state,volumes,{places,worlds,parents,sections,splines},hidden,added,problems,time,frame)
    fog_submit(state,app)
}

// The volumes of the world, in the order they apply, and over them the media of the plugins into the frame.
@(private)
fog_gather :: proc(
    state:^Fog_Gpu,volumes:^core.Table(Fog_Volume,.Read),zones:volume.Where,hidden:^core.Table(render.Hidden,.Read),added:[]Medium,problems:^core.Problems,
    time:core.Time,frame:core.Frame_Time,
) {
    places,worlds,parents:=zones.volumes,zones.worlds,zones.parents
    fog_clear(state)
    if reserve(&state.order,core.count(volumes))!=nil || reserve(&state.volumes,core.count(volumes)+len(added))!=nil {
        core.report(problems,core.NONE,"fog.memory","No memory for the %d volumes of fog of the frame: none is drawn; free memory",core.count(volumes)+len(added))
        return
    }
    for row in 0..<core.count(volumes) {
        e:=core.entity_at(volumes,row)
        fog:=core.at(volumes,row)
        // A clear Replace volume removes the lower-priority fog behind it, and one that only dims the light holds none.
        if !(fog.density>=0) || fog.density==0 && fog.zone.mode==.Add && fog.sun_scale==1 && fog.ambient_scale==1 || render.is_hidden(hidden,parents,e) {continue}
        if place,at,outline,ok:=volume.placed(zones,e);ok {append(&state.order,Ordered{volume.hit_of(row,place,at,outline,fog.zone,1),e})}
    }
    // The order they apply where they meet (volume.hit_below), the same in every frame.
    slice.sort_by(state.order[:],proc(a,b:Ordered) -> bool {
        if volume.hit_below(a.hit,b.hit) {return true}
        return !volume.hit_below(b.hit,a.hit) && a.entity<b.entity
    })
    for entry in state.order {
        e:=entry.entity
        fog:=core.at(volumes,int(entry.row))
        place,at,outline,_:=volume.placed(zones,e)
        if place.shape==.Unbounded {
            core.report(problems,e,"fog.volume","its Fog_Volume fills nothing: a fog fills a Volume of shape Box, Sphere, Capsule, Cylinder, Plane or Outline; give its entity one, or for a haze over the whole world raise the mie of the air of the Sky")
            continue
        }
        if own,has:=core.get(places,e);time.playing && has && own.shape!=.Unbounded {
            if world,posed:=core.get(worlds,e);posed {at=render.drawn_transform(world,frame)}
        }
        if !volume_gpu(state,fog,place,at,outline) {
            core.report(problems,e,"fog.volume","its Fog_Volume fills nothing: the shaders do not weigh a Volume of shape %v as it is; give its entity one of shape Box, Sphere, Capsule, Cylinder or Plane, or an Outline of up to %d points",place.shape,volume.VOLUME_OUTLINE_POINTS)
        }
    }
    for medium in added {if medium_gpu(state,medium) {state.media+=1}}
}

// A volume of the world placed at a pose into the frame; false for one the shaders do not weigh.
@(private)
volume_gpu :: proc(state:^Fog_Gpu,fog:Fog_Volume,place:volume.Volume,at:mm.Transform,outline:[]mm.Path_Point) -> bool {
    color:=linalg.clamp(fog.color,0,1)
    wisps:=fog_wisps(fog)
    points:volume.Gpu_Outlines
    entry:=Placed{drift=fog.drift,priority=fog.zone.priority,bounds=volume.bounds(place,at,outline),outline=i32(len(state.outlines))}
    entry.gpu={
        volume=volume.gpu_volume(place,at,fog.zone,outline,&points),
        medium={color.r*fog.density,color.g*fog.density,color.b*fog.density,fog.density},
        params={wisps>0?1/wisps:0,clamp(fog.anisotropy,-0.95,0.95),max(fog.falloff,0),at.position.y},
        glow={max(fog.glow.r,0),max(fog.glow.g,0),max(fog.glow.b,0),0},
        start={max(fog.start_distance,0),clamp(fog.sun_scale,0,4),max(fog.ambient_scale,0),0},
    }
    if entry.gpu.volume.kind.x>=volume.VOLUME_NONE {return false}
    // The base is the lowest point of a volume that has one.
    if place.shape!=.Plane && place.shape!=.Unbounded {entry.gpu.params.w=entry.bounds.min.y}
    if place.shape==.Outline {if _,err:=append(&state.outlines,points);err!=nil {return true}}
    append(&state.volumes,entry)
    return true
}

// The volumes of the state into the frame, at the time of the world it shows;
// none when no volume stops light: dry boxes and empty media leave the image
// as it is, and a glow is given for what a medium stops.
@(private)
fog_submit :: proc(state:^Fog_Gpu,app:^host.App) {
    stops:=false
    for &v in state.volumes {stops||=v.gpu.medium.a>0}
    if !stops {return}
    state.time=f64(app.time)
    // 0 while the shaders in use have no fog: a generation made without the plugin.
    shaders,names:=FOG_PIPELINE_SHADERS,FOG_PIPELINE_NAMES
    for &pipeline,at in state.pipelines {
        pipeline=render.stage_pipeline(app.renderer,{stage=.Lit,shader=shaders[at],name=names[at]})
        if pipeline==0 {return}
    }
    textures:=FOG_TEXTURE_NAMES
    for &texture,at in state.textures {
        texture=render.resource_declare(app.renderer,textures[at])
        if texture==.None {return}
    }
    t:=&state.textures
    uses:=[?]render.Render_Use{
        {resource=.Image,access=.Write},{resource=.Opaque_Depth},{resource=.Water_Depth},{resource=.Shadow_Atlas},{resource=.Media,access=.Write},
        {resource=.Reactive,access=.Write},{resource=.Ray_Scene},
        {resource=t[.Far],access=.Write},{resource=t[.Far],previous=true},{resource=t[.Reach],access=.Write},
        {resource=t[.Light],access=.Write},{resource=t[.Light],previous=true},{resource=t[.Medium],access=.Write},
        {resource=t[.Blocks],access=.Write},{resource=t[.Noise],access=.Write},{resource=t[.Rays],access=.Write},{resource=t[.Rays],previous=true},
        {resource=t[.Sun_Rays],access=.Write},{resource=t[.Sun_Rays],previous=true},{resource=t[.Around],access=.Write},
    }
    render.frame_node(app.renderer,{stage=.Lit,name="fog",uses=uses[:],record=fog_record,user=state,visibility=fog_visibility})
}

// Distance to the inside of a convex volume in metres. An outline can have
// holes anywhere in its box, so it cannot certify a path through the fog.
@(private)
fog_clearance :: proc "contextless" (g:^volume.Gpu_Volume,eye:[3]f32) -> f32 {
    if g.kind.x==u32(volume.Volume_Shape.Outline) {return 0}
    return volume.gpu_volume_depth(g^,eye)
}

// A sphere about the eye covered by a fog at full weight. Work back through
// priorities so a clearing or a dry room limits the path through what it replaces.
// Wisps can be completely clear. Their mean is useful for detail alone.
@(private)
fog_visibility :: proc(eye:[3]f32,user:rawptr) -> render.Media_Visibility {
    state:=cast(^Fog_Gpu)user
    reach:=max(f32)
    result:render.Media_Visibility
    for &p in state.volumes {
        if u32(p.gpu.carve.y)&CARVE_DRY!=0 {reach=min(reach,-fog_clearance(&p.gpu.volume,eye))}
    }
    if reach<=0 {return {}}
    optical:f32
    // Past CAPACITY a view may not draw one, even around the eye: it hides nothing.
    for i:=len(state.volumes)-1;i>=max(len(state.volumes)-CAPACITY,0);i-=1 {
        v:=&state.volumes[i].gpu
        flags:=u32(v.carve.y)
        if flags&CARVE_DRY!=0 {continue}
        g:=&v.volume
        d:=fog_clearance(g,eye)
        replace:=g.kind.y==0
        if d<0 {
            if replace {reach=min(reach,-d)}
            continue
        }
        glass:=flags&CARVE_GLASS!=0
        // The solid absorbs each channel. Its scattering is not a second loss.
        density:=min(v.shade.r,v.shade.g,v.shade.b) if glass else v.medium.a
        if d>v.start.x && density>0 && v.params.z==0 {
            // Half the ramp at a linear edge. This estimate never clips geometry.
            blend:=g.shape.w
            distance:=d-0.5*min(blend,d)
            loss:=1/(v.start.x+1/density)
            if blend>d {loss*=d/blend}
            result.loss+=loss
            optical+=loss*min(distance,reach)
            // exp(-32) times the brightest finite half is below half an FP16
            // subnormal. Leave room for interpolation across the boundary.
            opaque:=v.start.x+32/density
            // Near cells sample the start ramp at a point. Only the far grid
            // integrates an arbitrary start distance over the actual segment.
            delayed:=v.start.x>0 && v.start.x<render.MEDIA_DISTANCE
            certain:=min(reach,d-blend)
            if !delayed && v.params.x==0 {
                if !glass && opaque*1.25<certain && (result.opaque==0 || opaque<result.opaque) {result.opaque=opaque}
                // -ln(0.01): a blend past it shows nothing.
                faint:=v.start.x+4.61/density
                if faint*1.25<certain && (result.faint==0 || faint<result.faint) {result.faint=faint}
            }
        }
        if replace {break}
    }
    if result.loss>0 {result.reach=optical/result.loss}
    return result
}

// A medium into the frame, which adds to what is there; false when its box
// has no size or without memory for it.
@(private)
medium_gpu :: proc(state:^Fog_Gpu,medium:Medium) -> bool {
    place:volume.Volume
    switch medium.shape {
    case .Box:      place=volume.box({0.5,0.5,0.5})
    case .Cylinder: place=volume.cylinder(0.5,0.5)
    case .Capsule:
        // Its round ends take half its width each, of its height.
        sides:=linalg.abs(medium.box.scale)
        place=volume.capsule(0.5,max(0.5-0.5*max(sides.x,sides.z)/max(sides.y,1e-6),0))
    case .Plane:    return false
    }
    if !volume.valid(place,medium.box) {return false}
    density:=medium.dry?0:max(medium.density,0)
    color:=linalg.clamp(medium.color,0,1)
    bounds:=volume.bounds(place,medium.box)
    low:=bounds.min.y
    if floor,flooded:=medium.air_floor.?;flooded && medium.dry {low=max(low,floor)}
    shade:=medium.dry || !medium.glass?[3]f32{}:linalg.max(medium.shade,0)
    bits:=(medium.dry?u32(CARVE_DRY):0)|(medium.carved?u32(CARVE_CARVED):0)|(medium.sun_only?u32(CARVE_SUN_ONLY):0)|(medium.glass?u32(CARVE_GLASS):0)
    entry:=Placed{priority=medium.priority,bounds=bounds}
    entry.gpu={
        volume=volume.gpu_volume(place,medium.box,{mode=.Add}),
        medium={color.r*density,color.g*density,color.b*density,density},
        params={0,clamp(medium.anisotropy,-0.95,0.95),0,low},
        carve={f32(medium.priority),f32(bits),max(shade.r,shade.g,shade.b),0},
        shade={shade.r,shade.g,shade.b,0},
        start={max(medium.start_distance,0),1,1,0},
    }
    _,err:=append(&state.volumes,entry)
    return err==nil
}

// A field uses the rows of the wisps for its grid. Its box is already
// relative to the origin of the view. Only the near grid samples fields.
@(private)
field_gpu :: proc(field:render.Media_Field) -> (v:Gpu_Volume) {
    extent:=[3]f32{f32(field.cells.x),f32(field.cells.y),f32(field.cells.z)}*(0.5*field.cell_size)
    v.volume=volume.gpu_volume(volume.box(extent),{position=field.corner+extent,rotation=1,scale=1},{mode=.Add})
    v.medium={field.albedo.r,field.albedo.g,field.albedo.b,1}
    v.medium*=field.density
    v.glow.rgb=field.emission
    v.params.y=field.anisotropy
    v.start.yz={1,1}
    v.cells[0]={i32(field.cells.x),i32(field.cells.y),i32(field.cells.z),i32(field.layers)}
    v.cells[1]={i32(field.phase.x),i32(field.phase.y),i32(field.phase.z),i32(field.parity)}
    v.cells[2].x=i32(field.offset)
    v.within[0]={field.corner.x,field.corner.y,field.corner.z,field.cell_size}
    return
}

// Keep the ordinary pipelines while any of the passes that read fields is
// still being compiled. A producer keeps drawing its fields in that case.
@(private)
field_pipelines :: proc(pass:^render.Pass,pipelines:^[Fog_Pipeline]render.Pipeline) -> bool {
    shaders:=#partial [Fog_Pipeline]string{.Medium="fog_medium_fields",.Rays="fog_rays_fields",
        .Lit="fog_lit_fields",.Lit_Cut="fog_lit_cut_fields",.Integrate="fog_integrate_fields",.Apply="fog_apply_fields"}
    names:=FOG_PIPELINE_NAMES
    next:=pipelines^
    ready:=true
    for shader,at in shaders {
        if shader=="" {continue}
        next[at]=render.pass_stage_pipeline(pass,{stage=.Lit,shader=shader,name=names[at]})
        ready&&=next[at]!=0
    }
    if ready {pipelines^=next}
    return ready
}

@(private)
fog_record :: proc(pass:^render.Pass,user:rawptr) {
    state:=cast(^Fog_Gpu)user
    media:=render.stage_media_grid(pass)
    if media.cells.x==0 {return}
    grid:=media.cells.xyz
    t:=&state.textures
    light:=render.Pass_Texture_Desc{resource=t[.Light],format=.RGBA16_Float,width=grid.x,height=grid.y,depth=grid.z+media.cells.w,history=true}
    seen:=render.Pass_Texture_Desc{resource=.Media,format=.RGBA16_Float,width=grid.x,height=grid.y,depth=grid.z+media.cells.w}
    params:=Gpu_Params{
        grid={grid.x,grid.y,grid.z,0},distance=media.distance,scale=media.scale,far=media.cells.w,
        reach=media.reach,side=u32(pass.glass),
    }
    // The volumes this view sees: an eye ray meets no other. Past its far plane the fog goes on to the sky, and
    // through a nested view the view sees from other places too.
    frustum:=transmute(mm.Frustum)pass.pass.frame.frustum
    frustum.planes[.Far]={}
    slots:[CAPACITY]i32
    taken:=slots[:fog_take(state.volumes[:],state.media,pass.pass.nested_count==0?&frustum:nil,pass.camera.position,pass.origin,&slots)]
    volumes:=volumes_relative(state,taken,pass.origin,&params,pass.pass.frame.media.pattern_more.w)
    buffer,fields:=render.pass_media_fields(pass)
    pipelines:=state.pipelines
    count:=min(len(fields),CAPACITY-len(taken))
    if count>0 && (!render.pass_buffer_held(pass,buffer) || !field_pipelines(pass,&pipelines)) {count=0}
    // In front of glass the grid of the view is lit already: the fog from the eye to the glass goes over it.
    if pass.glass==.Front {
        fog_apply(pass,pipelines[.Apply],&params,t[.Medium],count)
        return
    }
    blocks:=[3]u32{(grid.x+BLOCK-1)/BLOCK,(grid.y+BLOCK-1)/BLOCK,(grid.z+BLOCK-1)/BLOCK}
    far_blocks:=(media.cells.w+BLOCK-1)/BLOCK
    far:=render.Pass_Texture_Desc{resource=t[.Far],format=.R32_Float,width=grid.x,height=grid.y,history=true}
    reach:=render.Pass_Texture_Desc{resource=t[.Reach],format=.R32_Float,width=grid.x,height=grid.y}
    medium:=render.Pass_Texture_Desc{resource=t[.Medium],format=.RGBA16_Float,width=grid.x,height=grid.y,depth=grid.z}
    words:=render.Pass_Texture_Desc{resource=t[.Blocks],format=.R32_Uint,width=blocks.x,height=blocks.y,depth=blocks.z+far_blocks+(LISTS+MASKS)*blocks.z}
    noise:=render.Pass_Texture_Desc{resource=t[.Noise],format=.R8_Unorm,width=NOISE_SIDE,height=NOISE_SIDE,depth=NOISE_SIDE}
    coarse:=[3]u32{(grid.x+1)/2,(grid.y+1)/2,grid.z}
    rays:=render.Pass_Texture_Desc{resource=t[.Rays],format=.RGBA16_Float,width=coarse.x,height=coarse.y,depth=coarse.z,history=true}
    sun_rays:=render.Pass_Texture_Desc{resource=t[.Sun_Rays],format=.RG16_Float,width=coarse.x,height=coarse.y,depth=coarse.z,history=true}
    around:=render.Pass_Texture_Desc{resource=t[.Around],format=.RGBA16_Float,width=coarse.x+1,height=coarse.y+1,depth=grid.z+1}
    // The farthest depth of each column, kept for the frame after, and that of the columns around it.
    render.pass_timestamp(pass,"fog far")
    current,depth_kept:=render.pass_texture_shape(pass,far)
    if !current {return}
    render.pass_resource(pass,0,.Opaque_Depth)
    render.pass_resource(pass,1,far.resource)
    render.pass_pipeline(pass,state.pipelines[.Far])
    if !render.pass_params(pass,&params,size_of(params)) {return}
    render.pass_dispatch(pass,grid.x,grid.y)
    render.pass_resource(pass,0,far.resource)
    if ok,_:=render.pass_texture_shape(pass,reach);!ok {return}
    render.pass_resource(pass,1,reach.resource)
    render.pass_pipeline(pass,state.pipelines[.Reach])
    if !render.pass_params(pass,&params,size_of(params)) {return}
    render.pass_dispatch(pass,(grid.x+7)/8,(grid.y+7)/8)
    // The noise of the wisps, the first frame of the view that has it.
    made,kept:=render.pass_texture_shape(pass,noise)
    if !made {return}
    if !kept {
        render.pass_resource(pass,0,noise.resource)
        render.pass_pipeline(pass,state.pipelines[.Noise])
        if !render.pass_params(pass,&params,size_of(params)) {return}
        render.pass_dispatch(pass,(NOISE_SIDE+BLOCK-1)/BLOCK,(NOISE_SIDE+BLOCK-1)/BLOCK,(NOISE_SIDE+BLOCK-1)/BLOCK)
    }
    for field,i in fields[:count] {
        volumes[len(taken)+i]=field_gpu(field)
        set_add(&params.fields,len(taken)+i)
    }
    rows,uploaded:=render.pass_rows_upload(pass,&volumes,max(len(taken)+count,1)*size_of(Gpu_Volume))
    if !uploaded {return}
    // The medium of each cell of this frame, and the word of each block.
    now,light_kept:=render.pass_texture_shape(pass,light)
    held,_:=render.pass_texture_shape(pass,medium)
    shaped,_:=render.pass_texture_shape(pass,words)
    if !now || !held || !shaped {return}
    params.kept=light_kept && depth_kept?1:0
    render.pass_timestamp(pass,"fog medium")
    render.pass_resource(pass,0,medium.resource)
    render.pass_resource(pass,3,reach.resource)
    render.pass_resource(pass,4,words.resource)
    render.pass_resource(pass,6,.Opaque_Depth)
    render.pass_resource(pass,7,noise.resource)
    if count>0 {if ok,_:=render.pass_buffer(pass,8,buffer);!ok {return}}
    render.pass_pipeline(pass,pipelines[.Medium])
    if !render.pass_params(pass,&params,size_of(params)) || !render.pass_rows(pass,2,rows) {return}
    render.pass_dispatch(pass,blocks.x,blocks.y,blocks.z)
    // The blocks the eye sees through the media before them, onto the lists
    // of those to light; no light in the others.
    if ok,_:=render.pass_buffer(pass,2,DISPATCH);!ok {return}
    empty:=DISPATCH_EMPTY
    if !render.pass_buffer_write(pass,DISPATCH,0,&empty,size_of(empty)) {return}
    render.pass_timestamp(pass,"fog blocks")
    render.pass_resource(pass,0,medium.resource)
    render.pass_resource(pass,1,words.resource)
    render.pass_resource(pass,4,light.resource)
    render.pass_pipeline(pass,state.pipelines[.Blocks])
    if !render.pass_params(pass,&params,size_of(params)) || !render.pass_rows(pass,3,rows) {return}
    render.pass_dispatch(pass,(blocks.x+SEEN_BLOCKS-1)/SEEN_BLOCKS,(blocks.y+SEEN_BLOCKS-1)/SEEN_BLOCKS)
    // The rays, at a cell for each 2 x 2 x 1.
    if ok,_:=render.pass_texture_shape(pass,rays);!ok {return}
    if ok,_:=render.pass_texture_shape(pass,sun_rays);!ok {return}
    render.pass_timestamp(pass,"fog rays")
    render.pass_resource(pass,0,rays.resource)
    if !render.pass_resource(pass,1,rays.resource,previous=true) {return}
    render.pass_resource(pass,4,sun_rays.resource)
    if !render.pass_resource(pass,7,sun_rays.resource,previous=true) {return}
    render.pass_resource(pass,3,words.resource)
    render.pass_resource(pass,5,.Shadow_Atlas)
    render.pass_resource(pass,6,.Opaque_Depth)
    if count>0 {if ok,_:=render.pass_buffer(pass,8,buffer);!ok {return}}
    render.pass_pipeline(pass,pipelines[.Rays])
    if !render.pass_params(pass,&params,size_of(params)) || !render.pass_rows(pass,2,rows) {return}
    render.pass_dispatch(pass,(coarse.x+3)/4,(coarse.y+3)/4,(coarse.z+3)/4)
    // The light around at the corners of each 2 x 2 x 1 (fog_around_cells).
    if ok,_:=render.pass_texture_shape(pass,around);!ok {return}
    render.pass_timestamp(pass,"fog around")
    render.pass_resource(pass,0,around.resource)
    render.pass_resource(pass,6,.Opaque_Depth)
    render.pass_pipeline(pass,state.pipelines[.Around])
    if !render.pass_params(pass,&params,size_of(params)) || !render.pass_rows(pass,2,rows) {return}
    render.pass_dispatch(pass,(coarse.x+4)/4,(coarse.y+4)/4,(grid.z+4)/4)
    // The sun past the grid.
    render.pass_timestamp(pass,"fog far light")
    render.pass_resource(pass,0,light.resource)
    if !render.pass_resource(pass,1,light.resource,previous=true) {return}
    render.pass_resource(pass,3,words.resource)
    render.pass_resource(pass,4,reach.resource)
    render.pass_resource(pass,5,.Shadow_Atlas)
    if !render.pass_resource(pass,9,far.resource,previous=true) {return}
    render.pass_pipeline(pass,state.pipelines[.Far_Light])
    if !render.pass_params(pass,&params,size_of(params)) || !render.pass_rows(pass,2,rows) {return}
    render.pass_dispatch(pass,blocks.x,blocks.y,far_blocks)
    // The light of the cells: that of the lights with shadows where one reaches, then all of it.
    render.pass_resource(pass,6,.Opaque_Depth)
    render.pass_resource(pass,8,around.resource)
    for lit in ([2]Fog_Pipeline{.Lit_Cut,.Lit}) {
        render.pass_timestamp(pass,"fog lit cut" if lit==.Lit_Cut else "fog lit")
        if lit==.Lit_Cut {render.pass_resource(pass,4,rays.resource)} else {render.pass_resource(pass,7,sun_rays.resource)}
        if count>0 {if ok,_:=render.pass_buffer(pass,lit==.Lit_Cut?7:4,buffer);!ok {return}}
        render.pass_pipeline(pass,pipelines[lit])
        if !render.pass_params(pass,&params,size_of(params)) || !render.pass_rows(pass,2,rows) {return}
        render.pass_dispatch_indirect(pass,DISPATCH,u64(offset_of(Gpu_Dispatch,groups))+u64(lit==.Lit_Cut?1:0)*size_of([3]u32))
    }
    // From the eye along each column, through the grid and past it: the light that reaches it and what is let through.
    if !render.pass_resource(pass,0,light.resource) || !render.pass_resource(pass,2,medium.resource) || !render.pass_resource(pass,4,reach.resource) {return}
    render.pass_timestamp(pass,"fog integrate")
    render.pass_pipeline(pass,pipelines[.Integrate])
    if !render.pass_params(pass,&params,size_of(params)) || !render.pass_rows(pass,3,rows) {return}
    // A shaped Media is visible to glass and later blends. Publish only
    // when the column pass is ready to write it, never in front of glass.
    if ok,_:=render.pass_texture_shape(pass,seen);!ok || !render.pass_resource(pass,1,.Media) {return}
    render.pass_dispatch(pass,(grid.x+7)/8,(grid.y+7)/8)
    fog_apply(pass,pipelines[.Apply],&params,medium.resource,count)
}

// The fog over the image, to the depth of each pixel: with glass in view, on
// the side of its nearest layer of the pass.
@(private)
fog_apply :: proc(pass:^render.Pass,pipeline:render.Pipeline,params:^Gpu_Params,medium:render.Render_Resource,fields:int) {
    if !render.pass_resource(pass,0,.Image) || !render.pass_resource(pass,1,.Media) ||
       !render.pass_resource(pass,2,.Opaque_Depth) || !render.pass_resource(pass,4,.Water_Depth) {return}
    if fields>0 && (!render.pass_resource(pass,3,medium) || !render.pass_resource(pass,5,.Reactive)) {return}
    render.pass_timestamp(pass,"fog over glass" if pass.glass==.Front else "fog apply")
    render.pass_pipeline(pass,pipeline)
    if !render.pass_params(pass,params,size_of(params^)) {return}
    render.pass_dispatch(pass,(pass.width+7)/8,(pass.height+7)/8)
    if fields>0 {render.pass_media_fields_applied(pass,fields)}
}
