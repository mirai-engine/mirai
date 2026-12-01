package fog

import "core:math"
import "core:math/linalg"
import "mirai:core"
import scene "mirai:engine/scene"
import volume "mirai:engine/volume"
import render "mirai:engine/render"
import "mirai:host"
import mm "mirai:std/math"

// Volumetric fog: a medium where the Volume of its entity says, a box, a
// sphere or everything under a plane, that dims what is behind it and shows
// the light that crosses it, with the shafts that what stands in the way of
// the sun and the lights cuts in it. The haze over the whole world is the air
// of the sky (render.Air, its Mie), not a fog: a Fog_Volume without a bounded
// Volume is a problem and fills nothing.
// Other plugins add media of their own to a frame (Fog_Media): the water
// under a surface, which takes the light of the sun that crosses it, and the
// dry boxes that take it out.

CAPACITY :: 16      // volumes a frame takes

@(component,description="A medium that dims what is behind it and shows the light that crosses it, with the shafts of the sun and the lights. Fills the Volume of its entity, a box, a sphere or everything under a plane, over what is below it or added to it. The haze of the whole world is the Mie of the air of the Sky.")
Fog_Volume :: struct {
    density:f32 `mirai:"min=0,unit=1/m"`,        // of the light that crosses a metre of it, about the share it stops
    color:[3]f32 `mirai:"color"`,                // of what it stops, the share it scatters; it absorbs the rest
    glow:[3]f32 `mirai:"min=0,unit=nit"`,        // the light it gives off on its own: where it is thick it shows this luminance, besides the light it scatters
    anisotropy:f32 `mirai:"min=-0.95,max=0.95"`, // above 0 it scatters forward, and a shaft glows more seen towards its light; below 0, back
    falloff:f32 `mirai:"min=0,unit=1/m"`,        // it thins with the height over its base: by e every 1/falloff metres
    base:f32 `mirai:"unit=m"`,                   // its base, where it has its density, over the bottom of its Volume or its entity: under it, it holds that density
    variable:bool,                               // its density varies from place to place, in wisps and banks that drift and change by themselves; density is their mean
    wisp_size:f32 `mirai:"min=0.1,unit=m"`,      // about how big its largest wisps are
    drift:[3]f32 `mirai:"unit=m/s"`,             // how fast its wisps move, and where to
    start_distance:f32 `mirai:"min=0,unit=m"`,   // from the eye: nearer than this it holds no medium, so what lies near the camera is clear
    zone:volume.Zone,
}

FOG_VOLUME_DEFAULT :: Fog_Volume{density=0.05,color={1,1,1},anisotropy=0.5,wisp_size=1.5,drift={0.5,0.05,0.2},zone=volume.ZONE_DEFAULT}

// The wisps of a variable volume are WISP_OCTAVES layers of noise, each
// smaller than the one before. Each moves with
// the drift times its share in WISP_DRIFT and on its own by WISP_CHANGE wisp
// sizes a second: the layers slide over each other and the wisps change
// shape as they go, with no wind.
WISP_OCTAVES :: 3
@(private) WISP_SIZES :: [WISP_OCTAVES]f32{1,0.47,0.22}
@(private) WISP_DRIFT :: [WISP_OCTAVES]f32{1,1.2,1.45}
@(private) WISP_CHANGE :: [WISP_OCTAVES][3]f32{{0,0.015,0.01},{0.04,-0.02,-0.03},{-0.05,0.03,0.06}}

// A volume as the shaders of the fog read it.
@(private)
Gpu_Volume :: struct {
    volume:volume.Gpu_Volume,
    medium:[4]f32, // rgb what it scatters in a metre, a what it stops; of a variable one, the mean
    params:[4]f32, // x 1 over its wisp size (0: it does not vary), y anisotropy, z falloff, w the height of its base
    carve:[4]f32,  // x priority, y CARVE_* bits, z 1/m it takes of the light of the sun that crosses it, w metres from the eye where its medium begins
    glow:[4]f32,   // rgb the luminance it gives off where it is thick, nits: for each metre of what it stops
    cells:[WISP_OCTAVES][4]i32,  // xyz the cell of each layer of its wisps at the origin of the render now
    within:[WISP_OCTAVES][4]f32, // xyz where in that cell, 0 to 1
}

