package water

import "core:math"
import "core:math/linalg"
import "core:os"
import "mirai:asset"
import "mirai:core"
import "mirai:engine/camera"
import "mirai:engine/input"
import render "mirai:engine/render"
import "mirai:engine/scene"
import "mirai:engine/volume"
import "mirai:host"
import "mirai:std/base"
import geom "mirai:std/geom"
import mm "mirai:std/math"
import fog "plugins:fog/runtime"
import phys "plugins:physics/runtime"
import shaders "plugins:water/runtime/shaders"

// Water: the Fluid rows of the physics drawn as water, from the same
// fluids the physics floats bodies in. Each surface is a solid of the glass
// of the renderer: a plane, an open grid around the camera on its waves; a
// box, a lake in its basin, that grid cut at its walls; a river, a ribbon
// along its path (river.odin). Under a plane and a box, a medium of the fog
// plugin that scatters the light that crosses it; the dry boxes take it out of
// where they are, and their floor of air under a surface is a surface of its
// own. The bodies, the caustic pattern of the sun and the band of the waves
// around the camera go to the renderer as the bodies of media of the frame
// (render.frame_media): everything under the water takes the light it lets
// through on its way down, with the caustics of the sun. A volume draws as
// WATER_DEFAULT unless its entity has a Water. A Water on a Volume without a
// Fluid draws no surface: it is a zone where the water around looks another
// way (zones.odin).

CAPACITY :: 8 // fluids a frame draws: those nearest the view (water_nearest)
ROOMS :: render.MEDIA_CUTS // dry rooms that open them, the same way
#assert(CAPACITY==render.MEDIA_BODIES)
SURFACE_PROGRAM :: "Water_Surface"
WATER_IOR :: f32(1.333)
CAUSTIC_TEXELS :: 256 // across one repeat of the pattern where the light lands, water.slang WATER_CAUSTIC_TEXELS
CAUSTIC_SAMPLES :: 2*CAUSTIC_TEXELS // of the surface across it, water.slang WATER_CAUSTIC_SAMPLES: light that spreads up to twice as wide still reaches every texel
OVER_CELLS :: [2]u32{48,27} // the view is drawn in to find where that line shows, water_over.vert OVER_CELLS
LENS_WIDTH :: f32(0.01) // m of the surface over and under the near plane where its line shows on the lens

@(component,description="How the water of the Fluid of this entity looks: the material of its surface, and of its solid what it absorbs and scatters. A Fluid without it looks as the default. On an entity with a Volume and no Fluid, a zone where the water it lies in absorbs, scatters and takes the sun as it says.")
Water :: struct {
    material:base.Asset_Id,                          // of its surface and its solid; zero: a glass of water with the program of Water_Settings and the values below
    attenuation_color:[3]f32 `mirai:"color"`,        // what the water leaves of white light that crosses attenuation_distance of it
    attenuation_distance:f32 `mirai:"min=0,unit=m"`,
    scatter_color:[3]f32 `mirai:"color"`,            // of what it stops, the share it scatters towards the eye; under opacity, the color of its surface too
    opacity:f32 `mirai:"min=0,max=1"`,               // hides what lies under the surface from above; under 1, a view from under it still sees the sky through it whole (0: clear transmission, <1 keeps dry-box glass cuts, 1: opaque surface)
    roughness:f32 `mirai:"min=0,max=1"`,             // surface roughness of the water (0: default 0.02 smooth water; higher values give a softer, stylized satin sheen)
    caustics:f32 `mirai:"min=0,max=4"`,              // how much the pattern of light under the surface changes the light of the sun: 1 as the surface makes it; over 1 only its bright lines grow, which adds light
    caustics_size:f32 `mirai:"min=0.25,max=8"`,       // how much wider that pattern is than the small waves of the surface make it: wider, its light and shade lie farther apart and it stays plain deeper down. A spectral ocean makes its own
    caustics_speed:f32 `mirai:"min=0,max=4"`,         // of the speed of real waves of that size, how fast it moves; Fluid_Waves do not change it. A spectral ocean moves its own
    start_distance:f32 `mirai:"min=0,unit=m"`,       // from a camera under the surface, or in a zone of the water: nearer than this the view through it is clear, and past it the water absorbs and scatters as it says (0: from the eye). What light comes down through it, and its look from above, stay
    loss_map:base.Asset_Id `mirai:"section=Map,kind=.tex"`, // of a water with a Fluid, from place to place over map_bounds: rgb the 1/m it absorbs in place of its attenuation, a what its caustics are times
    scatter_map:base.Asset_Id `mirai:"kind=.tex"`,   // the same of what it scatters: rgb the 1/m, no more than it absorbs, in place of its scatter_color, a what the light of the sun is times in it
    map_bounds:[4]f32 `mirai:"unit=m"`,              // of the maps in the world: x and z of their lowest corner, then their size along x and z; past it their border goes on. Without size: the box of a Fluid that ends, seen from above
    foam_bias:f32 `mirai:"section=Foam,min=-1,max=1"`, // of a spectral ocean: foam gathers where the Jacobian of its surface is under it; 0 where the crests fold over (Tessendorf eq. 45)
    foam_rate:f32 `mirai:"min=0"`,                   // how fast it gathers, a second, for each unit the Jacobian is under foam_bias
    foam_decay:f32 `mirai:"min=0,unit=s"`,           // it, and the wake of a body on any water, fades by 1/e in this long
    shore_foam:f32 `mirai:"min=0,unit=m"`,           // depth of contact foam against opaque surfaces (0 disables it)
    sun_scale:f32 `mirai:"section=Zone,min=0,max=4"`, // of a zone: what the light of the sun is times in its water, 0 in a cave it does not reach; an Add zone dims it over what is below
    ambient_scale:f32 `mirai:"min=0"`,              // the same of the light around of the sky, which reaches what no GI probes light; the light of the probes and the lamps stay
    zone:volume.Zone,                                // of a Water with a Volume and no Fluid: how it meets the water around, over its blend, and other zones
}

// The Surface program of the water without a material of its own; "" is
// SURFACE_PROGRAM. Another plugin that draws more on that surface names its
// own program here, one that takes the parameters of Water_Surface; a name no
// program has is SURFACE_PROGRAM.
@(storage,life="setting")
Water_Settings :: struct {
    surface_program:[asset.MATERIAL_NAME_BYTES]u8 `mirai:"text"`,
    // Quality: each spares GPU time for less of the light under the water; off, the physical side (water_savings).
    shafts_unpatterned:Water_Saving `mirai:"section=Quality"`, // the shafts of the sun in the water are even, not gathered and spread as the caustics are ([T] 7.2.2): spares about 0.5 ms of the fog's light on an RX 580
    caustics_sharp:Water_Saving, // the caustic planes are as sharp as a point sun makes them, not blurred by the disc of the sun: spares about 0.05 ms
    light_unrippled:Water_Saving, // the light under the water crosses the surface as if the ripples the bodies make were not on it: spares the focus of the ripples
}

// Auto: on where the graphics settings of the machine already spare what it adds to.
Water_Saving :: enum u8 {Auto,On,Off}

// What the light under the water of a frame spares.
Water_Savings :: struct {shafts_even,sharp,unrippled:bool}

// What Water_Settings spare on a machine of these graphics: what they say, and of what is Auto the shafts with
// the coarsest cells of the fog, which are wider than the pattern, and the sharper sun and the ripples with the
// shadows of the sun at their coarsest.
water_savings :: proc "contextless" (settings:Water_Settings,graphics:render.Graphics_Settings) -> Water_Savings {
    on :: proc "contextless" (saving:Water_Saving,auto:bool) -> bool {return saving==.Auto?auto:saving==.On}
    coarse:=graphics.shadows<=.Low
    return {on(settings.shafts_unpatterned,graphics.volumetric_fog<=.Medium),on(settings.caustics_sharp,coarse),on(settings.light_unrippled,coarse)}
}

CLEAR_VIEW :: f32(1e9) // m, past what any view reaches: a view clear so far sees no haze of the water
CAUSTIC_CASCADE :: 2 // the cascade of a spectral ocean whose maps make its caustic pattern, one repeat of its patch

WATER_DEFAULT :: Water{attenuation_color={0.3,0.7,0.75},attenuation_distance=4,scatter_color={0.1,0.6,0.7},caustics=1,caustics_size=2,caustics_speed=0.4,foam_bias=0.4,foam_rate=20,foam_decay=2.5,sun_scale=1,ambient_scale=1,zone=volume.ZONE_DEFAULT}

// water_waves.slang Water_Body: a fluid of the frame.
@(private)
Gpu_Body :: struct {
    to_box:[3][4]f32, // rows: from the world to its box, whose sides are 1
    surface:[4]f32,   // x the height of its still surface; y what it fills of its box (render.media_fill); z how many places of the light of the frame outrank it (media_publish), w priority
    look:[4]f32,      // x caustics, y the share of absorption diffuse light takes (diffuse_share), z the index of refraction of its surface, w its waves
    absorption:[4]f32, // xyz 1/m it takes of red, green and blue light; w of the spectral ocean how far its waves reach, else 0
    waves:[phys.FLUID_WAVES][4]f32, // physics.Wave_Term: k along x and z, amplitude, across; of the ocean, of each cascade its side and the origin in repeats of it (ocean_relative)
    phases:[2][4]f32, // of each wave, at the origin of the pass and the time of the frame; of the ocean the textures of its maps A and B
    ripples:[4]f32,   // of a plane with ripples (phys.fluid_ripples): x 1, y m of a cell, z and w x and z of the lowest corner of their grid; else 0
}
#assert(size_of(Gpu_Body)==272)

