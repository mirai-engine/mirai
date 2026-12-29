package water

import "core:math"
import "mirai:core"
import "mirai:std/jobs"
import render "mirai:engine/render"
import phys "plugins:physics/runtime"

// The spectral ocean: the first plane of the frame whose waves are of the
// model Fourier (.agents/skills/mirai-world/references/oceanography.md). Its modes come from the
// generator of the physics (phys.spectrum_mode), made on the CPU when its
// spectrum changes and uploaded once; every frame the Geometry stage takes
// them to the time of the frame and transforms their rows (water_ocean_rows.comp),
// then their columns, into level 0 of the textures of the maps of each cascade
// (water_ocean_columns.comp), and averages their levels in place
// (water_ocean_mips.comp). The sheet, foam, surface material and lighting all
// sample those textures. A frame whose view holds none of the surface's band
// writes only what the light under the water reads (level 0, ocean_record);
// one in which nothing reads the ocean writes nothing of it.
//
// Foam gathers where the surface folds: where the Jacobian of the whole map
// x -> x + lambda D, every cascade summed (Tessendorf eq. 45), is under the
// foam_bias of the Water. High and Ultra detail keep it in a grid around the
// camera (water_ocean_foam.comp), OCEAN_FOAM_SIDE texels of OCEAN_FOAM_TEXEL
// metres a side, texel w of the world at w modulo the side, so the grid
// follows the camera in place and what enters it enters without foam. A frame
// without a view from above keeps no foam: the next that draws it starts
// its grid without any.

OCEAN_PROGRAM :: "Water_Ocean"
OCEAN_MAPS :: 3 // displacement, derivatives and slope moments (water_ocean.slang)
OCEAN_LEVELS :: 9 // of each map: the map, then each the average of 2 x 2 texels of the one before
OCEAN_FOAM_SIDE :: 512        // texels a side of the grid of foam
OCEAN_FOAM_TEXEL :: f32(0.25) // m
OCEAN_FOAM_REPEAT :: 20       // texels nearest a repeat of the finest cascade
@(private) OCEAN_GRID :: phys.SPECTRUM_SIZE*phys.SPECTRUM_SIZE
@(private) OCEAN_TEXTURES :: phys.SPECTRUM_CASCADES*OCEAN_MAPS
@(private) OCEAN_DT_MAX :: f32(0.1) // s of foam a frame writes at most, after a pause

@(private) OCEAN_MODES :: "water ocean modes"
@(private) OCEAN_SPECTRA :: "water ocean spectra"
@(private) OCEAN_FOAM :: "water ocean foam"
@(private) OCEAN_RIPPLES :: "water ocean ripples" // the ripples of its plane, then where their grid is

// water_ocean.slang Ocean_Mode.
@(private)
Gpu_Ocean_Mode :: struct {
    h:[4]f32, // h~0(k), conj(h~0(-k))
    k:[4]f32, // kx, kz, q, 0
}

// water_ocean.slang Ocean_Params.
@(private)
Gpu_Ocean_Params :: struct {
    turn,choppiness:f32,
    step:u32,
    slope:f32, // mean square slope of the cascade at this amplitude
    gain:f32, // sqrt(A): the modes are of A = 1 (phys.spectrum_gain)
}

// water_ocean_foam.comp.slang Foam_Params.
@(private)
Gpu_Ocean_Foam :: struct {
    low:[2]i32,   // the texel of the storage of the lowest corner of the grid: its texel of the world modulo the side
    moved:[2]i32, // texels the lowest corner moved since the frame before (texels entering start without foam)
    phase_x,phase_z:[4]f32, // of each cascade, the lowest corner in repeats of its patch, 0 to 1
    sides:[4]f32,
    texel,dt,bias,rate:f32,
    decay:f32,
    fresh:u32, // 1: every texel starts without foam
    corner:[2]i32, // the texel of the world of the lowest corner, as i32 wrap it
    maps:[4]u32, // B of each cascade
}

// How foam gathers on the ocean: the values of its Water.
@(private)
Ocean_Foam :: struct {bias,decay,rate:f32}

