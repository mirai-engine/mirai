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
// Volume is a problem and fills nothing. Each view lights a
// grid of cells along its frustum (froxels, render.media_grid), keeps their
// light over frames and lays it over the lit opaque scene; with glass in
// view, what lies behind its nearest layer before the glass and what lies in
// front over it. Past the grid the same media go on to the depth of each
// pixel and to the sky, in closed form, lit by the light around and by the
// sun that reaches them through the scene, which cells past the grid keep as
// the grid keeps its light. What it integrates is the media of the view
// (render.MEDIA_TEXTURE): what is blended later, forward blends and particles, goes behind
// the same fog. Its cost depends neither on the resolution of the view nor on
// how many lights there are.
// Other plugins add media of their own to a frame (Fog_Media): the water
// under a surface, which takes the light of the sun that crosses it, and the
// dry boxes that take it out.

CAPACITY :: 16      // volumes a frame takes
HISTORY :: f32(0.9)   // the weight of what the frames before found, in each frame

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
// smaller than the one before (fog.slang FOG_WISP_SIZES). Each moves with
// the drift times its share in WISP_DRIFT and on its own by WISP_CHANGE wisp
// sizes a second: the layers slide over each other and the wisps change
// shape as they go, with no wind.
WISP_OCTAVES :: 3
@(private) WISP_SIZES :: [WISP_OCTAVES]f32{1,0.47,0.22}
@(private) WISP_DRIFT :: [WISP_OCTAVES]f32{1,1.2,1.45}
@(private) WISP_CHANGE :: [WISP_OCTAVES][3]f32{{0,0.015,0.01},{0.04,-0.02,-0.03},{-0.05,0.03,0.06}}

// How often a cell whose light nothing changed is lit: one whose lights,
// what casts their shadows or the sun moved is lit in that frame. No choice
// turns a fog off: what it hides and shows is of the scene, as under water.
Fog_Turns :: enum u8 {
    Every_Frame,
    Every_Fourth, // one frame in four, by turns, keeping what it had in the others: about a quarter of the cost of its light
}

@(storage,life="machine")
Fog_Settings :: struct {
    turns:Fog_Turns `mirai:"section=Lighting,graphics=Fog updates,choices=Every frame|1 in 4"`,
}

FOG_SETTINGS_DEFAULT :: Fog_Settings{turns=.Every_Fourth}

// fog.slang Fog_Volume.
@(private)
Gpu_Volume :: struct {
    volume:volume.Gpu_Volume,
    medium:[4]f32, // rgb what it scatters in a metre, a what it stops; of a variable one, the mean
    params:[4]f32, // x 1 over its wisp size (0: it does not vary), y anisotropy, z falloff, w the height of its base
    carve:[4]f32,  // x priority, y CARVE_* bits, z the most of shade.rgb (over 0: it takes of the sun), w the index of the surface over it (0 none)
    glow:[4]f32,   // rgb the luminance it gives off where it is thick, nits: for each metre of what it stops; w of shade, what diffuse light coming down takes (0: as the sun)
    shade:[4]f32,  // rgb 1/m it takes of each colour of the light of the sun that crosses it; w the height of the still surface over it (CARVE_SURFACE)
    start:[4]f32,  // x metres from the eye where its medium begins (Fog_Volume.start_distance); y of the light of the sky, the share its surface lets in (1 without one)
    light:[4]f32,  // of the sun this frame: xyz toward it at a point inside, bent by the surface over it; w the share that surface lets in (1 without one)
    cells:[WISP_OCTAVES][4]i32,  // xyz the cell of each layer of its wisps at the origin of the render now
    within:[WISP_OCTAVES][4]f32, // xyz where in that cell, 0 to 1
}

// fog.slang FOG_CARVE_*.
@(private) CARVE_DRY :: 1
@(private) CARVE_CARVED :: 2
@(private) CARVE_SUN_ONLY :: 4
@(private) CARVE_GLASS :: 8
@(private) CARVE_SURFACE :: 64   // shade.w is the still surface over it, where the light of the sun enters