@(private)
is_plane :: proc "contextless" (b:Gpu_Body) -> bool {return b.surface.y==f32(render.Media_Shape.Plane)}

// A dry room of the frame: what the light, the fog and the glass of the surfaces under its priority cut by.
@(private)
Room :: struct {
    media:render.Media_Body,
    box:mm.Transform, // whose sides are its scale
    priority:i32,
    entity:core.Entity,
}

// What the light under a water takes from its Water besides its Gpu_Body.
@(private)
Body_Optics :: struct {
    albedo:[3]f32, // of what it stops, the share it scatters
    maps:render.Media_Map,
}

// The waters and the rooms of the frame for the light that crosses them (render.frame_media): highest priority
// first, a water before a room of the same priority (a room must outrank the water it carves), up to the last water; the caustic pattern of the
// first water with caustics, with the focus of its ripples, and the band of the waves of the first plane with
// waves around the camera.
@(private)
media_publish :: proc(state:^Water_Gpu,renderer:^render.Renderer) {
    order:[CAPACITY]int
    for body,i in state.bodies[:state.count] {
        // Equal priorities keep the order of the fluids.
        j:=i
        for j>0 && body.surface.w>state.bodies[order[j-1]].surface.w {
            order[j]=order[j-1]
            j-=1
        }
        order[j]=i
    }
    bodies:[CAPACITY+ROOMS]render.Media_Body
    placed:[CAPACITY]int // where each body of the frame goes among them
    count,room:=0,0
    for i in order[:state.count] {
        b,optics:=&state.bodies[i],state.optics[i]
        for ;room<state.room_count && f32(state.rooms[room].priority)>b.surface.w;room+=1 {
            bodies[count]=state.rooms[room].media
            count+=1
        }
        placed[i],b.surface.z=count,f32(count)
        bodies[count]={
            to_box=b.to_box,still=b.surface.x,shape=render.Media_Shape(min(b.surface.y,f32(render.Media_Shape.Capsule))),
            ior=b.look.z,loss=b.absorption.xyz,diffuse_share=b.look.y,albedo=optics.albedo,forward=MEDIUM_FORWARD,optics=optics.maps,
            reach=i==ocean_body(state)?b.absorption.w:phys.waves_reach(state.waves[i]),
        }
        count+=1
    }
    pattern:render.Media_Pattern
    t:=&state.ocean_textures
    // Only of the textures the frame writes before the light reads them (under_record).
    if state.caustic && state.pattern_body>=0 && state.pipelines.caustics!=0 && state.pipelines.photons!=0 && t.caustics[0]!=0 && t.caustics[1]!=0 {
        b:=state.bodies[state.pattern_body]
        pattern={body=placed[state.pattern_body],planes=t.caustics,depths=CAUSTIC_DEPTHS,side=state.caustic_side,
            strength=b.look.x,shafts_even=state.pipelines.mips==0}
        // The detail waves read it twice; a cascade of the ocean once.
        if state.caustic_body<0 {pattern.patches=CAUSTIC_PATCHES}
        if state.pattern_body==state.ripple_body && state.focused && state.pipelines.focus!=0 {
            pattern.focus,pattern.focus_low,pattern.focus_side=t.focus,state.ripple_low,b.ripples.y*phys.RIPPLE_CELLS
        }
    }
    band:render.Media_Band
    if state.band_body>=0 && state.pipelines.band!=0 && t.band!=0 {
        band={body=placed[state.band_body],texture=t.band,low=state.band_low,side=BAND_SIDE,reach=bodies[placed[state.band_body]].reach}
    }
    render.frame_media(renderer,bodies[:count],pattern,band,state.zones[:state.zone_count])
}

RIPPLE_GRID :: phys.RIPPLE_CELLS*phys.RIPPLE_CELLS

// The height of the surface drawn over the eye: of its plane's Gerstner waves or of the spectral ocean at
// the time of the frame, with the ripples the bodies make on it as the sheet draws them; a plane drawn flat
// (a second spectral sea) at its still height; else, or out of the reach of the waves, as physics.
@(private)
eye_surface :: proc(state:^Water_Gpu,fluids:[]phys.Fluid_Info,entity:core.Entity,eye:[3]f32,physics:f32) -> f32 {
    for &info,i in fluids {
        if info.entity!=entity || info.desc.shape!=.Plane || info.desc.density<=0 {continue}
        still:=info.desc.position.y
        waves:=&info.desc.waves
        // Out of the reach of the waves the eye is over or under all of them at either time.
        if abs(eye.y-still)>phys.waves_reach(waves^) {return physics}
        rippled:=i==state.ripple_body?eye_ripple(state,eye.x,eye.z):0
        if waves.model==.Fourier {
            o:=state.ocean
            if o==nil || o.slot!=i+1 {return still}
            if len(o.kept)==0 {return physics}
            if height,computed:=o.eye_height.?;computed && eye==o.eye {return height}
            h,_:=phys.spectrum_surface_at(o.kept[:],o.now[:],&o.spectrum,state.time,f64(eye.x),f64(eye.z))
            if eye==o.eye {o.eye_height=still+h+rippled}
            return still+h+rippled
        }
        if waves.count==0 {return still+rippled}
        origin:=phys.wave_origin(eye.x,eye.z)
        terms,count:=phys.wave_terms(waves,state.time,origin)
        h,_:=phys.wave_surface(terms[:count],eye.x-f32(origin.x),eye.z-f32(origin.y))
        return still+h+rippled
    }
    return physics
}

// The ripples of the frame over (x, z), between the middles of their cells as the sheet draws them
// (water_sheet.comp.slang sheet_ripple) and the physics takes them; 0 off their grid or without them.
@(private)
eye_ripple :: proc "contextless" (state:^Water_Gpu,x,z:f32) -> f32 {
    N::phys.RIPPLE_CELLS
    if !state.rippled || !(state.ripple_cell>0) {return 0}
    u,v:=f32(f64(x)-state.ripple_low.x)/state.ripple_cell-0.5,f32(f64(z)-state.ripple_low.y)/state.ripple_cell-0.5
    i0,j0:=int(math.floor(u)),int(math.floor(v))
    fu,fv:=u-f32(i0),v-f32(j0)
    at :: proc "contextless" (state:^Water_Gpu,i,j:int) -> f32 {
        if i<0 || j<0 || i>=N || j>=N {return 0}
        return state.ripples[j*N+i]
    }
    return (at(state,i0,j0)*(1-fu)+at(state,i0+1,j0)*fu)*(1-fv)+(at(state,i0,j0+1)*(1-fu)+at(state,i0+1,j0+1)*fu)*fv
}

// water.slang Water_Params.
@(private)
Gpu_Params :: struct {
    count:u32,
    lens:f32,
    ior:f32, // of the surface the caustic pattern is made for
    caustic_body:i32,    // the spectral ocean the pattern is made of, among the bodies; -1: the detail waves
    caustic_cascade:u32, // its cascade
    caustic_side:f32,    // m: the repeat of the pattern
    flags:u32,           // WATER_CAUSTICS_SHARP, WATER_LIGHT_UNRIPPLED
    sun_radius:f32,      // radians: the angular radius of the sun over the water (render.sun_radius)
    caustic_pace:f32,    // of the detail waves of the pattern, their time over that of the surface
    band_body:i32,       // the plane whose band of waves water_band.comp writes; -1 none
    band_texel:f32,      // m across a texel of the band
    band_low:[2]f32,     // x and z of the lowest corner of its square, relative to the origin of the pass
}

WATER_CAUSTICS_SHARP :: u32(1) // Gpu_Params.flags: the caustic planes of a point sun (Water_Settings.caustics_sharp)
WATER_LIGHT_UNRIPPLED :: u32(2) // Gpu_Params.flags: the light under the water does not see the ripples (Water_Settings.light_unrippled)
CAUSTIC_PLANES :: 5 // layers of the caustic pattern, one a depth (water.slang WATER_CAUSTIC_DEPTHS)
// Even if the entire repeat focuses onto one texel, its fixed-point sum fits.
#assert(CAUSTIC_SAMPLES*CAUSTIC_SAMPLES*8192<=max(u32)) // water.slang WATER_PHOTON_UNITS
#assert(CAUSTIC_TEXELS&(CAUSTIC_TEXELS-1)==0)
CAUSTIC_DEPTHS :: [CAUSTIC_PLANES]f32{1.5,3,6,12,24} // water.slang WATER_CAUSTIC_DEPTHS
CAUSTIC_PATCHES :: f32(280)                 // m: water.slang WATER_CAUSTIC_PATCHES
DETAIL_SIZE :: f32(8) // m: water.slang WATER_DETAIL_SIZE, the repeat of the detail waves

RIPPLE_FOCUS_TEXELS :: 128 // across the focus of the ripples (water_ripple_caustics.comp WATER_RIPPLE_FOCUS_TEXELS)

BAND_SIDE :: f32(128) // m around the camera, at every detail

@(private)
band_size :: proc "contextless" (detail:render.Detail) -> (texels:u32,texel:f32) {
    texels=detail<=.Medium?128:256
    return texels,BAND_SIDE/f32(texels)
}

