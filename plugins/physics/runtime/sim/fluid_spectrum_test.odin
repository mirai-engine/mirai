package mirai_physics

import "base:runtime"
import "core:testing"
import cmath "core:math"

@(private="file")
sea_spectrum :: proc(choppiness:f32=0.8,amplitude:f32=1.6e-8) -> Fluid_Spectrum {
    s:=Fluid_Spectrum{kind=.Phillips,wind={11,4},amplitude=amplitude,align=2,cutoff=0.02,repeat=200,choppiness=choppiness,seed=7}
    s.sigma=spectrum_measure(&s)
    return s
}

@(private="file")
grid_of :: proc(t:^testing.T,s:^Fluid_Spectrum,time:f64) -> (g:Spectrum_Grid,ok:bool) {
    if !testing.expect(t,spectrum_grid_make(&g,context.allocator)) {return}
    spectrum_grid_modes(&g,s)
    spectrum_grid_evaluate(&g,s,time)
    return g,true
}

// The eight fields at grid point (a, b) of a cascade summed mode by mode, [T] 36, 37 and 44 as written.
@(private="file")
fields_by_sum :: proc(g:^Spectrum_Grid,cascade,a,b:int,time:f64,s:^Fluid_Spectrum) -> (v:[8]f64) {
    turn:=time/f64(s.repeat)
    turn-=cmath.floor(turn)
    for mode in g.modes[cascade*SPECTRUM_GRID:][:SPECTRUM_GRID] {
        p:=spectrum_phase(mode.q,turn)
        e:=complex(cmath.cos(p),cmath.sin(p))
        h:=complex(f64(mode.h0.x),f64(mode.h0.y))*e+complex(f64(mode.h0_minus.x),f64(mode.h0_minus.y))*conj(e)
        kx,kz:=f64(mode.k.x),f64(mode.k.y)
        k:=cmath.sqrt(kx*kx+kz*kz)
        if k==0 {continue}
        sides:=SPECTRUM_SIDES
        x,z:=f64(a)*f64(sides[cascade])/SPECTRUM_CPU,f64(b)*f64(sides[cascade])/SPECTRUM_CPU
        w:=h*complex(cmath.cos(kx*x+kz*z),cmath.sin(kx*x+kz*z))
        r :: proc(v:f64) -> complex128 {return complex(v,0)}
        i:=complex(0.0,1.0)
        terms:=[8]complex128{w,i*r(kx/k)*w,i*r(kz/k)*w,i*r(kx)*w,i*r(kz)*w,-r(kx*kx/k)*w,-r(kz*kz/k)*w,-r(kx*kz/k)*w}
        for term,f in terms {v[f]+=real(term)}
    }
    return
}

@(test)
the_fields_of_the_inverse_transform_are_the_sums_of_the_modes :: proc(t:^testing.T) {
    s:=sea_spectrum()
    g,ok:=grid_of(t,&s,37.25)
    if !ok {return}
    defer spectrum_grid_free(&g,context.allocator)
    for point in ([?][3]int{{0,0,0},{0,5,17},{1,63,2},{2,31,40},{3,12,12}}) {
        c,a,b:=point[0],point[1],point[2]
        want:=fields_by_sum(&g,c,a,b,37.25,&s)
        got:[8]f32
        grids:=g.fields[c*4*SPECTRUM_GRID*2:]
        for f in 0..<4 {
            got[2*f]=grids[(f*SPECTRUM_GRID+b*SPECTRUM_CPU+a)*2]
            got[2*f+1]=grids[(f*SPECTRUM_GRID+b*SPECTRUM_CPU+a)*2+1]
        }
        scale:=1e-4*max(abs(want[0]),abs(want[3]),abs(want[5]),1e-3)
        for f in 0..<8 {
            testing.expectf(t,abs(f64(got[f])-want[f])<=scale,"cascade %v (%v,%v) field %v: got %v, want %v",c,a,b,f,got[f],want[f])
        }
    }
}

@(test)
every_mode_moves_with_its_conjugate_so_the_height_is_real :: proc(t:^testing.T) {
    s:=sea_spectrum()
    for c in 0..<SPECTRUM_CASCADES {
        for nm in ([?][2]int{{1,0},{3,-7},{-20,9},{31,31},{100,-60}}) {
            plus,minus:=spectrum_mode(&s,c,nm.x,nm.y),spectrum_mode(&s,c,-nm.x,-nm.y)
            testing.expect_value(t,plus.q,minus.q)
            for time in ([?]f64{0,1.5,123.4}) {
                turn:=time/f64(s.repeat)
                a,b:=spectrum_packed(plus,turn),spectrum_packed(minus,turn)
                // h~(-k,t) = conj(h~(k,t)) ([T] 43): the real part of P0 = h~ + i Dx~ of both is h~ and Dx~ mixed;
                // recover h~ as (P0(k) + conj(P0(-k))) / 2.
                hr:=(a[0].x+b[0].x)*0.5
                hi:=(a[0].y-b[0].y)*0.5
                phase:=spectrum_phase(plus.q,turn)
                e:=complex(cmath.cos(phase),cmath.sin(phase))
                h:=complex(f64(plus.h0.x),f64(plus.h0.y))*e+complex(f64(plus.h0_minus.x),f64(plus.h0_minus.y))*conj(e)
                testing.expect(t,abs(f64(hr)-real(h))<=1e-5*max(cmath.abs(h),1e-9) && abs(f64(hi)-imag(h))<=1e-5*max(cmath.abs(h),1e-9))
            }
        }
    }
}

@(test)
each_wavenumber_belongs_to_one_cascade :: proc(t:^testing.T) {
    for k in ([?]f32{0.001,0.03,0.2,0.21,0.5,1.28,1.3,2,7.5,7.7,40,500}) {
        owners:=0
        for c in 0..<SPECTRUM_CASCADES {owners+=int(spectrum_keeps(c,k))}
        testing.expectf(t,owners==1,"k=%v kept by %v cascades",k,owners)
    }
}

// The physics keeps the whole band of every cascade but the last (whose band has no end), and the shortest
// wave it keeps spans more than three points of its grid.
@(test)
the_physics_keeps_every_band_but_the_last_whole :: proc(t:^testing.T) {
    sides:=SPECTRUM_SIDES
    for c in 0..<SPECTRUM_CASCADES-1 {
        end:=SPECTRUM_BAND*sides[c]/sides[c+1] // steps of cascade c where its band ends
        testing.expectf(t,end<SPECTRUM_CPU_MODES,"cascade %v ends at %v steps, past the %v kept",c,end,SPECTRUM_CPU_MODES)
    }
    testing.expect(t,f32(SPECTRUM_CPU)/f32(SPECTRUM_CPU_MODES-1)>3)
}

@(test)
the_field_repeats_after_its_repeat_time_and_comes_from_its_seed :: proc(t:^testing.T) {
    s:=sea_spectrum()
    a,ok:=grid_of(t,&s,12.5)
    if !ok {return}
    defer spectrum_grid_free(&a,context.allocator)
    b,ok2:=grid_of(t,&s,12.5+f64(s.repeat)*3)
    if !ok2 {return}
    defer spectrum_grid_free(&b,context.allocator)
    worst:f32
    for v,i in a.fields {worst=max(worst,abs(v-b.fields[i]))}
    testing.expectf(t,worst<1e-3*s.sigma,"the field after 3 repeats differs by %v",worst)
    other:=s
    other.seed+=1
    testing.expect(t,spectrum_mode(&s,1,4,9).h0!=spectrum_mode(&other,1,4,9).h0)
    testing.expect_value(t,spectrum_mode(&s,1,4,9),spectrum_mode(&s,1,4,9))
}

