package acoustics

import "core:math"
import "core:slice"
import "mirai:core"
import mixer "mirai:audio"

// Early reflections by image sources (Vorländer 2008, Auralization, 11.3) in a room of any shape (Borish 1984; Allen
// and Berkley 1979 treat the rectangular room). Rays find the walls and images are backtraced for their
// audibility (Vorländer 2008, 11.3.2), not the full hybrid of rays and images of 11.4: the planes of its walls are those
// the rays of the measure of a listener meet first and second (Reflectors), a source is mirrored in them up to the
// second order (eqs. 11.33 and 11.34), and an image is audible when the path it stands for, backtraced from the
// listener (11.3.2), meets each wall it was mirrored in where it crosses its plane and nothing else on its way: the
// probe of the physics is the test of the point in the polygon of the wall. Each wall the path meets gives back
// R = sqrt(1 - alpha) of the pressure of each band (eq. 11.37), alpha that of its Acoustic_Surface.

// Planes of walls a listener keeps.
REFLECTORS_MAX :: 16
// Two hits are on one plane when their normals are within this cosine and their planes within this distance.
@(private) PLANE_COSINE :: f32(0.999)
@(private) PLANE_DISTANCE :: f32(0.02) // m
// The hits a plane keeps of those it had each frame: one no ray meets any more fades in about a second.
PLANE_KEEP :: f32(0.95)
// A path meets a wall where it crosses its plane within this.
@(private) PLANE_SLACK :: f32(0.05) // m
// A path leaves a wall this far along its normal, so it does not meet it again where it starts.
@(private) PATH_LIFT :: f32(0.01) // m
// Image sources of a source tried at most: those of the first order and of the second of REFLECTORS_MAX planes.
@(private) IMAGES_TRIED :: REFLECTORS_MAX*REFLECTORS_MAX

Reflector :: struct {
    normal:[3]f32, // toward the side the rays that met it came from
    offset:f32,    // dot(normal, p) of the points p of the plane
    hits:f32,      // rays that met it, the old ones fading
    absorption:[BANDS]f32, // of the bodies they met there, their mean by the hits
}

Reflectors :: struct {
    planes:[REFLECTORS_MAX]Reflector,
    count:int,
}

// Counts a hit of a ray on a wall of normal n (toward where the ray came from) at point, which absorbs absorption:
// on a plane already known, or as a new one, in place of the one met least once it has faded under one hit.
reflectors_add :: proc(r:^Reflectors,point,normal:[3]f32,absorption:[BANDS]f32) {
    offset:=dot3(normal,point)
    for &p in r.planes[:r.count] {
        if dot3(p.normal,normal)>PLANE_COSINE && abs(p.offset-offset)<PLANE_DISTANCE {
            p.absorption=(p.absorption*p.hits+absorption)/(p.hits+1)
            p.hits+=1
            return
        }
    }
    plane:=Reflector{normal,offset,1,absorption}
    if r.count<REFLECTORS_MAX {
        r.planes[r.count]=plane
        r.count+=1
        return
    }
    least:=0
    for p,i in r.planes[:r.count] {
        if p.hits<r.planes[least].hits {least=i}
    }
    if r.planes[least].hits<1 {r.planes[least]=plane}
}

// The walls of the room of a listener at position for the scattering delay network of the mixer
// (mixer.Room_Nodes): of the planes its rays met, those met at least once of late that face it within
// mixer.SCATTERING_REACH, the most met first, up to mixer.SCATTERING_NODES, each where the listener's own reflection
// meets it, the foot of the perpendicular, with the absorption met there.
reflectors_nodes :: proc "contextless" (r:^Reflectors,position:[3]f32) -> (nodes:mixer.Room_Nodes) {
    taken:[REFLECTORS_MAX]bool
    for nodes.count<mixer.SCATTERING_NODES {
        best:=-1
        for p,i in r.planes[:r.count] {
            d:=side(p,position)
            if taken[i] || p.hits<1 || !(d>0) || !(d<mixer.SCATTERING_REACH) {continue}
            if best<0 || p.hits>r.planes[best].hits {best=i}
        }
        if best<0 {break}
        taken[best]=true
        p:=r.planes[best]
        nodes.at[nodes.count]=-side(p,position)*p.normal
        nodes.absorption[nodes.count]=p.absorption
        nodes.count+=1
    }
    return
}

reflectors_fade :: proc(r:^Reflectors,keep:f32) {
    for &p in r.planes[:r.count] {p.hits*=keep}
}

// An audible image source of a source.
Image :: struct {
    reflection:mixer.Reflection,
    key:u32,      // the planes it was mirrored in: 1 + the first, and 32 times 1 + the second
    strength:f32, // its mean reflectance over its distance from the listener: the ones kept when there are too many
}

Image_Desc :: struct {
    listener,source:[3]f32,
    source_entity:core.Entity, // not in the way of its own paths: the body it plays from
    order:int,                 // 1 or 2
}

