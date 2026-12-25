package mirai_physics

import cmath "core:math"
import "core:fmt"
import "core:slice"
import "core:testing"
import "core:time"

// A vessel the tests move, of a profile of (radius, height) pairs, filled with `volume` of water.
@(private="file")
Tray :: struct {
    desc:Fluid_Desc,
    points:[FLUID_PATH_POINTS]Path_Point,
    count:int,
    fluid:Fluid_Handle,
}

@(private="file")
tray_make :: proc(w:^World,pairs:[][2]f32,volume:f32) -> (t:Tray) {
    for p,i in pairs {t.points[i].position={p.x,p.y,0}}
    t.count=len(pairs)
    t.desc={shape=.Vessel,density=1000,viscosity=0.001,volume=volume,motion=.Shallow}
    t.fluid=fluid_create(w,t.desc,t.points[:t.count])
    return
}

@(private="file")
tray_move :: proc(w:^World,t:^Tray,x:f32) -> bool {
    t.desc.position.x=x
    return fluid_set(w,t.fluid,t.desc,t.points[:t.count])
}

@(private="file")
tray_sheet :: proc(w:^World,t:Tray) -> ^Shallow_Grid {
    _,index:=fluid_read(w,t.fluid)
    return index>=0?fluid_sheet(w,index):nil
}

@(private="file")
sheet_volume :: proc(g:^Shallow_Grid) -> (volume:f64,lowest:f32) {
    dx:=2*f64(g.half)/SHALLOW_CELLS
    lowest=max(f32)
    for h,c in g.h {
        if g.wet[c]==0 {continue}
        volume+=f64(h)*dx*dx
        lowest=min(lowest,h)
    }
    return
}

// A lake at rest over a bowl stays at rest to rounding: the scheme is well balanced (Kurganov & Petrova 2007,
// section 3.1), its fluxes and the source of the bottom cancel. Filled over the slope of the bowl, so every cell
// is wet: a cell the shore crosses starts with the depth of its middle, not a state at rest of the scheme.
@(test)
a_lake_at_rest_in_a_bowl_stays_at_rest :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    bowl:=[][2]f32{{0.05,0},{0.2,0.1},{0.2,0.2}}
    tray:=tray_make(&w,bowl,0.0055+PI*0.2*0.2*0.03)
    g:=tray_sheet(&w,tray)
    if !testing.expect(t,g!=nil,"the bowl has a sheet") {return}
    before:=g.h
    _,index:=fluid_read(&w,tray.fluid)
    for _ in 0..<300 {shallow_step(&w,int(index),{},9.81,1.0/60)}
    worst_h,worst_q:f32
    for h,c in g.h {
        worst_h=max(worst_h,abs(h-before[c]))
        worst_q=max(worst_q,abs(g.hu[c]),abs(g.hv[c]))
    }
    testing.expectf(t,worst_h<1e-6 && worst_q<1e-6,"depth moved %v m, discharge %v m2/s",worst_h,worst_q)
}

// Released from a tilt, a shallow tray rings at Dodge's first mode (eq. 1.40) at h/R = 0.1, where shallow water
// and his tanh agree within half a percent: the strongest frequency of its wave near the wall, within 2 %. It
// keeps its volume, and its depth stays positive.
@(test)
a_tilted_tray_rings_at_dodges_frequency :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    R,h,g:f32=0.2,0.02,9.81
    world_set_gravity(&w,{0,-g,0})
    tray:=tray_make(&w,{{R,0},{R,0.1}},PI*R*R*h)
    sheet:=tray_sheet(&w,tray)
    if !testing.expect(t,sheet!=nil) {return}
    _,index:=fluid_read(&w,tray.fluid)
    N::SHALLOW_CELLS
    dx:=2*sheet.half/N
    // The surface tilted 2 mm at the wall.
    for k in 0..<N {
        for j in 0..<N {
            c:=k*N+j
            if sheet.wet[c]!=0 {sheet.h[c]+=0.002*(-sheet.half+(f32(j)+0.5)*dx)/R}
        }
    }
    start,_:=sheet_volume(sheet)
    dt:=f32(1.0/120)
    STEPS::1440
    waves:[STEPS]f32
    lowest:=max(f32)
    for i in 0..<STEPS {
        shallow_step(&w,int(index),{},g,dt)
        height,_,_:=fluid_surface(&w,tray.fluid,0.9*R,0)
        waves[i]=height-h
        _,low:=sheet_volume(sheet)
        lowest=min(lowest,low)
    }
    end,_:=sheet_volume(sheet)
    testing.expectf(t,abs(end/start-1)<1e-5,"volume %v m3, then %v",start,end)
    testing.expectf(t,lowest>=0,"a depth of %v",lowest)
    // The strongest frequency from 0.2 to 2 Hz, by steps of 0.001 Hz.
    strongest,at:f64
    for step in 200..=2000 {
        f:=f64(step)*0.001
        re,im:f64
        for v,i in waves {
            s,c:=cmath.sincos(2*PI*f*f64(i)*f64(dt))
            re+=f64(v)*c
            im+=f64(v)*s
        }
        if re*re+im*im>strongest {strongest,at=re*re+im*im,f}
    }
    omega:=cmath.sqrt(f64(g)*1.841/f64(R)*cmath.tanh(1.841*f64(h)/f64(R)))
    testing.expectf(t,abs(at*2*PI/omega-1)<0.02,"rings at %v Hz, Dodge %v Hz",at,omega/(2*PI))
}

