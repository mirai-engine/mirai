package vfx

import "core:math"
import "core:math/linalg"
import "mirai:std/base"
import mm "mirai:std/math"
import "plugins:vfx/runtime/effect"

emitter_layer_mode :: proc(d:^Emitter_Desc,fields:^Gpu_Fields,listener,moved,overflow:bool,
) -> (effect.Particle_Mode,effect.Particle_Stateful_Reason) {
    m:=&d.info
    mode,reason:=effect.particle_layer_static_mode(m)
    if mode==.Stateful {return mode,reason}
    switch {
    case d.mesh_count>1: return .Stateful,.Multi_Mesh
    case m.lit && (d.blended || d.mixed): return .Stateful,.Lit_Shadows
    case listener: return .Stateful,.Channel_Listener
    case !m.local_space && moved: return .Stateful,.World_Space_Moving
    case overflow: return .Stateful,.Birth_Windows
    case fields_affect(fields,d): return .Stateful,.World_Forces
    }
    if m.orbit_speed!=0 {
        axis:=particle_unit(emitter_vector(d,{0,1,0}),{0,1,0})
        a:=m.acceleration+GRAVITY*m.gravity
        if linalg.length(linalg.cross(axis,a))>1e-6 {return .Stateful,.Orbit_Acceleration}
    }
    return .Stateless,.None
}

// Number of entries at or before an instant. Subtract large times before rounding ages.
@(private)
births_through :: proc(b:Particle_Birth,time:f64) -> u32 {
    if time<b.time {return 0}
    if b.spacing<=0 || time>=birth_end(b) {return b.count}
    return min(b.count,u32(math.floor((time-b.time)/f64(b.spacing))+1)*b.per)
}

// Windows can interleave (rate and several bursts in a single tick). Find the oldest
// retained birth by rank, breaking ties by its monotonic index, without scanning particles.
@(private)
births_cap :: proc(births:[]Particle_Birth,skip:^[SPAWNS]u32,excess:u64) {
    kept:[SPAWNS]u32
    for b,i in births {
        low,high:=skip[i],b.count
        for low<high {
            mid:=low+(high-low)/2
            instant:=b.time+f64(mid/b.per)*f64(b.spacing)
            older:=u64(mid-skip[i])
            for other,j in births {
                if j==i {continue}
                n:=births_through(other,instant)
                if j>i && n>0 && other.time+f64((n-1)/other.per)*f64(other.spacing)==instant {
                    n=(n-1)/other.per*other.per
                }
                older+=u64(max(n,skip[j])-skip[j])
            }
            if older<excess {low=mid+1} else {high=mid}
        }
        // Keep the original skips while ranking the other windows.
        kept[i]=low
    }
    skip^=kept
}

stateless_spawns_from_clock :: proc(info:^effect.Particle_Info,clock:^Emitter_Clock,most:u32=0,
) -> (spawns:[SPAWNS]Particle_Spawn) {
    if clock==nil {return}
    low:=clock.time-f64(max(info.lifetime.x,info.lifetime.y,0.001))
    births:=clock.births[:clock.birth_count]
    skip:[SPAWNS]u32
    total:u64
    for b,i in births {
        skip[i]=births_through(b,low)
        total+=u64(b.count-skip[i])
    }
    capacity:=u64(most if most>0 else emitter_capacity(info))
    if total>capacity {births_cap(births,&skip,total-capacity)}
    n:=0
    for b,i in births {
        if skip[i]>=b.count {continue}
        instant:=b.time+f64(skip[i]/b.per)*f64(b.spacing)
        spawns[n]={count=b.count-skip[i],per=b.per,birth=u32(b.first)+skip[i],
            age=f32(max(clock.time-instant,0)),spacing=b.spacing,ribbon=b.segment}
        n+=1
    }
    return
}

@(private)
emitter_schedule :: proc(d:^Emitter_Desc,clock:^Emitter_Clock,sync:^Particle_Sync,
    listens,moved:bool,started:^u64,
) {
    fields:^Gpu_Fields
    if sync!=nil && d.view==0 {fields=&sync.fields}
    mode,reason:=emitter_layer_mode(d,fields,listens,moved,clock!=nil && clock.windows_full)
    previous:=d.stateless
    d.stateless,d.stateful_reason=mode==.Stateless,reason
    if d.info.noise!=0 && sync!=nil {d.curl=curl_table(sync)}
    d.spawns={}
    if clock==nil {return}
    d.age,d.born=f32(clock.time),u32(started^)
    if d.stateless || previous {
        d.spawns=stateless_spawns_from_clock(&d.info,clock,d.capacity)
        started^=clock.emitted
    } else {
        d.spawns=births_since(clock,started)
    }
}