@(storage,life="host")
Water_Gpu :: struct {
    surface:base.Asset_Id, // the generated grid of the planes
    made:bool,             // surface was asked for
    pipelines:struct {photons,caustics,mips,band,focus,over:render.Pipeline},
    bodies:[CAPACITY]Gpu_Body,
    boxes:[CAPACITY]mm.Transform,
    kept:[CAPACITY]phys.Fluid_Info,     // the fluid each body was made of
    waves:[CAPACITY]phys.Surface_Waves, // of each body, in the world
    optics:[CAPACITY]Body_Optics,
    count:int,
    rooms:[ROOMS]Room, // the highest priority first and, of equal ones, by entity: the same room keeps its place as the view moves
    room_count:int,
    zones:[render.MEDIA_ZONES]render.Media_Zone, // where the water of the frame is another, in the order they apply (zones.odin)
    zone_bounds:[render.MEDIA_ZONES]mm.Aabb,     // of each, in the world; without end where it has none
    zone_starts:[render.MEDIA_ZONES]f32,         // of each, its Water.start_distance
    zone_count:int,
    time:f64,     // s of the simulation the waves of the frame are at
    wet:bool,     // some water of the frame has what is under it shown
    caustic:bool, // some fluid of the frame has caustics
    ior:f32,      // of the first fluid of the frame with caustics
    caustic_body:i32, // that fluid when it is the spectral ocean and its own maps make the pattern; else -1
    caustic_side:f32, // m: the repeat of the pattern
    caustic_pace:f32, // of the detail waves of the pattern, their time over that of the surface
    pattern_body:int, // the body of the frame the caustic pattern lies under: the first water with caustics; -1 none
    band_body:int,    // the plane of the frame whose band of waves the frame writes around the camera; -1 none
    band_texels:u32,
    band_texel:f32,
    band_low:[2]f64,  // m: x and z of the lowest corner of that band in the world
    focused:bool,     // the frame writes the focus of the ripples of ripple_body
    unbanded:bool,    // MIRAI_WATER_BAND=0, read once (a measurement switch, D5 P2): no band, the mean surface everywhere
    ripples:[RIPPLE_GRID]f32, // the heights of the ripples of the plane ripple_body, row by row from their lowest cell
    wakes:[RIPPLE_GRID]f32,   // the foam the bodies leave on their way, in the same cells (wakes_step)
    wakes_time:f64,           // s: the time of the frame they are of
    ripple_body:int,          // the body of the frame whose ripples those are; -1 none
    ripple_low:[2]f64,        // m: x and z of the lowest corner of their grid in the world
    ripple_cells:[2]i32,      // the world cell of that corner
    ripple_cell:f32,          // m of a cell of their grid
    rippled:bool,             // ripples holds those of a water this frame (of ripple_body, or of a river)
    ripple_textures:bool,     // ocean_textures has the textures of the ripples (ripples_prepare)
    savings:Water_Savings,
    sun_radius:f32,   // radians, of the renderer
    looks:[CAPACITY]Water_Look,
    look_count:int,
    waters_seen:core.Seen, // the Water rows the looks were made with
    looks_seen:u64, // and the rounds of the assets
    sheets:[CAPACITY]Sheet,
    ribbons:[CAPACITY]Ribbon,
    sheet_pipeline:render.Pipeline,
    frame:u64,
    fluids:[dynamic]phys.Fluid_Info, // every fluid and dry room of the frame, among which the nearest are drawn: grows with them
    oceans:[OCEAN_WORLDS]Water_Ocean, // of each world, its first plane of the model Fourier (ocean.odin)
    ocean:^Water_Ocean,               // that of the world of the frame; nil without one
    ocean_ready:bool,                 // its maps are written in this frame
    ocean_textures:Ocean_Textures,    // the oceans copy their maps and foam into, and the light under the water reads
}

water_gpu_free :: proc(state:^Water_Gpu) {
    delete(state.fluids)
    state.fluids=nil
    for &o in state.oceans {ocean_free(&o)}
    ocean_textures_free(&state.ocean_textures)
    state.ocean=nil
}

// Moves to the front of fluids the `count` nearest a point (0 m inside
// their bounds), nearest first; at the same distance, by entity and then by
// handle, whatever order the physics lists them in. The count it moved.
water_nearest :: proc "contextless" (fluids:[]phys.Fluid_Info,at:[3]f32,count:int) -> int {
    distance :: #force_inline proc "contextless" (info:phys.Fluid_Info,at:[3]f32) -> f32 {
        low,high:=info.bounds.min,info.bounds.max
        if low!=low || high!=high || at!=at {return max(f32)}
        outside:=linalg.max(linalg.max(low-at,at-high),[3]f32{})
        return linalg.length2(outside)
    }
    before :: #force_inline proc "contextless" (a,b:phys.Fluid_Info,da,db:f32) -> bool {
        if da!=db {return da<db}
        if a.entity!=b.entity {return a.entity<b.entity}
        return a.fluid<b.fluid
    }
    taken:=clamp(count,0,len(fluids))
    for i in 0..<taken {
        best,best_distance:=i,distance(fluids[i],at)
        for j in i+1..<len(fluids) {
            if d:=distance(fluids[j],at);before(fluids[j],fluids[best],d,best_distance) {best,best_distance=j,d}
        }
        nearest:=fluids[best]
        fluids[best]=fluids[i]
        fluids[i]=nearest
    }
    return taken
}

// The material of a volume, made again only when its Water or the assets change.
@(private)
Water_Look :: struct {
    entity:core.Entity,
    row:u32,
    ior:f32,
    keep_foam:bool, // the material binds the persistent foam textures
    opaque:bool, // its surface hides what is under it (surface_opaque)
}

// The row of the material of a volume and the index of refraction of its surface.
@(private)
look_of :: proc(state:^Water_Gpu,assets:^host.Assets,e:core.Entity,look:Water,program:string,ocean:^Water_Ocean=nil,ripples:^Ocean_Textures=nil) -> Water_Look {
    keep:=ocean!=nil && ocean.keep_foam
    for known in state.looks[:state.look_count] {if known.entity==e && known.keep_foam==keep {return known}}
    made:=Water_Look{entity=e,ior=WATER_IOR,keep_foam=keep}
    if look.material!={} {
        made.row=host.assets_material_row(assets,look.material)
        made.ior=max(host.assets_material_values(assets,made.row).ior,1)
    } else {made.row,_=default_material(assets,look,program,ocean,ripples)}
    made.opaque=made.row!=0 && surface_opaque(host.assets_material_values(assets,made.row))
    // A material not loaded yet is asked for again.
    if made.row!=0 && state.look_count<CAPACITY {
        state.looks[state.look_count]=made
        state.look_count+=1
    }
    return made
}

// Whether a surface of a material hides all that is behind it: no glass, no
// blending and no holes.
@(private)
surface_opaque :: proc "contextless" (m:render.Material_Desc) -> bool {
    return m.alpha_mode==.Opaque && !(m.transmission>0)
}

// Surface transmission, roughness and base tint derived from Water without altering underwater attenuation.
@(private)
surface_tint_for :: proc "contextless" (look:Water) -> (transmission,roughness:f32,tint:[3]f32) {
    opacity:=clamp(look.opacity,0,1)
    transmission=1-opacity
    roughness=look.roughness>0?clamp(look.roughness,0.02,1):0.02
    tint=opacity>0?look.scatter_color*0.06:{1,1,1}
    return
}

// The row of the material of a surface without one of its own: a solid of
// glass that absorbs and scatters as its Water says, with the Surface program
// named (Water_Settings); that of the spectral ocean, the program
// OCEAN_PROGRAM over its maps.
@(private)
default_material :: proc(assets:^host.Assets,look:Water,name:string,ocean:^Water_Ocean=nil,ripples:^Ocean_Textures=nil) -> (row:u32,ok:bool) {
    desc:=host.assets_material_values(assets,0)
    transmission,roughness,surface_tint:=surface_tint_for(look)
    desc.roughness,desc.transmission,desc.ior,desc.thickness=roughness,transmission,WATER_IOR,1
    if transmission<1 {desc.base_color,desc.clear_exit=surface_tint,true}
    desc.attenuation_color,desc.attenuation_distance,desc.scatter_color=look.attenuation_color,look.attenuation_distance,look.scatter_color
    name:=ocean!=nil?OCEAN_PROGRAM:name
    program:=render.program_find(assets,name,.Surface) if name!="" else nil
    if program==nil && ocean!=nil {return}
    if program==nil {name,program=SURFACE_PROGRAM,render.program_find(assets,SURFACE_PROGRAM,.Surface)}
    if program!=nil {
        desc.program_id=program.id
        desc.custom_params=render.program_defaults(program)
        base.text_set(desc.program[:],name)
        if parameter:=render.program_parameter(program,"roughness");parameter!=nil {
            render.program_parameter_set(&desc.custom_params,parameter,{f64(roughness),0,0,0})
        }
        if parameter:=render.program_parameter(program,"shore_foam");parameter!=nil {
            render.program_parameter_set(&desc.custom_params,parameter,{f64(max(look.shore_foam,0)),0,0,0})
        }
        if transmission<1 {
            if parameter:=render.program_parameter(program,"tint");parameter!=nil {
                render.program_parameter_set(&desc.custom_params,parameter,{f64(surface_tint.r),f64(surface_tint.g),f64(surface_tint.b),0})
            }
        }
    }
    if ocean!=nil {
        maps:[OCEAN_MAPS][4]f64
        for texture,i in ocean.shared.maps {maps[i%OCEAN_MAPS][i/OCEAN_MAPS]=f64(render.texture_index(texture))}
        sides:=phys.SPECTRUM_SIDES
        foam,corner:=ocean.shared.foam,ocean.shared.corner
        if !ocean.keep_foam {foam,corner=0,0}
        Value :: struct {name:string,v:[4]f64}
        values:=[?]Value{
            {"maps_a",maps[0]},{"maps_b",maps[1]},{"moments",maps[2]},
            {"foam_map",{f64(render.texture_index(foam)),0,0,0}},
            {"foam_corner",{f64(render.texture_index(corner)),0,0,0}},
            {"ripple_map",{f64(render.texture_index(ocean.shared.ripples)),0,0,0}},
            {"ripple_corner",{f64(render.texture_index(ocean.shared.ripples_corner)),0,0,0}},
            {"foam_grid",{f64(OCEAN_FOAM_SIDE)*f64(OCEAN_FOAM_TEXEL),f64(look.foam_bias),f64(max(look.foam_rate,0)),f64(max(look.foam_decay,0))}},
            {"sides",{f64(sides[0]),f64(sides[1]),f64(sides[2]),f64(sides[3])}},
        }
        for value in values {
            parameter:=render.program_parameter(program,value.name)
            if parameter==nil || !render.program_parameter_set(&desc.custom_params,parameter,value.v) {return}
        }
    } else if ripples!=nil && program!=nil {
        // The ripples, where its program takes them (Water_Surface; another program does not).
        for value in ([?]struct{name:string,v:[4]f64}{{"ripple_map",{f64(render.texture_index(ripples.ripples)),0,0,0}},{"ripple_corner",{f64(render.texture_index(ripples.ripples_corner)),0,0,0}}}) {
            if parameter:=render.program_parameter(program,value.name);parameter!=nil {render.program_parameter_set(&desc.custom_params,parameter,value.v)}
        }
    }
    return host.assets_material_derive(assets,desc)
}