// A dam breaks on a dry floor. The front of shallow water runs at 2 sqrt(g h0), the theory without vertical
// accelerations that Martin & Moyce (1952, part IV, p. 320) set beside their measured 1.62 to 1.71; on 32 cells
// the scheme's own smearing slows it to about 1.5 (1.9 on 64), and its depth stays positive.
@(test)
a_dam_breaks_at_twice_the_speed_of_long_waves :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    R,h0,g:f32=1,0.05,9.81
    tray:=tray_make(&w,{{R,0},{R,0.2}},PI*R*R*h0)
    sheet:=tray_sheet(&w,tray)
    if !testing.expect(t,sheet!=nil) {return}
    _,index:=fluid_read(&w,tray.fluid)
    N::SHALLOW_CELLS
    dx:=2*R/N
    // Water behind x = 0, the floor dry past it.
    for k in 0..<N {
        for j in 0..<N {
            c:=k*N+j
            if sheet.wet[c]==0 {continue}
            sheet.h[c]=-R+(f32(j)+0.5)*dx<0?h0:0
        }
    }
    // Where the front is along the middle row: the far side of the last wet cell, by how full it is.
    front :: proc(g:^Shallow_Grid,dx,h0:f32) -> f32 {
        k:=N/2
        for j:=N-1;j>=0;j-=1 {
            if g.wet[k*N+j]!=0 && g.h[k*N+j]>1e-6*h0 {return -g.half+f32(j+1)*dx}
        }
        return -g.half
    }
    dt:=f32(1.0/240)
    elapsed:f32
    from,to:f32=-1,-1
    from_time,to_time:f32
    for _ in 0..<480 {
        shallow_step(&w,int(index),{},g,dt)
        elapsed+=dt
        at:=front(sheet,dx,h0)
        if from<0 && at>=0.2 {from,from_time=at,elapsed}
        if at>=0.8 {
            to,to_time=at,elapsed
            break
        }
    }
    if !testing.expect(t,from>0 && to>0,"the front crosses the floor") {return}
    U:=(to-from)/(to_time-from_time)/cmath.sqrt(g*h0)
    testing.expectf(t,U>1.4 && U<2.1,"the front runs at %v sqrt(g h0)",U)
    _,lowest:=sheet_volume(sheet)
    testing.expectf(t,lowest>=0,"a depth of %v",lowest)
}

// A bottle filled into its neck has no sheet (no shallow water under a shoulder): it sloshes as Mechanical.
@(test)
a_level_past_the_widest_circle_has_no_sheet :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    bottle:=[][2]f32{{0.04,0},{0.04,0.2},{0.012,0.24},{0.012,0.3}}
    full:=tray_make(&w,bottle,PI*0.04*0.04*0.2+1e-5)
    testing.expect(t,full.fluid!={} && tray_sheet(&w,full)==nil,"no sheet past the shoulder")
    half:=tray_make(&w,bottle,PI*0.04*0.04*0.1)
    testing.expect(t,tray_sheet(&w,half)!=nil,"a sheet under it")
    for _ in 0..<3 {world_step(&w,1.0/60)}
    testing.expect(t,tray_move(&w,&full,0.01))
    for _ in 0..<10 {world_step(&w,1.0/60)}
    f,_:=fluid_read(&w,full.fluid)
    testing.expect(t,f!=nil && f.slosh!={},"the full bottle sloshes in its first mode")
}