// The volumes of the frame for its shaders, whose places are relative to the
// origin the renderer draws from: built in the world, they move by it. The
// layers of the wisps of each, where they are at the time of the frame.
// Of the sun of a frame, what a volume lets reach its inside: toward the sun bent by a still surface over it
// (Snell, Tessendorf eq. 56-60) and the share that surface lets in (eq. 61-62), none of a sun at or under the
// horizon; without a surface the sun unbent and whole. Once a frame, for the shaders to read.
@(private)
sun_into :: proc "contextless" (v:Gpu_Volume,sun:[3]f32) -> [4]f32 {
    n:=v.carve.w
    if !(n>1) {return {sun.x,sun.y,sun.z,1}}
    way:=sun
    if bent:=linalg.refract(-sun,[3]f32{0,1,0},1/n);bent.y<0 {way=-bent}
    share:f32=sun.y>0?1-mm.fresnel_dielectric(sun.y,n):0
    return {way.x,way.y,way.z,share}
}

@(private)
volumes_relative :: proc "contextless" (state:^Fog_Gpu,origin,sun:[3]f32) -> (volumes:[CAPACITY]Gpu_Volume) {
    for v,i in state.volumes[:state.count] {
        volumes[i]=v
        volumes[i].volume=volume.gpu_volume_relative(v.volume,origin)
        volumes[i].params.w=render.origin_point({0,v.params.w,0},origin).y
        if u32(v.carve.y)&CARVE_SURFACE!=0 {volumes[i].shade.w=render.origin_point({0,v.shade.w,0},origin).y}
        volumes[i].light=sun_into(v,sun)
        if v.params.x>0 {
            for k in 0..<WISP_OCTAVES {
                volumes[i].cells[k],volumes[i].within[k]=wisp_lattice(state.drift[i],1/f64(v.params.x),k,origin,state.time)
            }
        }
    }
    return
}
#assert(size_of(Gpu_Volume)==288)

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
    shade:[3]f32,      // 1/m it takes of each colour of the light of the sun that crosses it: the medium in it is darker deeper
    glass:bool,        // the glass of its surface takes what it stops of the view: it adds its light, dimmed on its way to the eye in it, and dims nothing behind it
    top_ior:f32,       // over 1: the index of a still surface over it, which reflects of the light of the sun that enters it as Fresnel says (with shade) and bends it (Snell): the sun goes down it refracted
    surface:f32,       // with top_ior: the height of that surface (world y), where the light of the sun enters, above the box when the box keeps under waves; not finite: the top of the box
    diffuse_share:f32, // of shade, what it takes of diffuse light coming down (K / c); 0: as of the sun
    pattern:Sun_Pattern, // the light of the sun in it is gathered and spread as this says; of the first medium of a frame that has one
}

// How a surface over a medium gathers and spreads the light of the sun in it, at depths under the surface
// (caustics; Tessendorf §7.2.2: the shafts of the sun under water are the light scattered out of the same
// focused beams): a texture of the frame of another plugin, one layer a depth, which repeats across the world
// every `side` metres. The sun crosses the still surface, bent by its index, and lights a point as the
// texture says where it crossed, at the depth of the point.
Sun_Pattern :: struct {
    texture:render.Pass_Texture_Desc, // R16 floats in layers, square (as the world repeats it); no name: none
    depths:[SUN_PATTERN_LAYERS]f32,   // m under the surface of each layer, deeper each
    side:f32,    // m of the world across one repeat of the texture, anchored at the origin of the world
    surface:f32, // y of the still surface in the world
    ior:f32,     // of the surface
    local:render.Pass_Texture_Desc, // R16 floats, one layer a depth as texture: what scales it over a square of the world, as ripples there focus it; no name: none
    local_low:[2]f64,               // m: x and z of the lowest corner of that square in the world
    local_side:f32,                 // m across it
    strength:f32, // how much it changes the light of the sun: by 1 + (pattern - 1) strength
    // Patches of `patches` m of the world choose between it and a second reading turned by the angle of a
    // 3-4-5 triangle (fog_pattern.slang), whose grid it shares every 5 repeats; 0: one reading.
    patches:f32,
}

SUN_PATTERN_LAYERS :: 5