@(test)
the_spectrum_follows_phillips_with_its_cutoff :: proc(t:^testing.T) {
    s:=sea_spectrum()
    // Across the wind |k^.w^| is 0 ([T] 40).
    across:=[2]f32{-s.wind.y,s.wind.x}
    across/=cmath.sqrt(across.x*across.x+across.y*across.y)
    testing.expect_value(t,spectrum_power(&s,1,across*0.5),f32(0))
    // Along it, the formula, of the patch of the first cascade.
    k:=[2]f32{0.05,0}
    v:=cmath.sqrt(s.wind.x*s.wind.x+s.wind.y*s.wind.y)
    big:=v*v/SPECTRUM_GRAVITY
    along:=s.wind.x/v
    want:=s.amplitude*cmath.exp(-1/(0.05*0.05*big*big))/cmath.pow(f32(0.05),4)*along*along*cmath.exp(-0.05*0.05*s.cutoff*s.cutoff)
    got:=spectrum_power(&s,0,k)
    testing.expectf(t,abs(got-want)<=1e-5*want,"got %v, want %v",got,want)
    // A finer cascade stands for more area of k per mode: (L0 / Lc)^2.
    sides:=SPECTRUM_SIDES
    k3:=[2]f32{40,0}
    testing.expect(t,spectrum_keeps(3,40))
    ratio:=spectrum_power(&s,3,k3)/(s.amplitude*cmath.exp(-1/(40*40*big*big))/cmath.pow(f32(40),4)*along*along*cmath.exp(-40*40*s.cutoff*s.cutoff))
    area:=sides[0]/sides[3]
    testing.expectf(t,abs(ratio-area*area)<=1e-3*area*area,"ratio %v",ratio)
    // [T] 32 and 33 reduce to [T] 31.
    testing.expect_value(t,spectrum_frequency(&s,2),cmath.sqrt(SPECTRUM_GRAVITY*2))
}

@(test)
the_height_over_a_place_is_that_of_the_water_displaced_onto_it :: proc(t:^testing.T) {
    s:=sea_spectrum(0.6)
    g,ok:=grid_of(t,&s,4)
    if !ok {return}
    defer spectrum_grid_free(&g,context.allocator)
    for rest in ([?][2]f64{{0.3,-2.1},{51.7,9.25},{-301.5,1024.75},{1e5,-3e4}}) {
        offset,_,j:=spectrum_point(&g,&s,rest.x,rest.y)
        if !(j[0,0]*j[1,1]-j[0,1]*j[1,0]>0.2) {continue}
        to:=[2]f64{rest.x+f64(offset.x),rest.y+f64(offset.z)}
        height,normal:=spectrum_surface(&g,&s,to.x,to.y)
        testing.expectf(t,abs(height-offset.y)<=1e-3*max(s.sigma,1e-3),"at %v: height %v, want %v",rest,height,offset.y)
        testing.expect(t,normal.y>0)
    }
}

@(test)
without_choppiness_the_jacobian_is_one_and_with_much_the_surface_folds :: proc(t:^testing.T) {
    flat:=sea_spectrum(0)
    g,ok:=grid_of(t,&flat,9)
    if !ok {return}
    defer spectrum_grid_free(&g,context.allocator)
    _,_,j:=spectrum_point(&g,&flat,13,-7)
    testing.expect_value(t,j,matrix[2,2]f32{1,0,0,1})
    steep:=sea_spectrum(6,4e-7)
    h,made:=grid_of(t,&steep,9)
    if !made {return}
    defer spectrum_grid_free(&h,context.allocator)
    lowest:=f32(1)
    for z in 0..<64 {
        for x in 0..<64 {
            _,_,j:=spectrum_point(&h,&steep,f64(x)*3.1,f64(z)*2.7)
            lowest=min(lowest,j[0,0]*j[1,1]-j[0,1]*j[1,0])
        }
    }
    testing.expectf(t,lowest<0,"the lowest Jacobian is %v",lowest)
}

@(test)
a_sea_of_the_model_fourier_floats_what_is_on_it :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    sea:=fluid_create(&w,{shape=.Plane,density=1025,waves={model=.Fourier,spectrum=sea_spectrum(0.5)}})
    if !testing.expect(t,sea!={}) {return}
    testing.expect(t,w.spectra!=nil && w.spectra[0].key!=0)
    reach:=spectrum_reach(&w.fluids[0].waves.spectrum)
    // No body near and nothing asks: the grids wait. A query takes them to the time of the world.
    test_steps(&w,10)
    testing.expect(t,w.spectra[0].time!=w.time)
    height,normal,ok:=fluid_surface(&w,sea,3,4)
    testing.expect(t,ok && abs(height)<=reach && normal.y>0)
    testing.expect_value(t,w.spectra[0].time,w.time)
    // A box lighter than water dropped on it floats by the surface, which follows the time of the world.
    desc:=BODY_DESC_DEFAULT
    desc.position={0,2,0}
    raft:=body_create(&w,desc)
    shape:=SHAPE_DESC_DEFAULT
    shape.geometry=Box{{0.5,0.25,0.5}}
    shape.density=400
    shape_create(&w,raft,shape)
    test_steps(&w,600)
    testing.expect_value(t,w.spectra[0].time,w.time)
    at:=body_center(&w,raft)
    surface,_,_:=fluid_surface(&w,sea,at.x,at.z)
    testing.expectf(t,abs(at.y-surface)<0.5,"the box is at %v, the surface under it at %v",at,surface)
}

// What a query answers does not hang on what asked before: a world asked every step and one asked only at
// the end give the same surface to the bit, as replicas that replay a step must.
@(test)
the_surface_of_a_sea_does_not_hang_on_what_asked_it_before :: proc(t:^testing.T) {
    worlds:[2]World
    seas:[2]Fluid_Handle
    for &w,i in worlds {
        testing.expect(t,test_world(&w))
        seas[i]=fluid_create(&w,{shape=.Plane,density=1025,waves={model=.Fourier,spectrum=sea_spectrum(0.8)}})
    }
    defer for &w in worlds {world_destroy(&w)}
    if !testing.expect(t,seas[0]!={} && seas[1]!={}) {return}
    for _ in 0..<150 {
        world_step(&worlds[0],1.0/60)
        world_step(&worlds[1],1.0/60)
        fluid_surface(&worlds[0],seas[0],5,-3)
    }
    for z in 0..<4 {
        for x in 0..<4 {
            a,na,_:=fluid_surface(&worlds[0],seas[0],f32(x)*7.3,f32(z)*5.1)
            b,nb,_:=fluid_surface(&worlds[1],seas[1],f32(x)*7.3,f32(z)*5.1)
            testing.expectf(t,a==b && na==nb,"at %v, %v: %v and %v",x,z,a,b)
        }
    }
}

// The surface the physics feels against the one drawn: the grids of the physics (the long modes of each
// cascade, sampled bilinearly, displaced and inverted) against every mode the GPU draws summed exactly and
// inverted, at places between the points of the grids. The GPU test of the water holds the drawn surface to
// that sum; .agents/skills/mirai-world/references/oceanography.md has the error of the grids.
@(test)
the_physics_feels_the_surface_that_is_drawn :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    sea:=fluid_create(&w,{shape=.Plane,density=1025,waves={model=.Fourier,spectrum=sea_spectrum(0.8)}})
    if !testing.expect(t,sea!={}) {return}
    test_steps(&w,7)
    s:=w.fluids[0].waves.spectrum
    drawn:[dynamic]Spectrum_Mode
    defer delete(drawn)
    for c in 0..<SPECTRUM_CASCADES {
        for m in -SPECTRUM_SIZE/2+1..<SPECTRUM_SIZE/2 {
            for n in -SPECTRUM_SIZE/2+1..<SPECTRUM_SIZE/2 {
                mode:=spectrum_mode(&s,c,n,m)
                if mode.h0!={} || mode.h0_minus!={} {append(&drawn,mode)}
            }
        }
    }
    now:=make([]Spectrum_Now,len(drawn))
    defer delete(now)
    POINTS :: 64
    miss,square,worst:f64
    for i in 0..<POINTS {
        x,z:=f32(i%8)*13.37+0.41,f32(i/8)*11.13+0.77
        felt,_,_:=fluid_surface(&w,sea,x,z)
        want,_:=spectrum_surface_at(drawn[:],now,&s,w.time,f64(x),f64(z))
        miss+=f64(felt-want)*f64(felt-want)
        square+=f64(want)*f64(want)
        worst=max(worst,abs(f64(felt-want)))
    }
    rms:=cmath.sqrt(square/POINTS)
    testing.expectf(t,cmath.sqrt(miss/POINTS)<0.12*rms && worst<0.4*rms,"felt against drawn: %v rms, %v at worst, of %v m",cmath.sqrt(miss/POINTS),worst,rms)
}

