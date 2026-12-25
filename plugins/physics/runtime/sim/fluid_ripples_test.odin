package mirai_physics

import "base:runtime"
import "core:testing"
import "core:time"
import cmath "core:math"
import math "mirai:std/math"

@(private="file")
rippled_sea :: proc(w:^World,cell:f32=0.5,damping:f32=0.3,follow:u64=0) -> Fluid_Handle {
    return fluid_create(w,{shape=.Plane,density=1000,waves={ripple_cell=cell,ripple_damping=damping,ripple_follow=follow}})
}

@(private="file")
floating :: proc(w:^World,half:Vec3,position:Vec3,density:f32) -> Body_Handle {
    desc:=BODY_DESC_DEFAULT
    desc.position=position
    body:=body_create(w,desc)
    shape:=SHAPE_DESC_DEFAULT
    shape.geometry=Box{half}
    shape.density=density
    shape_create(w,body,shape)
    return body
}

// A drop pushed on still water spreads as a ring and fades, and stays finite.
@(test)
a_drop_on_the_water_spreads_as_a_ring_and_fades :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    sea:=fluid_create(&w,{shape=.Plane,density=1000,waves={ripple_cell=0.5,ripple_damping=0.3}})
    world_step(&w,1.0/60)
    _,index:=fluid_read(&w,sea)
    g:=&w.fluid_ripples[index]
    if !testing.expect(t,bool(g.placed),"the grid is placed with the first step") {return}
    N::RIPPLE_CELLS
    middle:=[2]f32{(f32(g.low.x)+N/2)*0.5,(f32(g.low.y)+N/2)*0.5}
    testing.expect(t,fluid_ripple_push(&w,sea,middle.x,middle.y,1.5,0.2),"the drop is pushed")
    ring :: proc(g:^Ripple_Grid) -> (radius:f32,energy:f64) {
        for j in 0..<i32(N) {
            for i in 0..<i32(N) {
                h:=g.now[ripple_slot(g.low.x+i,g.low.y+j)]
                energy+=f64(h)*f64(h)
                // The radius of the energy: its mean distance from the drop.
                radius+=f32(f64(h)*f64(h))*cmath.sqrt(f32((i-N/2)*(i-N/2)+(j-N/2)*(j-N/2)))
            }
        }
        radius/=max(f32(energy),1e-30)
        return
    }
    start_radius,start:=ring(g)
    radii:[3]f32
    energies:[3]f64
    for k in 0..<3 {
        for _ in 0..<30 {world_step(&w,1.0/60)}
        radii[k],energies[k]=ring(g)
    }
    // The mound first falls in at its middle, then the ring leaves.
    testing.expectf(t,radii[0]<radii[1] && radii[1]<radii[2] && radii[2]>1.2*start_radius,"the ring goes out from %v: %v cells (energy %v)",start_radius,radii,energies)
    testing.expectf(t,energies[2]<start,"the drop fades: %v then %v",start,energies)
    for _ in 0..<600 {world_step(&w,1.0/60)}
    _,late:=ring(g)
    testing.expectf(t,late==late && late<start,"still finite and fading ten seconds on: %v",late)
}

// A standing wave of 8 cells, undamped, first crosses zero at a quarter of the period of [T] 31.
@(test)
the_ripples_keep_the_speed_of_deep_water :: proc(t:^testing.T) {
    quarter :: proc(t:^testing.T) -> f32 {
        w:World
        testing.expect(t,test_world(&w))
        defer world_destroy(&w)
        sea:=fluid_create(&w,{shape=.Plane,density=1000,waves={ripple_cell=0.5}})
        world_step(&w,1.0/240)
        _,index:=fluid_read(&w,sea)
        g:=&w.fluid_ripples[index]
        N::RIPPLE_CELLS
        k:=2*f32(cmath.PI)/(8*0.5)
        for j in 0..<i32(N) {
            for i in 0..<i32(N) {
                h:=0.01*cmath.cos(k*f32(i-N/2)*0.5)
                g.now[ripple_slot(g.low.x+i,g.low.y+j)],g.before[ripple_slot(g.low.x+i,g.low.y+j)]=h,h
            }
        }
        middle:=ripple_slot(g.low.x+N/2,g.low.y+N/2)
        for step in 1..=480 {
            before:=g.now[middle]
            world_step(&w,1.0/240)
            // Equal heights at two steps: a crest half a step before the first.
            if g.now[middle]<=0 {return (f32(step)-0.5+before/(before-g.now[middle]))/240}
        }
        return -1
    }
    want:=0.25*2*f32(cmath.PI)/cmath.sqrt(SPECTRUM_GRAVITY*2*f32(cmath.PI)/4)
    got:=quarter(t)
    testing.expectf(t,abs(got/want-1)<0.03,"a quarter period in %v s, [T] 31 %v s",got,want)
}