// What the oceans of every world share: the textures their maps and foam are written into each frame before
// they are drawn (a world draws its whole frame before another), and the pipelines.
@(private)
Ocean_Textures :: struct {
    maps:[OCEAN_TEXTURES]render.Texture_Handle, // RGBA16F with OCEAN_LEVELS levels, map m of cascade c at c*OCEAN_MAPS+m
    foam:render.Texture_Handle,                 // R8: the grid of foam
    corner:render.Texture_Handle,               // RGBA8 2 x 1: the lowest texel of the world of the grid, x and z as i32
    ripples:render.Texture_Handle,              // RGBA16F RIPPLE_CELLS^2: in r the heights of the ripples of the water of the frame that has them (ripples_record)
    ripples_corner:render.Texture_Handle,       // RGBA8 3 x 1: the lowest world cell of their grid, x and z as i32, and the metres of a cell as f32; 0 none
    caustics:[2]render.Texture_Handle,          // RGBA16F CAUSTIC_TEXELS^2: the caustic pattern, planes 0 to 3 and 4 (render.Media_Pattern)
    focus:[2]render.Texture_Handle,             // RGBA16F RIPPLE_FOCUS_TEXELS^2: the focus of the ripples at the depths of those planes
    band:render.Texture_Handle,                 // RGBA16F: the band of the waves around the camera (render.Media_Band)
    renderer:^render.Renderer,                  // the textures are of
    pipelines:[4]render.Pipeline,               // rows, columns, foam, levels
}

OCEAN_WORLDS :: 4 // worlds with a spectral ocean of their own at once; another draws its ocean flat

// The spectral ocean of a world (Water_Gpu.oceans): its buffers on the GPU are of that world, and so are the
// modes they were uploaded from and the grid of foam they keep.
@(private)
Water_Ocean :: struct {
    used:bool,                    // the place is of a world
    world:u64,                    // render.world_key of the world
    shared:^Ocean_Textures,       // of the Water_Gpu
    spectrum:phys.Fluid_Spectrum, // the modes are of
    key:u64,                      // of the spectrum; 0 none
    modes:[]Gpu_Ocean_Mode,       // SPECTRUM_CASCADES grids of SPECTRUM_SIZE^2, made the first time
    kept:[dynamic]phys.Spectrum_Mode, // the modes the physics keeps (phys.spectrum_modes_kept)
    now:[dynamic]phys.Spectrum_Now,   // as many: scratch of phys.spectrum_surface_at
    upload:bool,                  // the modes changed since they were uploaded
    slopes:[phys.SPECTRUM_CASCADES]f32, // mean square slope at A = 1 for caustics and distant glints
    slot:int,                     // the ocean among the bodies of the frame, plus one; 0 none
    time:f64,                     // s of the waves of the frame
    written:f64,                  // s the foam was last written at; NaN: never
    foam:Ocean_Foam,
    keep_foam:bool,               // the surface reads the persistent grid this frame
    eye_height:Maybe(f32),        // y of the surface over the eye in the wave band
    eye:[3]f32,                   // of the view of the frame: the grid of foam is around it
    low:[2]i64,                   // texel of the world at the lowest corner of the grid of foam
    placed:bool,                  // low is that of a frame before
    drawn:bool,                   // the view of the frame may hold its surface: the sheet, the material and the foam read its maps
    read:bool,                    // something of the frame reads its maps: drawn, or the light under the water
}

// A world that goes takes the buffers of its ocean with it: the renderer keeps
// them under the world until they are released.
// Its ocean goes with it too, so a pass of it still to record finds none (ocean_record) and makes no buffer
// again.
@(step="release")
water_ocean_release :: proc(state:^Water_Gpu,id:core.World_Id,renderer:^render.Renderer) {
    if renderer!=nil {
        for name in ([]string{OCEAN_MODES,OCEAN_SPECTRA,OCEAN_FOAM,OCEAN_RIPPLES}) {
            render.buffer_release(renderer,id,name)
        }
    }
    if state==nil {return}
    key:=render.world_key(id)
    for &o in state.oceans {if o.used && o.world==key {ocean_free(&o)}}
    if state.ocean!=nil && !state.ocean.used {state.ocean=nil}
}

