package fluid_media

import "core:math"
import "mirai:core"
import render "mirai:engine/render"
import volume "mirai:engine/volume"

// The gas of a Gas_Column seen as an instrument sees it, over the resolved image of each view (the Post stage,
// before the tonemap): light crossing a gas bends toward where its index of refraction is higher, by
//     eps_y = (1/n) integral dn/dy dz        (Settles 2001, Schlieren and Shadowgraph Techniques, eq. 2.4)
// along its path. The column's index varies with its height only, so only its vertical gradient bends light; seen
// along a ray, the bend's share across the image's vertical is the cosine between the world's up and the image's.
// A candle's plume (gas.odin, candle_plume) adds its own deficiency of n around its axis, which bends light every
// way across the ray.
// - Schlieren: a knife edge at the focus of the light cuts what a bend moves into it, so the image brightens or
//   darkens by C = f2 eps / a (eq. 3.6), eps the bend across the knife: a horizontal knife (Knife_Edge.Horizontal)
//   takes the bend across the image's vertical, which the surface of a pit makes; a vertical one the bend across
//   its horizontal, which a rising plume makes. f2 is SCHLIEREN_FOCAL, a Fluid_Media_Settings.knife (mm) or
//   SCHLIEREN_CUT; C is clamped where the knife takes all of the light or none.
// - Shadowgraph: a bend that grows across the image spreads the light and one that falls gathers it, by
//   dE/E = g d(eps)/dy (eq. 6.10, Hannes's form, parallel light) at a screen SHADOW_DISTANCE away; across both of
//   the image's axes, g times the integral of the Laplacian of n across the ray.
// The instrument is declared: f2 = 1 m, a = 0.5 mm, a shadowgraph screen 5 m away. The image takes 1 + C, in [0, 2].

SCHLIEREN_FOCAL :: f32(1)     // m, of the second mirror
SCHLIEREN_CUT :: f32(0.5e-3)  // m of the light source's image the knife leaves
SHADOW_DISTANCE :: f32(5)     // m from the gas to the screen
SCHLIEREN_COLUMNS :: 4        // columns a frame shows
SCHLIEREN_STEPS :: 32         // samples along a ray through a column
SCHLIEREN_PLUMES :: 4         // candles' plumes a frame shows

// Which bends the schlieren's knife takes: Horizontal, those across the image's vertical; Vertical, across its
// horizontal.
Knife_Edge :: enum u8 {Horizontal, Vertical}

// fluid_media_schlieren.comp.slang Schlieren_Column.
@(private)
Gpu_Column :: struct {
    box:[4]f32,  // xyz the middle of its Volume, relative to the frame's origin; w the y of its bottom, relative
    size:[4]f32, // x and y its half sizes across x and z, z its height, w its layers' thickness
    layers:[GAS_LAYERS]f32, // n - 1 of each, bottom first
}
#assert(size_of(Gpu_Column)==32+4*GAS_LAYERS)

// fluid_media_schlieren.comp.slang Schlieren_Plume.
@(private)
Gpu_Plume :: struct {
    at:[4]f32,   // xyz its source, the flame, relative to the frame's origin; w F* (m4/s3)
    look:[4]f32, // x n - 1 of the air around it, y PLUME_HEIGHT, z PLUME_ALPHA, w PLUME_DEFICIT_MOST
}

// fluid_media_schlieren.comp.slang Schlieren_Params.
@(private)
Gpu_Params :: struct {
    image:[4]f32, // xy size of the image, zw its inverse
    look:[4]f32,  // x 1 schlieren, 2 shadowgraph; y f2 / a (1/rad); z g (m); w columns
    more:[4]f32,  // x plumes, y 1 for a vertical knife
}
#assert(size_of(Gpu_Params)==48)

// What the pass of a frame draws: the columns as the GPU takes them, by the origin of the frame they were placed for.
@(storage,life="host")
Schlieren_Gpu :: struct {
    pipeline:render.Pipeline,
    columns:[SCHLIEREN_COLUMNS]Gpu_Column,
    places:[SCHLIEREN_COLUMNS][3]f32, // of each, in the world
    count:int,
    plumes:[SCHLIEREN_PLUMES]Gpu_Plume,
    sources:[SCHLIEREN_PLUMES][3]f32, // of each, in the world
    plume_count:int,
    view:Gas_View,
    cut:f32,
    knife:Knife_Edge,
}

