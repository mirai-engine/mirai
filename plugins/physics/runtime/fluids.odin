package physics

import "core:math"
import "core:math/linalg"
import "mirai:core"
import scene "mirai:engine/scene"
import volume "mirai:engine/volume"
import "core:slice"
import "mirai:std/base"
import mm "mirai:std/math"
import sim "plugins:physics/runtime/sim"

Fluid_Shape :: sim.Fluid_Shape
Fluid_Desc :: sim.Fluid_Desc
Fluid_Sample :: sim.Fluid_Sample
Fluid_Flag :: sim.Fluid_Flag
Fluid_Flags :: sim.Fluid_Flags
Fluid_Wave :: sim.Fluid_Wave
Wave_Term :: sim.Wave_Term
FLUID_WAVES :: sim.FLUID_WAVES
wave_terms :: sim.wave_terms
wave_point :: sim.wave_point
wave_surface :: sim.wave_surface
Surface_Waves :: sim.Fluid_Waves
Wave_Model :: sim.Wave_Model
Fluid_Spectrum :: sim.Fluid_Spectrum
Fluid_Motion :: sim.Fluid_Motion
Vof_Form :: sim.Vof_Form
Pour_Form :: sim.Pour_Form
Landing_Kind :: sim.Landing_Kind
Vof_Forces :: sim.Vof_Forces
Vof_Mode :: sim.Vof_Mode
Vof_Passes :: sim.Vof_Passes
vof_passes :: sim.vof_passes
Fluid_Handle :: sim.Fluid_Handle
Vof_Device_Job :: sim.Vof_Device_Job
Vof_Fixed :: sim.Vof_Fixed
Vof_Fixed_Set :: sim.Vof_Fixed_Set
vof_twin :: sim.vof_twin // a job of Vof_Device_Hook on the CPU's twin, on this thread: what a device must give
Vof_Params :: sim.Vof_Params
Vof_Kernel :: sim.Vof_Kernel
VOF_SET_WORDS :: sim.VOF_SET_WORDS
VOF_CLOCK_WORDS :: sim.VOF_CLOCK_WORDS
VOF_CLOCK_PASSES :: sim.VOF_CLOCK_PASSES
VOF_SOLVED :: sim.VOF_SOLVED
VOF_FIXED_WORDS :: sim.VOF_FIXED_WORDS
VOF_ONE :: sim.VOF_ONE
VOF_CELL_COUNT :: sim.VOF_CELLS*sim.VOF_HEIGHT*sim.VOF_CELLS // cells of a grid's arrays
Vof_Grid :: sim.Vof_Grid
Vof_View :: sim.Vof_View
Vof_Drive :: sim.Vof_Drive
VOF_DRIVES :: sim.VOF_DRIVES

// The volume of fluid of a Gpu_View vessel entity's fluid as it was made (read only: the grid holds still), the
// drives of its steps and its slot among the world's grids; the floor of its sheet under each cell less its still
// level, and whether it is wet: what the GPU steps and draws a copy from. False for another fluid.
fluid_vof_view :: proc(physics:core.Ref(Physics_State),fluid:sim.Fluid_Handle,floor:^[SHALLOW_CELLS*SHALLOW_CELLS][2]f32) -> (grid:^Vof_Grid,view:^Vof_View,slot:int,ok:bool) {
    if physics.ptr==nil || !physics.ready {return}
    w:=&physics.ptr.world
    grid,view,slot,ok=sim.fluid_vof_view(w,fluid)
    if ok && floor!=nil {ok=sim.fluid_sheet_floor(w,fluid,floor)}
    return
}

// A device for the volumes of fluid of Vof_Mode.Gpu_Synced: the plugin that reaches the GPU (water) sets it in
// each frame it can step them, physics_step gives it to the simulation of its step (sim.World_Desc.vof_device),
// which calls it inside the step and takes back the same bits its twin on the CPU gives. Unset, they step on the
// twin.
@(storage,life="host")
Vof_Device_Hook :: struct {
    step:sim.Vof_Device,
    user:rawptr,
}
VOF_CELLS_DEFAULT :: sim.VOF_CELLS_DEFAULT
slosh_surface :: sim.slosh_surface
slosh_surface_box :: sim.slosh_surface_box
SHALLOW_CELLS :: sim.SHALLOW_CELLS
Spectrum_Mode :: sim.Spectrum_Mode
SPECTRUM_CASCADES :: sim.SPECTRUM_CASCADES
SPECTRUM_SIZE :: sim.SPECTRUM_SIZE
SPECTRUM_SIDES :: sim.SPECTRUM_SIDES
spectrum_mode :: sim.spectrum_mode
Spectrum_Sums :: sim.Spectrum_Sums
spectrum_sums_make :: sim.spectrum_sums_make
spectrum_sums_free :: sim.spectrum_sums_free
spectrum_index :: sim.spectrum_index
spectrum_measure :: sim.spectrum_measure
spectrum_phase :: sim.spectrum_phase
spectrum_modes_kept :: sim.spectrum_modes_kept
spectrum_key :: sim.spectrum_key
spectrum_gain :: sim.spectrum_gain
spectrum_surface_at :: sim.spectrum_surface_at
Spectrum_Now :: sim.Spectrum_Now
wave_origin :: sim.wave_origin
FLUID_PATH_POINTS :: sim.FLUID_PATH_POINTS
#assert(FLUID_PATH_POINTS==volume.SPLINE_POINTS)

// The points of the path a fluid fills (Fluid_Info.fluid), laid on the ground, whose curve its surface
// follows (mm.path_at), each no higher than the one before; zero for another fluid.
fluid_path :: proc(physics:core.Ref(Physics_State),fluid:sim.Fluid_Handle,out:^[FLUID_PATH_POINTS]mm.Path_Point) -> int {
    return physics.ptr!=nil && physics.ready?sim.fluid_path(&physics.world,fluid,out):0
}

// How far the waves reach over and under the still surface.
waves_reach :: proc "contextless" (waves:Surface_Waves) -> f32 {
    w:=waves
    return sim.waves_reach(&w)
}