// Whether a medium's sun pattern can light it: a square texture of some layers over a repeat of the world.
sun_pattern_usable :: proc "contextless" (p:Sun_Pattern) -> bool {
    return p.texture.name!="" && p.texture.width>0 && p.texture.width==p.texture.height && p.side>0
}

// Of a sun pattern, what the light of the fog reads it by from the origin of the render (Gpu_Params).
@(private)
pattern_params :: proc "contextless" (p:Sun_Pattern,origin,sun:[3]f32) -> (at,depths,more,varied,look,crossing:[4]f32) {
    texels:=f32(p.texture.width)
    // The texel of the origin of the render: where the world repeats the texture, in f64.
    x,z:=f64(origin.x)/f64(p.side),f64(origin.z)/f64(p.side)
    at={texels/p.side,f32(x-math.floor(x))*texels,f32(z-math.floor(z))*texels,render.origin_point({0,p.surface,0},origin).y}
    depths={p.depths[0],p.depths[1],p.depths[2],p.depths[3]}
    more={p.depths[4],p.ior,f32(max(p.texture.layers,1)),-1}
    // Of the second reading: the texel of the origin where the turned grid repeats (5 repeats), and the origin
    // in turns of the patches.
    if p.patches>0 {
        tx,tz:=x/5,z/5
        px,pz:=f64(origin.x)/f64(p.patches),f64(origin.z)/f64(p.patches)
        varied={f32(tx-math.floor(tx))*5*texels,f32(tz-math.floor(tz))*5*texels,f32(px-math.floor(px)),f32(pz-math.floor(pz))}
    }
    look={p.strength,0,0,0}
    // Where the sun that reaches a point crossed the still surface: back along it, bent by the surface (Snell,
    // Tessendorf eq. 56-58), in metres of x and z for each metre under the surface.
    down:=linalg.refract(-sun,[3]f32{0,1,0},1/max(p.ior,1))
    rise:=max(-down.y,0.2)
    crossing={-down.x/rise,-down.z/rise,texels,f32(max(p.local.layers,1))}
    return
}

// fog.slang Fog_Params.
@(private)
Gpu_Params :: struct {
    grid:[4]u32, // columns, rows, slices, volumes
    kept:u32,    // the light of the frame before is there
    distance:f32,
    scale:f32,
    history:f32, // of a cell lit by its turn
    turns:u32,   // a cell whose light nothing changed is lit one frame in this many
    dry:u32,     // bit per dry box in the frame
    shade:u32,   // some volume takes the light of the sun
    far:u32,     // slices past the grid
    reach:f32,   // metres along the view where the last of them begins
    side:u32,    // render.Glass_Side of the nearest layer of glass, where fog_apply lays the fog
    glass:u32,         // bit per volume whose surface absorbs the background
    history_frame:f32, // of a cell lit every frame (HISTORY)
    pattern_map:[4]f32,    // x texels of the sun pattern a metre, y and z the texel of the origin of the render, w y of its surface there
    pattern_depths:[4]f32, // m under the surface of its layers 0 to 3
    pattern_more:[4]f32,   // x of layer 4, y the index of the surface, z layers, w the volume it lights (-1 none)
    pattern_local:[4]f32,  // of the square its local texture scales it over: x and z of its lowest corner from the origin of the render, z m across (0 none), w m of the patches of its second reading (0 none)
    pattern_varied:[4]f32, // of its second reading: xy the texel of the origin of the render where the turned grid repeats, zw the origin in turns of the patches
    pattern_look:[4]f32,   // x strength; yzw none
    pattern_crossing:[4]f32, // xy m of x and z back to where the sun crossed the surface, for each metre under it; z texels across the pattern, w layers of its local texture
    outlines:volume.Gpu_Outlines, // of the volumes
}
#assert(size_of(Gpu_Params)==176+size_of(volume.Gpu_Outlines))