// Gpu_Volume.carve.y.
@(private) CARVE_DRY :: 1
@(private) CARVE_CARVED :: 2
@(private) CARVE_SUN_ONLY :: 4
@(private) CARVE_GLASS :: 8

// The volumes of the frame for its shaders, whose places are relative to the
// origin the renderer draws from: built in the world, they move by it. The
// layers of the wisps of each, where they are at the time of the frame.
@(private)
volumes_relative :: proc "contextless" (state:^Fog_Gpu,origin:[3]f32) -> (volumes:[CAPACITY]Gpu_Volume) {
    for v,i in state.volumes[:state.count] {
        volumes[i]=v
        volumes[i].volume=volume.gpu_volume_relative(v.volume,origin)
        volumes[i].params.w=render.origin_point({0,v.params.w,0},origin).y
        if v.params.x>0 {
            for k in 0..<WISP_OCTAVES {
                volumes[i].cells[k],volumes[i].within[k]=wisp_lattice(state.drift[i],1/f64(v.params.x),k,origin,state.time)
            }
        }
    }
    return
}
#assert(size_of(Gpu_Volume)==240)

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

// A medium another plugin adds to a frame, before fog_render: a box of the
// world, which adds to the volumes of the world. A dry box holds no medium:
// it takes out of itself the media that carve and have a lower priority, and
// their shade.
Medium :: struct {
    box:mm.Transform,  // the box, whose sides are its scale
    density:f32,       // 1/m, of the light that crosses a metre of it, about the share it stops
    color:[3]f32,      // of what it stops, the share it scatters; it absorbs the rest
    anisotropy:f32,
    priority:i32,
    dry:bool,
    carved:bool,       // dry boxes of higher priority take it out
    sun_only:bool,     // the sun alone lights it, in shafts: the light around it is drawn by the plugin that adds it
    shade:f32,         // 1/m it takes of the light of the sun that crosses it: the medium in it is darker deeper
    glass:bool,        // the glass of its surface takes what it stops of the view: it adds its light, dimmed on its way to the eye in it, and dims nothing behind it
}

// fog.slang Fog_Params.
@(private)
Gpu_Params :: struct {
    cells:[4]u32, // columns, rows, slices, volumes
    reach:[4]f32, // x how far along the view the slices begin, y where they end
    dry:u32,      // some volume is a dry box
    shade:u32,    // some volume takes the light of the sun
    side:u32,     // render.Glass_Side of the nearest surface that blends, where fog_apply lays the fog
    pad:u32,
    outlines:volume.Gpu_Outlines, // of the volumes
}
#assert(size_of(Gpu_Params)==48+size_of(volume.Gpu_Outlines))

// The cells of a view, by how much of the fog the machine draws: columns and rows over it and slices along it; and metres
// along it where they begin and end; past it what is seen takes all the fog to there.
CELLS :: #partial [render.Graphics_Level][3]u32{.Low={96,54,32},.Medium={128,72,48},.High={160,90,64},.Ultra={240,135,96}}
REACH :: [2]f32{0.5,1200}

// The fog of the frame, for what draws it.
@(storage,host)
Fog_Gpu :: struct {
    pipelines:[3]render.Pipeline, // the light of the cells, its sum along each column, laying it over the image
    volumes:[CAPACITY]Gpu_Volume,
    drift:[CAPACITY][3]f32, // of the wisps of each variable volume, m/s
    count:int,
    time:f64,   // seconds of the world the frame shows
    cells:[3]u32,
    dry:bool,   // some volume of the frame is a dry box
    shade:bool, // some volume of the frame takes the light of the sun
    outlines:volume.Gpu_Outlines,
}

// The media other plugins add to the frame.
@(storage,queue)
Fog_Media :: struct {
    queue:core.Queue(Medium),
}