// A dry box holds no water to ripple: one with ripples is not made, and makes no grids.
@(test)
a_dry_box_with_ripples_is_not_made :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    loop:=[]Path_Point{{position={-4,0,-4}},{position={4,0,-4}},{position={4,0,4}},{position={-4,0,4}}}
    dry:=fluid_create(&w,{shape=.Prism,density=0,depth=2,waves={ripple_cell=0.25}},loop)
    testing.expect(t,dry=={} && w.fluid_ripples==nil && !w.rippled,"a dry box with ripples is made")
    box:=fluid_create(&w,{shape=.Prism,density=0,depth=2},loop)
    testing.expect(t,box!={},"a dry box is made")
    testing.expect(t,!fluid_set(&w,box,{shape=.Prism,density=0,depth=2,waves={ripple_cell=0.25}},loop) && w.fluid_ripples==nil,"a dry box takes ripples")
}

// The shore of a prism stops its ripples: what is pushed in the pool stays inside it.
@(test)
the_ripples_of_a_pool_stay_inside_its_shore :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    loop:=[]Path_Point{{position={-4,0,-4}},{position={4,0,-4}},{position={4,0,4}},{position={-4,0,4}}}
    pool:=fluid_create(&w,{shape=.Prism,density=1000,depth=2,waves={ripple_cell=0.25,ripple_damping=0.1}},loop)
    if f,_:=fluid_read(&w,pool);!testing.expect(t,f!=nil,"the pool is made") {return}
    world_step(&w,1.0/60)
    testing.expect(t,fluid_ripple_push(&w,pool,0,0,1,0.1),"the drop is pushed")
    _,index:=fluid_read(&w,pool)
    g:=&w.fluid_ripples[index]
    inside:f32
    for _ in 0..<240 {
        world_step(&w,1.0/60)
        for j in 0..<i32(RIPPLE_CELLS) {
            for i in 0..<i32(RIPPLE_CELLS) {
                x,z:=(f32(g.low.x+i)+0.5)*0.25,(f32(g.low.y+j)+0.5)*0.25
                h:=abs(g.now[ripple_slot(g.low.x+i,g.low.y+j)])
                if abs(x)>4.25 || abs(z)>4.25 {testing.expectf(t,h==0,"%v, %v past the shore holds %v",x,z,h)} else {inside=max(inside,h)}
            }
        }
    }
    testing.expectf(t,inside>1e-4,"the pool keeps waves: %v",inside)
    height,_,ok:=fluid_surface(&w,pool,0.6,0)
    testing.expect(t,ok && height!=0,"its surface feels them")
    testing.expect(t,!fluid_ripple_push(&w,pool,0,0,0,1) && !fluid_ripple_push(&w,pool,0,0,1,cmath.inf_f32(1)),"a push out of range is refused")
}

// The grid is state of the world: a world put back from a copy steps its ripples as it did.
@(test)
the_ripples_are_state_of_the_world :: proc(t:^testing.T) {
    w,kept:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    defer world_destroy(&kept)
    sea:=rippled_sea(&w)
    floating(&w,{0.4,0.4,0.4},{0,1,0},500)
    for _ in 0..<30 {world_step(&w,1.0/60)}
    if !testing.expect(t,test_keep(&kept,&w)) {return}
    _,index:=fluid_read(&w,sea)
    for _ in 0..<30 {world_step(&w,1.0/60)}
    first:=w.fluid_ripples[index]
    testing.expect(t,test_restore(&w,&kept))
    for _ in 0..<30 {world_step(&w,1.0/60)}
    again:=w.fluid_ripples[index]
    testing.expect(t,first.now==again.now && first.before==again.before && first.low==again.low,"the same ripples again")
    any:bool
    for h in first.now {any||=h!=0}
    testing.expect(t,any,"the falling box made ripples")
}