// What the passes of each view draw the fog of the frame with.
@(storage,life="host")
Fog_Gpu :: struct {
    pipelines:[5]render.Pipeline, // the farthest depth of each column and of those around it, the light of the grid, integrating it, laying it over the image
    volumes:[CAPACITY]Gpu_Volume,
    drift:[CAPACITY][3]f32, // of the wisps of each variable volume, m/s
    count:int,
    turns:u32,
    time:f64,   // seconds of the world the frame shows
    dry:u32,    // bit per dry box in the frame
    shade:bool, // some volume of the frame takes the light of the sun
    outlines:volume.Gpu_Outlines,
    pattern:Sun_Pattern, // of the medium pattern_volume
    pattern_volume:i32,  // the volume whose sun pattern lights it; -1 none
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
    hidden:^core.Table(render.Hidden,.Read),parents:^core.Table(core.Parent,.Read),sections:^core.Table(scene.Scene_Reference,.Read),splines:^core.Table(volume.Spline,.Read),settings:core.Ref(Fog_Settings),app:^host.App,problems:^core.Problems,
    time:core.Time,frame:core.Frame_Time,
) {
    zones:=volume.Where{places,worlds,parents,sections,splines}
    state.count,state.dry,state.shade,state.outlines.count=0,0,false,{}
    state.pattern,state.pattern_volume={},-1
    state.turns=settings.turns==.Every_Fourth?4:1
    added:=core.take(&media.queue)
    if app.renderer==nil || core.count(volumes)==0 && len(added)==0 {return}
    // The media keep their room: the lowest priorities of the world are left out first.
    rows:[CAPACITY]i32
    for row in rows[:volume.ordered(zones,volumes,rows[:CAPACITY-min(len(added),CAPACITY)])] {
        e:=core.entity_at(volumes,int(row))
        fog:=core.at(volumes,int(row))
        // A clear Replace volume removes the lower-priority fog behind it.
        if !(fog.density>=0) || fog.density==0 && fog.zone.mode==.Add || render.is_hidden(hidden,parents,e) {continue}
        place,at,outline,_:=volume.placed(zones,e)
        if place.shape==.Unbounded {
            core.report(problems,e,"fog.volume","its Fog_Volume fills nothing: a fog fills a Volume of shape Box, Sphere, Plane or Outline; give its entity one, or for a haze over the whole world raise the mie of the air of the Sky")
            continue
        }
        if own,has:=core.get(places,e);time.playing && has && own.shape!=.Unbounded {
            if world,posed:=core.get(worlds,e);posed {at=render.drawn_transform(world,frame)}
        }
        volume_gpu(state,fog,place,at,outline)
    }
    for medium in added {medium_gpu(state,medium)}
    fog_submit(state,app)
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
        start={max(fog.start_distance,0),1,0,0},
    }
    // The base is over the lowest point of a box, a sphere or an outline.
    if place.shape==.Box || place.shape==.Sphere || place.shape==.Outline {entry.params.w=volume.bounds(place,at,outline).min.y}
    entry.params.w+=fog.base
    state.volumes[state.count]=entry
    state.drift[state.count]=fog.drift
    state.count+=1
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
        render.stage_pipeline(app.renderer,{stage=.Lit,shader="fog_far",name="fog far"}),
        render.stage_pipeline(app.renderer,{stage=.Lit,shader="fog_reach",name="fog reach"}),
        render.stage_pipeline(app.renderer,{stage=.Lit,shader="fog_light",name="fog light"}),
        render.stage_pipeline(app.renderer,{stage=.Lit,shader="fog_integrate",name="fog integrate"}),
        render.stage_pipeline(app.renderer,{stage=.Lit,shader="fog_apply",name="fog apply"}),
    }
    for pipeline in state.pipelines {if pipeline==0 {return}}
    render.frame_pass(app.renderer,.Lit,fog_record,state)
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
    shade:=medium.dry?[3]f32{}:linalg.max(medium.shade,0)
    top:=medium.dry || !(medium.top_ior>1) || !(medium.top_ior<1e6)?0:medium.top_ior
    bits:=(medium.dry?u32(CARVE_DRY):0)|(medium.carved?u32(CARVE_CARVED):0)|(medium.sun_only?u32(CARVE_SUN_ONLY):0)|(medium.glass?u32(CARVE_GLASS):0)
    finite:=medium.surface-medium.surface==0 // else the light enters at the top of the box
    surface:=finite?medium.surface:0
    if top>1 && finite {bits|=CARVE_SURFACE}
    state.drift[state.count]={}
    state.volumes[state.count]={
        volume=volume.gpu_volume(volume.box({0.5,0.5,0.5}),medium.box,{mode=.Add}),
        medium={color.r*density,color.g*density,color.b*density,density},
        params={0,clamp(medium.anisotropy,-0.95,0.95),0,low},
        carve={f32(medium.priority),f32(bits),medium.dry?0:max(shade.r,shade.g,shade.b),top},
        glow={0,0,0,medium.dry?0:max(medium.diffuse_share,0)},
        shade={shade.r,shade.g,shade.b,top>1?surface:0},
        start={0,top>1?mm.fresnel_diffuse_transmittance(top):1,0,0},
    }
    // A pattern repeats over a square of the world, read by texels of its width both ways: one that is not
    // square has no place in it, and lights nothing.
    if !medium.dry && sun_pattern_usable(medium.pattern) && state.pattern_volume<0 {
        state.pattern,state.pattern_volume=medium.pattern,i32(state.count)
    }
    if medium.dry {state.dry|=1<<u32(state.count)}
    state.count+=1
    state.shade||=(max(shade.r,shade.g,shade.b)>0 || top>1) && !medium.dry
    return true
}