// Water, or another fluid, that bodies float in by their density and
// characters swim in, where the Volume of its entity says: a Plane is
// everything under the height of the entity, a Box its volume, with the top
// as the surface (a lake in its basin, a pool); the yaw of the entity turns a
// box and its current. A Sphere, a Capsule or a Cylinder is filled to its
// highest point, however the entity turns it, and holds still. A volume.Spline on the entity makes it water along its
// path instead (a river), as deep as the height of its points, flowing along it
// at their speed and across and up by its current, whose z is zero; its
// surface never rises from the first point to the last. With density zero, the
// air of a volume with an end that takes the fluid of lower priority out of where it is: a
// base under the sea, a room that floods as the floor of its air rises (fill).
// Where two fluids meet, or two dry boxes, the one of higher priority decides.
// A fluid ends at its border.
@(component,replicated,shared,description="Water or another fluid in the Volume of its entity, a Plane (a sea), a Box or an Outline (a lake, a pool), a Sphere, a Capsule or a Cylinder, or along the Spline of its entity (a river): bodies float in it by their density and characters swim in it. With density 0, a dry volume that takes out the fluid of lower priority, as the air of a base under the sea; its fill is how much of it has flooded.")
Fluid :: struct {
    density:f32 `mirai:"min=0,unit=kg/m3"`, // 1000 fresh water, 1025 the sea; 0: dry, only in a volume with an end
    current:[3]f32 `mirai:"unit=m/s"`,      // in the frame of the entity; of a river, across it (+X to its right) and up, along it the speed of its points
    priority:i32,                           // where fluids or dry boxes meet, the higher decides
    fill:f32 `mirai:"min=0,max=1"`,         // of a dry volume, the share of its height the fluid under it took back from its floor up: 0 dry, 1 flooded whole
}

FLUID_DEFAULT :: Fluid{density=1000}

VESSEL_POINTS :: 16

// The vessel a Fluid fills, in place of its Volume (sim/fluid_vessel.odin): a
// solid of revolution about the up of the entity, upright whatever it turns,
// whose profile gives the radius of the inside at each height over the entity,
// bottom up, widening and then narrowing (a glass, a bottle, a crucible). Its
// liquid is a mass, not a level: the level is the height that holds mass over
// the density of the fluid (of its substance, when fluid_media gives one), so
// a liquid that expands as it warms rises in the glass. Past what the vessel
// holds it is full to its rim. No current, waves or ripples: as its entity
// moves, its liquid sloshes as motion says (sim/fluid_slosh.odin).
@(component,replicated,description="The vessel the Fluid of this entity fills, in place of its Volume: a solid of revolution about the up of the entity whose profile gives the radius of the inside at each height, bottom up (a glass, a bottle, a crucible). Its liquid has a mass, and rises to the level that holds it at its density; as the entity moves, it sloshes as motion says.")
Fluid_Vessel :: struct {
    mass:f32 `mirai:"min=0,unit=kg"`,              // of the liquid
    count:u32 `mirai:"min=2,max=16"`,              // points of the profile
    profile:[VESSEL_POINTS][2]f32 `mirai:"section=Profile,unit=m"`, // radius of the inside and height over the entity, each higher than the one before
    motion:Fluid_Motion,                           // how its liquid moves as the entity does: Still stays level; Mechanical sloshes in the first two modes of the vessel, masses on springs (Dodge 2000); Shallow as a sheet of shallow water (Kurganov & Petrova 2007); Vof as a volume of fluid (Hirt & Nichols 1981)
    ambient:f32 `mirai:"min=0,unit=kg/m3"`,        // of what surrounds it (the air): a Shallow sheet of a heavy gas feels the reduced gravity g (rho - ambient) / rho; 0 a vacuum
    pour:f32 `mirai:"min=0,unit=m3/s"`,            // poured into the middle of a Shallow or Vof vessel; what passes the rim spills
    pour_height:f32 `mirai:"min=0,unit=m"`,        // over the floor of the vessel, where the stream leaves its spout and falls from; 0 at the surface
    pour_spout:f32 `mirai:"min=0,unit=m"`,         // across the spout; 0 for 1 cm. A rise of the pour disturbs the stream, whose cavity takes in air (Zhu et al. 2000)
    pour_form:Pour_Form,                           // how a Vof vessel takes the pour: Source adds it without momentum; Stream as the jet, or past its break-up length its drops (Rayleigh 1878, Pilch & Erdman 1987), that push the liquid
    cells:u32 `mirai:"max=32"`,                    // across the volume of fluid of a Vof vessel, 8 to 32; 0 for 24
    form:Vof_Form,                                 // of a Vof vessel: Minimal relaxes its pressure 30 passes at most; Complete solves it (conjugate gradients and multigrid); Bounded also keeps F in [0, 1] by flux-corrected transport (Zalesak 1979)
    forces:Vof_Forces,                             // of a Vof vessel past gravity: None; Viscous, its liquid's viscosity (implicit); Capillary, that and its surface tension (Brackbill et al. 1992)
    mode:Vof_Mode,                                 // where a Vof vessel steps: Cpu, part of the world's state; Gpu_View on the GPU, drawn only (outside the state); Gpu_Synced on the GPU in fixed point, read back into the state, the same bits as on the CPU (Minimal's method, no forces, in both)
    passes:Vof_Passes,                             // of a Vof vessel of the form Minimal, its pressure's passes a substep: Until_Solved stops once no cell draws in or forces out more than 1e-5 m/s; All runs the 30; By_Mode, the faster as measured in its mode: All for Gpu_View, Until_Solved for Cpu and Gpu_Synced
    wetting:f32 `mirai:"min=-1,max=1"`,            // of a Capillary Vof vessel, cos of its liquid's contact angle with its wall: 1 water on clean glass (a small angle), -0.74 mercury on glass (128-148 degrees; Adamson & Gast table X-2); 0 meets it at 90 degrees
    box:f32 `mirai:"min=0,unit=m"`,                 // half the depth along z of a vessel that is a box (a prism of its profile, whose radius is then half its width along x); 0 a solid of revolution. A box moves as Still, Shallow or Vof
    obstacle:[3]f32 `mirai:"unit=m"`,              // of a box: a block on its floor across its depth, from x [0] to [1] from its axis, [2] high; [2] 0 none
    gate:f32 `mirai:"unit=m"`,                     // of a box: x from its axis of a wall that holds its liquid on the -x side, a dam; 0 none
    gate_open:bool,                                // the gate is lifted and the dam breaks; closed again, the vessel fills again behind it
}

// A tumbler: 4 cm across the inside, 10 cm high, with 100 g of water, that sloshes as it moves.
FLUID_VESSEL_DEFAULT :: Fluid_Vessel{mass=0.1,count=2,profile={0={0.04,0.005},1={0.04,0.1}},motion=.Mechanical}

// m3 a vessel holds to its rim, by its profile as it is drawn (scaled by its entity).
fluid_vessel_capacity :: proc(vessel:Fluid_Vessel,scale:=[3]f32{1,1,1}) -> f32 {
    points:[VESSEL_POINTS]mm.Path_Point
    count:=vessel_points(vessel,scale,&points)
    return count>=2?sim.vessel_capacity(points[:count],max(vessel.box,0)*abs(scale.z),vessel.box>0?vessel.obstacle:{}):0
}