// A box that falls in and bobs makes waves that a box floating still a few metres off feels: it moves, as it
// does not on water without ripples.
@(test)
a_body_that_bobs_makes_waves_another_feels :: proc(t:^testing.T) {
    moved :: proc(t:^testing.T,cell:f32) -> (most:f32) {
        w:World
        testing.expect(t,test_world(&w))
        defer world_destroy(&w)
        rippled_sea(&w,cell)
        floating(&w,{0.5,0.5,0.5},{0,1.2,0},500)
        still:=floating(&w,{0.2,0.2,0.2},{3,0,0},500)
        for _ in 0..<240 {
            world_step(&w,1.0/60)
            most=max(most,abs(body_linear_velocity(&w,still).y))
        }
        return
    }
    calm,rippled:=moved(t,0),moved(t,0.25)
    testing.expectf(t,rippled>2*calm && rippled>0.01,"the floating box moves %v m/s on the ripples, %v without",rippled,calm)
}

// A river carries its ripples: a drop pushed on one flowing at 1 m/s along +x drifts downstream with it, as
// one on still water does not.
@(test)
the_ripples_of_a_river_go_with_its_current :: proc(t:^testing.T) {
    drift :: proc(t:^testing.T,speed:f32) -> f32 {
        w:World
        testing.expect(t,test_world(&w))
        defer world_destroy(&w)
        path:=[]Path_Point{{position={-20,0,0},width=12,height=2,speed=speed},{position={20,0,0},width=12,height=2,speed=speed}}
        river:=fluid_create(&w,{shape=.Path,density=1000,waves={ripple_cell=0.25,ripple_damping=0.1}},path)
        if f,_:=fluid_read(&w,river);!testing.expect(t,f!=nil,"the river is made") {return 0}
        world_step(&w,1.0/60)
        testing.expect(t,fluid_ripple_push(&w,river,0,0,0.75,0.05),"the drop is pushed")
        _,index:=fluid_read(&w,river)
        g:=&w.fluid_ripples[index]
        for _ in 0..<120 {world_step(&w,1.0/60)}
        // The mean x of the energy of the waves.
        x,energy:f64
        for j in 0..<i32(RIPPLE_CELLS) {
            for i in 0..<i32(RIPPLE_CELLS) {
                h:=f64(g.now[ripple_slot(g.low.x+i,g.low.y+j)])
                energy+=h*h
                x+=h*h*(f64(g.low.x+i)+0.5)*0.25
            }
        }
        height,_,ok:=fluid_surface(&w,river,0.5,0)
        testing.expect(t,ok && height==height,"the surface of the river is finite")
        return f32(x/max(energy,1e-30))
    }
    still,flowing:=drift(t,0),drift(t,1)
    testing.expectf(t,abs(still)<0.2,"on still water the waves stay around the drop: %v m",still)
    testing.expectf(t,flowing>1.5 && flowing<2.5,"carried 2 s at 1 m/s: %v m",flowing)
}

