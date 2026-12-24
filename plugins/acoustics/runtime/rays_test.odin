package acoustics

import "core:math"
import "core:testing"
import "mirai:core"

// The inside of a box as a world: a ray meets the first of its six faces ahead of it, each a body of its own
// (entity 1 to 6: -x, +x, -y, +y, -z, +z); open, its top (+y) is not there.
// With body, a small box of that half size about body_at is a body too (entity 7), as the capsule of a listener;
// stuck, every ray starts inside whatever it ignores.
@(private="file")
Box :: struct {center,half:[3]f32,open:bool,body:f32,body_at:[3]f32,stuck:bool}

@(private="file")
box_probe :: proc(user:rawptr,origin,direction:[3]f32,length,radius:f32,ignore:core.Entity,mask:u32) -> (hit:core.World_Hit,found:bool) {
    b:=(^Box)(user)
    if b.stuck {return {entity=core.entity_make(9,1)},true}
    if b.body>0 && ignore!=core.entity_make(7,1) {
        // Inside the body it is met at once; outside, where the ray crosses it.
        inside:=true
        for axis in 0..<3 {inside&&=abs(origin[axis]-b.body_at[axis])<b.body}
        if inside {return {point=origin,normal={0,1,0},entity=core.entity_make(7,1)},true}
    }
    best:=max(f32)
    face:=-1
    for axis in 0..<3 {
        d:=direction[axis]
        if d==0 {continue}
        wall:=b.center[axis]+(b.half[axis] if d>0 else -b.half[axis])
        t:=(wall-origin[axis])/d
        if t>=0 && t<best {best,face=t,axis*2+(1 if d>0 else 0)}
    }
    if face<0 || best>length || b.open && face==3 {return}
    hit.distance,hit.point=best,origin+direction*best
    hit.normal[face/2]=-1 if face%2==1 else 1
    hit.entity=core.entity_make(face+1,1)
    return hit,true
}

@(private="file")
box_query :: proc(b:^Box) -> core.World_Query {return {user=b,probe=box_probe}}

// Every face absorbs as the Surface of user, its floor (-y) as the second one when there are two.
@(private="file")
Faces :: struct {walls,floor:Surface}
@(private="file")
faces_surface :: proc(user:rawptr,body:core.Entity) -> Surface {
    f:=(^Faces)(user)
    return f.floor if body==core.entity_make(3,1) else f.walls
}

@(private="file") SPEED :: f32(343)
@(private="file") CUBE :: [3]f32{2.5,2.5,2.5}

// Kuttruff 2000, Room Acoustics, eqs. 5.32 and 5.33 with air (5.23): T = 24 ln10 V / (c (S a'' + 4 m V)), a'' =
// -ln(1-a) (1 + gamma2/2 ln(1-a)); gamma2 = 0 is Eyring's (5.22). m is the attenuation of the energy, 1/m.
@(private="file")
kuttruff :: proc(volume,surface,alpha,gamma2,m:f64) -> f64 {
    l:=math.ln(1-alpha)
    a:=-l*(1+gamma2/2*l)
    return 24*math.ln(f64(10))*volume/(f64(SPEED)*(surface*a+4*m*volume))
}

@(private="file")
cube_desc :: proc(origin:[3]f32,count:int) -> Trace_Desc {
    return {origin=origin,receiver=origin,detector=0.5,speed=SPEED,seconds=2,floor=1e-7,seed=7,count=count}
}

