package acoustics

import "core:math"
import "mirai:core"

// Stochastic ray tracing of a room (Krokstad, Strøm and Sørsdal 1968; as Vorländer 2008, Auralization, 11.2,
// describes it): rays leave a point in directions uniform on the sphere (eq. 11.1), each carrying an energy per
// band that every wall it hits multiplies by 1 - its absorption and the medium takes along its flight, and leave
// each wall specularly or, as often as its scattering says, by Lambert's law (eqs. 11.2 to 11.4). A sphere around
// the same point detects them (eq. 11.5) and sums the energy of each passage in an echogram of a millisecond a
// bin (11.2.3): the energy impulse response of the room at that point.

ECHOGRAM_BIN :: f32(0.001) // s
ECHOGRAM_BINS :: 2048
// A ray leaves a wall this far along its normal, so it does not meet the wall again where it starts.
@(private) RAY_LIFT :: f32(1e-4)
// A ray that meets nothing within this many meters has left the room; one that meets something past its time
// only ended.
ESCAPE_REACH :: f32(1000)
// A ray that leaves the listener and meets a body closer than this starts inside it, the listener's own: it is
// traced again past that body. One whose free paths are this short this many times in a row is caught where
// bodies overlap and is given up.
@(private) RAY_INSIDE :: f32(1e-3)
@(private) RAY_STUCK :: 8
// The surfaces a trace keeps of the bodies its rays met, by entity: what a room's few walls are asked again and
// again.
@(private) SURFACE_MEMO_BITS :: 5
@(private) SURFACE_MEMO :: 1<<SURFACE_MEMO_BITS

Echogram :: struct {
    energy:[BANDS][ECHOGRAM_BINS]f32, // detected, summed over the rays
    rays:int,                         // launched
    escaped:int,                      // that met nothing within ESCAPE_REACH: their energy left the room
    stuck:int,                        // caught where bodies overlap, given up
    free_path:f64,                    // m of the free paths from a wall to the next, summed
    free_paths:int,                   // of them
}

Trace_Desc :: struct {
    origin:[3]f32,     // of the rays
    receiver:[3]f32,   // the middle of the detector
    detector:f32,      // m, the radius of the detector
    medium:[BANDS]f32, // nepers a meter the medium takes of the amplitude of each band: the energy goes as exp(-2 a d)
    speed:f32,         // m/s of sound in the medium
    seconds:f32,       // the longest a ray is followed
    floor:f32,         // the energy below which a ray is no longer followed, of its start in every band
    seed:u64,
    first,count:int,   // the rays traced: those of index first to first+count-1 of the sequence of seed
}

// What a hit body does to the sound it reflects.
Surface_Of :: proc(user:rawptr,body:core.Entity) -> Surface