// The points of the profile of a vessel, as the simulation takes them: x the radius and y the height over
// its entity, // scaled by the entity (the radius by its larger scale across).
@(private)
vessel_points :: proc(vessel_in:Fluid_Vessel,scale:[3]f32,out:^[VESSEL_POINTS]mm.Path_Point) -> int {
    vessel:=vessel_in
    count:=int(min(vessel.count,VESSEL_POINTS))
    across:=max(abs(scale.x),abs(scale.z))
    for p,i in vessel.profile[:count] {out[i]={position={p[0]*across,p[1]*abs(scale.y),0}}}
    return count
}

// What the substance of a Fluid is at its state: the plugin that knows media
// (fluids) writes it from a medium, its temperature and its pressure, and the
// simulation, the water and the audio read it in place of Fluid.density and of
// the constants of water. A Fluid without it is the water its density says.
@(component,life="runtime",description="The properties of the substance of a Fluid at its temperature and pressure, from its medium: what the simulation, the water and the audio read in place of the constants of water.")
Fluid_Properties :: struct {
    temperature:f32 `mirai:"transient,readonly,unit=K"`,
    density:f32 `mirai:"transient,readonly,unit=kg/m3"`,
    viscosity:f32 `mirai:"transient,readonly,unit=Pa s"`,       // dynamic
    surface_tension:f32 `mirai:"transient,readonly,unit=N/m"`,  // 0 for a gas
    sound_speed:f32 `mirai:"transient,readonly,unit=m/s"`,
    // Nepers a meter it takes of sound at 400, 2530 and 16000 Hz, the middles of the bands the audio mixes
    // in, by its medium's model; zero: unknown, its viscosity alone (fluid_sound_absorption).
    sound_absorption:[3]f32 `mirai:"transient,readonly,unit=1/m"`,
    refractive_index:[3]f32 `mirai:"transient,readonly"`,       // at 650, 550 and 450 nm
    absorption:[3]f32 `mirai:"transient,readonly,unit=1/m"`,    // Beer-Lambert, at the same
    emission:[3]f32 `mirai:"transient,readonly,unit=nits"`,     // of a melt's surface at its temperature, linear sRGB
    reflectance:[3]f32 `mirai:"transient,readonly"`,            // of a melt (opaque), at normal incidence: 1 - its emissivity
    flags:Fluid_Property_Flags `mirai:"transient,readonly"`,
}

Fluid_Property_Flag :: enum u32 {
    Gas,          // drawn and heard as a gas, not as water
    Melt,         // a molten solid: it glows by its emissivity
    Out_Of_Range, // its temperature is outside the range its models hold for
}
Fluid_Property_Flags :: bit_set[Fluid_Property_Flag;u32]

// Nepers a meter a fluid of those properties takes of a sound of frequency Hz by its viscosity alone,
// the classical absorption of Stokes (1845): 2 mu w^2 / (3 rho c^3), what a fluid without
// sound_absorption is heard through. A lower bound: heat conduction and the relaxation of its molecules
// take more (in water three times more, in air ten to a hundred times). 0 without a density or a speed of
// sound.
fluid_sound_absorption :: proc "contextless" (p:Fluid_Properties,frequency:f32) -> f32 {
    if !(p.density>0) || !(p.sound_speed>0) {return 0}
    w:=2*math.PI*f64(frequency)
    c:=f64(p.sound_speed)
    return f32(2*f64(p.viscosity)*w*w/(3*f64(p.density)*c*c*c))
}

// The kinematic viscosity (m2/s) of a fluid of those properties; 0 without a density.
fluid_kinematic_viscosity :: proc "contextless" (p:Fluid_Properties) -> f32 {
    return p.viscosity/p.density if p.density>0 else 0
}

// The waves on the surface of a Fluid whose Volume is a Plane, a Box or an
// Outline. Of the model Gerstner, on any of them: those the Wind of the world
// raises where the volume is, as a sea that has felt it long
// (Pierson-Moskowitz), and its own, as a swell from far away. Of the model
// Fourier, on a Plane only: a random field of the sea that Wind raises over a
// fetch (JONSWAP; TMA in a depth), by inverse FFT, with choppy displacement (Tessendorf 2004;
// .agents/skills/mirai-world/references/oceanography.md). Bodies float on them, characters swim in them
// and the water draws them, all from the one surface of the simulation. A
// river and a dry box (density 0) hold still water.
@(component,replicated,description="The waves of the Fluid of this entity, when its Volume is a Plane, a Box or an Outline: Gerstner, those the Wind of the world raises where it is and its own; or, on a Plane, Fourier, the random sea that Wind raises over a fetch, in water of a depth, by inverse FFT. Bodies float on them, characters swim in them and the water draws them.")
Fluid_Waves :: struct {
    model:Wave_Model,                   // Gerstner: a sum of waves; Fourier: a field of a spectrum by inverse FFT
    wind:f32 `mirai:"min=0,max=2"`,      // of the height of the sea the Wind where the volume is raises, the share it has: Gerstner, when it has blown long; Fourier, over fetch; 0: no waves of the wind
    spread:f32 `mirai:"min=0,max=1"`,    // how far the waves of the wind stray from where it blows: 0 all along it, 1 up to across it
    steepness:f32 `mirai:"min=0,max=1"`, // how sharp the crests are: 0 round as sines, 1 as sharp as they go without folding
    speed:f32 `mirai:"min=0"`,           // of the speed of waves of their length in deep water, the share they go at
    seed:u32,                            // tells apart two seas that would rise as one
    waves:[FLUID_WAVES]Wave_Train `mirai:"section=Waves"`, // of its own besides those of the wind, which take the places these leave
    fetch:f32 `mirai:"section=Fourier,min=1,unit=m"`, // how far the wind has blown over the water: a longer one raises a higher, longer sea, up to the sea fully developed
    depth:f32 `mirai:"min=0,unit=m"`,   // of the bottom under the still surface: less of it holds less of the sea and slows its waves; 0 deep water
    cutoff:f32 `mirai:"min=0,unit=m"`,  // waves shorter than it fade
    tension:f32 `mirai:"min=0,unit=m"`, // L of eq. 33, the scale of surface tension; 0 none
    repeat:f32 `mirai:"min=1,unit=s"`,  // T of eq. 34: the sea repeats after it
    choppiness:f32 `mirai:"min=-4,max=4"`, // lambda of eq. 44: how far the water moves sideways, sharpening the crests; past folding (Jacobian under 0) the crests break. Under 0: the sign of eq. 44 as printed, which sharpens the troughs (the equation as printed)
    peak_enhancement:f32 `mirai:"min=1,max=10"`, // how far its waves gather around one length: 1 a sea fully developed, 3.3 the mean of one that grows (gamma of JONSWAP)
    swell:f32 `mirai:"min=0,max=1"`,             // the long waves elongate, as a swell from far away (Horvath 2015)
    distant_share:f32 `mirai:"section=Distant sea,min=0"`, // of its energy, the share of a second sea raised by another wind far away; 0 none
    distant_speed:f32 `mirai:"min=0,unit=m/s"`,  // of the wind that raised it
    distant_yaw:f32 `mirai:"unit=rad"`,          // where its waves travel, about +Y from the forward (-Z) of the entity
    distant_fetch:f32 `mirai:"min=1,unit=m"`,    // how far that wind blew over the water
    distant_swell:f32 `mirai:"min=0,max=1"`,     // the same of it
    ripple_cell:f32 `mirai:"section=Ripples,min=0,unit=m"`, // on a Plane or a Box: the cells of a grid of RIPPLE_CELLS a side where the bodies in it make waves (Tessendorf's iWave), felt and drawn; 0 none
    ripple_damping:f32 `mirai:"min=0,max=10"`,   // 1/s: how fast those waves fade (0.3 in Tessendorf's code)
    ripple_follow:core.Entity,                   // the body the grid stays around; none: around the middle of the fluid
}