// A cube of 5 m whose walls scatter all they reflect (Lambert) and absorb 0.1, 0.2 and 0.3 of the three bands:
// its free paths average 4V/S, as the Monte-Carlo of Kuttruff's table 5.1 finds them (1.0090 of it), and it
// rings down in the time of his eq. 5.32 with the variance of those paths of that table (gamma2 0.342), longer
// than Eyring's. Nothing leaves a closed room.
@(test)
a_diffuse_cube_reverberates_as_kuttruff_says :: proc(t:^testing.T) {
    box:=Box{half=CUBE}
    faces:=Faces{walls={absorption={0.1,0.2,0.3},scattering=1}}
    faces.floor=faces.walls
    echogram:=new(Echogram)
    defer free(echogram)
    trace(echogram,box_query(&box),cube_desc({0.7,-0.4,0.9},4000),faces_surface,&faces)
    testing.expect_value(t,echogram.rays,4000)
    testing.expect_value(t,echogram.escaped,0)
    volume,surface:=f64(125),f64(150)
    free_path:=echogram.free_path/f64(echogram.free_paths)
    testing.expectf(t,abs(free_path/(4*volume/surface*1.0090)-1)<0.02,"free path %v m",free_path)
    d:=decay_of(echogram)
    for alpha,b in faces.walls.absorption {
        want:=kuttruff(volume,surface,f64(alpha),0.342,0)
        eyring:=kuttruff(volume,surface,f64(alpha),0,0)
        testing.expectf(t,abs(f64(d.t30[b])/want-1)<0.05,"band %d: T30 %v s, Kuttruff %v s",b,d.t30[b],want)
        testing.expectf(t,f64(d.t30[b])>eyring,"band %d: T30 %v s, Eyring %v s",b,d.t30[b],eyring)
    }
}

// A decay is fitted only over what the echogram holds: an exponential of 1 s gives its T30, and one of 5 s, cut
// off at 2.048 s where its curve has fallen about 25 dB, has no T30 (unknown, 0) and rings as its EDT says.
@(test)
a_decay_is_fitted_only_where_the_echogram_reaches :: proc(t:^testing.T) {
    for seconds in ([]f64{1,5}) {
        echogram:=new(Echogram)
        defer free(echogram)
        for b in 0..<BANDS {
            for k in 0..<ECHOGRAM_BINS {echogram.energy[b][k]=f32(math.exp(-6*math.ln(f64(10))*f64(k)*f64(ECHOGRAM_BIN)/seconds))}
        }
        d:=decay_of(echogram)
        if seconds==1 {
            testing.expectf(t,abs(f64(d.t30[0])-1)<0.02,"1 s: T30 %v s",d.t30[0])
        } else {
            testing.expectf(t,d.t30[0]==0,"5 s: T30 %v s from a curve that fell 25 dB",d.t30[0])
            testing.expectf(t,abs(f64(decay_time(d,0))-5)<0.25,"5 s: rings %v s",decay_time(d,0))
        }
    }
}

// What the medium takes along the rays shortens the reverberation as Kuttruff's term 4mV says, m twice the nepers
// a meter of the amplitude: 0, 0.01 and 0.05 Np/m in the three bands of a cube whose walls absorb 0.1.
@(test)
the_medium_takes_its_share_of_the_reverberation :: proc(t:^testing.T) {
    box:=Box{half=CUBE}
    faces:=Faces{walls={absorption={0.1,0.1,0.1},scattering=1}}
    faces.floor=faces.walls
    echogram:=new(Echogram)
    defer free(echogram)
    desc:=cube_desc({0.7,-0.4,0.9},4000)
    desc.medium={0,0.01,0.05}
    trace(echogram,box_query(&box),desc,faces_surface,&faces)
    d:=decay_of(echogram)
    for a,b in desc.medium {
        want:=kuttruff(125,150,0.1,0.342,2*f64(a))
        testing.expectf(t,abs(f64(d.t30[b])/want-1)<0.05,"band %d: T30 %v s, Kuttruff %v s",b,d.t30[b],want)
    }
}