// The sheet is state of the world: a world put back from a copy shakes it as it did.
@(test)
the_sheet_is_state_of_the_world :: proc(t:^testing.T) {
    w,kept:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    defer world_destroy(&kept)
    tray:=tray_make(&w,{{0.15,0},{0.15,0.1}},PI*0.15*0.15*0.02)
    shake :: proc(w:^World,t:^Tray,from,to:int) {
        for i in from..<to {
            tray_move(w,t,0.02*f32(cmath.sin(f64(i)*0.2)))
            world_step(w,1.0/60)
        }
    }
    shake(&w,&tray,0,30)
    if !testing.expect(t,test_keep(&kept,&w)) {return}
    shake(&w,&tray,30,90)
    first:=tray_sheet(&w,tray)^
    testing.expect(t,test_restore(&w,&kept))
    shake(&w,&tray,30,90)
    again:=tray_sheet(&w,tray)
    moving:=false
    for q in first.hu {moving||=q!=0}
    testing.expect(t,moving && first.h==again.h && first.hu==again.hu && first.hv==again.hv,"the same sheet again")
}

// 8 trays of water 30 cm across and 1.5 cm deep, shaken: what the step of their sheets takes (fluid_sloshes_step),
// on one thread, and how many substeps a step takes.
@(test)
bench_shallow :: proc(t:^testing.T) {
    if !PHYSICS_BENCH {return}
    w:=new(World)
    defer free(w)
    if !test_world(w) {return}
    defer world_destroy(w)
    trays:[8]Tray
    for &tray,i in trays {
        tray=tray_make(w,{{0.15,0},{0.15,0.05}},PI*0.15*0.15*0.015)
        tray.desc.position.z=f32(i)
    }
    STEPS::1200
    times:[STEPS]f64
    for step in 0..<STEPS {
        for &tray,i in trays {tray_move(w,&tray,0.02*f32(cmath.sin(f64(step)*0.15+f64(i))))}
        lap:=time.tick_now()
        fluid_sloshes_step(w,1.0/60)
        times[step]=time.duration_microseconds(time.tick_since(lap))
    }
    slice.sort(times[:])
    fmt.printfln("BENCH 8 shallow trays: the step %.1f us median (%.1f us a tray, best %.1f), %.1f substeps a tray a step, %d steps dropped",
        times[STEPS/2],times[STEPS/2]/8,times[0],f64(w.stats.shallow_substeps)/(8*STEPS),w.stats.shallow_dropped)
}

// The strongest frequency of a series of the surface, from 0.1 to 2 Hz by steps of 0.001 Hz.
@(private="file")
strongest_frequency :: proc(waves:[]f32,dt:f32) -> (at:f64) {
    strongest:f64
    for step in 100..=2000 {
        f:=f64(step)*0.001
        re,im:f64
        for v,i in waves {
            s,c:=cmath.sincos(2*PI*f*f64(i)*f64(dt))
            re+=f64(v)*c
            im+=f64(v)*s
        }
        if re*re+im*im>strongest {strongest,at=re*re+im*im,f}
    }
    return
}

// A heavy gas under the air sloshes as a liquid under the reduced gravity g (rho - rho_air) / rho (Hankin &
// Britter 1999, eqs. 15-17): a tray of it rings at Dodge's frequency of that gravity, within 2 %.
@(test)
a_heavy_gas_rings_by_its_reduced_gravity :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    R,h,g:f32=0.2,0.02,9.81
    gas,air:f32=6.07,1.204
    world_set_gravity(&w,{0,-g,0})
    tray:Tray
    for p,i in ([][2]f32{{R,0},{R,0.1}}) {tray.points[i].position={p.x,p.y,0}}
    tray.count=2
    tray.desc={shape=.Vessel,density=gas,volume=PI*R*R*h,motion=.Shallow,ambient=air}
    tray.fluid=fluid_create(&w,tray.desc,tray.points[:2])
    sheet:=tray_sheet(&w,tray)
    if !testing.expect(t,sheet!=nil) {return}
    N::SHALLOW_CELLS
    dx:=2*sheet.half/N
    for k in 0..<N {for j in 0..<N {if sheet.wet[k*N+j]!=0 {sheet.h[k*N+j]+=0.002*(-sheet.half+(f32(j)+0.5)*dx)/R}}}
    dt:=f32(1.0/120)
    STEPS::1440
    waves:[STEPS]f32
    for i in 0..<STEPS {
        world_step(&w,dt)
        height,_,_:=fluid_surface(&w,tray.fluid,0.9*R,0)
        waves[i]=height-h
    }
    reduced:=g*(gas-air)/gas
    omega:=cmath.sqrt(f64(reduced)*1.841/f64(R)*cmath.tanh(1.841*f64(h)/f64(R)))
    at:=strongest_frequency(waves[:],dt)
    testing.expectf(t,abs(at*2*PI/omega-1)<0.02,"rings at %v Hz, Dodge at the reduced gravity %v Hz",at,omega/(2*PI))
}