// The ocean of a world, taking a free place the first time; nil when every place is taken.
@(private)
ocean_of :: proc(state:^Water_Gpu,world:u64) -> ^Water_Ocean {
    free:^Water_Ocean
    for &o in state.oceans {
        if o.used && o.world==world {return &o}
        if !o.used && free==nil {free=&o}
    }
    if free!=nil {free^={used=true,world=world,shared=&state.ocean_textures,written=math.nan_f64()}}
    return free
}

// The body of the frame that is the spectral ocean of its world; -1 none.
@(private)
ocean_body :: proc "contextless" (state:^Water_Gpu) -> int {
    return state.ocean!=nil && state.ocean.slot>0?state.ocean.slot-1:-1
}

ocean_free :: proc(o:^Water_Ocean) {
    delete(o.modes);delete(o.kept);delete(o.now)
    o^={}
}

ocean_textures_free :: proc(t:^Ocean_Textures) {
    if t.renderer!=nil {
        for texture in t.maps {if texture!=0 {render.texture_remove(t.renderer,texture)}}
        if t.foam!=0 {render.texture_remove(t.renderer,t.foam)}
        if t.corner!=0 {render.texture_remove(t.renderer,t.corner)}
        if t.ripples!=0 {render.texture_remove(t.renderer,t.ripples)}
        if t.ripples_corner!=0 {render.texture_remove(t.renderer,t.ripples_corner)}
        for texture in t.caustics {if texture!=0 {render.texture_remove(t.renderer,texture)}}
        for texture in t.focus {if texture!=0 {render.texture_remove(t.renderer,texture)}}
        if t.band!=0 {render.texture_remove(t.renderer,t.band)}
    }
    t^={}
}

// The modes of the ocean for a spectrum, made again when it changes, and the textures of its maps and of its
// foam, made the first time. False when there is no memory for them.
@(private)
ocean_prepare :: proc(o:^Water_Ocean,renderer:^render.Renderer,s:phys.Fluid_Spectrum,workers:^jobs.Job_System,detail:render.Detail) -> bool {
    if o.modes==nil {
        made,failed:=make([]Gpu_Ocean_Mode,phys.SPECTRUM_CASCADES*OCEAN_GRID)
        if failed!=nil {return false}
        o.modes=made
    }
    if key:=phys.spectrum_key(s);key!=o.key {
        s:=s
        // Without memory for the sums of its rings the modes are not made (the physics' are of them): again next frame.
        sums,made_sums:=phys.spectrum_sums_make(&s,context.allocator)
        if !made_sums {return false}
        defer phys.spectrum_sums_free(&sums,context.allocator)
        // Cascades have disjoint rings in the sums and disjoint slices of the grid.
        Grid :: struct {o:^Water_Ocean,s:^phys.Fluid_Spectrum,sums:^phys.Spectrum_Sums}
        init :: proc(g:^Grid,first,last,worker:int) {
            N::phys.SPECTRUM_SIZE
            for c in first..<last {
                modes:=g.o.modes[c*OCEAN_GRID:][:OCEAN_GRID]
                slope:f32
                for j in 0..<N {
                    for i in 0..<N {
                        n,m:=phys.spectrum_index(i,N),phys.spectrum_index(j,N)
                        at:=j*N+i
                        if n== -N/2 || m== -N/2 {modes[at]={};continue}
                        // Each mode holds h0(k) and conj(h0(-k)). Its opposite is already solved.
                        opposite:=((N-j)%N)*N+(N-i)%N
                        if at>opposite {
                            a:=modes[opposite]
                            modes[at]={h={a.h.z,-a.h.w,a.h.x,-a.h.y},k={-a.k.x,-a.k.y,a.k.z,0}}
                        } else {
                            v:=phys.spectrum_mode(g.s,c,n,m,g.sums)
                            modes[at]={h={v.h0.x,v.h0.y,v.h0_minus.x,v.h0_minus.y},k={v.k.x,v.k.y,v.q,0}}
                        }
                        h,k:=modes[at].h,modes[at].k
                        slope+=(h.x*h.x+h.y*h.y+h.z*h.z+h.w*h.w)*(k.x*k.x+k.y*k.y)
                    }
                }
                g.o.slopes[c]=slope
            }
        }
        grid:=Grid{o,&s,&sums}
        if jobs.worker_count(workers)>1 {
            jobs.parallel_for(workers,jobs.OWNER,phys.SPECTRUM_CASCADES,1,init,&grid)
        } else {init(&grid,0,phys.SPECTRUM_CASCADES,jobs.OWNER)}
        // The modes the physics keeps, to find the surface over the eye at the time of the frame
        // (phys.spectrum_surface_at); without memory for them the eye takes the still surface.
        if !phys.spectrum_modes_kept(&s,&o.kept) || resize(&o.now,len(o.kept))!=nil {clear(&o.kept)}
        o.key,o.upload=key,true
    }
    o.spectrum=s
    t:=o.shared
    if renderer!=nil && t.maps[0]==0 {
        t.renderer=renderer
        for &texture in t.maps {
            ok:bool
            if texture,ok=render.texture_add_dynamic(renderer,phys.SPECTRUM_SIZE,phys.SPECTRUM_SIZE,.RGBA16F,false,"water ocean map",levels=OCEAN_LEVELS,storage=true);!ok {
                for &made in t.maps {if made!=0 {render.texture_remove(renderer,made)};made=0}
                return false
            }
        }
    }
    if detail<.High {return t.maps[0]!=0}
    if renderer!=nil && t.foam==0 {
        t.foam,_=render.texture_add_dynamic(renderer,OCEAN_FOAM_SIDE,OCEAN_FOAM_SIDE,.R8,false,"water ocean foam",storage=true)
    }
    if renderer!=nil && t.corner==0 {
        t.corner,_=render.texture_add_dynamic(renderer,2,1,.RGBA8,false,"water ocean foam corner",storage=true)
    }
    return t.maps[0]!=0 && t.foam!=0 && t.corner!=0
}