// CPU inspection of the same packed spawns the vertices draw. Positions and
// velocities are in world axes even for an emitter that carries its particles.
Stateless_Look :: struct {
    color:[4]f32,
    size,frame:f32,
}

@(private)
particle_seed :: proc "contextless" (d:^Emitter_Desc) -> u32 {
    id:=d.seed_id!=0?d.seed_id:d.id
    return u32(base.hash_combine(id,0x7061727469636c65))
}

@(private)
particle_hash :: proc "contextless" (v:u32) -> u32 {
    state:=v*747796405+2891336453
    word:=((state>>((state>>28)+4))~state)*277803737
    return (word>>22)~word
}

@(private)
particle_random :: proc "contextless" (seed:^u32) -> f32 {
    seed^=particle_hash(seed^)
    return f32(seed^>>8)*(1.0/16777216)
}

@(private)
particle_unit :: proc "contextless" (v,fallback:[3]f32) -> [3]f32 {
    n:=linalg.dot(v,v)
    return v*(1/math.sqrt(n)) if n>1e-12 else fallback
}

@(private)
// radial: from the center of the shape, or the axis of a cylinder, to position.
stateless_shape :: proc(m:^effect.Particle_Info,seed:^u32) -> (position,direction,radial:[3]f32) {
    r :: particle_random
    shell:=m.shell
    reach:=math.lerp(math.pow(r(seed),f32(1.0/3)),1,shell)
    direction={0,1,0}
    switch m.shape {
    case .Point,.Sphere,.Hemisphere,.Surface:
        z:=r(seed)*2-1
        angle:=r(seed)*2*math.PI
        side:=math.sqrt(max(1-z*z,0))
        direction={side*math.cos(angle),z,side*math.sin(angle)}
        if m.shape==.Hemisphere {direction.y=abs(z)}
        if m.shape==.Sphere || m.shape==.Hemisphere {position=direction*m.shape_size.x*reach}
    case .Cone,.Circle,.Cylinder:
        angle:=r(seed)*2*math.PI
        across:=math.lerp(math.sqrt(r(seed)),1,shell)
        direction={math.cos(angle),0,math.sin(angle)}
        position=direction*m.shape_size.x*across
        if m.shape==.Cone {
            tilt:=m.shape_angle*across
            direction*=math.sin(tilt)
            direction.y=math.cos(tilt)
        }
        if m.shape==.Cylinder {
            radial=position
            position.y=(r(seed)*2-1)*m.shape_size.y
        }
    case .Box:
        for &x in position {x=r(seed)*2-1}
        if r(seed)<shell {
            axis:=min(int(r(seed)*3),2)
            position[axis]=-1 if position[axis]<0 else 1
        }
        position*=m.shape_size
    case .Line:
        position.x=(r(seed)*2-1)*m.shape_size.x
    }
    if m.shape!=.Cylinder {radial=position}
    position+=m.shape_offset
    return
}

CURL_PATHS :: 32
CURL_STEPS :: 64
EVAL_HZ :: 60
Curl_Table :: [CURL_PATHS][CURL_STEPS][3]f32

@(private)
curl_table :: proc(sync:^Particle_Sync) -> ^Curl_Table {
    if !sync.curl_ready {curl_build(&sync.curl);sync.curl_ready=true}
    return &sync.curl
}

// Only table construction samples the quintic lattice.
@(private)
curl_gradient :: proc(x:[3]f32) -> [3]f32 {
    i:[3]u32
    w:[3]f32
    for v,k in x {
        cell:=math.floor(v)
        i[k],w[k]=u32(i32(cell)),v-cell
    }
    u:=w*w*w*(w*(w*6-15)+10)
    du:=30*w*w*(w*(w-2)+1)
    values:[8]f32
    for &value,k in values {
        cell:=i+[3]u32{u32(k&1),u32((k>>1)&1),u32(k>>2)}
        h:=particle_hash(cell.x*73856093 ~ cell.y*19349663 ~ cell.z*83492791)
        value=f32(h>>8)*(2.0/16777216)-1
    }
    a,b,c,d:=values[0],values[1],values[2],values[3]
    e,f,g,h:=values[4],values[5],values[6],values[7]
    k4,k5,k6,k7:=a-b-c+d,a-c-e+g,a-b-e+f,-a+b+c-d+e-f-g+h
    y:=c-a+k5*u.z+k4*u.x+k7*u.z*u.x
    return du*[3]f32{b-a+k4*u.y+k6*u.z+k7*u.y*u.z,y,e-a+k6*u.x+k5*u.y+k7*u.x*u.y}
}

