package creatures

import "core:slice"

Metrics :: struct {
    width_mm,height_mm,length_mm:f32,
}
Report :: struct {
    valid:bool,
    recipe:Recipe,
    detail:int,
    measurements:Metrics,
    joints:[]Joint,
    contacts:int,
    support:string,
    support_margin_mm,stance_shift_mm:f32,
    warnings:[dynamic]string,
}

stance_weight :: proc(y:f32) -> f32 {
    return ease((22-y)/16)
}

// Intersect the convex hull of the contact patch with the sagittal plane
// through the estimated mass centre. A staggered pair of feet supports less
// weight at the midline than its two most distant toes would suggest.
footprint :: proc(m:^Builder,x:f32) -> (f32,f32) {
    floor:=m.points[0].y
    for p in m.points {floor=min(floor,p.y)}
    pts:=make([dynamic]V)
    defer delete(pts)
    for p in m.points {
        if p.y<=floor+1.0 {append(&pts,p)}
    }
    slice.sort_by(pts[:],proc(a,b:V)->bool {
        if a.x==b.x {return a.z<b.z}
        return a.x<b.x
    })
    chain:=make([dynamic]V,0,len(pts))
    defer delete(chain)
    lo,hi:=f32(1e5),f32(-1e5)
    for pass in 0..<2 {
        clear(&chain)
        for i in 0..<len(pts) {
            p:=pts[i if pass==0 else len(pts)-1-i]
            for len(chain)>1 {
                a,b:=chain[len(chain)-2],chain[len(chain)-1]
                if (b.x-a.x)*(p.z-b.z)>(b.z-a.z)*(p.x-b.x) {break}
                pop(&chain)
            }
            append(&chain,p)
        }
        for b,i in chain {
            if b.x==x {lo=min(lo,b.z);hi=max(hi,b.z)}
            if i==0 {continue}
            a:=chain[i-1]
            if min(a.x,b.x)<x && x<max(a.x,b.x) {
                z:=a.z+(b.z-a.z)*(x-a.x)/(b.x-a.x)
                lo=min(lo,z)
                hi=max(hi,z)
            }
        }
    }
    return lo,hi
}

support :: proc(m:^Builder,center:V) -> (string,f32,f32) {
    if m.plan.family=="marine" {return "aquatic",0,0}
    if len(m.feet)==0 && !m.limbless {return "no_contacts",0,0}
    lo,hi:=footprint(m,center.x)
    if hi<lo {return "outside",0,0}
    // A long tail can move the center behind the heel. Slide both feet
    // together and fade the adjustment out below the knees. The filled
    // volume also moves by its mean stance weight times the displacement.
    shift:f32
    // Reserve the radius of a metatarsal pad at either end of the
    // support interval before adjusting the bipedal stance.
    if len(m.feet)==2 && hi-lo>4.2 && m.moving_fraction<0.5 {
        target:=clamp(center.z,lo+2.1,hi-2.1)
        shift=clamp((center.z-target)/(1-m.moving_fraction),-5,5)
        for &p in m.points {p.z+=shift*stance_weight(p.y)}
        for &j in m.joints {j.position.z+=shift*stance_weight(j.position.y)}
    }
    z:=center.z-shift*(1-m.moving_fraction)
    margin:=min(z-lo,hi-z)
    return "inside" if margin>=0 else "outside",margin,shift
}

// Check the minimum axis separation of distal segments from different legs.
clearance :: proc(m:^Builder) -> bool {
    for id,i in m.feet {
        for other in m.feet[:i] {
            a:=m.joints[id]
            b:=m.joints[other]
            u:=m.joints[a.parent].position-a.position
            v:=m.joints[b.parent].position-b.position
            for k in 0..=10 {
                p:=a.position+u*(f32(k)*0.1)-b.position
                t:=clamp(dot(p,v)/max(dot(v,v),0.001),0,1)
                if norm(p-v*t)<4 {return false}
            }
        }
    }
    return true
}