RIPPLE_CELLS :: sim.RIPPLE_CELLS
RIPPLE_FINEST :: sim.RIPPLE_FINEST
RIPPLE_COARSEST :: sim.RIPPLE_COARSEST
Ripple_Grid :: sim.Ripple_Grid

// The grid of the waves the bodies make on a fluid (Fluid_Waves.ripple_cell) and the metres of its cells; nil
// without one.
fluid_ripples :: proc(physics:core.Ref(Physics_State),fluid:sim.Fluid_Handle) -> (grid:^Ripple_Grid,cell:f32) {
    if physics.ptr==nil || !physics.ready {return}
    return sim.fluid_ripples_of(&physics.world,fluid)
}

// A wave of a Fluid_Waves of its own; an amplitude or a length of zero is none.
Wave_Train :: struct {
    amplitude:f32 `mirai:"min=0,unit=m"`, // from the still surface to a crest
    length:f32 `mirai:"min=0,unit=m"`,    // crest to crest
    yaw:f32 `mirai:"unit=rad"`,           // where it travels, about +Y from the forward (-Z) of the entity
}

FLUID_WAVES_DEFAULT :: Fluid_Waves{wind=1,spread=0.5,steepness=0.6,speed=1,cutoff=0.02,repeat=200,choppiness=0.8,fetch=1e5,peak_enhancement=3.3,distant_fetch=1e6,ripple_damping=0.3}

@(private) WAVE_GRAVITY :: f32(9.81) // m/s2 of the deep-water speed of the waves without a world to give it (the waves of a Fourier sea keep it: their spectra are fits of seas of the Earth)
@(private) WAVE_PEAK_LOW :: f32(0.8) // of the frequency at the peak of the sea of the wind, the lowest of its waves
@(private) WAVE_PEAK_HIGH :: f32(4)  // and the highest

// The waves of the simulation for a Fluid_Waves of a plane whose yaw is `yaw`, under a wind of `wind` m/s
// (x and z of the world): the waves of its own first, then those of the wind in the places left, from the
// longest. The height of these is that of the sea of Pierson-Moskowitz under that wind (at 10 m), by
// Fluid_Waves.wind.
fluid_waves_of :: proc(waves:Fluid_Waves,yaw:f32,wind:[2]f32,gravity:=WAVE_GRAVITY) -> (out:sim.Fluid_Waves) {
    if waves.model==.Fourier {
        out.model=.Fourier
        s:=&out.spectrum
        share:=max(waves.wind,0)
        s^={wind=wind,amplitude=share*share,cutoff=max(waves.cutoff,0),
            depth=max(waves.depth,0),tension=max(waves.tension,0),repeat=max(waves.repeat,1),choppiness=waves.choppiness,seed=waves.seed,
            fetch=waves.fetch,peak_enhancement=waves.peak_enhancement,swell=waves.swell}
        if waves.distant_share>0 {
            angle:=yaw+waves.distant_yaw
            speed:=max(waves.distant_speed,0)
            s.distant={wind={-mm.sin_det(angle)*speed,-mm.cos_det(angle)*speed},fetch=waves.distant_fetch,share=waves.distant_share,swell=waves.distant_swell}
        }
    }
    out.ripple_cell,out.ripple_damping,out.ripple_follow=max(waves.ripple_cell,0),max(waves.ripple_damping,0),u64(waves.ripple_follow)
    if waves.model==.Fourier {return}
    rng:=base.rng_make(u64(waves.seed),0x57415645)
    unit :: proc "contextless" (rng:^base.Rng) -> f32 {return f32(base.rng_u32(rng)>>8)/f32(1<<24)}
    toward :: proc "contextless" (angle:f32) -> [2]f32 {return {-mm.sin_det(angle),-mm.cos_det(angle)}}
    deep :: proc "contextless" (length,gravity:f32) -> f32 {return math.sqrt(gravity*length/(2*math.PI))}
    speed:=max(waves.speed,0)
    out.steepness=clamp(waves.steepness,0,1)
    for train in waves.waves {
        if !(train.amplitude>0) || !(train.length>0) || out.count==FLUID_WAVES {continue}
        out.waves[out.count]={direction=toward(yaw+train.yaw),length=train.length,amplitude=train.amplitude,speed=speed*deep(train.length,gravity),phase=2*math.PI*unit(&rng)}
        out.count+=1
    }
    blowing:=math.sqrt(wind.x*wind.x+wind.y*wind.y)
    left:=int(FLUID_WAVES-out.count)
    if !(waves.wind>0) || !(blowing>0.1) || left==0 {return}
    // The spectrum of Pierson-Moskowitz under the wind (Horvath 2015 eq. 18, sim.SPECTRUM_PM_ALPHA), in bands of
    // equal ratio from below its peak, (4 beta / 5)^(1/4) w_0, to above it. Its significant height 4 sqrt(m0) is
    // 4 sqrt(alpha / (4 beta)) g / w_0^2.
    w0:=gravity/(sim.SPECTRUM_PM_HEIGHT*blowing)
    peak:=mm.pow_det(f32(0.8*sim.SPECTRUM_PM_BETA),0.25)*w0
    height:=4*math.sqrt(f32(sim.SPECTRUM_PM_ALPHA/(4*sim.SPECTRUM_PM_BETA)))*gravity/(w0*w0)*waves.wind
    ratio:=left>1?mm.pow_det(WAVE_PEAK_HIGH/WAVE_PEAK_LOW,1/f32(left-1)):1
    band:=left>1?math.sqrt(ratio)-1/math.sqrt(ratio):1
    along:=math.atan2(-wind.x,-wind.y)
    energy:f32
    first:=int(out.count)
    for i in 0..<left {
        w:=peak*WAVE_PEAK_LOW*mm.pow_det(ratio,f32(i))
        density:=f32(sim.SPECTRUM_PM_ALPHA)*gravity*gravity/mm.pow_det(w,5)*mm.exp_det(-f32(sim.SPECTRUM_PM_BETA)*mm.pow_det(w0/w,4))
        amplitude:=math.sqrt(2*density*w*band)
        length:=2*math.PI*gravity/(w*w)
        stray:=clamp(waves.spread,0,1)*0.5*math.PI*(2*unit(&rng)-1)
        out.waves[first+i]={direction=toward(along+stray),length=length,amplitude=amplitude,speed=speed*deep(length,gravity),phase=2*math.PI*unit(&rng)}
        energy+=0.5*amplitude*amplitude
    }
    // The significant height of a sea is 4 sqrt(m0), m0 the sum of a^2/2 of its waves.
    scale:=energy>0?height/(4*math.sqrt(energy)):0
    for &wave in out.waves[first:first+left] {wave.amplitude*=scale}
    out.count+=u32(left)
    return
}