@(private)
curl_build :: proc(table:^Curl_Table) {
    for &path,i in table {
        seed:=u32(i+1)
        origin:[3]f32
        for &v in origin {v=particle_random(&seed)*16}
        path[0]={}
        for k in 1..<CURL_STEPS {
            p:=origin+path[k-1]
            x:=curl_gradient(p)
            y:=curl_gradient(p+[3]f32{31.416,-47.853,12.679})
            z:=curl_gradient(p+[3]f32{-233.145,113.29,71.27})
            path[k]=path[k-1]+[3]f32{z.y-y.z,x.z-z.x,y.x-x.y}*0.04
        }
        // Close the loop smoothly. Bound both displacement and distance per sample.
        scale:=f32(1)
        for &v,k in path {
            t:=f32(k)/(CURL_STEPS-1)
            v-=path[CURL_STEPS-1]*(t*t*(3-2*t))
            scale=max(scale,linalg.length(v),8*linalg.length(v-path[max(k-1,0)]))
        }
        for &v in path {v/=scale}
    }
}

@(private)
curl_sample :: proc(table:^Curl_Table,seed:u32,step:f32) -> [3]f32 {
    row:=int(seed%CURL_PATHS)
    next:=(row+1)%CURL_PATHS
    x:=f32(seed>>8)*(1.0/16777216)
    t:=math.mod(step,f32(CURL_STEPS-1))
    k:=min(int(t),CURL_STEPS-2)
    a:=table[row][k]+(table[row][k+1]-table[row][k])*(t-f32(k))
    b:=table[next][k]+(table[next][k+1]-table[next][k])*(t-f32(k))
    return a+(b-a)*x
}

@(private)
emitter_vector :: proc "contextless" (d:^Emitter_Desc,v:[3]f32) -> [3]f32 {
    return (d.transform*[4]f32{v.x,v.y,v.z,0}).xyz
}

// Mirai transforms have orthogonal scaled axes. A collapsed axis carries no acceleration.
@(private)
stateless_acceleration :: proc(d:^Emitter_Desc) -> [3]f32 {
    a:=d.info.acceleration+GRAVITY*d.info.gravity
    if !d.info.local_space {return a}
    local:[3]f32
    for &x,i in local {
        axis:=[3]f32{d.transform[0,i],d.transform[1,i],d.transform[2,i]}
        if length2:=linalg.dot(axis,axis);length2>1e-12 {x=linalg.dot(axis,a)/length2}
    }
    return local
}

@(private)
stateless_position_rotation :: proc(d:^Emitter_Desc,birth:Gpu_Particle,age:f32,
) -> (position:[3]f32,rotation:f32) {
    m:=&d.info
    first,second:=stateless_response(age,m.drag)
    position=birth.position+birth.velocity*first+stateless_acceleration(d)*second
    if m.noise!=0 && d.curl!=nil {
        step:=age*effect.particle_curl_rate(m)
        for i in 0..<clamp(m.noise_octaves,1,3) {
            frequency:=f32(u32(1)<<i)
            position+=curl_sample(d.curl,birth.seed+i,step*frequency)*(m.noise/frequency)
        }
    }
    if m.orbit_speed!=0 {
        axis:=[3]f32{0,1,0}
        if !m.local_space {axis=particle_unit(emitter_vector(d,axis),axis)}
        position=mm.quat_rotate(mm.quat_axis_angle(axis,m.orbit_speed*age),position)
    }
    spin,_:=stateless_response(age,m.spin_drag)
    rotation=birth.rotation+birth.spin*spin
    return
}

@(private)
stateless_response :: proc(age,drag:f32) -> (f32,f32) {
    x:=age*drag
    if x<0.05 {
        second:=0.5-x*(1.0/6-x*(1.0/24-x/120))
        return age*(1-x*second),age*age*second
    }
    first:=(1-math.exp(-x))/drag
    return first,(age-first)/drag
}