medium_add :: proc(media:^Fog_Media,medium:Medium) {core.push(&media.queue,medium)}

// The volumes of the world and, over them, the media of the frame into the frame.
@(step="render",loops="game editor",after="render_sync")
fog_render :: proc(
    state:^Fog_Gpu,volumes:^core.Table(Fog_Volume,.Read),places:^core.Table(volume.Volume,.Read),media:^Fog_Media,worlds:^core.Table(core.World_Transform,.Read),
    hidden:^core.Table(render.Hidden,.Read),parents:^core.Table(core.Parent,.Read),sections:^core.Table(scene.Scene_Reference,.Read),splines:^core.Table(volume.Spline,.Read),app:^host.App,problems:^core.Problems,graphics:render.Graphics_Settings,
) {
    zones:=volume.Where{places,worlds,parents,sections,splines}
    state.count,state.dry,state.shade,state.outlines.count=0,false,false,{}
    added:=core.take(&media.queue)
    cells:=CELLS
    state.cells=cells[graphics.fog]
    if app.renderer==nil || graphics.fog==.Off || core.count(volumes)==0 && len(added)==0 {return}
    // The media keep their room: the lowest priorities of the world are left out first.
    rows:[CAPACITY]i32
    for row in rows[:volume.ordered(zones,volumes,rows[:CAPACITY-min(len(added),CAPACITY)])] {
        e:=core.entity_at(volumes,int(row))
        fog:=core.at(volumes,int(row))
        if !(fog.density>0) || render.is_hidden(hidden,parents,e) {continue}
        place,at,outline,_:=volume.placed(zones,e)
        if place.shape==.Unbounded {
            core.report(problems,e,"fog.volume","its Fog_Volume fills nothing: a fog fills a Volume of shape Box, Sphere, Plane or Outline; give its entity one, or for a haze over the whole world raise the mie of the air of the Sky")
            continue
        }
        volume_gpu(state,fog,place,at,outline)
    }
    for medium in added {medium_gpu(state,medium)}
    fog_submit(state,app)
}

// The volumes of the state into the frame, at the time of the world it shows;
// none when no volume stops light: dry boxes and empty media leave the image
// as it is, and a glow is given for what a medium stops.
@(private)
fog_submit :: proc(state:^Fog_Gpu,app:^host.App) {
    stops:=false
    for v in state.volumes[:state.count] {stops||=v.medium.a>0}
    if !stops {return}
    state.time=f64(app.time)
    // 0 while the shaders in use have no fog: a generation made without the plugin.
    state.pipelines={
        render.stage_pipeline(app.renderer,{stage=.Lit,shader="fog_light",name="fog light"}),
        render.stage_pipeline(app.renderer,{stage=.Lit,shader="fog_sum",name="fog sum"}),
        render.stage_pipeline(app.renderer,{stage=.Lit,shader="fog_apply",name="fog apply"}),
    }
    for pipeline in state.pipelines {if pipeline==0 {return}}
    render.frame_pass(app.renderer,.Lit,fog_record,state)
}

// A volume of the world placed at a pose into the frame.
@(private)
volume_gpu :: proc(state:^Fog_Gpu,fog:Fog_Volume,place:volume.Volume,at:mm.Transform,outline:[]mm.Path_Point) {
    if state.count>=CAPACITY {return}
    color:=linalg.clamp(fog.color,0,1)
    entry:=Gpu_Volume{
        volume=volume.gpu_volume(place,at,fog.zone,outline,&state.outlines),
        medium={color.r*fog.density,color.g*fog.density,color.b*fog.density,fog.density},
        params={fog.variable?1/max(fog.wisp_size,0.1):0,clamp(fog.anisotropy,-0.95,0.95),max(fog.falloff,0),at.position.y},
        glow={max(fog.glow.r,0),max(fog.glow.g,0),max(fog.glow.b,0),0},
        carve={0,0,0,max(fog.start_distance,0)},
    }
    // The base is over the lowest point of a box, a sphere or an outline.
    if place.shape==.Box || place.shape==.Sphere || place.shape==.Outline {entry.params.w=volume.bounds(place,at,outline).min.y}
    entry.params.w+=fog.base
    state.volumes[state.count]=entry
    state.drift[state.count]=fog.drift
    state.count+=1
}