// A fluid measures the spread of its modes when made and when they change, and keeps it while a change
// leaves them as they were; sigma is sqrt(A) times it, and what a description says of either is not read.
@(test)
a_sea_measures_its_spread_only_when_its_modes_change :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    s:=sea_spectrum(0.8)
    s.sigma,s.spread=999,999
    desc:=Fluid_Desc{shape=.Plane,density=1025,waves={model=.Fourier,spectrum=s}}
    sea:=fluid_create(&w,desc)
    if !testing.expect(t,sea!={}) {return}
    measured:=spectrum_measure(&s)
    got:=w.fluids[0].waves.spectrum
    testing.expectf(t,abs(got.sigma-measured)<=1e-5*measured,"sigma %v, measured %v",got.sigma,measured)
    w.fluids[0].waves.spectrum.spread=123 // not what measuring gives: kept only if not measured again
    desc.density=1000
    testing.expect(t,fluid_set(&w,sea,desc))
    testing.expect_value(t,w.fluids[0].waves.spectrum.spread,f32(123))
    testing.expect_value(t,w.fluids[0].waves.spectrum.sigma,spectrum_gain(&s)*123)
    desc.waves.spectrum.wind*=1.5
    testing.expect(t,fluid_set(&w,sea,desc))
    testing.expect(t,w.fluids[0].waves.spectrum.spread!=123)
}

// A storm rising: A and lambda change while the modes stay as they were made, so the sea grows as the square
// root of A at once, with no mode made or measured again; the wind shapes the modes, which are made again.
@(test)
a_storm_rises_without_making_the_sea_again :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    desc:=Fluid_Desc{shape=.Plane,density=1025,waves={model=.Fourier,spectrum=sea_spectrum(0)}}
    sea:=fluid_create(&w,desc)
    if !testing.expect(t,sea!={}) {return}
    test_steps(&w,3)
    calm,_,_:=fluid_surface(&w,sea,3,4)
    key,spread,sigma:=w.spectra[0].key,w.fluids[0].waves.spectrum.spread,w.fluids[0].waves.spectrum.sigma
    w.fluids[0].waves.spectrum.spread=123 // measured again only if the modes change
    desc.waves.spectrum.amplitude*=9
    desc.waves.spectrum.choppiness=1.5
    testing.expect(t,fluid_set(&w,sea,desc))
    testing.expect_value(t,w.spectra[0].key,key)
    testing.expect_value(t,w.fluids[0].waves.spectrum.spread,f32(123))
    w.fluids[0].waves.spectrum.spread=spread
    desc.waves.spectrum.choppiness=0
    testing.expect(t,fluid_set(&w,sea,desc))
    testing.expectf(t,abs(w.fluids[0].waves.spectrum.sigma-3*sigma)<=1e-5*sigma,"sigma %v, was %v",w.fluids[0].waves.spectrum.sigma,sigma)
    storm,_,_:=fluid_surface(&w,sea,3,4)
    testing.expectf(t,abs(storm-3*calm)<=1e-5*abs(storm)+1e-6,"nine times A: %v, was %v",storm,calm)
    desc.waves.spectrum.wind*=1.5
    testing.expect(t,fluid_set(&w,sea,desc))
    testing.expect(t,w.spectra[0].key!=key && w.fluids[0].waves.spectrum.spread!=spread)
}

// The fold of the spectral sea: where its map folds (the Jacobian under 0) and where that water is, as the
// grids give them; a world without a plane of the model Fourier has none.
@(test)
the_fold_of_a_spectral_sea_is_found_where_it_folds :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    _,none:=fluid_fold(&w,0,0)
    testing.expect(t,!none)
    s:=sea_spectrum(2,4e-7)
    sea:=fluid_create(&w,{shape=.Plane,position={0,-1,0},density=1025,user_data=77,waves={model=.Fourier,spectrum=s}})
    if !testing.expect(t,sea!={}) {return}
    test_steps(&w,2)
    folds:=0
    for z in 0..<32 {
        for x in 0..<32 {
            px,pz:=f32(x)*3.1,f32(z)*2.7
            fold,ok:=fluid_fold(&w,px,pz)
            if !testing.expect(t,ok) {return}
            offset,_,m:=spectrum_point(&w.spectra[0],&w.fluids[0].waves.spectrum,f64(px),f64(pz))
            least,across:=fold_least(m)
            testing.expect_value(t,fold,Fluid_Fold{m[0,0]*m[1,1]-m[0,1]*m[1,0],least,across,Vec3{px,-1,pz}+offset,s.wind,77})
            // J- and e- are an eigenpair of the matrix, and J- is under 0 wherever J is ([T] 46-47: J < 0 is
            // J- < 0 < J+; past it both may be).
            got:=m*across
            testing.expectf(t,abs(got.x-least*across.x)+abs(got.y-least*across.y)<=1e-4*(1+abs(least)),"m e- %v, J- e- %v",got,least*across)
            testing.expect(t,!(fold.j<0) || least<0)
            if fold.j<0 {folds+=1}
        }
    }
    testing.expectf(t,folds>0,"no place of a steep sea folds")
    // A place that is not finite has no fold, and reads no grid.
    for place in ([3][2]f32{{cmath.nan_f32(),0},{0,cmath.inf_f32(1)},{cmath.inf_f32(-1),cmath.nan_f32()}}) {
        _,found:=fluid_fold(&w,place.x,place.y)
        testing.expectf(t,!found,"a fold at %v",place)
    }
}

// The displacement sharpens the crests, as Gerstner's waves and the text of [T] 4.6: where the map folds
// most (the Jacobian under 0.4) the water stands well over its mean; the sign of [T] 44 as printed (a negative
// lambda) folds it in the troughs.
@(test)
the_water_folds_on_its_crests :: proc(t:^testing.T) {
    for choppiness in ([?]f32{2,-2}) {
        s:=sea_spectrum(choppiness,4e-7)
        g,ok:=grid_of(t,&s,9)
        if !ok {return}
        defer spectrum_grid_free(&g,context.allocator)
        folded,count:f64
        for z in 0..<96 {
            for x in 0..<96 {
                offset,_,m:=spectrum_point(&g,&s,f64(x)*1.7,f64(z)*1.3)
                if m[0,0]*m[1,1]-m[0,1]*m[1,0]<0.4 {folded+=f64(offset.y);count+=1}
            }
        }
        testing.expectf(t,count>0,"lambda %v: nothing folds",choppiness)
        mean:=folded/max(count,1)
        testing.expectf(t,(mean>0)==(choppiness>0) && abs(mean)>0.4*f64(s.sigma),"lambda %v: the water that folds stands at %v, sigma %v",choppiness,mean,s.sigma)
    }
}

// A spectrum whose modes would not stay finite, or whose quickest phase would not hold in f32, is refused.
@(test)
a_spectrum_that_overflows_is_refused :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    testing.expect(t,spectrum_valid(sea_spectrum(0.8)))
    hostile:=[]Fluid_Spectrum{sea_spectrum(0.8),sea_spectrum(0.8),sea_spectrum(0.8),sea_spectrum(0.8),sea_spectrum(0.8)}
    hostile[0].tension=1e20
    hostile[1].amplitude=1e35
    hostile[2].repeat=1e5
    hostile[3].choppiness=1e30
    hostile[4].sigma=-1 // measured, not read: still usable
    for s,i in hostile {
        made:=fluid_create(&w,{shape=.Plane,density=1025,waves={model=.Fourier,spectrum=s}})
        testing.expectf(t,(made!={})==(i==4),"spectrum %d is made: %v",i,made!={})
    }
}