// Poured into, a vessel's sheet gains what is poured; past its rim the rest spills, and no cell stands over it.
@(test)
a_pour_fills_a_vessel_and_spills_at_its_rim :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    R,rim:f32=0.15,0.05
    tray:Tray
    for p,i in ([][2]f32{{R,0},{R,rim}}) {tray.points[i].position={p.x,p.y,0}}
    tray.count=2
    tray.desc={shape=.Vessel,density=1000,volume=PI*R*R*0.005,motion=.Shallow,pour=2e-4}
    tray.fluid=fluid_create(&w,tray.desc,tray.points[:2])
    sheet:=tray_sheet(&w,tray)
    if !testing.expect(t,sheet!=nil) {return}
    start,_:=sheet_volume(sheet)
    for _ in 0..<60 {world_step(&w,1.0/60)}
    filled,_:=sheet_volume(sheet)
    testing.expectf(t,abs((filled-start)/2e-4-1)<0.02,"poured %v m3 in a second",filled-start)
    for _ in 0..<1200 {world_step(&w,1.0/60)}
    N::SHALLOW_CELLS
    worst:f32
    for k in 0..<N {for j in 0..<N {if sheet.wet[k*N+j]!=0 {worst=max(worst,sheet.h[k*N+j]+shallow_cell_bottom(sheet,j,k)-rim)}}}
    full,lowest:=sheet_volume(sheet)
    testing.expectf(t,worst<=0 && lowest>=0,"a cell %v m over the rim, a depth of %v",worst,lowest)
    testing.expectf(t,full>0.9*f64(PI*R*R*rim),"full: %v m3",full)
}

// A stream of 0.1 L/s out of a spout of 1 cm (1.27 m/s) falling 20 cm meets the surface at sqrt(1.27^2 + 2 g 0.2)
// = 2.355 m/s, 7.35 mm across; the cavity a disturbance of it opens takes in 2 Fr^(1/3) D^3 (Zhu et al. 2000 eq.
// 3.11), Fr = v^2 / (g D) = 76.9: 3.38 cm3, worked by hand.
@(test)
a_poured_stream_speeds_up_narrows_and_takes_in_air :: proc(t:^testing.T) {
    speed,diameter:=pour_jet(1e-4,0.01,0.2,9.81)
    testing.expectf(t,abs(speed-2.3548)<0.001 && abs(diameter-0.007353)<1e-5,"%v m/s, %v m across",speed,diameter)
    air:=pour_entrains(speed,diameter,9.81)
    testing.expectf(t,abs(air/3.381e-6-1)<0.01,"%v m3 of air",air)
    s0,d0:=pour_jet(1e-4,0,0,9.81)
    testing.expectf(t,abs(s0-1.2732)<1e-3 && abs(d0-0.01)<1e-5,"out of the default spout at the surface: %v m/s, %v m",s0,d0)
    testing.expect_value(t,pour_entrains(0,0.01,9.81),0)
}

// That stream, steady, takes in air by Bin 1993 eq. 37: Fr_j = 2.3548^2 / (9.81 0.01) = 56.53 and L_j / d_0 = 20,
// 0.04 56.53^0.28 20^0.4 = 0.4103 of its flow, worked by hand. A stream that meets the pool under 1 m/s (McKeogh &
// Ervine's onset at 3 % turbulence) takes in none. A fall past the break-up length (17.4 Q^0.31, 24 cm at 1 mL/s)
// counts up to it: two such falls differ by their Froude numbers alone.
@(test)
a_steady_pour_takes_in_air_past_its_onset :: proc(t:^testing.T) {
    air:=pour_aerates(1e-4,0.01,0.2,9.81)
    testing.expectf(t,abs(air/(0.4103*1e-4)-1)<0.002,"%v m3/s of air",air)
    testing.expect_value(t,pour_aerates(1e-5,0.01,0.03,9.81),0)
    testing.expect_value(t,pour_aerates(1e-4,0.01,0,9.81),0)
    testing.expect_value(t,pour_aerates(0,0.01,0.2,9.81),0)
    far,near:=pour_aerates(1e-6,0.01,1,9.81),pour_aerates(1e-6,0.01,0.5,9.81)
    v1,_:=pour_jet(1e-6,0.01,1,9.81)
    v2,_:=pour_jet(1e-6,0.01,0.5,9.81)
    testing.expectf(t,abs(far/near-cmath.pow(v1*v1/(v2*v2),0.28))<1e-4,"%v against %v",far,near)
}