// The ripples of a fluid (phys.fluid_ripples) into those of the frame, at the time of the frame: between the
// last two steps, as the bodies are drawn. False without a grid.
@(private)
ripples_gather :: proc(state:^Water_Gpu,physics:core.Ref(phys.Physics_State),info:phys.Fluid_Info,time:core.Time,frame:core.Frame_Time,foam_decay:f32) -> bool {
    grid,cell:=phys.fluid_ripples(physics,info.fluid)
    if grid==nil {return false}
    N::phys.RIPPLE_CELLS
    blend:=time.playing?clamp(frame.alpha,0,1):1
    for j in 0..<i32(N) {
        for i in 0..<i32(N) {
            x,z:=grid.low.x+i,grid.low.y+j
            slot:=int(((z%N)+N)%N)*N+int(((x%N)+N)%N)
            state.ripples[int(j)*N+int(i)]=grid.before[slot]+blend*(grid.now[slot]-grid.before[slot])
        }
    }
    // The wakes start again with another grid, or when the time jumps.
    passed:=state.time-state.wakes_time
    fresh:=cell!=state.ripple_cell || !(passed>=0 && passed<1)
    bodies:[WAKE_BODIES]phys.Fluid_Body
    count:=0
    for b in bodies[:min(phys.fluid_bodies(physics,bodies[:]),WAKE_BODIES)] {if b.fluid==info.fluid {bodies[count]=b;count+=1}}
    wakes_step(&state.wakes,state.ripple_cells,grid.low,cell,fresh?0:math.exp(-f32(passed)/max(foam_decay,1e-3)),bodies[:count])
    state.wakes_time=state.time
    state.ripple_low={f64(grid.low.x)*f64(cell),f64(grid.low.y)*f64(cell)}
    state.ripple_cells,state.ripple_cell,state.rippled=grid.low,cell,true
    return true
}

// The textures of the ripples the surface programs read (water_ripple_surface.slang), made the first time;
// false without them.
@(private)
ripples_prepare :: proc(state:^Water_Gpu,renderer:^render.Renderer) -> bool {
    t:=&state.ocean_textures
    if t.renderer==nil {
        t.renderer=renderer
        state.unbanded=os.get_env("MIRAI_WATER_BAND",context.temp_allocator)=="0"
    }
    if t.renderer!=renderer {return false}
    if t.ripples==0 {t.ripples,_=render.texture_add_dynamic(renderer,phys.RIPPLE_CELLS,phys.RIPPLE_CELLS,.RGBA16F,false,"water ripples")}
    if t.ripples_corner==0 {t.ripples_corner,_=render.texture_add_dynamic(renderer,3,1,.RGBA8,false,"water ripples corner")}
    if t.ripples==0 || t.ripples_corner==0 {return false}
    return render.frame_node(renderer,{stage=.Geometry,name="water ripples",record=ripples_record,user=state})
}

// The speeds across the water, in m/s, at which a body starts to leave foam and leaves it whole.
WAKE_SPEED :: [2]f32{0.3,3}
WAKE_BODIES :: 64 // most bodies that leave one

// The wakes of the bodies, 0 to 1, over the grid of the ripples: each cell fades by keep, the ones that enter
// the grid (low, was low) start without, and a body that moves at the surface fills the width of its way.
@(private)
wakes_step :: proc "contextless" (wakes:^[RIPPLE_GRID]f32,was,low:[2]i32,cell,keep:f32,bodies:[]phys.Fluid_Body) {
    N::i32(phys.RIPPLE_CELLS)
    before:=wakes^
    for &wake,i in wakes {
        from:=low-was+{i32(i)%N,i32(i)/N}
        wake=min(from.x,from.y)>=0 && max(from.x,from.y)<N?before[from.y*N+from.x]*keep:0
    }
    for b in bodies {
        strength:=mm.smoothstep(WAKE_SPEED[0],WAKE_SPEED[1],linalg.length(b.velocity.xz))
        if !(strength>0) || !(b.volume>0 && b.volume<b.whole) {continue}
        radius:=0.6*math.cbrt(b.whole)/cell // half the side of a cube of its volume, and a little out of its hull
        middle:=b.center.xz/cell-[2]f32{f32(low.x),f32(low.y)}-0.5
        reach:=[2]i32{i32(clamp(middle.y-radius,-1,f32(N))),i32(clamp(middle.y+radius+1,-1,f32(N)))}
        for j in max(reach[0],0)..<min(reach[1]+1,N) {
            for i in 0..<N {
                over:=clamp(radius+0.5-linalg.length([2]f32{f32(i),f32(j)}-middle),0,1)
                wakes[j*N+i]=max(wakes[j*N+i],strength*over)
            }
        }
    }
}

// The ripples of the frame into their textures, and where their grid is: no cell without them.
@(private)
ripples_record :: proc(pass:^render.Pass,user:rawptr) {
    state:=cast(^Water_Gpu)user
    t:=&state.ocean_textures
    ripples:=render.Buffer_Desc{name=OCEAN_RIPPLES,size=u64(RIPPLE_GRID*size_of([4]f16)+size_of([3]i32))}
    if ok,_:=render.pass_buffer(pass,5,ripples);!ok {return}
    placed:=[3]i32{}
    if state.rippled {
        halves:[RIPPLE_GRID][4]f16
        N::phys.RIPPLE_CELLS
        for &half,i in halves {
            x,z:=i%N,i/N
            half.z=f16(state.wakes[i])
            if x==0 || z==0 || x==N-1 || z==N-1 {continue}
            slope:=[2]f32{state.ripples[i+1]-state.ripples[i-1],state.ripples[i+N]-state.ripples[i-N]}/(2*state.ripple_cell)
            half.xy={f16(clamp(slope.x,-60000,60000)),f16(clamp(slope.y,-60000,60000))}
        }
        if render.pass_buffer_write(pass,ripples,0,&halves,size_of(halves)) {
            render.pass_texture_copy(pass,ripples,0,t.ripples)
            placed={state.ripple_cells.x,state.ripple_cells.y,transmute(i32)state.ripple_cell}
        }
    }
    if render.pass_buffer_write(pass,ripples,RIPPLE_GRID*size_of([4]f16),&placed,size_of(placed)) {
        render.pass_texture_copy(pass,ripples,RIPPLE_GRID*size_of([4]f16),t.ripples_corner)
    }
}

// The bodies of the frame for its shaders, whose places are relative to an
// origin (that the renderer draws from, or the middle of a sheet): built in
// the world, they move by it, and the phases of their waves are measured
// from it at the time of the frame.
@(private)
bodies_relative :: proc "contextless" (state:^Water_Gpu,origin:[3]f32) -> (bodies:[CAPACITY]Gpu_Body) {
    for b,i in state.bodies[:state.count] {
        bodies[i]=b
        bodies[i].to_box=render.origin_from_world(b.to_box,origin)
        bodies[i].surface.x=render.origin_point({0,b.surface.x,0},origin).y
        if b.ripples.x>0 {bodies[i].ripples.zw={f32(state.ripple_low.x-f64(origin.x)),f32(state.ripple_low.y-f64(origin.z))}}
        if i==ocean_body(state) {
            ocean_relative(state.ocean,&bodies[i],origin)
            continue
        }
        terms,count:=phys.wave_terms(&state.waves[i],state.time,{f64(origin.x),f64(origin.z)})
        for term,k in terms[:count] {
            bodies[i].waves[k]={term.k.x,term.k.y,term.amplitude,term.across}
            bodies[i].phases[k/4][k%4]=term.phase
        }
    }
    return
}

// 1/m the water takes of red, green and blue light: what its attenuation takes of each.
@(private)
absorption :: proc "contextless" (look:Water) -> (taken:[3]f32) {
    if !(look.attenuation_distance>0) {return}
    for c,i in look.attenuation_color {taken[i]=-math.ln(max(c,1e-4))/look.attenuation_distance}
    return
}