// Summing the kept modes at a place gives what the grids give where they hold the field exactly (at the
// points of a cascade, without displacement, the others left out), and at any time.
@(test)
the_surface_summed_at_a_place_is_that_of_the_grids :: proc(t:^testing.T) {
    s:=sea_spectrum(0)
    all:[dynamic]Spectrum_Mode
    defer delete(all)
    if !testing.expect(t,spectrum_modes_kept(&s,&all)) {return}
    now:=make([]Spectrum_Now,len(all))
    defer delete(now)
    g:Spectrum_Grid
    if !testing.expect(t,spectrum_grid_make(&g,context.allocator)) {return}
    defer spectrum_grid_free(&g,context.allocator)
    sides:=SPECTRUM_SIDES
    for c in 0..<SPECTRUM_CASCADES {
        spectrum_grid_modes(&g,&s)
        for &mode,i in g.modes {if i/SPECTRUM_GRID!=c {mode.h0,mode.h0_minus={},{}}}
        spectrum_grid_evaluate(&g,&s,37)
        modes:[dynamic]Spectrum_Mode
        defer delete(modes)
        for mode in all {if spectrum_keeps(c,cmath.sqrt(mode.k.x*mode.k.x+mode.k.y*mode.k.y)) {append(&modes,mode)}}
        for a in ([?]int{0,5,77}) {
            x,z:=f64(a)*f64(sides[c])/SPECTRUM_CPU,f64(3*a+1)*f64(sides[c])/SPECTRUM_CPU
            want,_:=spectrum_surface(&g,&s,x,z)
            got,_:=spectrum_surface_at(modes[:],now,&s,37,x,z)
            testing.expectf(t,abs(got-want)<1e-4,"cascade %v at (%v, %v): summed %v, grid %v",c,x,z,got,want)
        }
    }
    first,_:=spectrum_surface_at(all[:],now,&s,37,0,0)
    later,_:=spectrum_surface_at(all[:],now,&s,38,0,0)
    testing.expect(t,abs(later-first)>1e-3)
}

// JONSWAP of [H] 2.4.1 under a wind over a fetch ([H] 2.4.3-2.4.5), as a frequency spectrum: E(w) in m^2 s.
@(private="file")
jonswap_of :: proc(speed,fetch,omega:f64) -> f64 {
    g:=f64(SPECTRUM_GRAVITY)
    x:=g*fetch/(speed*speed)
    alpha:=0.076*cmath.pow(x,-0.22)
    peak:=2*cmath.PI*3.5*(g/speed)*cmath.pow(x,-0.33)
    width:=omega<=peak?0.07:0.09
    r:=cmath.exp(-(omega-peak)*(omega-peak)/(2*width*width*peak*peak))
    return alpha*g*g*cmath.pow(omega,-5)*cmath.exp(-1.25*cmath.pow(peak/omega,4))*cmath.pow(3.3,r)
}

@(private="file")
wind_sea :: proc(kind:Wave_Spectrum,spreading:Wave_Spreading,depth:f32=0) -> Fluid_Spectrum {
    return {kind=kind,wind={15,0},amplitude=1,align=2,depth=depth,repeat=1000,seed=3,fetch=1e5,peak_enhancement=3.3,spreading=spreading}
}

// The modes of a sea of JONSWAP hold the energy of its frequency spectrum, m0 = int E(w) dw, whatever way it
// spreads: the variance of the height (spectrum_measure) is m0 within 5 % (the grid of the first cascade
// steps 0.0061 rad/m under a peak at 0.083).
@(test)
a_jonswap_sea_holds_the_energy_of_its_spectrum :: proc(t:^testing.T) {
    m0:f64
    for i in 0..<200000 {
        omega:=0.05+(f64(i)+0.5)*0.0005
        m0+=jonswap_of(15,1e5,omega)*0.0005
    }
    for spreading in Wave_Spreading {
        s:=wind_sea(.JONSWAP,spreading)
        testing.expectf(t,spectrum_valid(s),"%v: a valid spectrum",spreading)
        sigma:=f64(spectrum_measure(&s))
        testing.expectf(t,abs(sigma*sigma/m0-1)<0.05,"%v: the modes hold %v m^2, the spectrum %v (Hs %v m)",spreading,sigma*sigma,m0,4*cmath.sqrt(m0))
    }
}

// A distant sea adds its energy to that of the sea of the wind of the plane: the variance holds m0 of each,
// the distant one by its share, within 5 %.
@(test)
a_distant_sea_adds_its_energy :: proc(t:^testing.T) {
    m0,distant:f64
    for i in 0..<200000 {
        omega:=0.05+(f64(i)+0.5)*0.0005
        m0+=jonswap_of(15,1e5,omega)*0.0005
        distant+=jonswap_of(12,2e5,omega)*0.0005
    }
    s:=wind_sea(.JONSWAP,.Mitsuyasu)
    s.distant={wind={0,12},fetch=2e5,share=0.5,swell=0.8}
    testing.expect(t,spectrum_valid(s),"a valid spectrum")
    sigma:=f64(spectrum_measure(&s))
    want:=m0+0.5*distant
    testing.expectf(t,abs(sigma*sigma/want-1)<0.05,"the modes hold %v m^2, the two seas %v",sigma*sigma,want)
    no_fetch:=s;no_fetch.distant.fetch=0
    testing.expect(t,!spectrum_valid(no_fetch),"a distant sea without fetch is refused")
}

// Each spreading of a sea of the wind is of integral 1 over the circle, at frequencies around the peak, alone,
// blended with Cos2 and with a swell.
@(test)
the_spreadings_of_a_wind_sea_keep_its_energy :: proc(t:^testing.T) {
    for spreading in Wave_Spreading do for blend in ([?]f32{0,0.4}) do for swell in ([?]f32{0,0.5,1}) {
        s:=wind_sea(.JONSWAP,spreading)
        s.spread_blend=blend
        for ratio in ([?]f64{0.3,0.6,1,1.5,3}) {
            sum:f64
            N::4000
            for i in 0..<N {sum+=spectrum_spreading(&s,-cmath.PI+(f64(i)+0.5)*2*cmath.PI/N,ratio,ratio*ratio,0.8,15,swell)*2*cmath.PI/N}
            testing.expectf(t,abs(sum-1)<2e-3,"%v blend %v swell %v at %v of the peak: the spreading adds up to %v",spreading,blend,swell,ratio,sum)
        }
    }
}

// The spreadings of the papers at points they print: Mitsuyasu's s_m = 11.5 (w_p U / g)^-2.5 at the peak;
// Hasselmann's 6.97 at f_m and 9.77 (f / f_m)^mu past 1.05 f_m; Donelan's beta 2.61 at 0.95 of the peak (2.44 /
// 0.95^1.3 there; eq. 8.4) and 1.24 under 0.56. And the swell of Horvath elongates the long waves more than
// the short.
@(test)
the_spreadings_are_those_of_their_papers :: proc(t:^testing.T) {
    g:=f64(SPECTRUM_GRAVITY)
    cos2s :: proc(power:f64) -> f64 {
        top,_:=cmath.lgamma(power+1)
        bottom,_:=cmath.lgamma(power+0.5)
        return cmath.exp(top-bottom)/(2*cmath.sqrt(f64(cmath.PI)))
    }
    s:=wind_sea(.JONSWAP,.Mitsuyasu)
    peak,speed:=g/15*1.5,15.0 // w_p U / g = 1.5
    want:=cos2s(11.5*cmath.pow(1.5,-2.5))
    testing.expectf(t,abs(spectrum_spreading(&s,0,1,1,peak,speed,0)/want-1)<1e-9,"Mitsuyasu at the peak: %v, %v",spectrum_spreading(&s,0,1,1,peak,speed,0),want)
    s.spreading=.Hasselmann
    testing.expectf(t,abs(spectrum_spreading(&s,0,1,1,peak,speed,0)/cos2s(6.97)-1)<1e-9,"Hasselmann at the peak")
    mu:=-2.33-1.45*(1.5-1.17)
    testing.expectf(t,abs(spectrum_spreading(&s,0,2,4,peak,speed,0)/cos2s(9.77*cmath.pow(2,mu))-1)<1e-9,"Hasselmann at twice the peak")
    s.spreading=.Donelan_Banner
    at :: proc(beta:f64) -> f64 {return beta/(2*cmath.tanh(beta*cmath.PI))}
    testing.expectf(t,abs(spectrum_spreading(&s,0,0.9499,0.9499*0.9499,peak,speed,0)/at(2.44*cmath.pow(0.9499/0.95,1.3))-1)<2e-3,"Donelan at 0.95 (2.44 / 0.95^1.3 is 2.608)")
    testing.expectf(t,abs(spectrum_spreading(&s,0,0.4,0.16,peak,speed,0)/at(1.24)-1)<1e-9,"Donelan under 0.56")
    s.spreading=.Mitsuyasu
    long:=spectrum_spreading(&s,0,0.7,0.49,peak,speed,1)/spectrum_spreading(&s,0,0.7,0.49,peak,speed,0)
    short:=spectrum_spreading(&s,0,2,4,peak,speed,1)/spectrum_spreading(&s,0,2,4,peak,speed,0)
    testing.expectf(t,long>short && short>1,"the swell narrows the long waves (%v) more than the short (%v)",long,short)
}