// A world holds no ripple grids until a fluid has ripples (2 MiB at 64 fluids, and as much in each copy kept
// for it): a world put back to before them hashes as it did, and its next fluid with ripples starts still.
@(test)
the_ripple_grids_are_made_with_the_first_fluid_that_has_them :: proc(t:^testing.T) {
    w,kept,early:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    defer world_destroy(&kept)
    defer world_destroy(&early)
    still:=fluid_create(&w,{shape=.Plane,density=1000,position={0,-10,0}})
    testing.expect(t,still!={} && w.fluid_ripples==nil && !w.rippled,"still water makes no grids")
    floating(&w,{0.4,0.4,0.4},{0,1,0},500)
    for _ in 0..<5 {world_step(&w,1.0/60)}
    if !testing.expect(t,test_keep(&early,&w)) {return}
    testing.expect(t,early.fluid_ripples==nil,"nor does a copy kept for it")
    before:=world_hash(&w)
    sea:=rippled_sea(&w)
    testing.expect(t,sea!={} && w.fluid_ripples!=nil && bool(w.rippled),"the first fluid with ripples makes them")
    for _ in 0..<30 {world_step(&w,1.0/60)}
    if !testing.expect(t,test_keep(&kept,&w)) {return}
    testing.expect(t,kept.fluid_ripples!=nil && bool(kept.rippled),"a copy kept of a world with ripples holds them")
    testing.expect(t,world_hash(&kept)==world_hash(&w),"and hashes as it")
    // Back to before the ripples: the grids it holds are no state, and hash nothing.
    if !testing.expect(t,test_restore(&w,&early)) {return}
    testing.expect(t,!w.rippled && world_hash(&w)==before,"put back to before the ripples, it hashes as it did")
    again:=rippled_sea(&w)
    _,index:=fluid_read(&w,again)
    testing.expect(t,again!={} && bool(w.rippled) && !w.fluid_ripples[index].placed,"a fluid with ripples after that starts still")
    for _ in 0..<5 {world_step(&w,1.0/60)}
    if !testing.expect(t,test_keep(&kept,&w)) {return}
    testing.expect(t,world_hash(&kept)==world_hash(&w),"and its copies take them")
}

// The grids and the scratch of the exact operator are made with the fluid: without memory for them the fluid
// is not made and the world is as it was; with it, its steps allocate nothing.
@(test)
a_fluid_without_memory_for_its_ripples_is_not_made_and_its_steps_allocate_nothing :: proc(t:^testing.T) {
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
    made,refused:=false,false
    sea:Fluid_Handle
    for served in 0..<64 {
        limit.remaining=served
        sea=rippled_sea(&w)
        limit.remaining=max(int)
        if sea!={} {
            made=true
            break
        }
        refused=true
        if !testing.expectf(t,w.fluid_count==0 && !w.rippled && world_hash(&w)==before,"with %d requests served the refused fluid left something",served) {return}
    }
    testing.expect(t,made && refused,"refused without memory, and made with it")
    floating(&w,{0.4,0.4,0.4},{0,1,0},500)
    world_step(&w,1.0/60)
    asked:=limit.asked
    for _ in 0..<30 {world_step(&w,1.0/60)}
    testing.expectf(t,limit.asked==asked,"its steps allocate nothing: %d requests",limit.asked-asked)
}

// A step longer than the grid holds (a hitch, a world stepped coarsely: 0.25 s on cells of 5 cm, g dt^2 |k| of
// 54) takes substeps: the ripples of a drop fade, they do not blow up.
@(test)
a_long_step_does_not_blow_the_ripples_up :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    sea:=rippled_sea(&w,cell=0.05)
    world_step(&w,1.0/60)
    testing.expect(t,fluid_ripple_push(&w,sea,0,0,0.2,0.002),"the drop is pushed")
    _,index:=fluid_read(&w,sea)
    g:=&w.fluid_ripples[index]
    first:f32
    for h in g.now {first=max(first,abs(h))}
    for _ in 0..<200 {world_step(&w,0.25)}
    highest:f32
    finite:=true
    for h in g.now {
        finite&=h==h && abs(h)<cmath.inf_f32(1)
        highest=max(highest,abs(h))
    }
    testing.expectf(t,finite && highest<=first,"after 200 steps of 0.25 s the highest ripple is %v m, the drop %v m",highest,first)
    // A step that is not finite or of no end takes RIPPLE_LONGEST: a few substeps, not one per tick of it.
    for dt in ([4]f32{cmath.inf_f32(1),1e30,cmath.nan_f32(),-1}) {
        fluid_ripples_step(&w,dt)
        for h in g.now {finite&=h==h && abs(h)<cmath.inf_f32(1)}
        testing.expectf(t,finite,"a step of %v s left the ripples not finite",dt)
    }
}