// The audible image sources of a source for a listener, up to its order, in the planes of r: written to images,
// as many as there are, their count returned.
images_find :: proc(query:core.World_Query,r:^Reflectors,desc:Image_Desc,surface_of:Surface_Of,user:rawptr,images:^[IMAGES_TRIED]Image) -> (count:int) {
    if query.probe==nil || desc.order<1 {return}
    l,s:=desc.listener,desc.source
    planes:=r.planes[:r.count]
    for p1,i in planes {
        s_side:=side(p1,s)
        if !(s_side>0) {continue}
        s1:=mirror(p1,s)
        if side(p1,l)>0 {
            // The first order: listener, its wall, the source.
            q:=l+(s1-l)*(side(p1,l)/(side(p1,l)+s_side))
            if r1,met:=path_meets(query,surface_of,user,l,q,p1,true);met && path_clear(query,lift(p1,q),s,desc.source_entity) {
                count=image_add(images,count,l,s1,r1,u32(1+i),q-s)
            }
        }
        if desc.order<2 {continue}
        for p2,j in planes {
            if j==i {continue}
            s1_side,l_side:=side(p2,s1),side(p2,l)
            if !(s1_side>0) || !(l_side>0) {continue}
            s12:=mirror(p2,s1)
            q2:=l+(s12-l)*(l_side/(l_side+s1_side))
            q2_side:=side(p1,q2)
            if !(q2_side>0) {continue}
            q1:=q2+(s1-q2)*(q2_side/(q2_side+s_side))
            r2,met2:=path_meets(query,surface_of,user,l,q2,p2,true)
            if !met2 {continue}
            r1,met1:=path_meets(query,surface_of,user,lift(p2,q2),q1,p1,false)
            if !met1 || !path_clear(query,lift(p1,q1),s,desc.source_entity) {continue}
            count=image_add(images,count,l,s12,r1*r2,u32(1+i)+32*u32(1+j),q1-s)
        }
    }
    return
}

// Keeps at most REFLECTIONS_MAX of images, the strongest, sorted by key (as found when there are no more than that).
images_strongest :: proc(images:[]Image) -> []Image {
    if len(images)<=mixer.REFLECTIONS_MAX {return images}
    slice.stable_sort_by(images,proc(a,b:Image) -> bool {return a.strength>b.strength})
    kept:=images[:mixer.REFLECTIONS_MAX]
    slice.sort_by(kept,proc(a,b:Image) -> bool {return a.key<b.key})
    return kept
}

@(private)
image_add :: proc(images:^[IMAGES_TRIED]Image,count:int,listener,position:[3]f32,reflectance:[BANDS]f32,key:u32,leg:[3]f32) -> int {
    if count>=len(images) {return count}
    distance:=max(length3(position-listener),1e-3)
    // The way the path leaves the source: toward where it meets its first wall.
    leaves:=leg/max(length3(leg),1e-6)
    images[count]={{position,reflectance,leaves},key,(reflectance[0]+reflectance[1]+reflectance[2])/(3*distance)}
    return count+1
}

// Whether the path from a to b, a point of the plane of p, meets a wall of that plane there first, and what that
// wall gives back. from_listener: a is the listener, whose own body a path starting inside it passes.
@(private)
path_meets :: proc(query:core.World_Query,surface_of:Surface_Of,user:rawptr,a,b:[3]f32,p:Reflector,from_listener:bool) -> (reflectance:[BANDS]f32,met:bool) {
    to:=b-a
    length:=length3(to)
    if !(length>1e-4) {return}
    direction:=to/length
    hit,found:=query.probe(query.user,a,direction,length+PLANE_SLACK,0,core.NONE,~u32(0))
    if from_listener && found && hit.distance<RAY_INSIDE {
        hit,found=query.probe(query.user,a,direction,length+PLANE_SLACK,0,hit.entity,~u32(0))
    }
    if !found || abs(hit.distance-length)>PLANE_SLACK || abs(dot3(hit.normal,p.normal))<PLANE_COSINE {return}
    surface:=surface_of(user,hit.entity)
    for &x,band in reflectance {x=math.sqrt(clamp(1-surface.absorption[band],0,1))}
    return reflectance,true
}

// Whether nothing but the source's own body stands between a and the source.
@(private)
path_clear :: proc(query:core.World_Query,a,source:[3]f32,source_entity:core.Entity) -> bool {
    to:=source-a
    length:=length3(to)
    if !(length>1e-4) {return true}
    _,found:=query.probe(query.user,a,to/length,length,0,source_entity,~u32(0))
    return !found
}

@(private) side :: #force_inline proc "contextless" (p:Reflector,point:[3]f32) -> f32 {return dot3(p.normal,point)-p.offset}
@(private) mirror :: #force_inline proc "contextless" (p:Reflector,point:[3]f32) -> [3]f32 {return point-2*side(p,point)*p.normal}
@(private) lift :: #force_inline proc "contextless" (p:Reflector,point:[3]f32) -> [3]f32 {return point+p.normal*PATH_LIFT}