// TMA ([B] 10) is JONSWAP in deep water, and holds less in shallow water, where phi_K ([B] 7) goes to
// w_H^2 / 2 ([B] 9).
@(test)
a_tma_sea_is_jonswap_in_deep_water_and_less_in_shallow :: proc(t:^testing.T) {
    deep:=wind_sea(.JONSWAP,.Cos2,2000)
    tma:=wind_sea(.TMA,.Cos2,2000)
    shallow:=wind_sea(.TMA,.Cos2,5)
    a,b,c:=spectrum_measure(&deep),spectrum_measure(&tma),spectrum_measure(&shallow)
    testing.expectf(t,abs(b/a-1)<1e-3,"2000 m: TMA %v m, JONSWAP %v m",b,a)
    testing.expectf(t,c<0.8*b,"5 m: TMA %v m, not under what it holds in deep water (%v m)",c,b)
    // phi_K by itself, against [B] 7 found another way: k of w by bisection on the dispersion of 5 m and dk/dw
    // by central differences. Modes of the second cascade around w_H = 1.
    g:=f64(SPECTRUM_GRAVITY)
    k_of :: proc(omega,depth,g:f64) -> f64 {
        low,high:f64=1e-9,1e4
        for _ in 0..<200 {
            middle:=0.5*(low+high)
            if g*middle*cmath.tanh(middle*depth)<omega*omega {low=middle} else {high=middle}
        }
        return 0.5*(low+high)
    }
    jonswap5:=wind_sea(.JONSWAP,.Cos2,5)
    for k in ([?]f32{0.24,0.4,0.8}) {
        mode:=[2]f32{k,0}
        ratio:=f64(spectrum_power(&shallow,1,mode))/f64(spectrum_power(&jonswap5,1,mode))
        omega:=cmath.sqrt(g*f64(k)*cmath.tanh(f64(k)*5))
        e:=omega*1e-5
        kh:=k_of(omega,5,g)
        slope:=(k_of(omega+e,5,g)-k_of(omega-e,5,g))/(2*e)
        want:=(slope/(kh*kh*kh))/(2*g*g*cmath.pow(omega,-5))
        testing.expectf(t,abs(ratio/want-1)<1e-3,"w_H %v: phi_K %v, [B] 7 %v",omega*cmath.sqrt(5/g),ratio,want)
    }
}

// TMA of 1987 takes alpha of kappa = k_m U^2 / g (Bouws et al. 1987 table 3): 0.86e-2 at kappa = 10^0.090,
// with k_m of the peak in the depth.
@(test)
a_tma_of_1987_takes_alpha_of_the_peak_in_the_depth :: proc(t:^testing.T) {
    g:=f64(SPECTRUM_GRAVITY)
    old,new:=wind_sea(.TMA,.Cos2,10),wind_sea(.TMA_1987,.Cos2,10)
    x:=g*1e5/(15*15)
    peak:=2*cmath.PI*3.5*(g/15)*cmath.pow(x,-0.33)
    k_of :: proc(omega,depth,g:f64) -> f64 {
        low,high:f64=1e-9,1e4
        for _ in 0..<200 {
            middle:=0.5*(low+high)
            if g*middle*cmath.tanh(middle*depth)<omega*omega {low=middle} else {high=middle}
        }
        return 0.5*(low+high)
    }
    kappa:=k_of(peak,10,g)*15*15/g
    want:=0.86e-2*cmath.pow(kappa/cmath.pow(10,0.090),0.49)/(0.076*cmath.pow(x,-0.22))
    mode:=[2]f32{0.3,0}
    ratio:=f64(spectrum_power(&new,1,mode))/f64(spectrum_power(&old,1,mode))
    testing.expectf(t,abs(ratio/want-1)<1e-4,"alpha of 1987 over that of [H]: %v, want %v (kappa %v)",ratio,want,kappa)
}

// [H]'s laws hold to the fetches of its data: past x~ = 1.9e4 its peak would fall under that of the sea fully
// developed (Pierson-Moskowitz, (4 beta / 5)^(1/4) g / U_19.5), so a longer fetch raises the sea of that one.
// And Hasselmann et al. 1980's mu, fitted for U >= c_m, is that of U = c_m under it.
@(test)
a_sea_of_the_wind_holds_to_the_fetches_of_its_data :: proc(t:^testing.T) {
    g:=f64(SPECTRUM_GRAVITY)
    developed:=spectrum_developed()
    testing.expectf(t,abs(developed-1.878e4)<20,"the fetch of the sea fully developed: %v",developed)
    peak:=2*cmath.PI*3.5*cmath.pow(developed,-0.33)
    testing.expectf(t,abs(peak-cmath.pow(0.8*0.74,0.25)/1.026)<1e-9,"there [H]'s peak is that of Pierson-Moskowitz: %v",peak)
    held,far:=wind_sea(.JONSWAP,.Cos2),wind_sea(.JONSWAP,.Cos2)
    held.fetch=f32(developed*15*15/g)
    far.fetch=1e7
    for mode in ([?][2]f32{{0.01,0},{0.03,0},{0.1,0}}) {
        a,b:=spectrum_power(&held,0,mode),spectrum_power(&far,0,mode)
        testing.expectf(t,abs(b/a-1)<1e-4,"at %v a fetch of 10^4 km holds %v, the sea fully developed %v",mode,b,a)
    }
    s:=wind_sea(.JONSWAP,.Hasselmann)
    slow:=g/15*0.8 // U / c_m = 0.8
    at_one:=spectrum_spreading(&s,0,2,4,g/15,15,0)
    testing.expectf(t,abs(spectrum_spreading(&s,0,2,4,slow,15,0)/at_one-1)<1e-12,"Hasselmann under U = c_m takes mu of U = c_m")
}

// The sea of Pierson-Moskowitz (Horvath 2015 eq. 18) holds m0 = alpha g^2 / (4 beta w_0^4) within 5 %, whatever
// way it spreads, and is the same for every fetch.
@(test)
a_pierson_moskowitz_sea_holds_its_energy :: proc(t:^testing.T) {
    g:=f64(SPECTRUM_GRAVITY)
    w0:=g/(1.026*8)
    m0:=8.1e-3*g*g/(4*0.74*w0*w0*w0*w0)
    for spreading in ([?]Wave_Spreading{.Cos2,.Donelan_Banner}) {
        s:=wind_sea(.Pierson_Moskowitz,spreading)
        s.wind={8,0}
        testing.expect(t,spectrum_valid(s))
        sigma:=f64(spectrum_measure(&s))
        testing.expectf(t,abs(sigma*sigma/m0-1)<0.05,"%v: the modes hold %v m^2, the spectrum %v",spreading,sigma*sigma,m0)
        other:=s;other.fetch=10
        testing.expect(t,spectrum_power(&s,0,{0.1,0.02})==spectrum_power(&other,0,{0.1,0.02}),"no fetch")
    }
}