// Of the ocean body of the frame relative to an origin: of each cascade, its side, x and z of the origin in
// repeats of it and its mean square slope (both axes, at the amplitude of the sea), and the indices of the
// textures of its maps A and B.
@(private)
ocean_relative :: proc "contextless" (o:^Water_Ocean,body:^Gpu_Body,origin:[3]f32) {
    sides:=phys.SPECTRUM_SIDES
    for c in 0..<phys.SPECTRUM_CASCADES {
        side:=f64(sides[c])
        x,z:=f64(origin.x)/side,f64(origin.z)/side
        body.waves[c]={sides[c],f32(x-math.floor(x)),f32(z-math.floor(z)),o.slopes[c]*o.spectrum.amplitude}
        body.phases[0][c]=transmute(f32)render.texture_index(o.shared.maps[c*OCEAN_MAPS])
        body.phases[1][c]=transmute(f32)render.texture_index(o.shared.maps[c*OCEAN_MAPS+1])
    }
    for c in phys.SPECTRUM_CASCADES..<phys.FLUID_WAVES {body.waves[c]={}}
}

@(private)
ocean_buffers :: proc "contextless" () -> (modes,spectra,foam:render.Buffer_Desc) {
    modes={name=OCEAN_MODES,size=u64(phys.SPECTRUM_CASCADES*OCEAN_GRID*size_of(Gpu_Ocean_Mode))}
    spectra={name=OCEAN_SPECTRA,size=u64(phys.SPECTRUM_CASCADES*4*OCEAN_GRID*size_of([2]f32))}
    foam={name=OCEAN_FOAM,size=u64(OCEAN_FOAM_SIDE*OCEAN_FOAM_SIDE*size_of(f32))}
    return
}

// Texel i of the world kept at i modulo the side of the grid of foam.
@(private)
ocean_foam_wrap :: proc "contextless" (i:i64) -> i32 {
    m:=i%OCEAN_FOAM_SIDE
    return i32(m+OCEAN_FOAM_SIDE if m<0 else m)
}

