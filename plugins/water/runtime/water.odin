package water

import "core:math"
import "core:math/linalg"
import "core:os"
import "mirai:asset"
import "mirai:core"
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

CAPACITY :: 8 // fluids and dry boxes a frame draws: those nearest the view (water_nearest)
SURFACE_PROGRAM :: "Water_Surface"
WATER_IOR :: f32(1.333)
CAUSTIC_TEXELS :: 256 // across one repeat of the pattern where the light lands, water.slang WATER_CAUSTIC_TEXELS
CAUSTIC_SAMPLES :: 2*CAUSTIC_TEXELS // of the surface across it, water.slang WATER_CAUSTIC_SAMPLES: light that spreads up to twice as wide still reaches every texel
LENS_WIDTH :: f32(0.01) // m of the surface over and under the near plane where its line shows on the lens

@(component,description="How the water of the Fluid of this entity looks: the material of its surface, and of its solid what it absorbs and scatters. A Fluid without it looks as the default. On an entity with a Volume and no Fluid, a zone where the water it lies in absorbs, scatters and takes the sun as it says.")
Water :: struct {
    material:base.Asset_Id,                          // of its surface and its solid; zero: a glass of water with the program of Water_Settings and the values below
    attenuation_color:[3]f32 `mirai:"color"`,        // what the water leaves of white light that crosses attenuation_distance of it
    attenuation_distance:f32 `mirai:"min=0,unit=m"`,
    scatter_color:[3]f32 `mirai:"color"`,            // of what it stops, the share it scatters towards the eye; under opacity, the color of its surface too
    opacity:f32 `mirai:"min=0,max=1"`,               // hides what lies behind the surface without darkening underwater diving (0: clear transmission, <1 keeps dry-box glass cuts, 1: opaque surface)
    roughness:f32 `mirai:"min=0,max=1"`,             // surface roughness of the water (0: default 0.02 smooth water; higher values give a softer, stylized satin sheen)
    caustics:f32 `mirai:"min=0,max=4"`,              // how much the pattern of light under the surface changes the light of the sun
    caustics_size:f32 `mirai:"min=0.25,max=8"`,       // how much wider that pattern is than the small waves of the surface make it: wider, its light and shade lie farther apart and it stays plain deeper down. A spectral ocean makes its own
    caustics_speed:f32 `mirai:"min=0,max=4"`,         // of the speed of real waves of that size, how fast it moves; Fluid_Waves do not change it. A spectral ocean moves its own
    foam_bias:f32 `mirai:"min=-1,max=1"`,            // of a spectral ocean: foam gathers where the Jacobian of its surface is under it; 0 where the crests fold over (Tessendorf eq. 45)
    foam_rate:f32 `mirai:"min=0"`,                   // how fast it gathers, a second, for each unit the Jacobian is under foam_bias
    foam_decay:f32 `mirai:"min=0,unit=s"`,           // it, and the wake of a body on any water, fades by 1/e in this long
    sun_scale:f32 `mirai:"section=Zone,min=0,max=4"`, // of a zone: what the light of the sun is times in its water, 0 in a cave it does not reach; an Add zone dims it over what is below
    zone:volume.Zone,                                // of a Water with a Volume and no Fluid: how it meets the water around, over its blend, and other zones
}

// The Surface program of the water without a material of its own; "" is
// SURFACE_PROGRAM. Another plugin that draws more on that surface names its
// own program here, one that takes the parameters of Water_Surface; a name no
// program has is SURFACE_PROGRAM.
@(storage,life="setting")
Water_Settings :: struct {
    surface_program:[asset.MATERIAL_NAME_BYTES]u8 `mirai:"text"`,
    // Quality: each spares GPU time for less of the light under the water; off, the physical side.
    shafts_unpatterned:bool `mirai:"section=Quality"`, // the shafts of the sun in the water are even, not gathered and spread as the caustics are ([T] 7.2.2): spares about 0.5 ms of the fog's light on an RX 580
    caustics_sharp:bool,     // the caustic planes are as sharp as a point sun makes them, not blurred by the disc of the sun: spares about 0.05 ms
    light_unrippled:bool,    // the light under the water crosses the surface as if the ripples the bodies make were not on it: spares the focus of the ripples
    // The bubbles a liquid rings (sounds.odin): .sound_sets of single bubbles that plugins/water/sounds/bubbles.py writes.
    splash_sound:base.Asset_Id `mirai:"optional,kind=.sound .sound_set,section=Sounds"`,   // of a body falling in; none: silent
    bubbling_sound:base.Asset_Id `mirai:"optional,kind=.sound .sound_set"`, // of a body moving under the surface; none: silent
    // The same in a liquid whose bubbles die fast, as glycerol's (BUBBLES_VISCOUS_DAMPING): the viscous banks.
    viscous_splash_sound:base.Asset_Id `mirai:"optional,kind=.sound .sound_set"`,   // none: splash_sound
    viscous_bubbling_sound:base.Asset_Id `mirai:"optional,kind=.sound .sound_set"`, // none: bubbling_sound
    // The same dying twice as fast as water's: the bubbles of a hot melt (BUBBLES_HOT_DAMPING).
    hot_splash_sound:base.Asset_Id `mirai:"optional,kind=.sound .sound_set"`,   // none: splash_sound
    hot_bubbling_sound:base.Asset_Id `mirai:"optional,kind=.sound .sound_set"`, // none: bubbling_sound
    bubble_gas:Bubble_Gas,   // the temperature the air of a bubble has, which its thermal damping goes with (Devin eq. 54)
    bubble_ring:Bubble_Ring, // how long a bubble rings: Own, as its liquid damps it; Nearest, as the bank nearest in damping, three steps
    pour:Pour_Sound,         // how the air a pour takes in rings: Sized, at its bubbles' Hinze radius; Bank, at the splash bank's own pitch; Silent
    wall:Wall_Sound,         // how a wave against a wall rings: Topliss, its impact and its pocket of air in the pocket's free modes; Pocket, the pocket as a hemisphere; Impact, the impact alone; Silent
}