// Open at the top, a box loses what goes up and rings for less than closed: its walls scatter half of what they
// reflect, and nearly every ray finds its way out.
@(test)
an_open_room_lets_its_sound_out :: proc(t:^testing.T) {
    faces:=Faces{walls={absorption={0.05,0.05,0.05},scattering=0.5}}
    faces.floor=faces.walls
    closed,open:=new(Echogram),new(Echogram)
    defer {free(closed);free(open)}
    a,b:=Box{half={1.5,1.2,3.5}},Box{half={1.5,1.2,3.5},open=true}
    trace(closed,box_query(&a),cube_desc({0,-0.4,1},2000),faces_surface,&faces)
    trace(open,box_query(&b),cube_desc({0,-0.4,1},2000),faces_surface,&faces)
    testing.expectf(t,closed.escaped==0 && open.escaped>1900,"the open box lets nearly every ray out: %d and %d",closed.escaped,open.escaped)
    c,o:=decay_of(closed),decay_of(open)
    testing.expectf(t,o.edt[1]>0 && o.edt[1]<c.edt[1]*0.5,"EDT open %v s, closed %v s",o.edt[1],c.edt[1])
}

// A carpet on the floor of a hard room takes most of its highs: its high band rings down far sooner than its low.
@(test)
a_carpeted_floor_takes_the_highs :: proc(t:^testing.T) {
    box:=Box{half={3,1.5,4}}
    faces:=Faces{walls=surface_of_material(.Rough_Concrete),floor=surface_of_material(.Carpet)}
    echogram:=new(Echogram)
    defer free(echogram)
    trace(echogram,box_query(&box),cube_desc({0.3,-0.2,0.5},3000),faces_surface,&faces)
    d:=decay_of(echogram)
    testing.expectf(t,d.t20[2]>0 && d.t20[2]<d.t20[0]*0.6,"T20 %v s",d.t20)
}

// Any split of the rays of a sequence adds up to the same echogram, in any order: what tracing them on several
// threads needs.
@(test)
rays_trace_alike_however_split :: proc(t:^testing.T) {
    box:=Box{half=CUBE}
    faces:=Faces{walls={absorption={0.1,0.2,0.3},scattering=0.3}}
    faces.floor=faces.walls
    whole,parts:=new(Echogram),new(Echogram)
    defer {free(whole);free(parts)}
    trace(whole,box_query(&box),cube_desc({0.7,-0.4,0.9},300),faces_surface,&faces)
    for first in ([3]int{200,0,100}) {
        desc:=cube_desc({0.7,-0.4,0.9},100)
        desc.first=first
        trace(parts,box_query(&box),desc,faces_surface,&faces)
    }
    testing.expect(t,whole.rays==parts.rays && whole.free_paths==parts.free_paths)
    for b in 0..<BANDS {
        for k in 0..<ECHOGRAM_BINS {
            if abs(whole.energy[b][k]-parts.energy[b][k])>1e-6*max(whole.energy[b][k],1e-12) {
                testing.expectf(t,false,"band %d bin %d: %v and %v",b,k,whole.energy[b][k],parts.energy[b][k])
                return
            }
        }
    }
}

// A ray that starts inside the body of the listener is traced past it: a listener of 10 cm in the cube hears it
// ring as one without a body. One caught where it cannot leave is given up, and the trace ends.
@(test)
a_ray_leaves_the_body_it_starts_in :: proc(t:^testing.T) {
    faces:=Faces{walls={absorption={0.1,0.2,0.3},scattering=1}}
    faces.floor=faces.walls
    free_,bodied:=new(Echogram),new(Echogram)
    defer {free(free_);free(bodied)}
    origin:=[3]f32{0.7,-0.4,0.9}
    a,b:=Box{half=CUBE},Box{half=CUBE,body=0.05,body_at=origin}
    trace(free_,box_query(&a),cube_desc(origin,1000),faces_surface,&faces)
    trace(bodied,box_query(&b),cube_desc(origin,1000),faces_surface,&faces)
    testing.expect_value(t,bodied.stuck,0)
    x,y:=decay_of(free_),decay_of(bodied)
    for band in 0..<BANDS {testing.expectf(t,abs(y.t30[band]/x.t30[band]-1)<0.05,"band %d: %v s and %v s",band,y.t30[band],x.t30[band])}
    stuck:=Box{half=CUBE,stuck=true}
    lost:=new(Echogram)
    defer free(lost)
    trace(lost,box_query(&stuck),cube_desc(origin,50),faces_surface,&faces)
    testing.expect(t,lost.rays==50 && lost.stuck==50 && decay_of(lost)=={})
}