build :: proc(lib:Library,r:Recipe,detail:int,clay:bool) -> (Model,Report,string) {
    if why:=check(r,lib); why!="" {return {},{},why}
    m:=Builder{plan=lib[r.species],dna=r,detail=detail,clay=clay}
    if why:=assemble(&m,lib); why!="" {return {},{},why}
    if !clearance(&m) {return {},{},"distal limbs intersect"}
    center:V
    if m.plan.family=="marine" {
        if err:=aquatic_surface(&m,lib);err!="" {return {},{},err}
    } else {
        err:string
        center,err=surface(&m)
        if err!="" {return {},{},err}
        relief(&m)
    }
    if !cover(&m) {return {},{},"coat exceeds vertex budget"}
    index_face(&m)
    features(&m)
    for &cell in m.face_cells {delete(cell)}
    if m.profiled {rest_arc(&m)}
    parts:=make([dynamic]Primitive)
    add :: proc(ps:^[dynamic]Primitive,name:string,indices:[]u32,clay:bool,rough:f32) {
        if len(indices)==0 {return}
        color:=[4]f32{1,1,1,1}
        if name=="Membrane" {color[3]=0.69}
        if clay {color={}}
        append(ps,Primitive{name=name,indices=indices,color=color,roughness=rough,double_sided=name=="Cover"})
    }
    roughness:=f32(0.807)
    if m.plan.family=="marine" {roughness=0.487}
    if m.plan.id=="alien" {roughness=0.697}
    if m.plan.family=="shell" {roughness=0.52}
    if m.face_start>0 {
        add(&parts,"Surface",m.skin[:m.face_start],clay,roughness)
        add(&parts,"Rostrum",m.skin[m.face_start:],clay,roughness)
    } else {
        add(&parts,"Surface",m.skin[:],clay,roughness)
    }
    add(&parts,"Features",m.trim[:],clay,0.473 if m.plan.family=="shell" else 0.584)
    add(&parts,"Carapace",m.armour[:],clay,0.518 if m.plan.id=="beetle" else 0.557)
    add(&parts,"Cover",m.coat[:],clay,0.83)
    add(&parts,"Eyes",m.glass[:],clay,0.342 if r.parts["head"]=="dog" else 0.247)
    add(&parts,"Flight",m.vanes[:],clay,0.78)
    add(&parts,"Membrane",m.membrane[:],clay,0.41)
    for &part in parts {
        if part.name=="Flight" || part.name=="Membrane" {part.double_sided=true}
        if !clay {
            amount:=m.dna.traits["cover"]
            if amount>0 || part.name=="Flight" {
                part.maps=detail_map(&m,part.name)
                part.maps.strength*=amount*1.21
            }
        }
    }
    factor:=m.plan.unit*r.traits["scale"]
    status,margin,shift:=support(&m,center)
    lo,hi:=m.points[0],m.points[0]
    for p in m.points {lo=vmin(lo,p);hi=vmax(hi,p)}
    size:=(hi-lo)*(1000*factor)
    report:=Report{valid=true,recipe=r,detail=detail,measurements={size.x,size.y,size.z},
                   joints=m.joints[:],contacts=len(m.feet),support=status,
                   support_margin_mm=margin*1000*factor,stance_shift_mm=shift*1000*factor}
    if report.support=="outside" {append(&report.warnings,"estimated_center_outside_support")}
    for slot in SLOTS {
        if r.species!=r.parts[slot] {append(&report.warnings,"fictional_graft"); break}
    }
    floor:=V{0,lo.y,0}
    for &p in m.points {p=(p-floor)*factor}
    for &joint in m.joints {joint.position=(joint.position-floor)*factor}
    mesh:=Model{name=r.species,positions=m.points[:],primitives=parts[:],
                         joints=m.joints[:],joint_ids=m.ids[:],weights=m.weights[:]}
    if !clay {
        mesh.colors=m.colors[:]
        if r.traits["cover"]>0 || len(m.vanes)>0 || r.parts["head"]=="raptor" {
            mesh.texcoords=m.uv[:]
        }
    }
    normals,problem:=surface_normals(mesh)
    if problem=="" {
        coated_normals(&m,normals)
        mesh.normals=normals
    }
    report.valid=problem=="" && report.support!="no_contacts"
    return mesh,report,problem
}