// The temperature of the air in a bubble (sounds.odin: bubble_damping). Liquid: the liquid's own, which in a melt
// makes its thermal damping larger as the hot air conducts heat faster. Room: 293.15 K in every liquid.
Bubble_Gas :: enum u8 {Liquid, Room}

// How long a bubble rings (sounds.odin: bubble_fall). Own: its bank dies faster or slower, by the damping of a bubble
// of BUBBLE_Q_RADIUS in its liquid. Nearest: as its bank was written, one of water's, the hot and the viscous.
Bubble_Ring :: enum u8 {Own, Nearest}

// How the air a stream poured into a vessel takes in rings (sounds.odin: landing_pitch).
Pour_Sound :: enum u8 {Sized, Bank, Silent}

// How a wave against the wall of a vessel rings (sounds.odin: landing_heard, landing_pitch): Topliss, the impact and
// the air it traps against the wall (Peregrine 2003) at the pocket's free radial mode against the wall, under the
// surface and over the bed (Topliss, Cooker & Peregrine 1992); Pocket, the same pocket as a hemisphere of its
// volume, ringing as Minnaert's bubble of its radius; Impact, the impact alone; Silent.
Wall_Sound :: enum u8 {Topliss, Pocket, Impact, Silent}

CAUSTIC_CASCADE :: 2 // the cascade of a spectral ocean whose maps make its caustic pattern, one repeat of its patch

WATER_DEFAULT :: Water{attenuation_color={0.3,0.7,0.75},attenuation_distance=4,scatter_color={0.1,0.6,0.7},caustics=1,caustics_size=2,caustics_speed=0.4,foam_bias=0.4,foam_rate=20,foam_decay=2.5,sun_scale=1,zone=volume.ZONE_DEFAULT}

// water_waves.slang Water_Body: a fluid or a dry box of the frame.
@(private)
Gpu_Body :: struct {
    to_box:[3][4]f32, // rows: from the world to its box, whose sides are 1
    surface:[4]f32,   // x the height of its still surface, of a dry room the height its air starts at (AIR_WHOLE: all of it); y what it fills of its box (render.media_fill); z 1 for a dry room, w priority
    look:[4]f32,      // x caustics, y the share of absorption diffuse light takes (diffuse_share), z the index of refraction of its surface, w its waves
    absorption:[4]f32, // xyz 1/m it takes of red, green and blue light; w of the spectral ocean how far its waves reach, else 0
    waves:[phys.FLUID_WAVES][4]f32, // physics.Wave_Term: k along x and z, amplitude, across; of the ocean, of each cascade its side and the origin in repeats of it (ocean_relative)
    phases:[2][4]f32, // of each wave, at the origin of the pass and the time of the frame; of the ocean the textures of its maps A and B
    ripples:[4]f32,   // of a plane with ripples (phys.fluid_ripples): x 1, y m of a cell, z and w x and z of the lowest corner of their grid; else 0
}
#assert(size_of(Gpu_Body)==272)

@(private) AIR_WHOLE :: f32(-1e30) // m: where the air of a dry room starts while no water came back into it

@(private)
is_plane :: proc "contextless" (b:Gpu_Body) -> bool {return b.surface.y==f32(render.Media_Shape.Plane)}

// A dry room of the frame as a body of media: what the light, the fog and the glass of the surface cut by.
@(private)
room_media :: proc "contextless" (b:Gpu_Body) -> (room:render.Media_Body) {
    room={to_box=b.to_box,shape=render.Media_Shape(min(b.surface.y,f32(render.Media_Shape.Capsule)))}
    if b.surface.x>AIR_WHOLE {room.air_floor=b.surface.x}
    return
}