// A medium into the frame, a box that adds to what is there; false when the
// frame holds CAPACITY volumes already or its box has no size.
@(private)
medium_gpu :: proc(state:^Fog_Gpu,medium:Medium) -> bool {
    sides:=linalg.abs(medium.box.scale)
    if state.count>=CAPACITY || !(sides.x*sides.y*sides.z>0) {return false}
    density:=medium.dry?0:max(medium.density,0)
    color:=linalg.clamp(medium.color,0,1)
    low:=max(f32)
    for corner in 0..<8 {
        local:=[3]f32{f32(corner&1),f32(corner>>1&1),f32(corner>>2&1)}-0.5
        low=min(low,mm.transform_point(medium.box,local).y)
    }
    state.drift[state.count]={}
    state.volumes[state.count]={
        volume=volume.gpu_volume(volume.box({0.5,0.5,0.5}),medium.box,{mode=.Add}),
        medium={color.r*density,color.g*density,color.b*density,density},
        params={0,clamp(medium.anisotropy,-0.95,0.95),0,low},
        carve={f32(medium.priority),f32((medium.dry?u32(CARVE_DRY):0)|(medium.carved?u32(CARVE_CARVED):0)|(medium.sun_only?u32(CARVE_SUN_ONLY):0)|(medium.glass?u32(CARVE_GLASS):0)),medium.dry?0:max(medium.shade,0),0},
    }
    state.count+=1
    state.dry||=medium.dry
    state.shade||=medium.shade>0 && !medium.dry
    return true
}

@(private)
fog_record :: proc(pass:^render.Pass,user:rawptr) {
    state:=cast(^Fog_Gpu)user
    cells:=state.cells
    params:=Gpu_Params{cells={cells.x,cells.y,cells.z,u32(state.count)},reach={REACH.x,REACH.y,0,0},dry=state.dry?1:0,shade=state.shade?1:0,side=u32(pass.glass),outlines=state.outlines}
    light:=render.Pass_Texture_Desc{name="fog light",format=.RGBA16_Float,width=cells.x,height=cells.y,depth=cells.z}
    sum:=render.Pass_Texture_Desc{name="fog sum",format=.RGBA16_Float,width=cells.x,height=cells.y,depth=cells.z}
    // In front of what blends the cells of the view are lit already.
    if pass.glass!=.Front {
        volumes:=volumes_relative(state,pass.origin)
        render.pass_timestamp(pass,"fog light")
        render.pass_pipeline(pass,state.pipelines[0])
        if ok,_:=render.pass_texture(pass,0,light);!ok {return}
        if !render.pass_params(pass,&params,size_of(params)) || !render.pass_upload(pass,1,&volumes,state.count*size_of(Gpu_Volume)) || !render.pass_light_bind(pass) {return}
        render.pass_dispatch(pass,(cells.x+7)/8,(cells.y+7)/8,cells.z)
        render.pass_timestamp(pass,"fog sum")
        render.pass_pipeline(pass,state.pipelines[1])
        if ok,_:=render.pass_texture(pass,0,sum);!ok {return}
        render.pass_texture(pass,1,light)
        if !render.pass_params(pass,&params,size_of(params)) {return}
        render.pass_dispatch(pass,(cells.x+7)/8,(cells.y+7)/8)
    }
    if !render.pass_medium(pass,sum,REACH.x,REACH.y) {return}
    render.pass_timestamp(pass,"fog")
    render.pass_pipeline(pass,state.pipelines[2])
    render.pass_image_bind(pass,0)
    render.pass_surface_read(pass,1,.Linear_Depth)
    render.pass_surface_read(pass,2,.Glass_Depth)
    if !render.pass_params(pass,&params,size_of(params)) {return}
    render.pass_dispatch(pass,(pass.width+7)/8,(pass.height+7)/8)
}