// Banner 1990 eq. 2.9b is of k / k_p: in shallow water, where k / k_p is not (w / w_p)^2, the spreading past 1.6
// of the peak takes the wavenumbers in the depth.
@(test)
banner_spreads_by_the_wavenumbers_in_the_depth :: proc(t:^testing.T) {
    s:=wind_sea(.TMA,.Donelan_Banner,3)
    b :: proc(x:f64) -> f64 {
        beta:=cmath.pow(10,-0.4+0.8393*cmath.exp(-0.567*cmath.ln(x)))
        return beta/(2*cmath.tanh(beta*cmath.PI))
    }
    testing.expectf(t,abs(spectrum_spreading(&s,0,2,5,0.5,15,0)/b(5)-1)<1e-9,"of k / k_p")
    testing.expect(t,abs(spectrum_spreading(&s,0,2,5,0.5,15,0)/b(4)-1)>1e-3,"not of (w / w_p)^2")
    peak:=0.9
    k_p:=spectrum_peak_number(&s,peak)
    testing.expectf(t,abs(f64(SPECTRUM_GRAVITY)*k_p*cmath.tanh(3*k_p)-peak*peak)<1e-9,"k_p of the dispersion in 3 m: %v",k_p)
}

// A sea of the wind that would overflow, or that has no fetch, is refused.
@(test)
a_wind_sea_out_of_range_is_refused :: proc(t:^testing.T) {
    s:=wind_sea(.JONSWAP,.Cos2)
    testing.expect(t,spectrum_valid(s))
    no_fetch:=s;no_fetch.fetch=0
    flat:=s;flat.peak_enhancement=0.5
    loud:=s;loud.amplitude=1e12
    for bad in ([?]Fluid_Spectrum{no_fetch,flat,loud}) {testing.expect(t,!spectrum_valid(bad))}
}

// Whether the spreading of a spectrum, with its swell, is made of integral 1 by an integral: of a swell over a
// base that is not a cos-2s alone (spectrum_spreading).
@(private="file")
spectrum_swell_integrated :: proc "contextless" (s:^Fluid_Spectrum) -> bool {
    if s.kind==.Phillips || (s.spread_blend<=0 && (s.spreading==.Mitsuyasu || s.spreading==.Hasselmann)) {return false}
    return s.swell>0 || (s.distant.share>0 && s.distant.swell>0)
}

// The integrals of a spreading with a swell, shared by the modes of one |k| (Spectrum_Sums), give the modes each
// mode's own integral gives, for both seas and every cascade; and TMA's peak wavenumber, found until Newton
// stops moving, is that of the dispersion.
@(test)
the_shared_sums_of_a_swell_give_the_same_modes :: proc(t:^testing.T) {
    s:=wind_sea(.TMA,.Donelan_Banner,15)
    s.swell,s.spread_blend=0.6,0.3
    s.distant={wind={0,10},fetch=2e5,share=0.5,swell=1}
    testing.expect(t,spectrum_swell_integrated(&s))
    sums,_:=spectrum_sums_make(&s,context.allocator)
    defer spectrum_sums_free(&sums,context.allocator)
    testing.expect(t,len(sums.rings)>0)
    worst:f64
    for c in 0..<SPECTRUM_CASCADES {
        for m in -40..<40 {
            for n in -40..<40 {
                shared:=spectrum_mode(&s,c,n,m,&sums)
                own:=spectrum_mode(&s,c,n,m)
                for v in ([?][2][2]f32{{shared.h0,own.h0},{shared.h0_minus,own.h0_minus}}) {
                    size:=max(abs(f64(v[1].x))+abs(f64(v[1].y)),1e-30)
                    worst=max(worst,(abs(f64(v[0].x-v[1].x))+abs(f64(v[0].y-v[1].y)))/size)
                }
            }
        }
    }
    testing.expectf(t,worst<1e-5,"the modes differ by %v of their size",worst)
    closed:=wind_sea(.JONSWAP,.Mitsuyasu)
    closed.swell=1
    testing.expect(t,!spectrum_swell_integrated(&closed),"a cos-2s alone adds its powers: no integral")
}

// The sea of Donelan et al. 1985: its modes hold m0 of their eq. 5.1 within 5 % (the step of the grid), and that m0
// is their eq. 5.7, 0.00274 (U / c_p)^-3.3 U^4 / g^2, within the 4 % they fitted sigma (5.4) to (5.1 % at U / c_p
// = 1.4, as written); U / c_p is 11.6 x~^-0.23 (5.5), held to 0.83 (fully developed) past their fetches.
@(test)
a_donelan_sea_holds_the_variance_of_its_paper :: proc(t:^testing.T) {
    g:=f64(SPECTRUM_GRAVITY)
    for fetch in ([?]f32{2e4,1e5,3e5}) {
        s:=wind_sea(.Donelan,.Cos2)
        s.wind,s.fetch={10,0},fetch
        testing.expect(t,spectrum_valid(s))
        driven:=11.6*cmath.pow(g*f64(fetch)/100,-0.23)
        peak:=driven*g/10
        alpha,gamma,width:=0.006*cmath.pow(driven,0.55),driven<1?1.7:1.7+6.0*cmath.log10(driven),0.08*(1+4/(driven*driven*driven))
        m0:f64
        step:=peak/4000
        for i in 1..<200000 {
            w:=f64(i)*step
            r:=cmath.exp(-(w-peak)*(w-peak)/(2*width*width*peak*peak))
            m0+=alpha*g*g*cmath.pow(w,-4)/peak*cmath.exp(-cmath.pow(peak/w,4))*cmath.pow(gamma,r)*step
        }
        paper:=0.00274*cmath.pow(driven,-3.3)*10000/(g*g)
        sigma:=f64(spectrum_measure(&s))
        testing.expectf(t,abs(sigma*sigma/m0-1)<0.05,"fetch %v m (U / c_p %v): the modes hold %v m^2, eq. 5.1 %v",fetch,driven,sigma*sigma,m0)
        testing.expectf(t,abs(m0/paper-1)<0.055,"fetch %v m: eq. 5.1 holds %v m^2, eq. 5.7 %v",fetch,m0,paper)
    }
    far:=wind_sea(.Donelan,.Cos2)
    far.wind,far.fetch={10,0},1e7
    testing.expectf(t,abs(spectrum_donelan_driven(&far,10,1e7)-0.83)<1e-12,"held fully developed")
    testing.expectf(t,abs(spectrum_donelan_driven(&far,10,1)-5)<1e-12,"and to the young sea of its data")
}

// The rings of a spectrum (Spectrum_Ring) give every mode its own numbers give it, for every sea of the wind
// and every spreading, with and without a swell and a distant sea, across the whole grid of the GPU; a
// distant sea the rings were not made for is not kept in them.
@(test)
the_rings_of_a_spectrum_give_the_modes_of_each_mode :: proc(t:^testing.T) {
    for kind in Wave_Spectrum do for spreading in Wave_Spreading do for swell in ([?]f32{0,0.6}) do for distant in ([?]f32{0,0.5}) {
        if kind==.Phillips {continue}
        s:=wind_sea(kind,spreading,kind==.TMA || kind==.TMA_1987?12:0)
        s.swell,s.spread_blend=swell,0.25
        if distant>0 {s.distant={wind={0,9},fetch=3e5,share=distant,swell=swell}}
        sums,_:=spectrum_sums_make(&s,context.allocator)
        defer spectrum_sums_free(&sums,context.allocator)
        if !testing.expect(t,len(sums.rings)>0) {return}
        worst:f64
        for c in 0..<SPECTRUM_CASCADES {
            for m:=-SPECTRUM_SIZE/2+1;m<SPECTRUM_SIZE/2;m+=21 {
                for n:=-SPECTRUM_SIZE/2+1;n<SPECTRUM_SIZE/2;n+=17 {
                    shared,own:=spectrum_mode(&s,c,n,m,&sums),spectrum_mode(&s,c,n,m)
                    for v in ([?][2][2]f32{{shared.h0,own.h0},{shared.h0_minus,own.h0_minus}}) {
                        size:=max(abs(f64(v[1].x))+abs(f64(v[1].y)),1e-30)
                        worst=max(worst,(abs(f64(v[0].x-v[1].x))+abs(f64(v[0].y-v[1].y)))/size)
                    }
                }
            }
        }
        testing.expectf(t,worst<1e-5,"%v %v swell %v distant %v: the modes differ by %v of their size",kind,spreading,swell,distant,worst)
        if distant==0 {testing.expect(t,spectrum_ring_at(&sums,1,0,spectrum_k(0,3,4))==nil,"no ring of a distant sea it was not made for")}
    }
}