// The ripples of a river wake a body asleep on it however far down its points it lies: the grid looks for
// bodies over the height the river falls, not around its first point alone.
@(test)
the_ripples_of_a_falling_river_wake_a_body_asleep_downstream :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    // 10 m down over 30 m of river; a box asleep on it 6 m down from its first point, inside the grid (16 m
    // around the middle of the river).
    path:=[]Path_Point{{position={-15,10,0},width=12,height=2},{position={15,0,0},width=12,height=2}}
    river:=fluid_create(&w,{shape=.Path,density=1000,waves={ripple_cell=0.25,ripple_damping=0.1}},path)
    if !testing.expect(t,river!={},"the river is made") {return}
    desc:=BODY_DESC_DEFAULT
    desc.position,desc.asleep={6,2.8,0},true
    box:=body_create(&w,desc)
    shape:=SHAPE_DESC_DEFAULT
    shape.geometry=Box{{0.3,0.3,0.3}}
    shape.density=500
    shape_create(&w,box,shape)
    world_step(&w,1.0/60)
    if b,_:=body_read(&w,box);!testing.expect(t,b!=nil && .Awake not_in b.flags,"the box sleeps") {return}
    testing.expect(t,fluid_ripple_push(&w,river,6,1,1,0.2),"a drop is pushed beside it")
    woke:=false
    for _ in 0..<30 {
        world_step(&w,1.0/60)
        if b,_:=body_read(&w,box);b!=nil && .Awake in b.flags {woke=true;break}
    }
    testing.expect(t,woke,"the waves that reach it wake it")
}

// The exact operator with its factors cached by depth and cell gives the bits it gave computing them for every
// wave each step: against that, copied here, at deep water and 20 m, alternating so the table is made again.
@(test)
the_exact_operator_caches_its_factors_bit_for_bit :: proc(t:^testing.T) {
    uncached :: proc(w:^World,g:^Ripple_Grid,cell,depth:f32,v:^[RIPPLE_CELLS*RIPPLE_CELLS]f32) {
        N,M::RIPPLE_CELLS,RIPPLE_WIDE
        work:=make([]f32,M*M*2,context.temp_allocator)
        column:=make([]f32,M*2,context.temp_allocator)
        for j in 0..<i32(N) {
            for i in 0..<i32(N) {work[(int(j)*M+int(i))*2]=g.now[ripple_slot(g.low.x+i,g.low.y+j)]}
        }
        for j in 0..<N {math.fft_complex(&w.ripple_fft,work[j*M*2:][:M*2],-1)}
        step:=2*cmath.PI/(f32(M)*cell)
        signed :: #force_inline proc "contextless" (i:int) -> f32 {return f32(i<M/2?i:i-M)}
        for i in 0..<M {
            for j in 0..<M {column[j*2],column[j*2+1]=work[(j*M+i)*2],work[(j*M+i)*2+1]}
            math.fft_complex(&w.ripple_fft,column,-1)
            kx:=signed(i)*step
            for j in 0..<M {
                kz:=signed(j)*step
                k:=cmath.sqrt(kx*kx+kz*kz)
                factor:=k*(depth>0?cmath.tanh(min(k*depth,20)):1)/f32(M*M)
                column[j*2]*=factor
                column[j*2+1]*=factor
            }
            math.fft_complex(&w.ripple_fft,column,1)
            for j in 0..<N {work[(j*M+i)*2],work[(j*M+i)*2+1]=column[j*2],column[j*2+1]}
        }
        for j in 0..<N {
            row:=work[j*M*2:][:M*2]
            math.fft_complex(&w.ripple_fft,row,1)
            for i in 0..<N {v[j*N+i]=row[i*2]}
        }
    }
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    sea:=rippled_sea(&w,cell=0.25)
    if !testing.expect(t,sea!={}) {return}
    g:Ripple_Grid
    rng:u32=7
    for &h in g.now {rng=rng*1664525+1013904223;h=f32(rng>>8)/f32(1<<24)-0.5}
    want,got:[RIPPLE_CELLS*RIPPLE_CELLS]f32
    for depth in ([]f32{0,20,0,20,3}) {
        uncached(&w,&g,0.25,depth,&want)
        ripple_exact(&w,&g,0.25,depth,&got)
        same:=true
        for x,i in want {same&=transmute(u32)x==transmute(u32)got[i]}
        testing.expectf(t,same,"the same bits at a depth of %v m",depth)
    }
    free_all(context.temp_allocator)
}