// The shape of the scattering of water: its medium in the fog scatters with
// this anisotropy, and of what it scatters (1 + it) / 2 goes on ahead, down
// with the light it was part of.
MEDIUM_ANISOTROPY :: f32(0.6)
MEDIUM_FORWARD :: (1+MEDIUM_ANISOTROPY)*0.5
// The mean cosine of the light that comes down around a point under the
// water, scattered off the beam of the sun: it crosses 1 / it metres of water
// for each metre of depth.
DIFFUSE_COSINE :: f32(0.8)

// What diffuse light going down through the water loses for each metre of
// depth, as a share of absorption: the light it scatters back is lost and
// what it scatters ahead goes on down, slanted (DIFFUSE_COSINE). The rest of
// what the water stops of a beam of the sun comes down around it.
@(private)
diffuse_share :: proc "contextless" (look:Water) -> f32 {
    scattered:=clamp((look.scatter_color.r+look.scatter_color.g+look.scatter_color.b)/3,0,1)
    // Near the surface, where diffuse light comes down slanted: in water that scatters little K passes c
    // (a / the mean cosine). Tessendorf §7.1's a < K < c is of the K deep down (the asymptotic limit).
    return (1-scattered*MEDIUM_FORWARD)/DIFFUSE_COSINE
}

// The scalar density stores the largest extinction coefficient so the
// scattering per channel is albedo times that channel's extinction.
@(private)
scattering :: proc "contextless" (loss,albedo:[3]f32) -> (density:f32,color:[3]f32) {
    density=max(loss.r,loss.g,loss.b)
    if density>0 {color=linalg.clamp(albedo,0,1)*(loss/density)}
    return
}

// The box of the world around a prism of the physics from its floor to its still surface, whose sides are
// its scale.
@(private)
fluid_box :: proc "contextless" (info:phys.Fluid_Info) -> mm.Transform {
    low,high:=[3]f32{info.bounds.min.x,info.top-info.desc.depth,info.bounds.min.z},[3]f32{info.bounds.max.x,info.top,info.bounds.max.z}
    // A dry box often fits the walls exactly. Keep the cut of the
    // water sheet 1 mm behind them so neither competes with the opaque depth.
    size:=high-low
    if info.desc.density<=0 {size+={0.002,0.002,0.002}}
    return {0.5*(low+high),1,size}
}

// How deep a plane reaches under its surface for its medium, and how far sideways from the camera.
PLANE_DEPTH :: f32(2048)
PLANE_REACH :: f32(8192)

// The time the waves show in a frame: that of the simulation the poses of its bodies are drawn at, between
// its last two steps; without playing, the clock of the application, for the waves to move in the editor.
@(private)
waves_time :: proc(physics:core.Ref(phys.Physics_State),time:core.Time,frame:core.Frame_Time,app:^host.App) -> f64 {
    if !time.playing {return app.seconds}
    return phys.fluid_time(physics)-f64((1-frame.alpha)*time.dt)
}

// A plane follows the view but its optical boundary stays at the mean
// level.
@(private)
medium_change :: proc(r:^render.Renderer,before,after:Gpu_Body,from,to:mm.Transform,looked,look:Body_Optics) {
    changed:=looked!=look || before.surface.xyw!=after.surface.xyw || before.absorption.xyz!=after.absorption.xyz || before.look.yz!=after.look.yz
    if is_plane(before) || is_plane(after) {
        if changed {render.frame_medium_changed(r)}
    } else if changed || from!=to {
        bounds:=mm.aabb_merge(box_bounds(from),box_bounds(to))
        render.frame_medium_changed(r,&bounds)
    }
}

// The bounds of a box whose sides are its scale.
@(private)
box_bounds :: proc "contextless" (box:mm.Transform) -> mm.Aabb {
    return mm.aabb_transform(mm.aabb_from_center({},{0.5,0.5,0.5}),mm.transform_matrix(box))
}

// Where the maps of a water lie, seen from above: its map_bounds, or without a size, the box of a fluid that
// ends. Of a sea nothing says it: no size.
@(private)
water_map_bounds :: proc "contextless" (look:Water,info:phys.Fluid_Info) -> [4]f32 {
    if look.map_bounds.zw!={} || info.desc.shape==.Plane {return look.map_bounds}
    low,high:=info.bounds.min.xz,info.bounds.max.xz
    return {low.x,low.y,high.x-low.x,high.y-low.y}
}

// The maps of a water, or none without them or without room in the world for them.
@(private)
water_maps :: proc(assets:^host.Assets,e:core.Entity,look:Water,info:phys.Fluid_Info,problems:^core.Problems) -> (maps:render.Media_Map) {
    if look.loss_map=={} && look.scatter_map=={} {return}
    bounds:=water_map_bounds(look,info)
    if !(bounds.z>0) || !(bounds.w>0) {
        core.report(problems,e,"water.map","its Water has maps that cover nothing, as a sea has no end to fit them to; give map_bounds the lowest x and z of the map and its size along x and z, in metres")
        return
    }
    texture :: proc(assets:^host.Assets,id:base.Asset_Id) -> render.Texture_Handle {
        entry:=host.assets_texture_image(assets,id)
        return entry!=nil && !entry.failed?entry.handle:0
    }
    return {loss=texture(assets,look.loss_map),scatter=texture(assets,look.scatter_map),low=bounds.xy,size=bounds.zw}
}