@(private)
fog_record :: proc(pass:^render.Pass,user:rawptr) {
    state:=cast(^Fog_Gpu)user
    media:=render.media_grid(pass.width,pass.height)
    grid:=media.cells.xyz
    if grid.x==0 {return}
    // Past the grid, its cells keep what of the sun reaches each slice beyond it.
    light:=render.Pass_Texture_Desc{name="fog light",format=.RGBA16_Float,width=grid.x,height=grid.y,depth=grid.z+media.cells.w,history=true}
    medium:=render.Pass_Texture_Desc{name="fog medium",format=.RGBA16_Float,width=grid.x,height=grid.y,depth=grid.z}
    seen:=render.Pass_Texture_Desc{name=render.MEDIA_TEXTURE,format=.RGBA16_Float,width=grid.x,height=grid.y,depth=grid.z+media.cells.w}
    far:=render.Pass_Texture_Desc{name="fog far",format=.R32_Float,width=grid.x,height=grid.y,history=true}
    reach:=render.Pass_Texture_Desc{name="fog reach",format=.R32_Float,width=grid.x,height=grid.y}
    params:=Gpu_Params{grid={grid.x,grid.y,grid.z,u32(state.count)},distance=media.distance,scale=media.scale,history=math.pow(HISTORY,f32(state.turns)),turns=state.turns,dry=state.dry,shade=state.shade?1:0,far=media.cells.w,reach=media.reach,side=u32(pass.glass),history_frame=HISTORY,outlines=state.outlines}
    // In front of glass the grid of the view is lit already: the fog from the eye to the glass goes over it.
    if pass.glass==.Front {
        fog_apply(pass,state,&params,seen)
        return
    }
    // Keep each column's reach before dilation. Reprojection tests against
    // the wall that hid a cell in the previous frame, even at full rate.
    render.pass_timestamp(pass,"fog far")
    render.pass_surface_read(pass,0,.Linear_Depth)
    current,depth_kept:=render.pass_texture(pass,1,far)
    if !current {return}
    render.pass_pipeline(pass,state.pipelines[0])
    if !render.pass_params(pass,&params,size_of(params)) {return}
    render.pass_dispatch(pass,grid.x,grid.y)
    if state.turns!=1 {
        render.pass_texture(pass,0,far)
        if ok,_:=render.pass_texture(pass,1,reach);!ok {return}
        render.pass_pipeline(pass,state.pipelines[1])
        if !render.pass_params(pass,&params,size_of(params)) {return}
        render.pass_dispatch(pass,(grid.x+7)/8,(grid.y+7)/8)
        render.pass_texture(pass,3,reach)
    } else {
        // Not read: every cell is lit.
        render.pass_surface_read(pass,3,.Linear_Depth)
    }
    // The medium of each cell, and its light with what the frame before found where it was then.
    now,kept:=render.pass_texture(pass,0,light)
    before,_:=render.pass_texture(pass,1,light,previous=true)
    held,_:=render.pass_texture(pass,4,medium)
    if !now || !before || !held {return}
    if ok,_:=render.pass_texture(pass,9,far,previous=true);!ok {return}
    params.kept=kept && depth_kept?1:0
    // The sun pattern of a medium, or a texture of two layers that nothing reads.
    params.pattern_more.w=-1
    none:=render.Pass_Texture_Desc{name="fog no sun pattern",format=.R16_Float,width=1,height=1,layers=2}
    if state.pattern_volume>=0 && render.pass_texture_sample(pass,7,state.pattern.texture) {
        params.pattern_map,params.pattern_depths,params.pattern_more,params.pattern_varied,params.pattern_look,params.pattern_crossing=pattern_params(state.pattern,pass.origin,pass.sun_direction)
        params.pattern_more.w=f32(state.pattern_volume)
    } else {
        if ok,_:=render.pass_texture(pass,7,none);!ok || !render.pass_texture_sample(pass,7,none) {return}
    }
    // What scales the pattern over a square, or the same texture of two layers that nothing reads.
    p:=&state.pattern
    if state.pattern_volume>=0 && p.local.name!="" && p.local_side>0 && render.pass_texture_sample(pass,8,p.local) {
        params.pattern_local={f32(p.local_low.x-f64(pass.origin.x)),f32(p.local_low.y-f64(pass.origin.z)),p.local_side,0}
    } else if ok,_:=render.pass_texture(pass,8,none);!ok || !render.pass_texture_sample(pass,8,none) {return}
    if state.pattern_volume>=0 {params.pattern_local.w=max(p.patches,0)}
    render.pass_timestamp(pass,"fog light")
    render.pass_surface_read(pass,5,.Shadow_Atlas)
    render.pass_surface_read(pass,6,.Linear_Depth)
    render.pass_pipeline(pass,state.pipelines[2])
    volumes:=volumes_relative(state,pass.origin,pass.sun_direction)
    for &v,i in volumes[:state.count] {
        if u32(v.carve.y)&CARVE_GLASS!=0 {params.glass|=1<<u32(i)}
    }
    if !render.pass_params(pass,&params,size_of(params)) || !render.pass_upload(pass,2,&volumes,state.count*size_of(Gpu_Volume)) {return}
    render.pass_dispatch(pass,(grid.x+3)/4,(grid.y+3)/4,(grid.z+media.cells.w+3)/4)
    // From the eye along each column, through the grid and past it: the light that reaches it and what is let through.
    render.pass_texture(pass,0,light)
    if ok,_:=render.pass_texture(pass,1,seen);!ok {return}
    render.pass_texture(pass,2,medium)
    render.pass_timestamp(pass,"fog integrate")
    render.pass_pipeline(pass,state.pipelines[3])
    if !render.pass_params(pass,&params,size_of(params)) || !render.pass_upload(pass,3,&volumes,state.count*size_of(Gpu_Volume)) {return}
    render.pass_dispatch(pass,(grid.x+7)/8,(grid.y+7)/8)
    fog_apply(pass,state,&params,seen)
}

// The fog over the image, to the depth of each pixel: with glass in view, on
// the side of its nearest layer of the pass.
@(private)
fog_apply :: proc(pass:^render.Pass,state:^Fog_Gpu,params:^Gpu_Params,seen:render.Pass_Texture_Desc) {
    render.pass_image_bind(pass,0)
    if ok,_:=render.pass_texture(pass,1,seen);!ok {return}
    render.pass_surface_read(pass,2,.Linear_Depth)
    render.pass_surface_read(pass,4,.Glass_Depth)
    render.pass_timestamp(pass,"fog over glass" if pass.glass==.Front else "fog apply")
    render.pass_pipeline(pass,state.pipelines[4])
    if !render.pass_params(pass,params,size_of(params^)) {return}
    render.pass_dispatch(pass,(pass.width+7)/8,(pass.height+7)/8)
}