// The columns of the frame and its node, while the gas is seen.
@(step="render",loops="game editor")
schlieren_render :: proc(
    state:^Schlieren_Gpu,columns:^core.Table(Gas_Column,.Read),substances:^core.Table(Fluid_Substance,.Read),
    volumes:^core.Table(volume.Volume,.Read),worlds:^core.Table(core.World_Transform,.Read),media:core.Records(Fluid_Medium),
    candles:^core.Table(Gas_Candle,.Read),settings:core.Ref(Fluid_Media_Settings),renderer:^render.Renderer,
) {
    state.count,state.plume_count=0,0
    state.view=settings.ptr!=nil?settings.view:.Schlieren
    data:=settings.ptr!=nil?settings.gas_data:.Papers
    state.cut=settings.ptr!=nil && settings.knife>0?settings.knife*1e-3:SCHLIEREN_CUT
    state.knife=settings.ptr!=nil?settings.knife_edge:.Horizontal
    if renderer==nil || state.view==.Off || core.count(columns)==0 {return}
    for row in 0..<core.count(columns) {
        if state.count>=SCHLIEREN_COLUMNS {break}
        e:=core.entity_at(columns,row)
        c:=core.at(columns,row)
        box,has_box:=core.get(volumes,e)
        at,has_at:=core.get(worlds,e)
        s,has_s:=core.get(substances,e)
        if !c.filled || !has_box || !has_at || !has_s {continue}
        _,_,centre,across,ok:=gas_box(at,box)
        if !ok {continue}
        medium,found:=core.record_get(media,s.medium)
        if !found {continue}
        gas:=max(medium.refractive_index[1]-1,0)
        pressure:=s.pressure>0?s.pressure:GAS_PRESSURE_STP
        g:=&state.columns[state.count]
        column:=c
        for k in 0..<GAS_LAYERS {g.layers[k]=gas_layer_refractivity(&column,k,gas,pressure,data)}
        g.size={across.x,across.y,c.height,c.height/GAS_LAYERS}
        state.places[state.count]={centre.x,c.bottom,centre.z}
        state.count+=1
    }
    // The plumes of the candles that burn in a column, over their flames, in the air of their layer.
    if settings.ptr==nil || settings.plume==.Drawn && settings.candle!=.Off {
        for row in 0..<core.count(candles) {
            if state.plume_count>=SCHLIEREN_PLUMES {break}
            candle:=core.at(candles,row)
            place,placed:=core.get(worlds,core.entity_at(candles,row))
            if !placed || !(candle.flame>0) {continue}
            air:=f32(2.77e-4) // Ciddor's standard air at 15 C, without a column under it
            for i in 0..<state.count {
                g:=state.columns[i]
                p:=state.places[i]
                if abs(place.position.x-p.x)<=g.size.x && abs(place.position.z-p.z)<=g.size.y {
                    f:=clamp(int((place.position.y-p.y)/g.size.w),0,GAS_LAYERS-1)
                    air=g.layers[f]
                }
            }
            heat:=candle_heat(candle.burn>0?candle.burn:CANDLE_BURN,candle.flame)
            state.plumes[state.plume_count]={at={0,0,0,plume_flux(heat,GAS_PRESSURE_STP)},look={air,PLUME_HEIGHT,PLUME_ALPHA,PLUME_DEFICIT_MOST}}
            state.sources[state.plume_count]=place.position
            state.plume_count+=1
        }
    }
    if state.count==0 {return}
    state.pipeline=render.stage_pipeline(renderer,{stage=.Post,shader="fluid_media_schlieren",name="fluid_media_schlieren"})
    // 0 while the shaders in use have no such stage: a generation made without the plugin.
    if state.pipeline==0 {return}
    uses:=[?]render.Render_Use{{resource=.Image},{resource=.Image_Next,access=.Write},{resource=.Opaque_Depth}}
    render.frame_node(renderer,{stage=.Post,name="fluid_media schlieren",uses=uses[:],record=schlieren_record,user=state})
}

@(private)
schlieren_record :: proc(pass:^render.Pass,user:rawptr) {
    state:=cast(^Schlieren_Gpu)user
    width,height:=pass.output_width,pass.output_height
    if state.count==0 || width<1 || height<1 {return}
    columns:=state.columns
    for i in 0..<state.count {
        p:=state.places[i]-pass.origin
        columns[i].box={p.x,0,p.z,p.y}
        columns[i].box.y=p.y+0.5*columns[i].size.z
    }
    plumes:=state.plumes
    for i in 0..<state.plume_count {
        p:=state.sources[i]-pass.origin
        plumes[i].at.xyz=p
    }
    params:=Gpu_Params{
        image={f32(width),f32(height),1/f32(width),1/f32(height)},
        look={state.view==.Schlieren?1:2,SCHLIEREN_FOCAL/state.cut,SHADOW_DISTANCE,f32(state.count)},
        more={f32(state.plume_count),state.knife==.Vertical?1:0,0,0},
    }
    render.pass_timestamp(pass,"fluid_media schlieren")
    render.pass_resource(pass,0,.Image)
    if !render.pass_resource(pass,1,.Image_Next) {return}
    render.pass_resource(pass,2,.Opaque_Depth)
    if !render.pass_upload(pass,3,&columns,state.count*size_of(Gpu_Column)) {return}
    if !render.pass_upload(pass,4,&plumes,max(state.plume_count,1)*size_of(Gpu_Plume)) {return}
    render.pass_pipeline(pass,state.pipeline)
    if !render.pass_params(pass,&params,size_of(Gpu_Params)) {return}
    render.pass_dispatch(pass,(width+7)/8,(height+7)/8)
}

// The bend (rad) across the image's vertical of light that crosses `length` m of a column whose index grows
// `gradient` (1/m) upward, the image's up at `angle` from the world's: Settles eq. 2.5 for a uniform gradient, the
// CPU's form of what the pass integrates.
schlieren_bend :: proc "contextless" (gradient,length,angle:f32) -> f32 {
    return gradient*length*math.cos(angle)
}

// The image's 1 + C at a bend: the schlieren's contrast f2 eps / a (Settles eq. 3.6) clamped to the knife's [0, 2].
schlieren_contrast :: proc "contextless" (bend:f32,cut:=SCHLIEREN_CUT) -> f32 {
    return clamp(1+SCHLIEREN_FOCAL/cut*bend,0,2)
}