// A wave of 8 cells on still water of a fluid of those properties, under a world of that gravity: the grid set
// to it and stepped at 1/240 s. Gives the world and the slot of the middle.
@(private="file")
ripple_mode :: proc(t:^testing.T,w:^World,density,viscosity,surface_tension:f32,gravity:=Vec3{0,-9.81,0},cell:f32=0.5,width:f32=0) -> (g:^Ripple_Grid,middle:int,ok:bool) {
    if !testing.expect(t,test_world(w)) {return}
    world_set_gravity(w,gravity)
    sea:=fluid_create(w,{shape=.Plane,density=density,viscosity=viscosity,surface_tension=surface_tension,waves={ripple_cell=cell}})
    if !testing.expect(t,sea!={}) {return}
    world_step(w,1.0/240)
    _,index:=fluid_read(w,sea)
    g=&w.fluid_ripples[index]
    N::RIPPLE_CELLS
    k:=2*f32(cmath.PI)/4 // a wave of 4 m
    for j in 0..<i32(N) {
        for i in 0..<i32(N) {
            x:=f32(i-N/2)*cell
            h:=0.01*cmath.cos(k*x)
            if width>0 {h*=cmath.exp(-0.5*x*x/(width*width))} // a packet, away from the edges of the grid
            g.now[ripple_slot(g.low.x+i,g.low.y+j)],g.before[ripple_slot(g.low.x+i,g.low.y+j)]=h,h
        }
    }
    return g,ripple_slot(g.low.x+N/2,g.low.y+N/2),true
}

// The time to the first zero of the middle of a wave set as a crest there: a quarter of its period.
@(private="file")
ripple_quarter :: proc(w:^World,g:^Ripple_Grid,middle:int) -> f32 {
    for step in 1..=2400 {
        before:=g.now[middle]
        world_step(w,1.0/240)
        if g.now[middle]<=0 {return (f32(step)-0.5+before/(before-g.now[middle]))/240}
    }
    return -1
}

// Surface tension raises the frequency of short waves: omega^2 = g k (1 + k^2 sigma / (rho g)) ([T] 33, L^2 =
// sigma / (rho g)). An exaggerated sigma makes it show at 4 m (k^2 L^2 = 0.25).
@(test)
surface_tension_quickens_the_ripples :: proc(t:^testing.T) {
    k:=2*f32(cmath.PI)/4
    L2:=0.25/(k*k)
    w:World
    defer world_destroy(&w)
    g,middle,ok:=ripple_mode(t,&w,1000,0,L2*1000*9.81)
    if !ok {return}
    quarter:=ripple_quarter(&w,g,middle)
    want:=0.25*2*f32(cmath.PI)/cmath.sqrt(9.81*k*(1+k*k*L2))
    testing.expectf(t,abs(quarter/want-1)<0.03,"a quarter period in %v s, the capillary-gravity dispersion %v s",quarter,want)
}

// The ripples follow the gravity of the world: on the Moon a wave of 4 m swings sqrt(9.81 / 1.62) slower.
@(test)
the_ripples_follow_the_gravity_of_the_world :: proc(t:^testing.T) {
    k:=2*f32(cmath.PI)/4
    w:World
    defer world_destroy(&w)
    g,middle,ok:=ripple_mode(t,&w,1000,0,0,{0,-1.62,0})
    if !ok {return}
    quarter:=ripple_quarter(&w,g,middle)
    want:=0.25*2*f32(cmath.PI)/cmath.sqrt(1.62*k)
    testing.expectf(t,abs(quarter/want-1)<0.03,"a quarter period in %v s, deep water at 1.62 m/s2 %v s",quarter,want)
}