// A shared screen can include a view above the waves even when the main eye is below.
@(private)
ocean_view :: proc(state:^Water_Gpu,view:core.View,views:bool,detail:render.Detail) {
    o:=state.ocean
    info:=&state.kept[o.slot-1]
    o.time,o.eye,o.eye_height=state.time,view.position,nil
    o.drawn=views || band_seen(view,info.top,phys.waves_reach(info.desc.waves))
    o.keep_foam=detail>=.High && o.drawn && (views ||
        o.eye.y>=eye_surface(state,state.kept[:o.slot],info.entity,o.eye,info.top))
}

// The maps of the ocean at the time of the frame into their textures, and the foam around the camera into
// its grid: of a frame that does not draw the surface, level 0 alone and no foam; of one that reads none of
// it, nothing.
@(private)
ocean_record :: proc(pass:^render.Pass,user:rawptr) {
    o:=cast(^Water_Ocean)user
    if o.slot==0 || o.modes==nil || o.shared==nil {return}
    // Without the foam of this frame, the next that draws it starts again without foam.
    if !o.keep_foam {o.placed=false}
    if !o.read {return}
    t:=o.shared
    first,end:=0,phys.SPECTRUM_CASCADES
    if !o.drawn {
        // Geometry runs before the views, so the pass itself has no sun.
        sun:=render.sunlight(t.renderer)
        if !sun.enabled || !(sun.direction.y>0) {return}
        first,end=CAUSTIC_CASCADE,CAUSTIC_CASCADE+1
    }
    modes,spectra,foam:=ocean_buffers()
    bound,made:=render.pass_buffer(pass,0,modes)
    if !bound {return}
    if made || o.upload {
        if !render.pass_buffer_write(pass,modes,0,raw_data(o.modes),len(o.modes)*size_of(Gpu_Ocean_Mode)) {return}
        o.upload=false
    }
    if ok,_:=render.pass_buffer(pass,1,spectra);!ok {return}
    s:=&o.spectrum
    turn:=o.time/f64(s.repeat)
    turn-=math.floor(turn)
    params:=Gpu_Ocean_Params{step=u32(first),turn=f32(turn),choppiness=s.choppiness,gain=phys.spectrum_gain(s)}
    size:=u32(phys.SPECTRUM_SIZE)
    render.pass_timestamp(pass,"water ocean rows")
    render.pass_pipeline(pass,t.pipelines[0])
    if !render.pass_params(pass,&params,size_of(params)) {return}
    render.pass_dispatch(pass,size,u32(end-first))
    render.pass_timestamp(pass,"water ocean columns")
    render.pass_pipeline(pass,t.pipelines[1])
    for c in first..<end {
        params.step,params.slope=u32(c),o.slopes[c]*s.amplitude
        for m in 0..<OCEAN_MAPS {if !render.pass_texture_bind(pass,u32(2+m),t.maps[c*OCEAN_MAPS+m],0) {return}}
        if !render.pass_params(pass,&params,size_of(params)) {return}
        render.pass_dispatch(pass,size)
    }
    // The sheet reads by cell size, the material by projected pixel footprint: two levels a dispatch, of the
    // one before them. The light under the water reads level 0 alone.
    if o.drawn {
        render.pass_timestamp(pass,"water mips")
        render.pass_pipeline(pass,t.pipelines[3])
        for c in 0..<phys.SPECTRUM_CASCADES {
            for level:=u32(1);level<OCEAN_LEVELS;level+=2 {
                params.step=level
                for m in 0..<OCEAN_MAPS {
                    texture:=t.maps[c*OCEAN_MAPS+m]
                    second:=i32(min(level+1,OCEAN_LEVELS-1))
                    if !render.pass_texture_bind(pass,u32(m),texture,i32(level-1)) || !render.pass_texture_bind(pass,u32(3+m),texture,i32(level)) || !render.pass_texture_bind(pass,u32(6+m),texture,second) {return}
                }
                if !render.pass_params(pass,&params,size_of(params)) {return}
                side:=size>>level
                render.pass_dispatch(pass,max(side/8,1),max(side/8,1))
            }
        }
    }
    for texture in t.maps[first*OCEAN_MAPS:end*OCEAN_MAPS] {render.pass_texture_settle(pass,texture)}
    if !o.keep_foam {return}
    // The grid of foam around the camera.
    fresh:bool
    if ok,started:=render.pass_buffer(pass,3,foam);!ok {return} else {fresh=started || !o.placed}
    low:=[2]i64{i64(math.floor(f64(o.eye.x)/f64(OCEAN_FOAM_TEXEL)))-OCEAN_FOAM_SIDE/2,i64(math.floor(f64(o.eye.z)/f64(OCEAN_FOAM_TEXEL)))-OCEAN_FOAM_SIDE/2}
    moved:=o.placed?low-o.low:[2]i64{}
    dt:=f32(0)
    if o.written==o.written {dt=clamp(f32(o.time-o.written),0,OCEAN_DT_MAX)}
    o.written,o.low,o.placed=o.time,low,true
    sides:=phys.SPECTRUM_SIDES
    grid:=Gpu_Ocean_Foam{
        low={ocean_foam_wrap(low.x),ocean_foam_wrap(low.y)},
        moved={i32(clamp(moved.x,-OCEAN_FOAM_SIDE,OCEAN_FOAM_SIDE)),i32(clamp(moved.y,-OCEAN_FOAM_SIDE,OCEAN_FOAM_SIDE))},
        sides=sides,texel=OCEAN_FOAM_TEXEL,dt=dt,bias=o.foam.bias,rate=o.foam.rate,decay=o.foam.decay,fresh=fresh?1:0,
        // Where the grid is, so the surface program reads it only inside (the texel of the world, wrapping as
        // i32 do, as origin_lattice gives it there).
        corner={i32(u32(u64(low.x)&0xffffffff)),i32(u32(u64(low.y)&0xffffffff))},
    }
    for c in 0..<phys.SPECTRUM_CASCADES {
        x,z:=f64(low.x)*f64(OCEAN_FOAM_TEXEL)/f64(sides[c]),f64(low.y)*f64(OCEAN_FOAM_TEXEL)/f64(sides[c])
        grid.phase_x[c],grid.phase_z[c]=f32(x-math.floor(x)),f32(z-math.floor(z))
        grid.maps[c]=render.texture_index(t.maps[c*OCEAN_MAPS+1])
    }
    render.pass_timestamp(pass,"water ocean foam")
    render.pass_pipeline(pass,t.pipelines[2])
    if !render.pass_texture_bind(pass,4,t.foam,0) || !render.pass_texture_bind(pass,5,t.corner,0) || !render.pass_params(pass,&grid,size_of(grid)) {return}
    // Groups of 8 x 8 fill blocks of two repeats a side, the last past the edge of the grid.
    blocks:=u32(OCEAN_FOAM_SIDE+2*OCEAN_FOAM_REPEAT-1)/(2*OCEAN_FOAM_REPEAT)
    render.pass_dispatch(pass,blocks*OCEAN_FOAM_REPEAT/4,blocks*OCEAN_FOAM_REPEAT/4)
    render.pass_texture_settle(pass,t.foam)
    render.pass_texture_settle(pass,t.corner)
}

// The pipelines of the ocean and its pass in the Geometry stage, before the sheets read its maps.
@(private)
ocean_draw :: proc(o:^Water_Ocean,renderer:^render.Renderer) -> bool {
    t:=o.shared
    t.pipelines={
        render.stage_pipeline(renderer,{stage=.Geometry,shader="water_ocean_rows",name="water ocean rows"}),
        render.stage_pipeline(renderer,{stage=.Geometry,shader="water_ocean_columns",name="water ocean columns"}),
        o.keep_foam?render.stage_pipeline(renderer,{stage=.Geometry,shader="water_ocean_foam",name="water ocean foam"}):0,
        render.stage_pipeline(renderer,{stage=.Geometry,shader="water_ocean_mips",name="water ocean mips"}),
    }
    for p,i in t.pipelines {if p==0 && (i!=2 || o.keep_foam) {return false}}
    return render.frame_node(renderer,{stage=.Geometry,name="water ocean",record=ocean_record,user=o})
}