// What the simulation made for a Fluid and the description it was made from.
@(private)
Fluid_Link :: struct {
    fluid:sim.Fluid_Handle,
    desc:sim.Fluid_Desc,
    path_key:u64, // of its points in the world: of a path, laid; of a prism, its loop
    refused:bool,
}

// The solid of a fluid or an air of the shape Round.
fluid_round :: proc "contextless" (desc:Fluid_Desc) -> mm.Revolution {
    return {center=desc.position,axis=desc.axis,radius=desc.radius,half=desc.half,caps=desc.caps}
}

// A volume as the simulation has it, for those that look at the fluids of a region: navigation, drawing.
Fluid_Info :: struct {
    entity:core.Entity,
    fluid:sim.Fluid_Handle,
    desc:sim.Fluid_Desc, // in the world, with the scale
    bounds:mm.Aabb,
    top:f32,             // the height of its still surface, the top of a dry prism; desc.waves move it
    slosh:[2]f32,        // m of a vessel: the height of the wave of the first mode of its sloshing at its wall toward +x and +z of the world (sim.slosh_surface)
    slosh2:[2]f32,       // m of a vessel: that of its second mode
    slosh_radius:f32,    // m of a vessel: of its free surface
}

// The fluid at a point, through the one surface query the physics reads too: the surface over a point in
// the fluid or under a point above it, its normal, the current and the density at the point (zero above
// the surface or in a dry box), and the entity of the fluid. false where there is none.
fluid_at :: proc(physics:core.Ref(Physics_State),point:[3]f32) -> (sample:Fluid_Sample,entity:core.Entity,ok:bool) {
    if physics.ptr==nil || !physics.ready {return}
    sample=sim.fluid_sample(&physics.world,point) or_return
    desc,_:=sim.fluid_desc(&physics.world,sample.fluid)
    return sample,core.Entity(desc.user_data),true
}

// The fluids and dry boxes whose bounds meet a box, in the order of the simulation; writes up to len(out) and
// returns how many there are.
fluids_in :: proc(physics:core.Ref(Physics_State),box:mm.Aabb,out:[]Fluid_Info) -> int {
    if physics.ptr==nil || !physics.ready {return 0}
    w:=&physics.world
    found:[64]sim.Fluid_Handle
    count,written:=0,0
    for {
        count=sim.fluids_overlap(w,box,found[:],written)
        batch:=min(count-written,len(out)-written,len(found))
        if batch<=0 {break}
        for handle,i in found[:batch] {
            desc,_:=sim.fluid_desc(w,handle)
            bounds:=sim.fluid_bounds(w,handle)
            top:=desc.shape==.Path || desc.shape==.Round?bounds.max.y:desc.position.y
            info:=Fluid_Info{entity=core.Entity(desc.user_data),fluid=handle,desc=desc,bounds=bounds}
            if desc.shape==.Vessel {info.slosh,info.slosh2,info.slosh_radius,top=sim.fluid_slosh(w,handle)}
            info.top=top
            out[written+i]=info
        }
        written+=batch
    }
    return count
}

// The first mode of the sloshing of the liquid of a vessel entity as it rings: its frequency (Hz, damped) and the
// seconds it takes to settle by 1/e (0 when nothing damps it). false for an entity whose liquid holds still or fills
// no vessel.
fluid_slosh_mode :: proc(physics:core.Ref(Physics_State),e:core.Entity) -> (hertz,settle:f32,ok:bool) {
    if physics.ptr==nil || !physics.ready {return}
    link:=core.entity_map_get(&physics.ptr.fluids,e)
    if link==nil {return}
    omega,gamma,found:=sim.fluid_slosh_mode(&physics.ptr.world,link.fluid)
    if !found {return}
    // Over critical damping it does not ring, and settles at the slower of its two rates.
    hertz=f32(omega*math.sqrt(max(1-gamma*gamma,0))/(2*math.PI))
    if rate:=omega*(gamma-math.sqrt(max(gamma*gamma-1,0)));rate>0 {settle=f32(1/rate)}
    return hertz,settle,true
}

// The sheet of shallow water of a vessel (Fluid_Motion.Shallow): its free surface at each cell less its still
// level (m; 0 over a wall), and the half width of its grid. False for a fluid without one.
fluid_shallow :: proc(physics:core.Ref(Physics_State),fluid:sim.Fluid_Handle,out:^[SHALLOW_CELLS*SHALLOW_CELLS]f32) -> (half:f32,ok:bool) {
    if physics.ptr==nil || !physics.ready {return}
    return sim.fluid_shallow_heights(&physics.ptr.world,fluid,out)
}

// How the liquid of a vessel entity moves (Fluid_Vessel.motion as the simulation took it) and the cells across
// its volume of fluid (0 for another motion); false for an entity without a fluid.
fluid_motion :: proc(physics:core.Ref(Physics_State),e:core.Entity) -> (motion:Fluid_Motion,cells:u32,ok:bool) {
    if physics.ptr==nil || !physics.ready {return}
    link:=core.entity_map_get(&physics.ptr.fluids,e)
    if link==nil {return}
    desc,found:=sim.fluid_desc(&physics.ptr.world,link.fluid)
    if desc.motion==.Vof {cells=desc.cells!=0?desc.cells:sim.VOF_CELLS_DEFAULT}
    return desc.motion,cells,found
}

// What landed in vessels in the last step, one entry for each vessel where some did, by its entity: the liquid
// that fell free across a cell at least onto the liquid of a volume of fluid, or the air a stream poured into a
// vessel took in, steadily or by the cavity of a disturbance (sim.pour_aerates, sim.pour_entrains). Returns how
// many it wrote.
VOF_GRIDS :: sim.VOF_GRIDS // vessels a world steps as volumes of fluid at most
FLUID_LANDINGS :: 16       // landings a reader takes a step at most