// Viscosity damps each wave by exp(-2 nu k^2 t) of its amplitude (Lamb, Hydrodynamics, §348). A packet of
// waves of 4 m, 8 cells, in the middle of the grid, its energy (g h |k| h + (dh/dt)^2 over every cell) against
// the same packet without viscosity: its amplitude falls within 3 % of Lamb's rate (measured 0.2425 against
// 0.2467 1/s). The stencil of five cells takes k^2 as kappa^2 = 2 (1 - cos(k cell)) / cell^2, 5 % under k^2 at 8
// cells a wave, and converges to it as the cells shrink (a periodic line: 0.2349, 0.2442 at 8 and 16 cells);
// the fade of the edges of the grid across the packet adds waves along z, which damp a little more (3.5 %).
@(test)
viscosity_damps_the_ripples_as_lamb_says :: proc(t:^testing.T) {
    k:=2*f32(cmath.PI)/4
    nu:=f32(0.05)
    seconds:=f32(4)
    cell:=f32(0.5)
    energy_of :: proc(t:^testing.T,viscosity,seconds:f32) -> f64 {
        w:World
        defer world_destroy(&w)
        g,_,ok:=ripple_mode(t,&w,1000,viscosity,0,width=6)
        if !ok {return 0}
        for _ in 0..<int(seconds*240) {world_step(&w,1.0/240)}
        v:[RIPPLE_CELLS*RIPPLE_CELLS]f32
        ripple_exact(&w,g,0.5,0,&v)
        sum:f64
        for j in 0..<i32(RIPPLE_CELLS) {
            for i in 0..<i32(RIPPLE_CELLS) {
                slot:=ripple_slot(g.low.x+i,g.low.y+j)
                rate:=f64(g.now[slot]-g.before[slot])*240
                sum+=9.81*f64(g.now[slot])*f64(v[int(j)*RIPPLE_CELLS+int(i)])+rate*rate
            }
        }
        return sum
    }
    e0,e1:=energy_of(t,0,seconds),energy_of(t,nu*1000,seconds)
    rate:=f32(-cmath.ln(e1/e0)/(2*f64(seconds)))
    stencil:=2*nu*2*(1-cmath.cos(k*cell))/(cell*cell)
    lamb:=2*nu*k*k
    testing.expectf(t,abs(rate/lamb-1)<0.03,"the amplitude falls at %v 1/s, Lamb's 2 nu k^2 %v",rate,lamb)
    testing.expectf(t,rate>=stencil && rate<1.05*stencil,"the amplitude falls at %v 1/s, the stencil's 2 nu kappa^2 alone %v",rate,stencil)
}

// A liquid as viscous as pitch (1e8 Pa s) over cells of 5 cm: at its own viscosity a step would take ten
// million substeps. It takes RIPPLE_VISCOUS, and what is raised goes back slowly, never under the still surface.
@(test)
the_ripples_of_a_very_viscous_liquid_take_few_substeps_and_go_back :: proc(t:^testing.T) {
    w:World
    if !testing.expect(t,test_world(&w)) {return}
    defer world_destroy(&w)
    world_set_gravity(&w,{0,-9.81,0})
    tar:=fluid_create(&w,{shape=.Plane,density=1100,viscosity=1e8,waves={ripple_cell=0.05}})
    world_step(&w,1.0/60)
    if !testing.expect(t,fluid_ripple_push(&w,tar,0,0,0.2,0.001)) {return}
    peak :: proc(w:^World) -> (most:f32) {
        for h in w.fluid_ripples[0].now {most=max(most,abs(h))}
        return
    }
    raised:=peak(&w)
    start:=time.tick_now()
    for _ in 0..<10 {world_step(&w,1.0/60)}
    testing.expect(t,time.duration_seconds(time.tick_since(start))<10,"ten steps take few substeps")
    left:=peak(&w)
    testing.expectf(t,raised>0 && left>0 && left<raised,"%v m raised, %v m left",raised,left)
    g:=&w.fluid_ripples[0]
    middle:=g.now[ripple_slot(0,0)]
    testing.expectf(t,middle>0,"the middle at %v m",middle)
}