// The water of the frame: its surfaces as instances, its media into the fog,
// the passes of the light under it and what goes over its glass.
@(step="render",loops="game editor",before="render_sync")
water_render :: proc(
    state:^Water_Gpu,media:^fog.Fog_Media,waters:^core.Table(Water,.Read),physics:core.Ref(phys.Physics_State),
    settings:Water_Settings,graphics:render.Graphics_Settings,view:core.View,app:^host.App,time:core.Time,frame:core.Frame_Time,id:core.World_Id,
    places:^core.Table(volume.Volume,.Read),worlds:^core.Table(core.World_Transform,.Read),seats:core.Ref(input.Seats),
    sources:^core.Table(phys.Fluid,.Read),parents:^core.Table(core.Parent,.Read),sections:^core.Table(scene.Scene_Reference,.Read),problems:^core.Problems,
) {
    previous,was_wet:=state.count,state.wet
    state.count,state.wet,state.caustic,state.ior,state.caustic_body,state.ripple_body,state.rippled=0,false,false,WATER_IOR,-1,-1,false
    state.pattern_body,state.band_body,state.focused=-1,-1,false
    state.frame+=1
    // A shader reload retires the renderer's stage pipelines between frames.
    state.sheet_pipeline=0
    defer sheets_release(state,app.renderer)
    defer ribbons_release(state,app.assets)
    if app.renderer==nil || app.assets==nil {return}
    defer {
        if was_wet!=state.wet || state.wet && previous!=state.count {render.frame_medium_changed(app.renderer)}
    }
    state.ripple_textures=false
    far:=f32(1e30)
    everywhere:=mm.Aabb{{-far,-far,-far},{far,far,far}}
    total:=phys.fluids_in(physics,everywhere,state.fluids[:])
    // More fluids than the frame before; without memory for them, those that find no room are not drawn.
    if total>len(state.fluids) && resize(&state.fluids,total)==nil {
        total=phys.fluids_in(physics,everywhere,state.fluids[:])
    }
    total=min(total,len(state.fluids))
    // The waters first, then the dry rooms.
    waters_end:=0
    for i in 0..<total {
        if state.fluids[i].desc.density<=0 {continue}
        state.fluids[i],state.fluids[waters_end]=state.fluids[waters_end],state.fluids[i]
        waters_end+=1
    }
    rooms_place(state,app.renderer,media,state.fluids[waters_end:total],places,worlds,view.position,time,frame,was_wet)
    found:[CAPACITY]phys.Fluid_Info
    count:=water_nearest(state.fluids[:waters_end],view.position,CAPACITY)
    copy(found[:],state.fluids[:count])
    if count==0 {return}
    zones_place(state,app.renderer,waters,sources,{places,worlds,parents,sections,nil},view,problems,time,frame)
    // The textures of the ripples and the pass that writes them, only for a frame with water.
    state.ripple_textures=ripples_prepare(state,app.renderer)
    if !state.made {
        state.made=true
        buffer:geom.Mesh_Buffer
        defer geom.mesh_buffer_destroy(&buffer)
        surface_build(&buffer)
        // u along x and v along z: the bitangent, along +Z, is -cross(normal, tangent).
        tangents:=make([][4]f32,len(buffer.positions),context.temp_allocator)
        for &t in tangents {t={1,0,0,-1}}
        state.surface,_=host.assets_mesh_generate(app.assets,geom.mesh_buffer_view(&buffer),options={no_lods=true,tangents=tangents,label="water surface"})
    }
    // A derived row lasts while the rounds of the assets keep it: a new round asks for them again.
    settings:=settings
    program:=base.text_get(settings.surface_program[:])
    // The first plane of the model Fourier is the spectral ocean of the frame, kept by its world.
    world:=render.world_key(id)
    state.ocean,state.ocean_ready=nil,false
    for &o in state.oceans {if o.used && o.world==world {state.ocean=&o;o.slot=0}}
    ocean_at:=-1 // its index in found
    for info,i in found[:count] {
        if info.desc.shape!=.Plane || info.desc.waves.model!=.Fourier {continue}
        if state.ocean==nil {state.ocean=ocean_of(state,world)}
        if state.ocean!=nil && ocean_prepare(state.ocean,app.renderer,info.desc.waves.spectrum,&app.jobs,graphics.detail) {ocean_at=i}
        break
    }
    // Only the owner of the shared textures is part of the material.
    // The spectrum, including changes in wind, is in the texels themselves.
    role:=ocean_at>=0?(u64(found[ocean_at].entity)+1)*0x9e3779b97f4a7c15:0
    if seen:=app.assets.revision+app.assets.appearance+base.name_hash(program)+role;core.touched(waters,&state.waters_seen) | (seen!=state.looks_seen) {
        state.looks_seen,state.look_count=seen,0
    }
    views:=seats.ptr!=nil && seats.local_count>1
    state.time=waves_time(physics,time,frame,app)
    near:=lens_reach(view)+LENS_WIDTH
    lens:bit_set[0..<CAPACITY]
    materials:[CAPACITY]u32
    pending:[CAPACITY]Body_Medium
    pending_count:=0
    for info,i in found[:count] {
        desc:=info.desc
        look,custom:=core.get(waters,info.entity)
        if !custom {look=WATER_DEFAULT}
        // Its program takes the ripples, of the first water that has them: their foam, and of a river, whose ribbon
        // is made once, their tilt.
        rippled:=desc.waves.ripple_cell>0 && state.ripple_textures
        if desc.shape==.Path {
            made:=look_of(state,app.assets,info.entity,look,program,nil,rippled?&state.ocean_textures:nil)
            if rippled && !state.rippled {ripples_gather(state,physics,info,time,frame,look.foam_decay)}
            ribbon_place(state,app,physics,found[:count],i,made.row)
            continue
        }
        body:Gpu_Body
        box:=fluid_box(info)
        shape:=desc.shape==.Plane?render.Media_Shape.Plane:.Box
        if desc.shape==.Round {box,shape,_=round_box(phys.fluid_round(desc),desc.depth,false)}
        top:=info.top
        reach:=phys.waves_reach(desc.waves)
        if desc.shape==.Plane {
            // The plane follows the camera: its grid by whole steps, its medium as it is, from under its troughs.
            box={{view.position.x,top-reach-0.5*PLANE_DEPTH,view.position.z},1,{2*PLANE_REACH,PLANE_DEPTH,2*PLANE_REACH}}
        }
        // The solid of the glass absorbs what the view crosses along its bent way and scatters the light
        // around. The fog adds the shafts of the sun and local lights in the water.
        taken:=absorption(look)
        density,color:=scattering(taken,look.scatter_color)
        medium:=fog.Medium{box=box,density=density,color=color,anisotropy=MEDIUM_ANISOTROPY,priority=desc.priority,carved=true,glass=true,shade=taken,start_distance=zones_start_most(state,look.start_distance)}
        if desc.shape==.Round {medium.shape=shape}
        pending[pending_count]={medium=medium,body=-1}
        pending_count+=1
        to_world:=mm.transform_matrix(box)
        if abs(linalg.determinant(to_world))<1e-12 {continue}
        inverse:=linalg.inverse(to_world)
        body.to_box=mm.mat4_rows(inverse)
        body.surface={top,render.media_fill(body.to_box,shape),0,f32(desc.priority)}
        body.absorption={taken.r,taken.g,taken.b,0}
        // The ripples the bodies in it make, of the first water that has them.
        if !state.rippled && ripples_gather(state,physics,info,time,frame,look.foam_decay) {
            state.ripple_body=state.count
            body.ripples={1,state.ripple_cell,0,0}
        }
        state.kept[state.count]=info
        if i==ocean_at {
            body.absorption.w=max(reach,1e-6)
            state.ocean.slot=state.count+1
            state.ocean.foam={look.foam_bias,max(look.foam_decay,0),max(look.foam_rate,0)}
            ocean_view(state,view,views,graphics.detail)
        }
        made:=look_of(state,app.assets,info.entity,look,program,i==ocean_at?state.ocean:nil,rippled?&state.ocean_textures:nil)
        body.look={max(look.caustics,0),diffuse_share(look),made.ior,i==ocean_at?0:f32(desc.waves.count)}
        pending[pending_count-1].body,pending[pending_count-1].opaque,pending[pending_count-1].caustics=state.count,made.opaque,look.caustics>0 || zones_caustic(state)
        pending[pending_count-1].size,pending[pending_count-1].speed=look.caustics_size,look.caustics_speed
        if abs(view.position.y-top)<=near+reach {lens+={state.count}}
        materials[state.count]=made.row
        state.waves[state.count]=desc.waves
        optics:=Body_Optics{linalg.clamp(look.scatter_color,0,1),water_maps(app.assets,info.entity,look,info,problems)}
        if was_wet && state.count<previous {
            medium_change(app.renderer,state.bodies[state.count],body,state.boxes[state.count],box,state.optics[state.count],optics)
        }
        state.optics[state.count]=optics
        state.boxes[state.count]=box
        state.bodies[state.count]=body
        state.count+=1
    }
    if ocean_body(state)>=0 {
        state.ocean_ready=ocean_draw(state.ocean,app.renderer)
        // Without its maps this frame the ocean is drawn still.
        if !state.ocean_ready {
            state.bodies[state.ocean.slot-1].absorption.w=0
            state.ocean.slot=0
        }
    }
    state.savings=water_savings(settings,graphics)
    water_media(state,media,pending[:pending_count],view)
    state.sun_radius=render.sun_radius(app.renderer)
    // Deep in a room that is cut out of it, the near plane crosses no line of a surface.
    for &room in state.rooms[:state.room_count] {
        if room_margin(&room,view.position)<=near {continue}
        for info,i in state.kept[:state.count] {if room.priority>info.desc.priority {lens-={i}}}
    }
    for info,i in state.kept[:state.count] {
        lake:=info.desc.shape==.Plane?nil:&state.kept[i]
        seen:=views || band_seen(view,info.top,phys.waves_reach(info.desc.waves))
        sheet_place(state,app.assets,app.renderer,&app.extras,view,i,info.entity,materials[i],physics,lake,seen)
    }
    if state.count==0 {return}
    state.pipelines={}
    if state.wet {
        light_prepare(state,app.renderer,view,graphics.detail)
        if state.caustic {
            state.pipelines.photons=render.stage_pipeline(app.renderer,{stage=.Simulate,shader="water_photons",name="water photons"})
            state.pipelines.caustics=render.stage_pipeline(app.renderer,{stage=.Simulate,shader="water_caustics",name="water caustics"})
            if state.focused {state.pipelines.focus=render.stage_pipeline(app.renderer,{stage=.Simulate,shader="water_ripple_caustics",name="water ripple focus"})}
        }
        if state.band_body>=0 {state.pipelines.band=render.stage_pipeline(app.renderer,{stage=.Simulate,shader="water_band",name="water band"})}
        if state.caustic || state.band_body>=0 {render.frame_node(app.renderer,{stage=.Simulate,name="water under",record=under_record,user=state})}
    }
    if ocean_body(state)>=0 {
        o:=state.ocean
        body:=state.bodies[o.slot-1]
        o.read=o.drawn || state.caustic && state.caustic_body>=0 && view.position.y<=body.surface.x+body.absorption.w
    }
    // Over the glass: the line of a surface the near plane may cross.
    if lens!={} {
        state.pipelines.over=render.stage_pipeline(app.renderer,{stage=.Blend,shader="water_over",name="water over",blend=.Alpha})
        if state.pipelines.over!=0 {render.frame_node(app.renderer,{stage=.Blend,name="water over",record=over_record,user=state})}
    }
}

// The water over the eye of each view of the frame, once each has its camera (camera.camera_local_views): that
// of the View, which a capture draws too, and those of the local players that share the screen.
@(step="render",loops="game editor",after="camera_local_views")
water_eyes :: proc(
    state:^Water_Gpu,waters:^core.Table(Water,.Read),physics:core.Ref(phys.Physics_State),view:core.View,
    locals:core.Ref(camera.Local_Views),seats:core.Ref(input.Seats),graphics:render.Graphics_Settings,renderer:^render.Renderer,
) {
    if renderer==nil {return}
    defer if state.wet {media_publish(state,renderer)}
    eye_place(state,waters,physics,renderer,view.position,graphics.fog)
    if locals.ptr==nil || seats.ptr==nil || seats.local_count<2 {return}
    for &local in locals.items[:min(seats.local_count,len(locals.items))] {
        if local.camera!=core.NONE && local.position!=view.position {eye_place(state,waters,physics,renderer,local.position,graphics.fog)}
    }
}