Fluid_Landing :: struct {
    entity:core.Entity,
    volume:f32, // m3
    speed:f32,  // m/s down, on average
    at:[3]f32,  // in the world, on the level of the vessel
    kind:Landing_Kind, // liquid that fell back, air a pour took in, liquid that met a wall, or air a wave trapped against one
    radius:f32, // m: of a pour's air, the Hinze radius of its bubbles (sim.pour_hinze); of a pocket, its hemisphere's; 0 unknown
    pocket:[3]f32, // of a pocket, as Topliss et al. take it: the radius of its semicircular section on the wall, d over the floor, h under the surface (m)
}

fluid_landings :: proc(physics:core.Ref(Physics_State),out:[]Fluid_Landing) -> (count:int) {
    if physics.ptr==nil || !physics.ready {return}
    found:[FLUID_LANDINGS]sim.Fluid_Landing
    count=sim.fluid_landings(&physics.ptr.world,found[:min(len(out),len(found))])
    for l,i in found[:count] {out[i]={core.Entity(l.user_data),l.volume,l.speed,l.at,l.kind,l.radius,l.pocket}}
    return
}

// What moving the liquids of vessels has cost a world so far, all told: steps, the wall time they took, and the
// work of its volumes of fluid and sheets. A reader takes the difference between two reads.
Fluid_Costs :: struct {
    steps:int,
    seconds:f64,
    vof_substeps,vof_krylov,vof_passes,vof_dropped:int,
    shallow_substeps,shallow_dropped:int,
    vof_device_steps,vof_twin_steps:int, // steps of Gpu_Synced volumes of fluid on a device, and on the CPU's twin
}

fluid_costs :: proc(physics:core.Ref(Physics_State)) -> (costs:Fluid_Costs,ok:bool) {
    if physics.ptr==nil || !physics.ready {return}
    s:=&physics.ptr.world.stats
    return {s.fluid_steps,s.fluid_seconds,s.vof_substeps,s.vof_krylov,s.vof_passes,s.vof_dropped,s.shallow_substeps,s.shallow_dropped,s.vof_device_steps,s.vof_twin_steps},true
}

Fluid_Fold :: sim.Fluid_Fold

// The fold of the spectral sea under a place, x and z of the world (sim.fluid_fold), and the entity of the
// sea; for what shows it, as spray.
fluid_fold :: proc(physics:core.Ref(Physics_State),x,z:f32) -> (fold:Fluid_Fold,entity:core.Entity,ok:bool) {
    if physics.ptr==nil || !physics.ready {return}
    fold,ok=sim.fluid_fold(&physics.world,x,z)
    return fold,core.Entity(fold.user_data),ok
}

// Seconds the simulation has stepped: the time of the waves of its fluids.
fluid_time :: proc(physics:core.Ref(Physics_State)) -> f64 {
    return physics.ptr!=nil && physics.ready?sim.world_time(&physics.world):0
}

// Whether a point is in the volume of a fluid or a dry box (Fluid_Info.fluid), whatever dry boxes take out of it.
fluid_holds :: proc(physics:core.Ref(Physics_State),fluid:sim.Fluid_Handle,point:[3]f32) -> bool {
    return physics.ptr!=nil && physics.ready && sim.fluid_holds(&physics.world,fluid,point)
}

// A body the last step found in a fluid, for what shows the water moving: splashes, wakes. Nothing of it
// goes back to the simulation.
Fluid_Body :: struct {
    entity:core.Entity,
    center:[3]f32,   // of mass
    velocity:[3]f32,
    volume:f32,      // m3 under the surface
    whole:f32,       // m3 of the body
    surface:f32,     // height of the surface of its fluid over its center
    reach:f32,       // m from its center to the farthest point of its shapes
    fluid:sim.Fluid_Handle, // the first it is in (Fluid_Info.fluid)
}

// The awake bodies the last step found in a fluid, in the order of the simulation; writes up to len(out)
// and returns how many there are.
fluid_bodies :: proc(physics:core.Ref(Physics_State),out:[]Fluid_Body) -> int {
    if physics.ptr==nil || !physics.ready {return 0}
    found:[64]sim.Fluid_Body
    count,written:=0,0
    for {
        count=sim.fluid_bodies(&physics.world,found[:],written)
        batch:=min(count-written,len(out)-written,len(found))
        if batch<=0 {break}
        for b,i in found[:batch] {
            out[written+i]={entity=core.Entity(b.user_data),center=b.center,velocity=b.velocity,volume=b.volume,whole=b.whole,surface=b.surface,reach=b.reach,fluid=b.fluid}
        }
        written+=batch
    }
    return count
}