// What does nothing leaves the echogram as it was.
@(test)
a_trace_without_what_it_needs_detects_nothing :: proc(t:^testing.T) {
    box:=Box{half=CUBE}
    faces:Faces
    echogram:=new(Echogram)
    defer free(echogram)
    for desc in ([?]Trace_Desc{{detector=0.5,speed=0,seconds=1,count=10},{detector=0,speed=343,seconds=1,count=10},{detector=0.5,speed=343,seconds=0,count=10},{detector=0.5,speed=343,seconds=1,count=-3}}) {
        trace(echogram,box_query(&box),desc,faces_surface,&faces)
    }
    trace(echogram,{},cube_desc({},10),faces_surface,&faces)
    testing.expect(t,echogram.rays==0 && decay_of(echogram)=={})
}

// An exponential fall of T seconds is read back as T by each of its fits.
@(test)
a_decay_of_known_time_is_read_back :: proc(t:^testing.T) {
    echogram:=new(Echogram)
    defer free(echogram)
    times:=[BANDS]f32{0.3,0.8,1.5}
    for time,b in times {
        for k in 20..<ECHOGRAM_BINS {
            echogram.energy[b][k]=f32(math.exp(-6*math.ln(f64(10))*(f64(k)+0.5)*f64(ECHOGRAM_BIN)/f64(time)))
        }
    }
    d:=decay_of(echogram)
    for time,b in times {
        testing.expectf(t,abs(d.t20[b]/time-1)<0.01 && abs(d.edt[b]/time-1)<0.02,"band %d: T20 %v, EDT %v of %v s",b,d.t20[b],d.edt[b],time)
        // The longest falls about 81 dB in the 2.048 s; only the two shorter are held to their T30 here.
        if time<1 {testing.expectf(t,abs(d.t30[b]/time-1)<0.01,"band %d: T30 %v of %v s",b,d.t30[b],time)}
    }
}

// A decay of 4 s cut off at 2.048 s, where it is 31 dB down, is read as 4 s by T20 and EDT with its tail added
// back, where the curve cut off would read it shorter; T30 does not reach -35 dB and says so.
@(test)
a_decay_cut_off_is_read_whole :: proc(t:^testing.T) {
    echogram:=new(Echogram)
    defer free(echogram)
    for k in 20..<ECHOGRAM_BINS {
        echogram.energy[0][k]=f32(math.exp(-6*math.ln(f64(10))*(f64(k)+0.5)*f64(ECHOGRAM_BIN)/4))
    }
    d:=decay_of(echogram)
    testing.expectf(t,abs(d.t20[0]/4-1)<0.02 && abs(d.edt[0]/4-1)<0.02 && d.t30[0]==0,"T20 %v, EDT %v, T30 %v of 4 s",d.t20[0],d.edt[0],d.t30[0])
}

// The bands of a material are its octaves at the middles of the bands of the mixer: walls, hard surfaces average
// (0.02 0.02 0.03 0.03 0.04 0.05 0.05) at 400 Hz, 2.53 kHz and 16 kHz.
@(test)
a_material_is_read_at_the_middles_of_the_bands :: proc(t:^testing.T) {
    s:=surface_of_material(.Hard_Average)
    want:=[BANDS]f32{0.02+0.01*math.log2(f32(400)/250),0.04+0.01*math.log2(f32(2529.822)/2000),0.05}
    for w,i in want {testing.expectf(t,abs(s.absorption[i]-w)<1e-6,"band %d: %v, not %v",i,s.absorption[i],w)}
    testing.expect_value(t,s.scattering,SCATTERING_FLAT)
    testing.expect_value(t,surface_of_material(.Custom),surface_of_material(SURFACE_DEFAULT))
    testing.expect_value(t,surface_of_material(Surface_Material(200)),surface_of_material(SURFACE_DEFAULT))
    own:=acoustic_surface({material=.Custom,absorption={-1,0.4,math.nan_f32()},scattering=3})
    testing.expect_value(t,own,Surface{{0,0.4,1},1})
}