@(private)
stateless_look :: proc(m:^effect.Particle_Info,p:Gpu_Particle) -> (look:Stateless_Look) {
    life:=math.saturate(p.age/p.lifetime)
    size,gradient:=&m.size_over_life,&m.color_over_life
    look.size=p.size*keys_at(size.times[:],size.values[:],life)
    for &x,i in look.color {x=f32((p.color>>(8*uint(i)))&255)*(1.0/255)}
    look.color.rgb*=look.color.rgb
    look.color*=keys_at(gradient.times[:],gradient.colors[:],life)
    look.color.rgb*=m.intensity
    frames:=max(m.flipbook.x,1)*max(m.flipbook.y,1)
    if frames<=1 {return}
    cursor:=p.age*m.flipbook_speed if m.flipbook_speed>0 else life*f32(frames)
    switch m.flipbook_mode {
    case .Clamp: look.frame=min(cursor,f32(frames-1));return
    case .Random_Frame: look.frame=f32(p.seed%frames);return
    case .Life: if m.flipbook_speed>0 {cursor+=f32(p.seed&255)}
    case .Random_Start: cursor+=f32(p.seed%frames)
    case .Loop:
    }
    look.frame=math.mod(cursor,f32(frames))
    return
}

stateless_eval :: proc(d:^Emitter_Desc,instance_id:u32) -> (p:Gpu_Particle,look:Stateless_Look,alive:bool) {
    if d==nil || d.spec==nil || !d.stateless {return}
    index:=instance_id
    birth:u32
    found:=false
    for group in d.spawns {
        if index>=group.count {index-=group.count;continue}
        per:=max(group.per,1)
        instant:=(group.count-1)/per-(group.count-1-index)/per
        p.age=max(0,group.age-f32(instant)*group.spacing)
        birth=group.birth+index
        found=true
        break
    }
    if !found {return}
    m:=&d.info
    seed:=particle_hash(particle_seed(d)*9781+birth*26699)
    p.seed=particle_hash(seed~0x9e3779b9)
    local,direction,radial:=stateless_shape(m,&seed)
    center:=[3]f32{d.transform[0,3],d.transform[1,3],d.transform[2,3]}
    offset,along,axis:=local,direction,[3]f32{0,1,0}
    if !m.local_space {
        offset,radial=emitter_vector(d,offset),emitter_vector(d,radial)
        along=particle_unit(emitter_vector(d,direction),direction)
        axis=particle_unit(emitter_vector(d,axis),axis)
    }
    r :: particle_random
    v:=along*math.lerp(m.speed.x,m.speed.y,r(&seed))
    extra:[3]f32
    for &value,i in extra {value=math.lerp(m.velocity[0][i],m.velocity[1][i],r(&seed))}
    if !m.local_space {extra=emitter_vector(d,extra)}
    v+=extra+m.radial_speed*particle_unit(radial,along)
    if m.orbit_radius>0 {
        out:=radial-axis*linalg.dot(radial,axis)
        across:=along-axis*linalg.dot(along,axis)
        side:=[3]f32{0,0,1} if abs(axis.z)<0.99 else [3]f32{1,0,0}
        fallback:=particle_unit(across,linalg.normalize(linalg.cross(axis,side)))
        offset+=m.orbit_radius*particle_unit(out,fallback)
    }
    p.lifetime=math.lerp(max(m.lifetime.x,0.001),max(m.lifetime.y,0.001),r(&seed))
    if p.age>=p.lifetime {return {},{},false}
    p.size=math.lerp(m.size.x,m.size.y,r(&seed))
    p.rotation=math.lerp(m.rotation.x,m.rotation.y,r(&seed))
    p.spin=math.lerp(m.spin.x,m.spin.y,r(&seed))
    color:=m.colors[0]+(m.colors[1]-m.colors[0])*r(&seed)
    for x,i in color {
        raw:=math.sqrt(max(x,0)) if i<3 else x
        p.color|=u32(math.saturate(raw)*255+0.5)<<(8*uint(i))
    }
    if m.render==.Mesh {
        pick:=r(&seed)
        for choice,i in d.meshes[:min(d.mesh_count,len(d.meshes))] {
            p.flags=u32(i)<<MESH_CHOICE_SHIFT
            if pick<choice.weight {break}
        }
    }
    p.position,p.velocity=offset,v
    before:=max(p.age-1.0/EVAL_HZ,0)
    previous,_:=stateless_position_rotation(d,p,before)
    p.position,p.rotation=stateless_position_rotation(d,p,p.age)
    p.velocity=(p.position-previous)/max(p.age-before,1e-4)
    p.spin*=math.exp(-m.spin_drag*p.age)
    if m.local_space {
        p.position=emitter_vector(d,p.position)
        p.velocity=emitter_vector(d,p.velocity)
    }
    p.position+=center
    return p,stateless_look(m,p),true
}