// Keeps the fluids of the simulation equal to the Fluid rows, in the Volume of their entities and where they
// are. Runs in both loops, before the step; does nothing while no row nor pose changed. Whoever steps the
// physics by hand without fluids can leave fluids zero.
@(private)
fluids_sync :: proc(
    state:^Physics_State,fluids:^core.Table(Fluid,.Read),volumes:^core.Table(volume.Volume,.Read),locals:^core.Table(core.Transform,$A),parents:^core.Table(core.Parent,.Read),problems:^core.Problems,
    waves:^core.Table(Fluid_Waves,.Read)=nil,winds:^core.Table(volume.Wind,.Read)=nil,worlds:^core.Table(core.World_Transform,.Read)=nil,
    splines:^core.Table(volume.Spline,.Read)=nil,ground:core.Ground_Query={},under:[]mm.Aabb=nil,sections:^core.Table(scene.Scene_Reference,.Read)=nil,
    properties:^core.Table(Fluid_Properties,.Read)=nil,vessels:^core.Table(Fluid_Vessel,.Read)=nil,
) {
    if fluids==nil {return}
    seen:=core.version(fluids)+core.layout(fluids)+core.version(locals)+core.layout(locals)+core.version(parents)+core.layout(parents)+u64(state.epoch)
    if volumes!=nil {seen+=core.version(volumes)+core.layout(volumes)}
    // The wind changes only the fluids with waves.
    if waves!=nil {
        seen+=core.version(waves)+core.layout(waves)
        if core.count(waves)>0 && winds!=nil && volumes!=nil && worlds!=nil {
            seen+=core.version(winds)+core.layout(winds)+core.version(worlds)+core.layout(worlds)
        }
    }
    if splines!=nil {seen+=core.version(splines)+core.layout(splines)}
    if properties!=nil {seen+=core.version(properties)+core.layout(properties)}
    if vessels!=nil {seen+=core.version(vessels)+core.layout(vessels)}
    // The gravity of the world: the speed of the waves and the ripples follow it.
    gravity:=linalg.length(sim.world_gravity(&state.world))
    seen+=u64(transmute(u32)gravity)
    // A river lies on the ground: when nothing else changed, only the rivers
    // whose reach a box under where the ground changed overlaps are laid again.
    only_ground:=seen==state.fluids_synced
    if only_ground && (splines==nil || len(under)==0) {return}
    w:=&state.world
    #reverse for &link,at in state.fluids.values {
        if core.has(fluids,state.fluids.entities[at]) {continue}
        sim.fluid_destroy(w,link.fluid)
        core.entity_map_remove_at(&state.fluids,at)
    }
    most:=0
    for row in 0..<core.count(fluids) {most=max(most,core.entity_index(core.entity_at(fluids,row)))}
    if !core.entity_map_reserve(&state.fluids,len(state.fluids.values)+core.count(fluids),most+1) {
        memory_problem(problems,core.NONE,"the links from entities to the fluids of the simulation, so no fluid changes in this tick")
        return
    }
    changed:=false
    laid:[FLUID_PATH_POINTS]mm.Path_Point
    profile:[VESSEL_POINTS]mm.Path_Point
    for row in 0..<core.count(fluids) {
        e:=core.entity_at(fluids,row)
        world,_:=core.world_of(locals,parents,e)
        if only_ground && !volume.spline_under(splines,e,world,under) {continue}
        fluid:=core.at(fluids,row)
        region:volume.Volume
        has_region:=false
        if volumes!=nil {region,has_region=core.get(volumes,e)}
        yaw:=yaw_of(world.rotation)
        turn:=mm.quat_axis_angle({0,1,0},yaw)
        // A sea, a prism of a box or an outline (a lake, a pool), or a path along the spline (a river); of
        // any other region, a prism without points, which the simulation refuses.
        desc:=sim.Fluid_Desc{shape=.Prism,position=world.position,density=fluid.density,current=mm.quat_rotate(turn,fluid.current),priority=fluid.priority,user_data=u64(e)}
        // What its substance is at its state, when the fluid_media plugin wrote it: a dry box (density 0)
        // stays dry whatever it names.
        if properties!=nil {
            if made,has:=core.get(properties,e);has && fluid.density>0 && made.density>0 {
                desc.density,desc.viscosity,desc.surface_tension=made.density,made.viscosity,made.surface_tension
            }
        }
        points:[]mm.Path_Point
        shaped:=has_region && region.shape==.Plane
        if shaped {desc.shape=.Plane}
        if has_region && (region.shape==.Box || region.shape==.Outline) {
            scale:=linalg.abs(world.scale)
            half:=region.extents*scale
            desc.position.y,desc.depth=world.position.y+half.y,2*half.y
            if fluid.density<=0 {desc.depth*=1-clamp(fluid.fill,0,1)}
            if region.shape==.Box {
                for corner,i in ([4][2]f32{{-1,-1},{1,-1},{1,1},{-1,1}}) {laid[i].position={corner.x*half.x,0,corner.y*half.z}}
                points=laid[:4]
            } else {
                points=laid[:copy(laid[:],volume.spline_outline(splines,e))]
                for &p in points {p.position*=scale}
            }
            for &p in points {p.position=world.position+mm.quat_rotate(turn,{p.position.x,0,p.position.z})}
            shaped=true
        } else if has_region && (region.shape==.Sphere || region.shape==.Capsule || region.shape==.Cylinder) {
            r:=volume.revolution(region,world)
            box:=mm.revolution_bounds(r)
            desc.shape,desc.axis,desc.radius,desc.half,desc.caps=.Round,r.axis,r.radius,r.half,r.caps
            desc.depth=(box.max.y-box.min.y)*(fluid.density>0?1:1-clamp(fluid.fill,0,1))
            shaped=true
        } else if row:=splines!=nil?core.row_of(splines,e):-1;row>=0 {
            points=laid[:copy(laid[:],volume.spline_points(&splines.values[row]))]
            for &p in points {p.position=volume.spline_lay(ground,world,p.position,p.height)}
            desc.shape,desc.position,desc.current=.Path,{},fluid.current
            shaped=true
        }
        // A vessel fills its profile with the volume of its mass at the density of the fluid.
        vessel:Fluid_Vessel
        in_vessel:=false
        if vessels!=nil {vessel,in_vessel=core.get(vessels,e)}
        if in_vessel {
            points=profile[:vessel_points(vessel,linalg.abs(world.scale),&profile)]
            desc.shape,desc.position,desc.current,desc.depth=.Vessel,world.position,{},0
            desc.volume=desc.density>0?max(vessel.mass,0)/desc.density:0
            desc.motion,desc.ambient,desc.pour=vessel.motion,max(vessel.ambient,0),max(vessel.pour,0)
            desc.pour_height,desc.pour_spout,desc.pour_form=max(vessel.pour_height,0),max(vessel.pour_spout,0),vessel.pour_form
            box:=max(vessel.box,0)*abs(world.scale.z)
            if box>0 {
                desc.box,desc.obstacle,desc.gate,desc.gate_open=box,vessel.obstacle,vessel.gate,vessel.gate_open
                // A box rolls with its entity about z: the angle its up leans by toward -x.
                up:=mm.quat_rotate(world.rotation,{0,1,0})
                desc.tilt=clamp(math.atan2(-up.x,up.y),-1.5,1.5)
            }
            desc.cells=vessel.cells!=0?clamp(vessel.cells,sim.VOF_CELLS_LEAST,sim.VOF_CELLS):0
            desc.form,desc.forces,desc.mode,desc.passes,desc.wetting=vessel.form,vessel.forces,vessel.mode,vessel.passes,clamp(vessel.wetting,-1,1)
            desc.carrier=vessel_carrier(state,parents,e)
            shaped=true
        }
        path_key:=base.hash64(slice.to_bytes(points))
        raised:Fluid_Waves
        has_waves:=false
        if waves!=nil && !in_vessel {raised,has_waves=core.get(waves,e)}
        if has_waves && shaped && desc.shape==.Prism && raised.model==.Fourier {
            core.report(problems,e,"physics.fluid_waves","its Fluid_Waves of the model Fourier makes no waves: a spectral sea fills a Plane, and a box or an outline holds still water; use the model Gerstner or a Volume of shape Plane")
        } else if has_waves && shaped && desc.shape==.Round {
            core.report(problems,e,"physics.fluid_waves","its Fluid_Waves makes no waves: a Sphere, a Capsule or a Cylinder holds still water; use a Volume of shape Box or Outline, or remove the Fluid_Waves")
        } else if has_waves && shaped && desc.shape!=.Path {
            desc.waves=fluid_waves_of(raised,yaw,volume_wind(winds,{volumes,worlds,parents,sections,splines},world.position),gravity if gravity>0 else WAVE_GRAVITY)
        } else if has_waves && shaped {
            // A river takes only the ripples of its Fluid_Waves: its surface follows its points.
            desc.waves.ripple_cell,desc.waves.ripple_damping=max(raised.ripple_cell,0),max(raised.ripple_damping,0)
            desc.waves.ripple_follow=u64(raised.ripple_follow)
            if !(raised.ripple_cell>0) {
                core.report(problems,e,"physics.fluid_waves","its Fluid_Waves makes no waves: a river holds still water across and takes only ripples; give it a ripple_cell, or remove the Fluid_Waves")
            }
        }
        l:=core.entity_map_get(&state.fluids,e)
        if shaped && (desc.shape==.Prism || desc.shape==.Round) && fluid.density<=0 && fluid.fill>=1 {
            // A dry volume flooded whole holds no air: the fluid under it is whole again.
            if l!=nil && sim.fluid_valid(w,l.fluid) {
                sim.fluid_destroy(w,l.fluid)
                l.fluid,l.desc,l.refused,changed={},desc,false,true
            }
            continue
        }
        if l==nil {
            if held:=core.entity_map_held(&state.fluids,e);held!=core.NONE {
                sim.fluid_destroy(w,core.entity_map_get(&state.fluids,held).fluid)
            }
            l,_=core.entity_map_put(&state.fluids,e,Fluid_Link{})
        }
        if sim.fluid_valid(w,l.fluid) {
            if l.desc==desc && l.path_key==path_key {continue}
            if sim.fluid_set(w,l.fluid,desc,points) {
                l.desc=desc
                l.path_key,l.refused,changed=path_key,false,true
                continue
            }
            sim.fluid_destroy(w,l.fluid)
            l.fluid={}
        } else if l.refused && l.desc==desc && l.path_key==path_key {continue}
        l.fluid=sim.fluid_create(w,desc,points)
        l.desc=desc
        l.path_key=path_key
        l.refused=l.fluid=={}
        changed=true
        if !l.refused {continue}
        if desc.shape==.Vessel {
            core.report(problems,e,"physics.fluid_vessel","its Fluid is not made in its vessel: a Fluid_Vessel needs a Fluid of density above 0, a mass above 0, and from 2 to %d points of its profile, each higher than the one before, with radii at or over 0 and some over it, widening and then narrowing (never widening again); fix its profile, its mass or its density",VESSEL_POINTS)
        } else if desc.shape==.Path {
            core.report(problems,e,"physics.fluid_path","its Fluid is not made along its path: water along a path needs a Fluid of density above 0 whose current along the path (z) is 0, since it flows along at the speed of its points, and from 2 to %d points of its Spline, each finite with width and height above 0 and apart from the next; fix its density, its current or its points",volume.SPLINE_POINTS)
        } else if !shaped {
            core.report(problems,e,"physics.fluid","its Fluid is not made: a fluid fills a Volume of shape Plane (a sea: everything under its entity), Box (a pool), Outline (a lake: the loop of the points of its Spline), Sphere, Capsule or Cylinder, or follows the Spline of its entity (a river); add that Volume (volume.plane, volume.box, volume.outline, volume.sphere, volume.capsule, volume.cylinder) or a Spline")
        } else if region.shape==.Plane && fluid.density<=0 {
            core.report(problems,e,"physics.fluid","its Fluid is not made: a plane of density 0 would be dry everywhere; give it a density above 0, or a Volume with an end (Box, Outline, Sphere, Capsule, Cylinder) for a dry volume")
        } else if (desc.shape==.Prism || desc.shape==.Round) && !volume.valid(region,world,volume.spline_outline(splines,e)) || desc.density<=0 && desc.waves.count>0 {
            core.report(problems,e,"physics.fluid","its Fluid is not made: a box needs extents above 0 on every axis, a sphere, a capsule or a cylinder a radius above 0 and a cylinder a half height above 0, an outline a height and 3 to %d points of its Spline that close some area, and a dry one no Fluid_Waves; fix its Volume, its Spline or its waves",volume.SPLINE_POINTS)
        } else {

            core.report(problems,e,"physics.fluids","its Fluid is not made: the %d fluids of Physics_Settings.fluids are in use, or its values are not finite; raise fluids",len(w.fluids))
        }
    }
    if changed {fluids_overlaps_report(state,problems)}
    state.fluids_synced=seen
}