// A trace asks for the surface of each body it meets once, and traces the same as one that asks at every hit.
@(test)
a_trace_asks_each_wall_for_its_surface_once :: proc(t:^testing.T) {
    Asked :: struct {faces:Faces,count:int}
    asking :: proc(user:rawptr,body:core.Entity) -> Surface {
        a:=(^Asked)(user)
        a.count+=1
        return faces_surface(&a.faces,body)
    }
    box:=Box{half=CUBE}
    asked:=Asked{faces={walls={absorption={0.1,0.2,0.3},scattering=0.5},floor={absorption={0.4,0.5,0.6}}}}
    once:=new(Echogram)
    defer free(once)
    trace(once,box_query(&box),cube_desc({0.7,-0.4,0.9},500),asking,&asked)
    testing.expect_value(t,asked.count,6)
    // Against the walls' surfaces as they were: the same echogram.
    every:=new(Echogram)
    defer free(every)
    trace(every,box_query(&box),cube_desc({0.7,-0.4,0.9},500),faces_surface,&asked.faces)
    testing.expect(t,once^==every^,"the surfaces kept change the trace")
}

// The tail of a diffuse cube carries the energy over the direct sound at 1 m that the room constant says,
// 16 pi / R, R = S a / (1 - a) (Hopkins and Stryker 1948; Vorländer 2008, eq. 11.19; Kuttruff 2000, eq. 5.37
// without the (1 - a) of the first reflection, which the rays leave out): within 5 % where its walls absorb 0.05 and 0.1, 10 % at 0.2, where
// the source stands nearer its first walls than a diffuse field asks. From past the first two reflections (their mean
// free path twice) it is less, by about what those carry.
@(test)
a_diffuse_cube_is_as_loud_as_its_room_constant :: proc(t:^testing.T) {
    box:=Box{half=CUBE}
    faces:=Faces{walls={absorption={0.05,0.1,0.2},scattering=1}}
    faces.floor=faces.walls
    echogram:=new(Echogram)
    defer free(echogram)
    desc:=cube_desc({0.7,-0.4,0.9},4000)
    trace(echogram,box_query(&box),desc,faces_surface,&faces)
    d:=decay_of(echogram)
    times:=[BANDS]f32{d.t30[0],d.t30[1],d.t30[2]}
    levels:=tail_level(echogram,4000,desc.detector,0,times,desc.seconds)
    surface:=f64(150)
    for alpha,b in faces.walls.absorption {
        a:=f64(alpha)
        want:=16*math.PI*(1-a)/(surface*a)
        within:=0.05 if b<2 else 0.10
        testing.expectf(t,abs(f64(levels[b])/want-1)<within,"absorbing %v: %v of the direct sound at 1 m, the room constant %v",a,levels[b],want)
    }
    free_path:=f32(echogram.free_path/f64(echogram.free_paths))
    late:=tail_level(echogram,4000,desc.detector,2*free_path/desc.speed,times,desc.seconds)
    for l,b in late {
        a:=faces.walls.absorption[b]
        share:=l/levels[b]
        testing.expectf(t,share<1 && share>(1-a)*(1-a)*0.8,"absorbing %v: %v of it past two reflections",a,share)
    }
    testing.expect_value(t,tail_level(echogram,0,1,0,times,2),[BANDS]f32{})
}