// Pass the wave top of every water surface over an eye and its higher-priority
// dry cuts, so glass clips the surface per fragment and integrates only wet
// ray segments, and what the water the eye is under does to its view: without
// haze, nothing, whatever that water and its zones say.
@(private)
eye_place :: proc(state:^Water_Gpu,waters:^core.Table(Water,.Read),physics:core.Ref(phys.Physics_State),renderer:^render.Renderer,at:[3]f32,haze:bool) {
    kept:=state.kept[:state.count]
    eye,entity,found:=phys.fluid_at(physics,at)
    // The physics answers at the time of the world; the waves are drawn at state.time (between its last two
    // steps, or the clock of the application without Play), so the surface over the eye is found there.
    if found && eye.normal.y>0 {eye.height=eye_surface(state,kept,entity,at,eye.height)}
    margins:[ROOMS]f32
    for &room,i in state.rooms[:state.room_count] {margins[i]=room_margin(&room,at)}
    clear:f32 // m from the eye, of the first water in priority order it is under the surface of or in a dry room of
    under:Maybe(i32) // its priority
    for info in kept {
        cuts:[ROOMS]render.Media_Body
        count:=0
        inside:=false
        for room,j in state.rooms[:state.room_count] {
            if room.priority<=info.desc.priority {break}
            inside||=margins[j]>=0
            cuts[count]=room.media
            count+=1
        }
        follows:=found && eye.normal.y>0 && info.entity==entity
        if !inside && !follows && count==0 {continue}
        surface:=info.top
        if inside {
            if info.desc.shape!=.Plane && !phys.fluid_holds(physics,info.fluid,at) {continue}
            surface=eye_surface(state,kept,info.entity,at,info.top)
        } else if follows {
            surface=eye.height
        }
        if first,held:=under.?;(inside || follows) && at.y<surface && (!held || info.desc.priority>first) {
            look,custom:=core.get(waters,info.entity)
            under,clear=info.desc.priority,custom?look.start_distance:WATER_DEFAULT.start_distance
        }
        render.frame_solid_top(renderer,u64(info.entity),base.name_hash("water"),at,surface,cuts[:count])
    }
    // The view exposes for the light that comes down around an eye under the surface.
    if under!=nil {clear=haze?zones_start(state,clear,at):CLEAR_VIEW}
    if under!=nil && haze && state.caustic && !state.savings.shafts_even && state.pipelines.mips==0 {
        state.pipelines.mips=render.stage_pipeline(renderer,{stage=.Simulate,shader="water_caustic_mips",name="water caustic mips"})
    }
    render.frame_eye_medium(renderer,at,found && eye.density>0?eye.height-at.y:0,clear)
}

// The dry rooms of the frame, the nearest to the view, and what they take out of the fog. What of the light
// was kept over frames is taken again where one came, went or moved, and nowhere else.
@(private)
rooms_place :: proc(
    state:^Water_Gpu,renderer:^render.Renderer,media:^fog.Fog_Media,rooms:[]phys.Fluid_Info,places:^core.Table(volume.Volume,.Read),
    worlds:^core.Table(core.World_Transform,.Read),eye:[3]f32,time:core.Time,frame:core.Frame_Time,relight:bool,
) {
    before,had:=state.rooms,state.room_count
    state.room_count=0
    for info in rooms[:water_nearest(rooms,eye,ROOMS)] {
        room,ok:=room_of(info,places,worlds,time,frame)
        if !ok {continue}
        fog.medium_add(media,{box=room.box,shape=room.media.shape,priority=room.priority,dry=true,air_floor=room.media.air_floor})
        at:=state.room_count
        for at>0 && (room.priority>state.rooms[at-1].priority || room.priority==state.rooms[at-1].priority && room.entity<state.rooms[at-1].entity) {
            state.rooms[at]=state.rooms[at-1]
            at-=1
        }
        state.rooms[at]=room
        state.room_count+=1
    }
    if !relight {return}
    lit :: proc(renderer:^render.Renderer,some,others:[]Room) {
        search: for room in some {
            for other in others {if room==other {continue search}}
            bounds:=box_bounds(room.box)
            render.frame_medium_changed(renderer,&bounds)
        }
    }
    lit(renderer,before[:had],state.rooms[:state.room_count])
    lit(renderer,state.rooms[:state.room_count],before[:had])
}

// A dry room as the frame draws it. It never draws a surface of its own: the surface of the water is clipped
// against it (layer_depth.frag.slang).
@(private)
room_of :: proc(info:phys.Fluid_Info,places:^core.Table(volume.Volume,.Read),worlds:^core.Table(core.World_Transform,.Read),time:core.Time,frame:core.Frame_Time) -> (room:Room,ok:bool) {
    desc:=info.desc
    if desc.shape==.Path {return}
    room={box=fluid_box(info),priority=desc.priority,entity=info.entity}
    solid:=phys.fluid_round(desc)
    // The simulation bounds enclose a turned prism. Use the drawn pose
    // for the wall, the water mask and the fog, including between ticks.
    place,has:=core.get(places,info.entity)
    if world,posed:=core.get(worlds,info.entity);has && posed {
        drawn:=time.playing?render.drawn_transform(world,frame):world.transform
        if desc.shape==.Round {solid=volume.revolution(place,drawn)}
        if place.shape==.Box {
            size:=2*place.extents*linalg.abs(drawn.scale)
            lift:=0.5*(size.y-desc.depth)
            size.y=desc.depth
            room.box={drawn.position+mm.quat_rotate(drawn.rotation,{0,lift,0}),drawn.rotation,size+0.002}
        }
    }
    if desc.shape==.Round {room.box,room.media.shape,room.media.air_floor=round_box(solid,desc.depth,true)}
    to_world:=mm.transform_matrix(room.box)
    if abs(linalg.determinant(to_world))<1e-12 {return}
    room.media.to_box=mm.mat4_rows(linalg.inverse(to_world))
    return room,true
}

// Metres from a point to the nearest wall of the room it is in, or to the water that came back into it; below 0 outside.
@(private)
room_margin :: proc "contextless" (room:^Room,at:[3]f32) -> f32 {
    local:[3]f32
    for row,i in room.media.to_box {local[i]=linalg.dot(row.xyz,at)+row.w}
    margin:f32
    if room.media.shape==.Box {margin=lens_margin(linalg.abs(local),room.box.scale)} else {
        size:=room.box.scale
        caps:=room.media.shape==.Capsule
        margin=mm.revolution_depth({axis={0,1,0},radius=0.5*size.x,half=0.5*size.y-(caps?0.5*size.x:0),caps=b32(caps)},local*size)
    }
    if floor,flooded:=room.media.air_floor.?;flooded {margin=min(margin,at.y-floor)}
    return margin
}

// The medium a fluid of the frame gives the fog, and what water_media decides by.
@(private)
Body_Medium :: struct {
    medium:fog.Medium,
    body:int,      // the body it is drawn as among those of the frame; -1: none
    opaque:bool,   // its surface hides what is under it
    caustics:bool, // its water has caustics
    size,speed:f32, // of them (Water.caustics_size, caustics_speed)
}

CLEAR_LOSS :: f32(1e-6) // 1/m: of a water that takes nothing by itself, under what does

// The media of the bodies of the frame into the fog, and the water whose caustic pattern the frame makes:
// neither of a water nothing under whose surface shows (water_hidden), and no medium of one that stops no
// light.
@(private)
water_media :: proc(state:^Water_Gpu,media:^fog.Fog_Media,bodies:[]Body_Medium,view:core.View) {
    for b in bodies {
        if b.body>=0 && b.opaque && water_hidden(state,b.body,view) {continue}
        if b.body>=0 {
            state.wet=true
            if !state.caustic && b.caustics {
                state.caustic,state.ior,state.pattern_body=true,state.bodies[b.body].look.z,b.body
                // Waves of deep water run with the root of their length.
                size:=max(b.size,0.25)
                state.caustic_side,state.caustic_pace=DETAIL_SIZE*size,max(b.speed,0)/math.sqrt(size)
                if state.ocean_ready && b.body==ocean_body(state) {
                    sides:=phys.SPECTRUM_SIDES
                    state.caustic_body,state.caustic_side=i32(b.body),sides[CAUSTIC_CASCADE]
                }
            }
        }
        medium:=b.medium
        // A clear water is seen where a zone or a map makes it another: the fog draws what stops some light.
        if b.body>=0 && (state.zone_count>0 || state.optics[b.body].maps!={}) {
            medium.density,medium.shade=max(medium.density,CLEAR_LOSS),linalg.max(medium.shade,CLEAR_LOSS)
        }
        if medium.density>0 {fog.medium_add(media,medium)}
    }
}

// The textures the light under the water reads, made the first time, and the band of the waves of the first
// plane of the frame with waves, around the eye of the view, where the view may see it: none of a plane
// without the textures.
@(private)
light_prepare :: proc(state:^Water_Gpu,renderer:^render.Renderer,view:core.View,detail:render.Detail) {
    t:=&state.ocean_textures
    if t.renderer==nil {
        t.renderer=renderer
        state.unbanded=os.get_env("MIRAI_WATER_BAND",context.temp_allocator)=="0"
    }
    if t.renderer!=renderer {return}
    held :: proc(renderer:^render.Renderer,texture:^render.Texture_Handle,side:u32,name:string,pattern:=false) -> bool {
        if texture^==0 {
            levels:=pattern?u32(asset.texture_mip_count(int(side),int(side))):u32(1)
            texture^,_=render.texture_add_dynamic(renderer,side,side,.RGBA16F,false,name,levels=levels,storage=true)
        }
        return texture^!=0
    }
    if state.caustic && !(held(renderer,&t.caustics[0],CAUSTIC_TEXELS,"water caustics",true) && held(renderer,&t.caustics[1],CAUSTIC_TEXELS,"water caustics deepest",true)) {state.caustic=false}
    state.focused=state.caustic && state.ripple_body>=0 && state.ripple_body==state.pattern_body && !state.savings.unrippled &&
        held(renderer,&t.focus[0],RIPPLE_FOCUS_TEXELS,"water ripple focus",true) && held(renderer,&t.focus[1],RIPPLE_FOCUS_TEXELS,"water ripple focus deepest",true)
    for b,i in state.bodies[:state.count] {
        if state.unbanded {break}
        if !is_plane(b) {continue}
        if !(b.look.w>0 || i==ocean_body(state)) {break}
        reach:=b.absorption.w if i==ocean_body(state) else phys.waves_reach(state.waves[i])
        if !band_seen(view,b.surface.x,reach) {break}
        size,texel:=band_size(detail)
        if t.band!=0 && state.band_texels!=size {
            if !render.texture_remove(renderer,t.band) {break}
            t.band=0
        }
        if !held(renderer,&t.band,size,"water band") {break}
        state.band_body,state.band_texels,state.band_texel=i,size,texel
        cell:=f64(texel)
        state.band_low={math.floor(f64(view.position.x)/cell)*cell,math.floor(f64(view.position.z)/cell)*cell}
        state.band_low-=f64(BAND_SIDE/2)
        break
    }
}