// The body a vessel rides on, which its liquid acts back on: the body of its entity or of the nearest ancestor
// with one (a Collider of a child is part of its ancestor's body); none past VESSEL_CARRIER_DEPTH ancestors.
VESSEL_CARRIER_DEPTH :: 16

@(private)
vessel_carrier :: proc(state:^Physics_State,parents:^core.Table(core.Parent,.Read),e:core.Entity) -> sim.Body_Handle {
    at:=e
    for _ in 0..<VESSEL_CARRIER_DEPTH {
        if l:=link_find(state,at);l!=nil {
            if l.kind==.Body {return l.body}
            if l.kind==.Compound {
                if l.owner==core.NONE {return {}}
                at=l.owner
                continue
            }
        }
        parent,has:=core.get(parents,at)
        if !has || parent.entity==core.NONE {return {}}
        at=parent.entity
    }
    return {}
}

// The wind over a point of the water, x and z of the world.
@(private)
volume_wind :: proc(winds:^core.Table(volume.Wind,$A),zones:volume.Where,point:[3]f32) -> [2]f32 {
    if winds==nil || zones.volumes==nil || zones.worlds==nil || core.count(winds)==0 {return {}}
    blowing:=volume.wind_at(winds,zones,point)
    return {blowing.x,blowing.z}
}

// Fluids that meet fluids at the same priority (sim.fluids_meet): nothing says which of the two decides
// where they meet. Dry boxes that meet are air either way: the rooms of a base side by side.
@(private)
fluids_overlaps_report :: proc(state:^Physics_State,problems:^core.Problems) {
    w:=&state.world
    links:=state.fluids.values
    for &a,i in links {
        if !sim.fluid_valid(w,a.fluid) || !(a.desc.density>0) {continue}
        for &b in links[i+1:] {
            if !sim.fluid_valid(w,b.fluid) || !(b.desc.density>0) || a.desc.priority!=b.desc.priority {continue}
            if !sim.fluids_meet(w,a.fluid,b.fluid) {continue}
            core.report(problems,core.Entity(b.desc.user_data),"physics.fluid_overlap","its Fluid meets another fluid (%v) of the same priority, so either may decide where they meet; give the Fluid that decides a higher priority, or move them apart",core.Entity(a.desc.user_data))
        }
    }
}