// The water's lens sums the modes the physics keeps by the tables of their lattice: every one of them is in the
// tables, and a mode off the lattice (summed by its own sine) and the tables give what the sum of the modes by
// their own sines gives.
@(test)
the_lens_sums_the_modes_by_the_tables_of_their_lattice :: proc(t:^testing.T) {
    s:=wind_sea(.JONSWAP,.Hasselmann)
    s.choppiness=0
    kept:[dynamic]Spectrum_Mode
    defer delete(kept)
    if !testing.expect(t,spectrum_modes_kept(&s,&kept)) {return}
    now:=make([]Spectrum_Now,len(kept)+1)
    defer delete(now)
    _,_=spectrum_surface_at(kept[:],now,&s,12.5,40,-70)
    tabled:=0
    for at in now[:len(kept)] {if at.inverse>0 && at.table {tabled+=1} else if at.inverse>0 {testing.fail_now(t,"a kept mode out of the tables")}}
    testing.expect(t,tabled>1000)
    off:=kept[len(kept)/2]
    off.k*=1.37 // off every lattice
    append(&kept,off)
    for place in ([?][2]f64{{0,0},{40,-70},{1234.5,-987.25}}) {
        got,_:=spectrum_surface_at(kept[:],now,&s,12.5,place.x,place.y)
        if !testing.expect(t,!now[len(kept)-1].table,"the mode off the lattice is summed by its own sine") {return}
        turn:=12.5/f64(s.repeat)
        turn-=cmath.floor(turn)
        want:f64
        for mode in kept {
            h:=spectrum_evolve(mode,turn)*spectrum_gain(&s)
            a:=f64(mode.k.x)*place.x+f64(mode.k.y)*place.y
            want+=f64(h.x)*cmath.cos(a)-f64(h.y)*cmath.sin(a)
        }
        testing.expectf(t,abs(f64(got)-want)<1e-4,"at %v: %v by the tables, %v by the sines",place,got,want)
    }
}

// A spectral sea fills a plane alone: a box (wet or dry) and a river with the model Fourier are refused, as the
// component says they make no waves; the same sea on a plane is made.
@(test)
a_spectral_sea_fills_a_plane_alone :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    waves:=Fluid_Waves{model=.Fourier,spectrum=sea_spectrum()}
    square:=[]Path_Point{{position={-2,0,-2}},{position={2,0,-2}},{position={2,0,2}},{position={-2,0,2}}}
    testing.expect(t,fluid_create(&w,{shape=.Prism,depth=2,density=0,waves=waves},square)=={},"a dry box holds no spectral sea")
    testing.expect(t,fluid_create(&w,{shape=.Prism,depth=2,density=1000,waves=waves},square)=={},"nor a wet box")
    river:=[]Path_Point{{position={0,0,0},width=4,height=1},{position={0,-1,20},width=4,height=1}}
    testing.expect(t,fluid_create(&w,{shape=.Path,density=1000,waves=waves},river)=={},"nor a river")
    testing.expect(t,fluid_create(&w,{shape=.Path,density=1000},river)!={},"the same river of still water is made")
    testing.expect(t,w.fluid_count==1 && w.spectra==nil)
    testing.expect(t,fluid_create(&w,{shape=.Plane,density=1025,waves=waves})!={},"a plane does")
}

// The spread of a sea (spectrum_measure, milliseconds) is measured when its modes are new to the world: not
// again for the amplitude alone (a storm rising), for modes it had before, or for another sea of the same modes.
@(test)
the_spread_of_a_sea_is_measured_once_for_its_modes :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    calm,other:=sea_spectrum(),sea_spectrum()
    other.seed=8
    sea:=fluid_create(&w,{shape=.Plane,density=1025,waves={model=.Fourier,spectrum=calm}})
    if !testing.expect(t,sea!={}) {return}
    testing.expect_value(t,w.stats.spectrum_measures,1)
    storm:=calm
    storm.amplitude*=4
    testing.expect(t,fluid_set(&w,sea,{shape=.Plane,density=1025,waves={model=.Fourier,spectrum=storm}}))
    testing.expect_value(t,w.stats.spectrum_measures,1)
    testing.expect(t,fluid_set(&w,sea,{shape=.Plane,density=1025,waves={model=.Fourier,spectrum=other}}))
    testing.expect_value(t,w.stats.spectrum_measures,2)
    testing.expect(t,fluid_set(&w,sea,{shape=.Plane,density=1025,waves={model=.Fourier,spectrum=calm}}))
    testing.expect_value(t,w.stats.spectrum_measures,2)
    testing.expect(t,fluid_create(&w,{shape=.Plane,position={0,-50,0},density=1025,waves={model=.Fourier,spectrum=calm}})!={})
    testing.expect_value(t,w.stats.spectrum_measures,2)
    // What was measured again is what was measured first: the same bits.
    testing.expect(t,w.fluids[0].waves.spectrum.spread==w.fluids[1].waves.spectrum.spread)
}

// The grid of a spectral sea is made with the sea: without memory for it the sea is not made and the world is
// as it was; with it, a step allocates nothing.
@(test)
a_sea_without_memory_for_its_grid_is_not_made_and_its_steps_allocate_nothing :: proc(t:^testing.T) {
    Limit :: struct {owner:runtime.Allocator,remaining,asked:int}
    limited :: proc(data:rawptr,mode:runtime.Allocator_Mode,size,alignment:int,old_memory:rawptr,old_size:int,loc:=#caller_location) -> ([]byte,runtime.Allocator_Error) {
        limit:=(^Limit)(data)
        if mode==.Alloc || mode==.Alloc_Non_Zeroed || mode==.Resize || mode==.Resize_Non_Zeroed {
            limit.asked+=1
            if limit.remaining<=0 {return nil,.Out_Of_Memory}
            limit.remaining-=1
        }
        return limit.owner.procedure(limit.owner.data,mode,size,alignment,old_memory,old_size,loc)
    }
    limit:=Limit{owner=context.allocator,remaining=max(int)}
    desc:=world_desc_default()
    desc.body_capacity,desc.shape_capacity,desc.contact_capacity,desc.joint_capacity=8,8,64,4
    desc.hull_capacity,desc.mesh_capacity,desc.heightfield_capacity,desc.event_capacity=2,2,2,16
    desc.allocator={limited,&limit}
    w:World
    if !testing.expect(t,world_init(&w,desc)) {return}
    defer world_destroy(&w)
    before:=world_hash(&w)
    s:=sea_spectrum()
    made,refused:=false,false
    for served in 0..<64 {
        limit.remaining=served
        sea:=fluid_create(&w,{shape=.Plane,density=1025,waves={model=.Fourier,spectrum=s}})
        limit.remaining=max(int)
        if sea!={} {
            made=true
            break
        }
        refused=true
        if !testing.expectf(t,w.fluid_count==0 && world_hash(&w)==before,"with %d requests served the refused sea left something",served) {return}
    }
    testing.expect(t,made && refused,"refused without memory, and made with it")
    // A box floating on it, so the steps take the grid to their time (spectrum_wanted).
    body:=BODY_DESC_DEFAULT
    body.position={0,0.5,0}
    raft:=body_create(&w,body)
    shape:=SHAPE_DESC_DEFAULT
    shape.geometry=Box{{0.5,0.25,0.5}}
    shape.density=400
    shape_create(&w,raft,shape)
    world_step(&w,1.0/60)
    limit.asked=0
    for _ in 0..<4 {world_step(&w,1.0/60)}
    testing.expectf(t,limit.asked==0,"the steps of a sea asked for memory %d times",limit.asked)
    testing.expect(t,w.spectra[0].time==w.time,"the steps took the grid to their time")
}