// Whether nothing under the opaque surface of water `body` of the frame shows in a view: a plane whose waves
// and lens the eye is over, which no dry box of the frame opens. Of a lake the eye may see under its surface
// through the sides of its basin.
@(private)
water_hidden :: proc "contextless" (state:^Water_Gpu,body:int,view:core.View) -> bool {
    b:=state.bodies[body]
    if !is_plane(b) || !(view.position.y-b.surface.x>LENS_WIDTH+phys.waves_reach(state.waves[body])+lens_reach(view)) {return false}
    for room in state.rooms[:state.room_count] {if room_crosses(room,state,body) {return false}}
    return true
}

// Metres from the eye to the nearest face of the dry box it is in, below 0 outside, from its absolute
// coordinates in it. A ball covering the near plane and the waterline must clear all six faces, including for a
// tilted cabin.
@(private)
lens_margin :: proc "contextless" (local,size:[3]f32) -> f32 {
    margin:=(0.5-local)*linalg.abs(size)
    return min(margin.x,margin.y,margin.z)
}

// The box around a round of the physics, whose sides are its scale, what the round fills of it and, of a dry one,
// where its air starts once water came back into it: depth under its highest point.
@(private)
round_box :: proc "contextless" (r:mm.Revolution,depth:f32,dry:bool) -> (box:mm.Transform,shape:render.Media_Shape,air:Maybe(f32)) {
    // As fluid_box, a dry one ends 1 mm behind its walls.
    box={r.center,mm.quat_between({0,1,0},r.axis),2*[3]f32{r.radius,r.half+(r.caps?r.radius:0),r.radius}+(dry?0.002:0)}
    whole:=mm.revolution_bounds(r)
    if dry && depth<0.9999*(whole.max.y-whole.min.y) {air=whole.max.y-depth}
    return box,r.caps?.Capsule:.Cylinder,air
}

// Whether a view may hold some of the band the waves of a surface reach, from top - reach to top + reach:
// false only where every ray of its image, all in a cone around where it looks, ends before the band.
@(private)
band_seen :: proc "contextless" (view:core.View,top,reach:f32) -> bool {
    below,above:=top-reach-view.position.y,view.position.y-top-reach // > 0: the band is that far over, under the eye
    if view.projection!=.Perspective || below<=0 && above<=0 {return true}
    aspect:=view.size.y>0?view.size.x/view.size.y:1
    across:=[2]f32{aspect*(1+abs(view.shift.x)),1+abs(view.shift.y)}
    half:=math.atan(math.tan(0.5*view.fov)*math.sqrt(across.x*across.x+across.y*across.y))
    pitch:=math.asin(clamp(mm.quat_forward(view.rotation).y,-1,1))
    // Of the rays of the cone, the one that climbs or falls fastest toward the band, and how far it goes.
    toward:=below>0?pitch+half:half-pitch
    if !(toward>0) {return false}
    rise:=math.sin(min(toward,0.5*math.PI))
    if !(view.far>0) {return true}
    return max(below,above)<=rise*view.far/max(math.cos(half),1e-3)
}

// How far from the eye of a view its near plane reaches within the image: where a surface can cross the lens.
@(private)
lens_reach :: proc "contextless" (view:core.View) -> f32 {
    aspect:=view.size.y>0?view.size.x/view.size.y:1
    across:=[2]f32{aspect*(1+abs(view.shift.x)),1+abs(view.shift.y)}
    switch view.projection {
    case .Perspective:
        t:=math.tan(0.5*view.fov)
        return view.near*math.sqrt(1+t*t*(across.x*across.x+across.y*across.y))
    case .Orthographic:
        return view.near+0.5*view.height*math.sqrt(across.x*across.x+across.y*across.y)
    case .Custom:
    }
    return max(f32)
}

// Each pair holds five planes. Only the shafts read their lower levels.
@(private)
pattern_settle :: proc(pass:^render.Pass,pipeline:render.Pipeline,textures:[2]render.Texture_Handle,size:u32) {
    if pipeline!=0 {
        render.pass_pipeline(pass,pipeline)
        for level:=u32(1);size>>level>0;level+=1 {
            for texture,i in textures {
                if !render.pass_texture_bind(pass,u32(i),texture,i32(level-1)) ||
                   !render.pass_texture_bind(pass,u32(i+2),texture,i32(level)) {return}
            }
            groups:=((size>>level)+7)/8
            render.pass_dispatch(pass,groups,groups)
        }
    }
    for texture in textures {render.pass_texture_settle(pass,texture)}
}

// What the light under the water reads, once a frame: the caustic pattern, the focus of the ripples at its
// depths and the band of the waves around the camera.
@(private)
under_record :: proc(pass:^render.Pass,user:rawptr) {
    state:=cast(^Water_Gpu)user
    if !(pass.sun_direction.y>0) {return}
    t:=&state.ocean_textures
    if state.caustic && state.pipelines.caustics!=0 && state.pipelines.photons!=0 {
        render.pass_timestamp(pass,"water caustics")
        light:=render.Buffer_Desc{name="water caustic light",size=CAUSTIC_TEXELS*CAUSTIC_TEXELS*CAUSTIC_PLANES*size_of(u32)}
        if ok,_:=render.pass_buffer(pass,2,light);!ok {return}
        if !render.pass_buffer_fill(pass,light,0,light.size) {return}
        render.pass_pipeline(pass,state.pipelines.photons)
        if !bodies_bind(pass,state) {return}
        render.pass_dispatch(pass,(CAUSTIC_SAMPLES+7)/8,(CAUSTIC_SAMPLES+7)/8)
        render.pass_pipeline(pass,state.pipelines.caustics)
        if ok,_:=render.pass_buffer(pass,2,light);!ok {return}
        if !bodies_bind(pass,state) || !render.pass_texture_bind(pass,0,t.caustics[0],0) || !render.pass_texture_bind(pass,1,t.caustics[1],0) {return}
        render.pass_dispatch(pass,(CAUSTIC_TEXELS+7)/8,(CAUSTIC_TEXELS+7)/8)
        pattern_settle(pass,state.pipelines.mips,t.caustics,CAUSTIC_TEXELS)
    }
    if state.focused && state.pipelines.focus!=0 {
        render.pass_timestamp(pass,"water ripple focus")
        render.pass_pipeline(pass,state.pipelines.focus)
        if !bodies_bind(pass,state) || !render.pass_upload(pass,6,&state.ripples,RIPPLE_GRID*size_of(f32)) {return}
        if !render.pass_texture_bind(pass,0,t.focus[0],0) || !render.pass_texture_bind(pass,1,t.focus[1],0) {return}
        render.pass_dispatch(pass,(RIPPLE_FOCUS_TEXELS+7)/8,(RIPPLE_FOCUS_TEXELS+7)/8)
        pattern_settle(pass,state.pipelines.mips,t.focus,RIPPLE_FOCUS_TEXELS)
    }
    if state.band_body>=0 && state.pipelines.band!=0 {
        render.pass_timestamp(pass,"water band")
        render.pass_pipeline(pass,state.pipelines.band)
        if !bodies_bind(pass,state) || !render.pass_texture_bind(pass,0,t.band,0) {return}
        render.pass_dispatch(pass,state.band_texels/8,state.band_texels/8)
        render.pass_texture_settle(pass,t.band)
    }
}

@(private)
over_record :: proc(pass:^render.Pass,user:rawptr) {
    state:=cast(^Water_Gpu)user
    if pass.glass==.Behind {return}
    render.pass_blend_begin(pass,"water over")
    render.pass_pipeline(pass,state.pipelines.over)
    if bodies_bind(pass,state) {render.pass_draw(pass,6*OVER_CELLS.x*OVER_CELLS.y)}
    render.pass_end(pass)
}

// Binds what water.slang declares for the stages of the water (WATER_STAGE):
// the constants of the pass and the bodies of the frame, relative to its
// origin. A pass of another plugin over the water binds them with this after
// its pipeline.
bodies_bind :: proc(pass:^render.Pass,state:^Water_Gpu) -> bool {
    params:=Gpu_Params{count=u32(state.count),lens=LENS_WIDTH,ior=state.ior,caustic_body=state.caustic_body,
        caustic_cascade=CAUSTIC_CASCADE,caustic_side=state.caustic_side,
        flags=(state.savings.sharp?WATER_CAUSTICS_SHARP:0)|(state.savings.unrippled?WATER_LIGHT_UNRIPPLED:0),sun_radius=state.sun_radius,caustic_pace=state.caustic_pace,
        band_body=pass.sun_direction.y>0?i32(state.band_body):-1,band_texel=state.band_texel,
        band_low={f32(state.band_low.x-f64(pass.origin.x)),f32(state.band_low.y-f64(pass.origin.z))}}
    bodies:=bodies_relative(state,pass.origin)
    return render.pass_params(pass,&params,size_of(params)) && render.pass_upload(pass,4,&bodies,state.count*size_of(Gpu_Body))
}