// A vessel poured into: the pour starting, and each rise of it by POUR_DISTURBANCE, lands the air of one cavity
// (fluid_landings) over what it takes in steadily; a steady pour and a falling one land that alone, and one that
// meets the surface too slowly none.
@(test)
a_pour_takes_in_air_only_when_it_is_disturbed :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    world_set_gravity(&w,{0,-9.81,0})
    points:[2]Path_Point
    points[0].position,points[1].position={0.04,0,0},{0.04,0.1,0}
    desc:=Fluid_Desc{shape=.Vessel,density=1000,volume=PI*0.04*0.04*0.02,motion=.Shallow,pour=1e-5,pour_height=0.2}
    fluid:=fluid_create(&w,desc,points[:])
    landed :: proc(w:^World) -> f32 {
        out:[4]Fluid_Landing
        sum:=f32(0)
        for l in out[:fluid_landings(w,out[:])] {sum+=l.volume}
        return sum
    }
    heard:[5]f32
    for pour,i in ([5]f32{1e-5,1e-5,2e-5,1.5e-5,1.5e-5}) {
        desc.pour=pour
        if i==4 {desc.pour_height=0.04} // it meets the surface at 0.65 m/s
        testing.expect(t,fluid_set(&w,fluid,desc,points[:]))
        world_step(&w,1.0/60)
        heard[i]=landed(&w)
    }
    steady:=pour_aerates(1e-5,0,0.18,9.81)/60
    testing.expectf(t,abs(heard[1]/steady-1)<0.05 && heard[0]>2*heard[1] && heard[2]>2*heard[3] && heard[3]>heard[1] && heard[4]==0,"air landed each step: %v",heard)
}

// The gallery's pour, 5 cL/s from a 1 cm spout meeting water at 2.4 m/s: V0 d0 = 0.0064 m2/s, H_p = 61 (V0 d0)^1.36
// = 6.3 cm, a cone 0.22 H_p across of 1.27e-5 m3, eps = Q V^2 / 2 over it = 11.3 W/kg, a_H = 2^(-8/5) eps^(-2/5)
// (3 sigma / rho)^(3/5) = 0.80 mm for water, worked by hand; a faster stream breaks them smaller, and a liquid
// without surface tension gives none.
@(test)
a_pours_bubbles_break_to_the_hinze_scale :: proc(t:^testing.T) {
    a:=pour_hinze(5e-5,0.01,2.4,998.2,0.0728)
    testing.expectf(t,abs(a/0.80e-3-1)<0.03,"Hinze radius %v m",a)
    testing.expect(t,pour_hinze(5e-5,0.01,4,998.2,0.0728)<a)
    testing.expect_value(t,pour_hinze(5e-5,0.01,2.4,998.2,0),0)
}

// A stream of 1 mL/s from a 1 cm spout breaks up past 17.4 Q^0.31 = 24.0 cm (McKeogh & Ervine, 3 %), 0.766 mm across
// there at 2.17 m/s; its drops are 1.891 times that (Rayleigh's 4.508 diameters), 1.449 mm. Falling 1 m they meet
// the water at 4.43 m/s, under Pilch & Erdman's critical Weber number in air (cap 37 mm); falling 30 m, at 24.3 m/s,
// the air breaks them to We_c sigma / (rho_a V^2) = 1.233 mm. The gallery's pour, 5 cL/s over 33 cm, is a jet still
// (its break-up length is 81 cm). All worked by hand; in a vacuum the drops keep Rayleigh's size.
@(test)
a_poured_stream_breaks_into_drops_past_its_length :: proc(t:^testing.T) {
    water :: proc(fall,air:f32) -> (f32,bool) {return pour_drops(1e-6,0.01,fall,9.81,998.2,1.0016e-3,0.0728,air)}
    d,broken:=water(1,1.204)
    testing.expectf(t,broken && abs(d/1.4485e-3-1)<2e-3,"%v m, broken %v",d,broken)
    d,broken=water(30,1.204)
    testing.expectf(t,broken && abs(d/1.2329e-3-1)<2e-3,"%v m in fast air",d)
    d,_=water(30,0)
    testing.expectf(t,abs(d/1.4485e-3-1)<2e-3,"%v m in a vacuum",d)
    jet,whole:=pour_drops(5e-5,0.01,0.33,9.81,998.2,1.0016e-3,0.0728,1.204)
    _,diameter:=pour_jet(5e-5,0.01,0.33,9.81)
    testing.expectf(t,!whole && jet==diameter,"the gallery's pour: %v m, broken %v",jet,whole)
}