// The bodies of the frame for the light that crosses them (render.frame_media): highest priority first, a
// water before a dry room of the same priority (a room must outrank the water it carves), up to the last water; the caustic pattern of the
// first water with caustics, with the focus of its ripples, and the band of the waves of the first plane with
// waves around the camera.
@(private)
media_publish :: proc(state:^Water_Gpu,renderer:^render.Renderer,shafts_even:bool) {
    order:[CAPACITY]int
    for body,i in state.bodies[:state.count] {
        // Equal priorities keep the order of the fluids. A dry room must
        // strictly outrank the water it carves.
        j:=i
        for j>0 {
            other:=state.bodies[order[j-1]].surface
            if body.surface.w<other.w || body.surface.w==other.w && body.surface.z>=other.z {break}
            order[j]=order[j-1]
            j-=1
        }
        order[j]=i
    }
    bodies:[CAPACITY]render.Media_Body
    placed:[CAPACITY]int // where each body of the frame goes among them
    count:=0
    for i,j in order[:state.count] {
        b:=state.bodies[i]
        bodies[j]=room_media(b)
        placed[i]=j
        if b.surface.z==0 {
            bodies[j].still,bodies[j].air_floor=b.surface.x,nil
            bodies[j].ior,bodies[j].loss,bodies[j].diffuse_share=b.look.z,b.absorption.xyz,b.look.y
            count=j+1
        }
    }
    pattern:render.Media_Pattern
    t:=&state.ocean_textures
    // Only of the textures the frame writes before the light reads them (under_record).
    if state.caustic && state.pattern_body>=0 && state.pipelines.caustics!=0 && state.pipelines.photons!=0 && t.caustics[0]!=0 && t.caustics[1]!=0 {
        b:=state.bodies[state.pattern_body]
        pattern={body=placed[state.pattern_body],planes=t.caustics,depths=CAUSTIC_DEPTHS,side=state.caustic_side,
            strength=b.look.x,shafts_even=shafts_even}
        // The detail waves read it twice; a cascade of the ocean once.
        if state.caustic_body<0 {pattern.patches=CAUSTIC_PATCHES}
        if state.pattern_body==state.ripple_body && state.focused && state.pipelines.focus!=0 {
            pattern.focus,pattern.focus_low,pattern.focus_side=t.focus,state.ripple_low,b.ripples.y*phys.RIPPLE_CELLS
        }
    }
    band:render.Media_Band
    if state.band_body>=0 && state.pipelines.band!=0 && t.band!=0 {
        band={body=placed[state.band_body],texture=t.band,low=state.band_low,side=BAND_TEXELS*BAND_TEXEL,reach=phys.waves_reach(state.waves[state.band_body])}
        if state.band_body==ocean_body(state) {band.reach=state.bodies[state.band_body].absorption.w}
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
            h,_:=phys.spectrum_surface_at(o.kept[:],o.now[:],&o.spectrum,state.time,f64(eye.x),f64(eye.z))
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

// The band of the waves of a plane around the camera (water_band.comp): BAND_TEXELS a side of BAND_TEXEL m.
BAND_TEXELS :: 256 // water_band.comp WATER_BAND_TEXELS
BAND_TEXEL :: f32(0.5)

@(storage,life="host")
Water_Gpu :: struct {
    surface:base.Asset_Id, // the generated grid of the planes
    made:bool,             // surface was asked for
    pipelines:struct {photons,caustics,band,focus,over:render.Pipeline},
    bodies:[CAPACITY]Gpu_Body,
    boxes:[CAPACITY]mm.Transform,
    waves:[CAPACITY]phys.Surface_Waves, // of each body, in the world
    count:int,
    zones:[render.MEDIA_ZONES]render.Media_Zone, // where the water of the frame is another, in the order they apply (zones.odin)
    zone_bounds:[render.MEDIA_ZONES]mm.Aabb,     // of each, in the world; without end where it has none
    zone_count:int,
    time:f64,     // s of the simulation the waves of the frame are at
    wet:bool,     // some fluid of the frame is water, not a dry box
    caustic:bool, // some fluid of the frame has caustics
    ior:f32,      // of the first fluid of the frame with caustics
    caustic_body:i32, // that fluid when it is the spectral ocean and its own maps make the pattern; else -1
    caustic_side:f32, // m: the repeat of the pattern
    caustic_pace:f32, // of the detail waves of the pattern, their time over that of the surface
    pattern_body:int, // the body of the frame the caustic pattern lies under: the first water with caustics; -1 none
    band_body:int,    // the plane of the frame whose band of waves the frame writes around the camera; -1 none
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
    sharp:bool,       // Water_Settings.caustics_sharp
    unrippled:bool,   // Water_Settings.light_unrippled
    sun_radius:f32,   // radians, of the renderer
    looks:[CAPACITY]Water_Look,
    look_count:int,
    waters_seen:core.Seen, // the Water rows the looks were made with
    properties_seen:core.Seen, // and the properties of the substances (phys.Fluid_Properties)
    looks_seen:u64, // and the rounds of the assets
    sheets:[CAPACITY]Sheet,
    ribbons:[CAPACITY]Ribbon,
    sheet_pipeline:render.Pipeline,
    frame:u64,
    fluids:[dynamic]phys.Fluid_Info, // every fluid of the frame, among which the nearest are drawn: grows with them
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
    opaque:bool, // its surface hides what is under it (surface_opaque)
}

// What the substance of a fluid gives its look, when fluid_media wrote its
// phys.Fluid_Properties: the index of refraction of a liquid's surface (at
// 550 nm), and of a melt the opaque metal of its surface, which reflects at
// normal incidence what it does not emit and glows at its temperature.
@(private)
Surface_Optics :: struct {
    ior:f32,
    melt:bool,
    reflectance:[3]f32,
    emission:[3]f32, // nits
}

// The look of the fluid of an entity: its Water (WATER_DEFAULT without one) with the absorption of its
// substance in place of the attenuation its Water gives, and its optics. gas: its substance is a gas, which
// the water does not draw (no surface, no medium of water, nobody under it).
@(private)
substance_look :: proc(waters:^core.Table(Water,.Read),properties:^core.Table(phys.Fluid_Properties,.Read),e:core.Entity) -> (look:Water,optics:Surface_Optics,gas:bool) {
    custom:bool
    look,custom=core.get(waters,e)
    if !custom {look=WATER_DEFAULT}
    optics.ior=WATER_IOR
    if properties==nil {return}
    p,has:=core.get(properties,e)
    if !has {return}
    if .Gas in p.flags {return look,optics,true}
    if .Melt in p.flags && p.reflectance!={} {
        optics.melt,optics.reflectance,optics.emission=true,p.reflectance,p.emission
        return
    }
    if p.refractive_index[1]>1 {optics.ior=p.refractive_index[1]} // 1: not known, so water's
    // Beer-Lambert's coefficients as what a length of it leaves of each channel: a metre, or for a liquid that
    // takes more than 1/m (a wine) the length its strongest channel falls to 1/e over, so no channel rounds to 0.
    if p.absorption!={} {
        look.attenuation_distance=substance_attenuation_distance(p.absorption)
        for a,i in p.absorption {look.attenuation_color[i]=math.exp(-max(a,0)*look.attenuation_distance)}
    }
    return
}

// The length (m) the attenuation of a substance that takes absorption (1/m) of each channel is given over: 1, or
// 1 / the largest past 1/m.
substance_attenuation_distance :: proc "contextless" (absorption:[3]f32) -> f32 {
    strongest:=max(absorption[0],absorption[1],absorption[2])
    return 1/strongest if strongest>1 else 1
}

// The row of the material of a volume and the index of refraction of its surface.
@(private)
look_of :: proc(state:^Water_Gpu,assets:^host.Assets,e:core.Entity,look:Water,program:string,ocean:^Water_Ocean=nil,ripples:^Ocean_Textures=nil,optics:=Surface_Optics{ior=WATER_IOR}) -> Water_Look {
    for known in state.looks[:state.look_count] {if known.entity==e {return known}}
    made:=Water_Look{entity=e,ior=optics.ior}
    if look.material!={} {
        made.row=host.assets_material_row(assets,look.material)
        made.ior=max(host.assets_material_values(assets,made.row).ior,1)
    } else {made.row,_=default_material(assets,look,program,ocean,ripples,optics)}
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
default_material :: proc(assets:^host.Assets,look:Water,name:string,ocean:^Water_Ocean=nil,ripples:^Ocean_Textures=nil,optics:=Surface_Optics{ior=WATER_IOR}) -> (row:u32,ok:bool) {
    desc:=host.assets_material_values(assets,0)
    if optics.melt {
        // A molten metal: opaque, as smooth as water, reflecting its reflectance and glowing in nits.
        desc.roughness,desc.metallic,desc.transmission,desc.base_color=0.02,1,0,optics.reflectance
        desc.emission,desc.emission_mode=optics.emission,.Physical
        return host.assets_material_derive(assets,desc)
    }
    transmission,roughness,surface_tint:=surface_tint_for(look)
    desc.roughness,desc.transmission,desc.ior,desc.thickness=roughness,transmission,optics.ior,1
    if transmission<1 {desc.base_color=surface_tint}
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
        Value :: struct {name:string,v:[4]f64}
        values:=[?]Value{
            {"maps_a",maps[0]},{"maps_b",maps[1]},{"moments",maps[2]},
            {"foam_map",{f64(render.texture_index(ocean.shared.foam)),0,0,0}},
            {"foam_corner",{f64(render.texture_index(ocean.shared.corner)),0,0,0}},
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
    return (1-scattered*(1+MEDIUM_ANISOTROPY)*0.5)/DIFFUSE_COSINE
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
// level. A moving room changes light paths at both its old and new pose.
@(private)
medium_change :: proc(r:^render.Renderer,before,after:Gpu_Body,from,to:mm.Transform) {
    changed:=before.surface!=after.surface || before.absorption.xyz!=after.absorption.xyz || before.look.yz!=after.look.yz
    if is_plane(before) || is_plane(after) {
        if changed {render.frame_medium_changed(r)}
    } else if changed || from!=to {
        unit:=mm.aabb_from_center({},{0.5,0.5,0.5})
        bounds:=mm.aabb_merge(mm.aabb_transform(unit,mm.transform_matrix(from)),mm.aabb_transform(unit,mm.transform_matrix(to)))
        render.frame_medium_changed(r,&bounds)
    }
}

// The water of the frame: its surfaces as instances, its media into the fog,
// the passes of the light under it and what goes over its glass.
@(step="render",loops="game editor",before="render_sync")
water_render :: proc(
    state:^Water_Gpu,media:^fog.Fog_Media,waters:^core.Table(Water,.Read),physics:core.Ref(phys.Physics_State),
    settings:Water_Settings,view:core.View,app:^host.App,time:core.Time,frame:core.Frame_Time,id:core.World_Id,
    places:^core.Table(volume.Volume,.Read),worlds:^core.Table(core.World_Transform,.Read),seats:core.Ref(input.Seats),
    properties:^core.Table(phys.Fluid_Properties,.Read),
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
    // Vessels draw by their own step (vessels_render) and a gas draws no surface: neither takes one of the
    // CAPACITY bodies of the frame from a water.
    kept_total:=0
    for info in state.fluids[:total] {
        if info.desc.shape==.Vessel {continue}
        if _,_,gas:=substance_look(waters,properties,info.entity);gas {continue}
        state.fluids[kept_total]=info
        kept_total+=1
    }
    total=kept_total
    found:[CAPACITY]phys.Fluid_Info
    count:=water_nearest(state.fluids[:total],view.position,CAPACITY)
    copy(found[:],state.fluids[:count])
    if count==0 {return}
    zones_place(state,app.renderer,waters,sources,{places,worlds,parents,sections,nil},view.position,problems,time,frame)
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
        if info.desc.shape!=.Plane || info.desc.density<=0 || info.desc.waves.model!=.Fourier {continue}
        if state.ocean==nil {state.ocean=ocean_of(state,world)}
        if state.ocean!=nil && ocean_prepare(state.ocean,app.renderer,info.desc.waves.spectrum,&app.jobs) {ocean_at=i}
        break
    }
    // Only the owner of the shared textures is part of the material.
    // The spectrum, including changes in wind, is in the texels themselves.
    role:=ocean_at>=0?(u64(found[ocean_at].entity)+1)*0x9e3779b97f4a7c15:0
    if seen:=app.assets.revision+app.assets.appearance+base.name_hash(program)+role;core.touched(waters,&state.waters_seen) | core.touched(properties,&state.properties_seen) | (seen!=state.looks_seen) {
        state.looks_seen,state.look_count=seen,0
    }
    state.time=waves_time(physics,time,frame,app)
    near:=lens_reach(view)+LENS_WIDTH
    lens,covered:bit_set[0..<CAPACITY]
    materials:[CAPACITY]u32
    kept:[CAPACITY]phys.Fluid_Info
    pending:[CAPACITY]Body_Medium
    pending_count:=0
    occupied:bit_set[0..<CAPACITY]
    for info,i in found[:count] {
        desc:=info.desc
        look,optics,gas:=substance_look(waters,properties,info.entity)
        if gas {continue}
        dry:=desc.density<=0
        // Its program takes the ripples, of the first water that has them: their foam, and of a river, whose ribbon
        // is made once, their tilt.
        rippled:=desc.waves.ripple_cell>0 && state.ripple_textures
        // Dry boxes never draw a surface of their own; glass_layer.frag.slang clips
        // the water surface against their Solid_Cuts and solid_segment integrates the
        // wet intervals around them.
        made:=dry?Water_Look{entity=info.entity,ior=WATER_IOR}:look_of(state,app.assets,info.entity,look,program,i==ocean_at?state.ocean:nil,rippled?&state.ocean_textures:nil,optics)
        if desc.shape==.Path {
            if rippled && !state.rippled {ripples_gather(state,physics,info,time,frame,look.foam_decay)}
            ribbon_place(state,app,physics,found[:count],i,made.row)
            continue
        }
        body:Gpu_Body
        box:=fluid_box(info)
        shape:=desc.shape==.Plane?render.Media_Shape.Plane:.Box
        solid:=phys.fluid_round(desc)
        // The simulation bounds enclose a turned prism. Use the drawn pose
        // for the wall, the water mask and the fog, including between ticks.
        if dry {
            place,has:=core.get(places,info.entity)
            world,posed:=core.get(worlds,info.entity)
            drawn:=time.playing?render.drawn_transform(world,frame):world.transform
            if has && posed && desc.shape==.Round {solid=volume.revolution(place,drawn)}
            if has && posed && place.shape==.Box {
                size:=2*place.extents*linalg.abs(drawn.scale)
                lift:=0.5*(size.y-desc.depth)
                size.y=desc.depth
                box={drawn.position+mm.quat_rotate(drawn.rotation,{0,lift,0}),drawn.rotation,size+0.002}
            }
        }
        air:=AIR_WHOLE
        if desc.shape==.Round {box,shape,air=round_box(solid,desc.depth,dry)}
        top:=info.top
        reach:=phys.waves_reach(desc.waves)
        if desc.shape==.Plane {
            // The plane follows the camera: its grid by whole steps, its medium as it is, from under its troughs.
            box={{view.position.x,top-reach-0.5*PLANE_DEPTH,view.position.z},1,{2*PLANE_REACH,PLANE_DEPTH,2*PLANE_REACH}}
        }
        // The solid of the glass absorbs what the view crosses along its bent way and scatters the light
        // around. The fog adds the shafts of the sun and local lights in the water.
        medium:=fog.Medium{box=box,priority=desc.priority,dry=true}
        if air>AIR_WHOLE {medium.air_floor=air}
        taken:=absorption(look)
        if !dry {
            density,color:=scattering(taken,look.scatter_color)
            medium={box=box,density=density,color=color,anisotropy=MEDIUM_ANISOTROPY,priority=desc.priority,carved=true,glass=true,shade=taken}
        }
        if desc.shape==.Round {medium.shape=shape}
        pending[pending_count]={medium=medium,body=-1}
        pending_count+=1
        to_world:=mm.transform_matrix(box)
        if abs(linalg.determinant(to_world))<1e-12 {continue}
        inverse:=linalg.inverse(to_world)
        body.to_box=mm.mat4_rows(inverse)
        local:=linalg.abs((inverse*[4]f32{view.position.x,view.position.y,view.position.z,1}).xyz)
        if dry {
            margin:=desc.shape==.Round?mm.revolution_depth(solid,view.position):lens_margin(local,box.scale)
            margin=min(margin,view.position.y-air)
            if margin>=0 {occupied+={state.count}}
            if margin>near {covered+={state.count}}
        }
        body.surface={dry?air:top,render.media_fill(body.to_box,shape),dry?1:0,f32(desc.priority)}
        body.look={max(look.caustics,0),diffuse_share(look),made.ior,f32(desc.waves.count)}
        body.absorption={taken.r,taken.g,taken.b,0}
        if i==ocean_at && !dry {
            body.absorption.w,body.look.w=max(reach,1e-6),0
            state.ocean.slot=state.count+1
            state.ocean.foam={look.foam_bias,max(look.foam_decay,0),max(look.foam_rate,0)}
        }
        // The ripples the bodies in it make, of the first water that has them.
        if !dry && !state.rippled && ripples_gather(state,physics,info,time,frame,look.foam_decay) {
            state.ripple_body=state.count
            body.ripples={1,state.ripple_cell,0,0}
        }
        pending[pending_count-1].body,pending[pending_count-1].opaque,pending[pending_count-1].caustics=state.count,made.opaque,!dry && (look.caustics>0 || zones_caustic(state))
        pending[pending_count-1].size,pending[pending_count-1].speed=look.caustics_size,look.caustics_speed
        if !dry && abs(view.position.y-top)<=near+reach {lens+={state.count}}
        materials[state.count]=made.row
        kept[state.count]=info
        state.waves[state.count]=desc.waves
        if was_wet && state.count<previous {
            medium_change(app.renderer,state.bodies[state.count],body,state.boxes[state.count],box)
        }
        state.boxes[state.count]=box
        state.bodies[state.count]=body
        state.count+=1
    }
    if ocean_body(state)>=0 {
        state.ocean.time,state.ocean.eye=state.time,view.position
        state.ocean_ready=ocean_draw(state.ocean,app.renderer)
        // Without its maps this frame the ocean is drawn still.
        if !state.ocean_ready {
            state.bodies[state.ocean.slot-1].absorption.w=0
            state.ocean.slot=0
        }
    }
    state.sharp,state.unrippled=settings.caustics_sharp,settings.light_unrippled
    water_media(state,media,pending[:pending_count],view)
    // The views of several players at this machine are not the view of the frame: each may hold the surface.
    views:=seats.ptr!=nil && seats.local_count>1
    if ocean_body(state)>=0 {
        o:=state.ocean
        body:=state.bodies[o.slot-1]
        o.drawn=views || band_seen(view,body.surface.x,body.absorption.w)
        // Over the band, the view sees under it only through it: the light under the water reads the maps of
        // what it sees there.
        o.read=o.drawn || state.wet && view.position.y<=body.surface.x+body.absorption.w
    }
    state.sun_radius=render.sun_radius(app.renderer)
    eye,eye_entity,eye_in:=phys.fluid_at(physics,view.position)
    // The physics answers at the time of the world; the waves are drawn at state.time (between its last two
    // steps, or the clock of the application without Play), so the surface over the eye is found there.
    if eye_in && eye.normal.y>0 {eye.height=eye_surface(state,kept[:state.count],eye_entity,view.position,eye.height)}
    // The eye under the surface of a water: the view exposes for the light that comes down around it.
    if eye_in && eye.density>0 {
        if look,_,gas:=substance_look(waters,properties,eye_entity);!gas {
            seen:=optics_zoned(optics_of(look),state.zones[:state.zone_count],view.position)
            render.frame_eye_medium(app.renderer,seen.loss*seen.diffuse_share*max(eye.height-view.position.y,0))
        }
    }
    // Pass every water surface's wave top and higher-priority dry cuts so glass
    // clips the surface per fragment and integrates only wet ray segments.
    for info,i in kept[:state.count] {
        if info.desc.density<=0 {continue}
        cuts:[CAPACITY]render.Media_Body
        count:=0
        inside:=false
        for room,j in kept[:state.count] {
            if room.desc.density>0 || room.desc.priority<=info.desc.priority {continue}
            inside||=j in occupied
            if j in covered {lens-={i}}
            cuts[count]=room_media(state.bodies[j])
            count+=1
        }
        follows:=eye_in && eye.normal.y>0 && info.entity==eye_entity
        if !inside && !follows && count==0 {continue}
        surface:=info.top
        if inside {
            if info.desc.shape!=.Plane && !phys.fluid_holds(physics,info.fluid,view.position) {continue}
            surface=eye_surface(state,kept[:state.count],info.entity,view.position,info.top)
        } else if follows {
            surface=eye.height
        }
        render.frame_solid_top(app.renderer,u64(info.entity),base.name_hash("water"),view.position,surface,cuts[:count])
    }
    for info,i in kept[:state.count] {
        if info.desc.density<=0 {continue}
        lake:=info.desc.shape==.Plane?nil:&kept[i]
        seen:=views || band_seen(view,info.top,phys.waves_reach(info.desc.waves))
        sheet_place(state,app.assets,app.renderer,&app.extras,view,i,info.entity,materials[i],physics,lake,seen)
    }
    if state.count==0 {return}
    state.pipelines={}
    if state.wet {
        light_prepare(state,app.renderer,view)
        if state.caustic {
            state.pipelines.photons=render.stage_pipeline(app.renderer,{stage=.Simulate,shader="water_photons",name="water photons"})
            state.pipelines.caustics=render.stage_pipeline(app.renderer,{stage=.Simulate,shader="water_caustics",name="water caustics"})
            if state.focused {state.pipelines.focus=render.stage_pipeline(app.renderer,{stage=.Simulate,shader="water_ripple_caustics",name="water ripple focus"})}
        }
        if state.band_body>=0 {state.pipelines.band=render.stage_pipeline(app.renderer,{stage=.Simulate,shader="water_band",name="water band"})}
        media_publish(state,app.renderer,settings.shafts_unpatterned)
        if state.caustic || state.band_body>=0 {render.frame_node(app.renderer,{stage=.Simulate,name="water under",record=under_record,user=state})}
    }
    // Over the glass: the line of a surface the near plane may cross.
    if lens!={} {
        state.pipelines.over=render.stage_pipeline(app.renderer,{stage=.Blend,shader="water_over",name="water over",blend=.Alpha})
        if state.pipelines.over!=0 {render.frame_node(app.renderer,{stage=.Blend,name="water over",record=over_record,user=state})}
    }
}

// The medium a fluid or a dry box of the frame gives the fog, in the order of the fluids, and what
// water_media decides by.
@(private)
Body_Medium :: struct {
    medium:fog.Medium,
    body:int,      // the body it is drawn as among those of the frame; -1: none
    opaque:bool,   // its surface hides what is under it
    caustics:bool, // its water has caustics
    size,speed:f32, // of them (Water.caustics_size, caustics_speed)
}

// The media of the bodies of the frame into the fog, and the water whose caustic pattern the frame makes:
// neither of a water nothing under whose surface shows (water_hidden), and no medium of one that stops no
// light.
@(private)
water_media :: proc(state:^Water_Gpu,media:^fog.Fog_Media,bodies:[]Body_Medium,view:core.View) {
    for b in bodies {
        if !b.medium.dry && b.body>=0 && b.opaque && water_hidden(state,b.body,view) {continue}
        if !b.medium.dry && b.body>=0 {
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
        // A clear water is seen where a zone makes it another.
        if b.medium.dry || b.medium.density>0 || state.zone_count>0 && b.body>=0 {fog.medium_add(media,b.medium)}
    }
}

// The textures the light under the water reads, made the first time, and the band of the waves of the first
// plane of the frame with waves, around the eye of the view, where the view may see it: none of a plane
// without the textures.
@(private)
light_prepare :: proc(state:^Water_Gpu,renderer:^render.Renderer,view:core.View) {
    t:=&state.ocean_textures
    if t.renderer==nil {
        t.renderer=renderer
        state.unbanded=os.get_env("MIRAI_WATER_BAND",context.temp_allocator)=="0"
    }
    if t.renderer!=renderer {return}
    held :: proc(renderer:^render.Renderer,texture:^render.Texture_Handle,side:u32,name:string) -> bool {
        if texture^==0 {texture^,_=render.texture_add_dynamic(renderer,side,side,.RGBA16F,false,name,storage=true)}
        return texture^!=0
    }
    if state.caustic && !(held(renderer,&t.caustics[0],CAUSTIC_TEXELS,"water caustics") && held(renderer,&t.caustics[1],CAUSTIC_TEXELS,"water caustics deepest")) {state.caustic=false}
    state.focused=state.caustic && state.ripple_body>=0 && state.ripple_body==state.pattern_body && !state.unrippled &&
        held(renderer,&t.focus[0],RIPPLE_FOCUS_TEXELS,"water ripple focus") && held(renderer,&t.focus[1],RIPPLE_FOCUS_TEXELS,"water ripple focus deepest")
    for b,i in state.bodies[:state.count] {
        if state.unbanded {break}
        if b.surface.z!=0 || !is_plane(b) {continue}
        if !(b.look.w>0 || i==ocean_body(state)) {break}
        reach:=b.absorption.w if i==ocean_body(state) else phys.waves_reach(state.waves[i])
        if !band_seen(view,b.surface.x,reach) || !held(renderer,&t.band,BAND_TEXELS,"water band") {break}
        half:=f64(BAND_TEXELS/2)*f64(BAND_TEXEL)
        state.band_body=i
        state.band_low={math.floor(f64(view.position.x)/f64(BAND_TEXEL))*f64(BAND_TEXEL)-half,math.floor(f64(view.position.z)/f64(BAND_TEXEL))*f64(BAND_TEXEL)-half}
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
    for dry in 0..<state.count {if dry_crosses(state,dry,body) {return false}}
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
// where its air starts: depth under its highest point, all of it unless water came back into it (AIR_WHOLE).
@(private)
round_box :: proc "contextless" (r:mm.Revolution,depth:f32,dry:bool) -> (box:mm.Transform,shape:render.Media_Shape,air:f32) {
    // As fluid_box, a dry one ends 1 mm behind its walls.
    box={r.center,mm.quat_between({0,1,0},r.axis),2*[3]f32{r.radius,r.half+(r.caps?r.radius:0),r.radius}+(dry?0.002:0)}
    whole:=mm.revolution_bounds(r)
    air=dry && depth<0.9999*(whole.max.y-whole.min.y)?whole.max.y-depth:AIR_WHOLE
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
        for texture in t.caustics {render.pass_texture_settle(pass,texture)}
    }
    if state.focused && state.pipelines.focus!=0 {
        render.pass_timestamp(pass,"water ripple focus")
        render.pass_pipeline(pass,state.pipelines.focus)
        if !bodies_bind(pass,state) || !render.pass_upload(pass,6,&state.ripples,RIPPLE_GRID*size_of(f32)) {return}
        if !render.pass_texture_bind(pass,0,t.focus[0],0) || !render.pass_texture_bind(pass,1,t.focus[1],0) {return}
        render.pass_dispatch(pass,(RIPPLE_FOCUS_TEXELS+7)/8,(RIPPLE_FOCUS_TEXELS+7)/8)
        for texture in t.focus {render.pass_texture_settle(pass,texture)}
    }
    if state.band_body>=0 && state.pipelines.band!=0 {
        render.pass_timestamp(pass,"water band")
        render.pass_pipeline(pass,state.pipelines.band)
        if !bodies_bind(pass,state) || !render.pass_texture_bind(pass,0,t.band,0) {return}
        render.pass_dispatch(pass,(BAND_TEXELS+7)/8,(BAND_TEXELS+7)/8)
        render.pass_texture_settle(pass,t.band)
    }
}

@(private)
over_record :: proc(pass:^render.Pass,user:rawptr) {
    state:=cast(^Water_Gpu)user
    if pass.glass==.Behind {return}
    render.pass_blend_begin(pass,"water over")
    render.pass_pipeline(pass,state.pipelines.over)
    if bodies_bind(pass,state) {render.pass_draw(pass,3)}
    render.pass_end(pass)
}

// Binds what water.slang declares for the stages of the water (WATER_STAGE):
// the constants of the pass and the bodies of the frame, relative to its
// origin. A pass of another plugin over the water binds them with this after
// its pipeline.
bodies_bind :: proc(pass:^render.Pass,state:^Water_Gpu) -> bool {
    params:=Gpu_Params{count=u32(state.count),lens=LENS_WIDTH,ior=state.ior,caustic_body=state.caustic_body,
        caustic_cascade=CAUSTIC_CASCADE,caustic_side=state.caustic_side,
        flags=(state.sharp?WATER_CAUSTICS_SHARP:0)|(state.unrippled?WATER_LIGHT_UNRIPPLED:0),sun_radius=state.sun_radius,caustic_pace=state.caustic_pace,
        band_body=i32(state.band_body),band_texel=BAND_TEXEL,
        band_low={f32(state.band_low.x-f64(pass.origin.x)),f32(state.band_low.y-f64(pass.origin.z))}}
    bodies:=bodies_relative(state,pass.origin)
    return render.pass_params(pass,&params,size_of(params)) && render.pass_upload(pass,4,&bodies,state.count*size_of(Gpu_Body))
}