// The rings shared by the modes of one n^2 + m^2 take the |k| of the first mode that asks, and two modes of it
// can round |k| otherwise ((5, 0) and (3, 4)): a mode that makes its own ring makes other bits. So a sea of
// the wind without memory for its rings is not made, rather than made of other bits than a machine with it:
// whatever is served, the sea made has the modes of the sea made with all the memory it wants.
@(test)
a_sea_of_the_wind_without_memory_for_its_rings_is_not_made_of_other_bits :: proc(t:^testing.T) {
    Limit :: struct {owner:runtime.Allocator,remaining:int}
    limited :: proc(data:rawptr,mode:runtime.Allocator_Mode,size,alignment:int,old_memory:rawptr,old_size:int,loc:=#caller_location) -> ([]byte,runtime.Allocator_Error) {
        limit:=(^Limit)(data)
        if mode==.Alloc || mode==.Alloc_Non_Zeroed || mode==.Resize || mode==.Resize_Non_Zeroed {
            if limit.remaining<=0 {return nil,.Out_Of_Memory}
            limit.remaining-=1
        }
        return limit.owner.procedure(limit.owner.data,mode,size,alignment,old_memory,old_size,loc)
    }
    world :: proc(w:^World,allocator:runtime.Allocator) -> bool {
        desc:=world_desc_default()
        desc.body_capacity,desc.shape_capacity,desc.contact_capacity,desc.joint_capacity=8,8,64,4
        desc.hull_capacity,desc.mesh_capacity,desc.heightfield_capacity,desc.event_capacity=2,2,2,16
        desc.allocator=allocator
        return world_init(w,desc)
    }
    s:=wind_sea(.JONSWAP,.Mitsuyasu)
    reference:World
    if !testing.expect(t,world(&reference,context.allocator)) {return}
    defer world_destroy(&reference)
    sea:=fluid_create(&reference,{shape=.Plane,density=1025,waves={model=.Fourier,spectrum=s}})
    _,index:=fluid_read(&reference,sea)
    if !testing.expect(t,sea!={} && reference.spectra!=nil) {return}
    want:=reference.spectra[index].modes
    limit:=Limit{owner=context.allocator,remaining=max(int)}
    w:World
    if !testing.expect(t,world(&w,{limited,&limit})) {return}
    defer world_destroy(&w)
    made,refused:=false,false
    for served in 0..<64 {
        limit.remaining=served
        h:=fluid_create(&w,{shape=.Plane,density=1025,waves={model=.Fourier,spectrum=s}})
        limit.remaining=max(int)
        if h=={} {
            refused=true
            continue
        }
        made=true
        _,at:=fluid_read(&w,h)
        same:=len(w.spectra[at].modes)==len(want)
        for mode,i in w.spectra[at].modes {same&=mode==want[i]}
        testing.expectf(t,same,"with %d requests served the sea is made of the bits of the one with all its memory",served)
        break
    }
    testing.expect(t,made && refused,"refused without memory, and made with it")
}

// A world that takes the state of one with a spectral sea makes the grid of that sea before it changes: without
// memory for it the copy fails and the world is as it was; with it, the sea of the copy has its waves.
@(test)
a_copy_without_memory_for_the_grid_of_a_sea_fails_and_changes_nothing :: proc(t:^testing.T) {
    Limit :: struct {owner:runtime.Allocator,remaining:int}
    limited :: proc(data:rawptr,mode:runtime.Allocator_Mode,size,alignment:int,old_memory:rawptr,old_size:int,loc:=#caller_location) -> ([]byte,runtime.Allocator_Error) {
        limit:=(^Limit)(data)
        if mode==.Alloc || mode==.Alloc_Non_Zeroed || mode==.Resize || mode==.Resize_Non_Zeroed {
            if limit.remaining<=0 {return nil,.Out_Of_Memory}
            limit.remaining-=1
        }
        return limit.owner.procedure(limit.owner.data,mode,size,alignment,old_memory,old_size,loc)
    }
    desc:=world_desc_default()
    desc.body_capacity,desc.shape_capacity,desc.contact_capacity,desc.joint_capacity=8,8,64,4
    desc.hull_capacity,desc.mesh_capacity,desc.heightfield_capacity,desc.event_capacity=2,2,2,16
    src,dst:World
    if !testing.expect(t,world_init(&src,desc)) {return}
    defer world_destroy(&src)
    s:=sea_spectrum()
    if !testing.expect(t,fluid_create(&src,{shape=.Plane,density=1025,waves={model=.Fourier,spectrum=s}})!={}) {return}
    limit:=Limit{owner=context.allocator,remaining=max(int)}
    desc.allocator={limited,&limit}
    if !testing.expect(t,world_init(&dst,desc)) {return}
    defer world_destroy(&dst)
    before:=world_hash(&dst)
    copied,refused:=false,false
    for served in 0..<64 {
        limit.remaining=served
        _,ok:=world_state_copy(&dst,&src)
        limit.remaining=max(int)
        if ok {
            copied=true
            break
        }
        refused=true
        if !testing.expectf(t,dst.fluid_count==0 && world_hash(&dst)==before,"with %d requests served the failed copy changed the world",served) {return}
    }
    testing.expect(t,copied && refused,"refused without memory, and copied with it")
    testing.expect(t,dst.fluid_count==1 && world_hash(&dst)==world_hash(&src),"the copy is the world it took")
    testing.expect(t,dst.spectra!=nil && dst.spectra[0].key==spectrum_key(s),"the sea of the copy has its grid")
}

// Making a sea of the wind with ripples, changing a fluid to one or copying a world with one asks for all the
// memory it needs before it changes anything: refused without it, the world is as it was, hash and all.
@(test)
a_sea_with_ripples_refused_for_memory_leaves_the_world_as_it_was :: proc(t:^testing.T) {
    Limit :: struct {owner:runtime.Allocator,remaining:int}
    limited :: proc(data:rawptr,mode:runtime.Allocator_Mode,size,alignment:int,old_memory:rawptr,old_size:int,loc:=#caller_location) -> ([]byte,runtime.Allocator_Error) {
        limit:=(^Limit)(data)
        if mode==.Alloc || mode==.Alloc_Non_Zeroed || mode==.Resize || mode==.Resize_Non_Zeroed {
            if limit.remaining<=0 {return nil,.Out_Of_Memory}
            limit.remaining-=1
        }
        return limit.owner.procedure(limit.owner.data,mode,size,alignment,old_memory,old_size,loc)
    }
    desc:=world_desc_default()
    desc.body_capacity,desc.shape_capacity,desc.contact_capacity,desc.joint_capacity=8,8,64,4
    desc.hull_capacity,desc.mesh_capacity,desc.heightfield_capacity,desc.event_capacity=2,2,2,16
    sea:=Fluid_Desc{shape=.Plane,density=1025,waves={model=.Fourier,spectrum=wind_sea(.JONSWAP,.Mitsuyasu),ripple_cell=0.5,ripple_damping=0.3}}
    src:World
    if !testing.expect(t,world_init(&src,desc)) {return}
    defer world_destroy(&src)
    if !testing.expect(t,fluid_create(&src,sea)!={} && bool(src.rippled)) {return}
    key:=spectrum_key(src.fluids[0].waves.spectrum)
    limit:=Limit{owner=context.allocator,remaining=max(int)}
    desc.allocator={limited,&limit}
    Way :: enum {Create,Set,Copy}
    for way in Way {
        w:World
        if !testing.expect(t,world_init(&w,desc)) {return}
        defer world_destroy(&w)
        still:Fluid_Handle
        if way==.Set {still=fluid_create(&w,{shape=.Plane,density=1025})}
        before:=world_hash(&w)
        done,refused:=false,false
        for served in 0..<4096 {
            limit.remaining=served
            ok:bool
            switch way {
            case .Create: ok=fluid_create(&w,sea)!={}
            case .Set:    ok=fluid_set(&w,still,sea)
            case .Copy:   _,ok=world_state_copy(&w,&src)
            }
            limit.remaining=max(int)
            if ok {
                done=true
                break
            }
            refused=true
            if !testing.expectf(t,!w.rippled && world_hash(&w)==before,"%v with %d requests served: the refusal changed the world",way,served) {return}
        }
        testing.expectf(t,done && refused,"%v: refused without memory, and done with it",way)
        testing.expectf(t,bool(w.rippled) && w.spectra!=nil && w.spectra[0].key==key,"%v: the sea has its ripples and its grid",way)
        if way==.Copy {testing.expect(t,world_hash(&w)==world_hash(&src),"the copy is the world it took")}
    }
}