// Traces the rays of desc through what query hits, adding what its detector meets to echogram, and the walls each
// ray meets first and second to planes when there are planes. surface_of is asked once per body a trace meets
// (while SURFACE_MEMO of them do not collide), so what it says of a body must hold for the whole trace.
trace :: proc(echogram:^Echogram,query:core.World_Query,desc:Trace_Desc,surface_of:Surface_Of,user:rawptr,planes:^Reflectors=nil) {
    if query.probe==nil || !(desc.speed>0) || !(desc.seconds>0) || !(desc.detector>0) {return}
    limit:=desc.seconds*desc.speed
    radius2:=desc.detector*desc.detector
    Memo :: struct {entity:core.Entity,surface:Surface,set:bool}
    memo:[SURFACE_MEMO]Memo
    for ray in desc.first..<desc.first+max(desc.count,0) {
        state:=ray_seed(desc.seed,u64(ray))
        z:=2*ray_random(&state)-1
        phi:=2*math.PI*ray_random(&state)
        ring:=math.sqrt(max(1-z*z,0))
        direction:=[3]f32{ring*math.cos(phi),z,ring*math.sin(phi)}
        at:=desc.origin
        energy:=[BANDS]f32{1,1,1}
        traveled:f32
        reflected:=false
        short:=0
        walls:=0
        for traveled<limit {
            remaining:=limit-traveled
            reach:=max(remaining,ESCAPE_REACH)
            hit,found:=query.probe(query.user,at,direction,reach,0,core.NONE,~u32(0))
            if !reflected && found && hit.distance<RAY_INSIDE {
                hit,found=query.probe(query.user,at,direction,reach,0,hit.entity,~u32(0))
            }
            if found && hit.distance<RAY_INSIDE {
                short+=1
                if short>RAY_STUCK {
                    echogram.stuck+=1
                    break
                }
            } else {short=0}
            ended:=found && hit.distance>remaining
            if ended {found=false}
            length:=max(hit.distance,0) if found else remaining
            // Only what comes back is detected: the direct sound leaves the detector of a listener, and is
            // direct_add's for a receiver apart.
            if reflected {
                along:=clamp(dot3(desc.receiver-at,direction),0,length)
                off:=at+direction*along-desc.receiver
                if dot3(off,off)<radius2 {
                    bin:=int((traveled+along)/desc.speed/ECHOGRAM_BIN)
                    if bin>=0 && bin<ECHOGRAM_BINS {
                        for b in 0..<BANDS {echogram.energy[b][bin]+=energy[b]*math.exp(-2*desc.medium[b]*along)}
                    }
                }
            }
            for b in 0..<BANDS {energy[b]*=math.exp(-2*desc.medium[b]*length)}
            traveled+=length
            if !found {
                if !ended {echogram.escaped+=1}
                break
            }
            if reflected {
                echogram.free_path+=f64(length)
                echogram.free_paths+=1
            }
            kept:=&memo[(u64(hit.entity)*0x9e3779b97f4a7c15)>>(64-SURFACE_MEMO_BITS)]
            if !kept.set || kept.entity!=hit.entity {kept^={hit.entity,surface_of(user,hit.entity),true}}
            surface:=kept.surface
            for b in 0..<BANDS {energy[b]*=1-surface.absorption[b]}
            if max(energy[0],energy[1],energy[2])<desc.floor {break}
            normal:=hit.normal
            if dot3(normal,direction)>0 {normal=-normal}
            if planes!=nil && walls<2 && hit.distance>=RAY_INSIDE {reflectors_add(planes,hit.point,normal,surface.absorption)}
            walls+=1
            if ray_random(&state)<surface.scattering {
                direction=lambert(normal,ray_random(&state),ray_random(&state))
            } else {
                direction=direction-2*dot3(direction,normal)*normal
            }
            at=hit.point+normal*RAY_LIFT
            reflected=true
        }
        echogram.rays+=1
    }
}

// A direction leaving a surface of normal n by Lambert's law: theta = arccos sqrt(z1) from the normal, phi = 2 pi z2
// about it (Vorländer 2008, eqs. 11.3 and 11.4).
@(private)
lambert :: proc "contextless" (n:[3]f32,z1,z2:f32) -> [3]f32 {
    cos_theta:=math.sqrt(z1)
    sin_theta:=math.sqrt(max(1-z1,0))
    phi:=2*math.PI*z2
    // Two directions across n.
    helper:=[3]f32{1,0,0} if abs(n.x)<0.9 else [3]f32{0,1,0}
    t:=normalize3(cross3(helper,n))
    b:=cross3(n,t)
    return t*(sin_theta*math.cos(phi))+b*(sin_theta*math.sin(phi))+n*cos_theta
}

// The state of ray index of the sequence of seed (splitmix64: Steele, Lea and Flood 2014), so any range of rays is
// traced alike in any order.
@(private)
ray_seed :: proc "contextless" (seed,index:u64) -> u64 {
    state:=seed~(index*0x9e3779b97f4a7c15)
    _=ray_next(&state)
    return state
}

@(private)
ray_next :: proc "contextless" (state:^u64) -> u64 {
    state^+=0x9e3779b97f4a7c15
    z:=state^
    z=(z~(z>>30))*0xbf58476d1ce4e5b9
    z=(z~(z>>27))*0x94d049bb133111eb
    return z~(z>>31)
}

// A number in [0,1).
@(private)
ray_random :: proc "contextless" (state:^u64) -> f32 {return f32(ray_next(state)>>40)/f32(1<<24)}

@(private) dot3 :: #force_inline proc "contextless" (a,b:[3]f32) -> f32 {return a.x*b.x+a.y*b.y+a.z*b.z}
@(private) cross3 :: #force_inline proc "contextless" (a,b:[3]f32) -> [3]f32 {return {a.y*b.z-a.z*b.y,a.z*b.x-a.x*b.z,a.x*b.y-a.y*b.x}}
@(private)
normalize3 :: #force_inline proc "contextless" (a:[3]f32) -> [3]f32 {
    l:=math.sqrt(dot3(a,a))
    return a/l if l>0 else {0,1,0}
}
