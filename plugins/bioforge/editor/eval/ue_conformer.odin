package eval

// Adapted from Epic Games' CharacterMeshConformer and RigMorphModule/GridDeformation.
// Copyright Epic Games, Inc. All Rights Reserved. Unreal Engine EULA applies.
import "core:mem"
import "core:math"
import "core:slice"
import mm "mirai:std/math"
import "core:math/linalg"
import "mirai:std/spatial"

@(private)
ue_alloc :: proc($T:typeid,n:int,a:mem.Allocator) -> ([]T,Eval_Error) {
    if n<0 || n>max(int)/size_of(T) {return nil,.Invalid_Model}
    if n==0 {return nil,.None}
    s,e:=make([]T,n,a)
    if e!=nil || len(s)!=n {return nil,.Out_Of_Memory}
    return s,.None
}

@(private)
ue_valid :: proc(pos:[]V3,tris:[]Tri=nil) -> bool {
    if len(pos)==0 || len(pos)>int(max(i32)) {return false}
    for p in pos {if !bounded(p) {return false}}
    for t in tris {for v in t {if int(v)>=len(pos) {return false}}}
    return true
}

@(private)
ue_surface :: proc(pos:[]V3,tris:[]Tri,a:mem.Allocator) -> (s:Wrap_Surface,e:Eval_Error) {
    if !ue_valid(pos,tris) {return {},.Invalid_Geometry}
    s.pos=pos
    s.tris=ue_alloc(Tri,len(tris),a) or_return
    n:=0
    for t in tris {
        normal:=linalg.cross(pos[t[1]]-pos[t[0]],pos[t[2]]-pos[t[0]])
        if linalg.dot(normal,normal)<=1e-16 {continue}
        s.tris[n]=t
        n+=1
    }
    if n==0 {delete(s.tris,a);return {},.Invalid_Geometry}
    ids:=([^]u32)(raw_data(s.tris))[:3*n]
    if !spatial.bvh_build_triangles(&s.tree,pos,ids,{allocator=a}) {
        delete(s.tris,a)
        return {},.Out_Of_Memory
    }
    return s,.None
}

@(private)
ue_release :: proc(s:^Wrap_Surface,a:mem.Allocator) {
    spatial.bvh_destroy(&s.tree)
    delete(s.tris,a)
}

// Last import corner wins on gather. Scatter copies one welded result to every split.
ue_corners :: proc(dense,corners:[]V3,import_ids:[]u32,gather:bool) -> Eval_Error {
    if len(corners)!=len(import_ids) || len(corners)==0 {return .Invalid_Model}
    for id,i in import_ids {
        if int(id)>=len(dense) || !bounded(gather ? corners[i] : dense[id]) {
            return .Invalid_Geometry
        }
    }
    for id,i in import_ids {
        if gather {dense[id]=corners[i]} else {corners[i]=dense[id]}
    }
    return .None
}

UE_Wrap :: struct {
    bindings:[]Wrap_Binding,
    weights:[]f32,
    allocator:mem.Allocator,
}

ue_wrap_destroy :: proc(w:^UE_Wrap) {
    if w==nil || len(w.bindings)==0 {return}
    delete(w.bindings,w.allocator)
    delete(w.weights,w.allocator)
    w^={}
}

ue_wrap_bind :: proc(src:[]V3,tris:[]Tri,cloth:[]V3,a:mem.Allocator) ->
                    (result:UE_Wrap,e:Eval_Error) {
    if !ue_valid(cloth) {return {},.Invalid_Geometry}
    s:=ue_surface(src,tris,a) or_return
    defer ue_release(&s,a)
    w:UE_Wrap
    w.allocator=a
    w.bindings=ue_alloc(Wrap_Binding,len(cloth),a) or_return
    defer if e!=.None {ue_wrap_destroy(&w)}
    w.weights=ue_alloc(f32,len(src),a) or_return
    for p,i in cloth {
        b,ok:=wrap_bind(&s,p)
        if !ok {e=.Invalid_Geometry;return}
        w.bindings[i]=b
        // Edge-only bindings still need support off the edge for the polar fit.
        for v,k in b.tri {w.weights[v]+=0.75*b.bary[k]+0.25/3}
    }
    return w,.None
}

ue_wrap_eval :: proc(w:^UE_Wrap,src,dst,cloth,out:[]V3,inner,outer:f32,
                     similarity:=false) -> Eval_Error {
    if w==nil || len(src)!=len(dst) || len(src)!=len(w.weights) ||
       len(cloth)!=len(out) || len(out)!=len(w.bindings) || !ue_valid(src) ||
       !ue_valid(dst) || !ue_valid(cloth) || !(inner>=0 && outer>=inner && outer<=100) {
        return .Invalid_Model
    }
    fit,ok:=rigid_fit(src,dst,w.weights)
    for b,i in w.bindings {
        for v in b.tri {if int(v)>=len(dst) {return .Invalid_Geometry}}
        far:=rigid_point(&fit,cloth[i],similarity ? fit.scale : 1)
        if !ok || b.distance<=inner {
            out[i]=wrap_point(b,dst,{},b.distance,b.distance+1)
        } else if b.distance>=outer {
            out[i]=far
        } else {
            out[i]=wrap_point(b,dst,far,inner,outer)
        }
        if !bounded(out[i]) {return .Invalid_Geometry}
    }
    return .None
}

// Output mask is indexed by original body face, so material and corner order stay stable.
ue_clearance :: proc(body:[]V3,tris:[]Tri,cloth:[]V3,coverage:[]bool,hidden:[]bool,
                     gap:f32,a:mem.Allocator) -> Eval_Error {
    if len(coverage)!=len(body) || len(hidden)!=len(tris) || !ue_valid(cloth) ||
       !(gap>=0 && gap<=1) {return .Invalid_Model}
    s:=ue_surface(body,tris,a) or_return
    defer ue_release(&s,a)
    for t,i in tris {hidden[i]=coverage[t.x] && coverage[t.y] && coverage[t.z]}
    for &p in cloth {
        for step in 0..=6 {
            b,ok:=wrap_bind(&s,p)
            if !ok {return .Invalid_Geometry}
            n:=wrap_frame(body,b.tri)[2]
            d:=linalg.dot(p-bary_point(body,b),n)
            if d>=gap {break}
            if step==6 {return .Invalid_Geometry}
            p+=n*(gap-d+0.0003)
        }
    }
    return .None
}

UE_Joint :: struct {
    rest:V3,
    inactive:bool,
    // Optional driving mesh for eye, teeth, jaw or limb Procrustes alignment.
    source,target:[]V3,
    weights:[]f32,
    // A triangulated target selects ray-sampled joint centering.
    target_faces:[]Tri,
    use_centroid:bool,
    copy_delta:bool,
    driver:int,
}

@(private)
ue_grid_row :: proc(p,lo,step:V3,n:int) -> (row:UE_Row) {
    cell:[3]int
    t:V3
    for k in 0..<3 {
        x:=clamp((p[k]-lo[k])/step[k],0,f32(n)-1.00001)
        cell[k]=min(int(x),n-2)
        t[k]=x-f32(cell[k])
    }
    row.count=8
    for i in 0..<8 {
        w:=f32(1)
        for k in 0..<3 {
            bit:=(i>>uint(k))&1
            w*=bit==1 ? t[k] : 1-t[k]
            row.id[i]+=(cell[k]+bit)*([3]int{1,n,n*n})[k]
        }
        row.w[i]=w
    }
    return
}

ue_rig_morph :: proc(src,dst:[]V3,mask:[]f32,joints:[]UE_Joint,out:[]V3,n:int,
                     a:mem.Allocator) -> Eval_Error {
    if !ue_valid(src) || !ue_valid(dst) || len(src)!=len(dst) || len(mask)!=len(src) ||
       len(joints)!=len(out) || n<2 || n>128 {return .Invalid_Model}
    lo,hi:=V3{101,101,101},V3{-101,-101,-101}
    active:=0
    for m,i in mask {
        if !(m>=0 && m<=1) {return .Invalid_Model}
        if m==0 {continue}
        active+=1
        for k in 0..<3 {lo[k]=min(lo[k],src[i][k]);hi[k]=max(hi[k],src[i][k])}
    }
    if active==0 {return .Invalid_Model}
    step:=(hi-lo+2e-6)/f32(n-1)
    lo-=1e-6
    rows:=ue_alloc(UE_Row,active,a) or_return
    defer delete(rows,a)
    count:=n*n*n
    edges:=ue_alloc(UE_Edge,3*n*n*(n-1),a) or_return
    defer delete(edges,a)
    offset:=ue_alloc(V3,count,a) or_return
    defer delete(offset,a)
    work:=ue_alloc(UE_CG,count,a) or_return
    defer delete(work,a)
    index:=0
    for i in 0..<count {
        for stride in ([3]int{1,n,n*n}) {
            if (i/stride)%n==n-1 {continue}
            edges[index]={i,i+stride,1}
            index+=1
        }
    }
    index=0
    for m,i in mask {
        if m==0 {continue}
        r:=ue_grid_row(src[i],lo,step,n)
        r.target=m*(dst[i]-src[i])
        r.weight=100 // GridDeformation boundary weight 10, squared in A' A.
        rows[index]=r
        index+=1
    }
    ue_solve(rows,edges,work,offset,100) or_return
    for j,i in joints {
        if !bounded(j.rest) {return .Invalid_Model}
        out[i]=j.rest
        if j.inactive {continue}
        if j.copy_delta {
            if j.driver<0 || j.driver>=len(joints) || joints[j.driver].copy_delta {
                return .Invalid_Model
            }
            continue
        }
        if len(j.target_faces)>0 {
            out[i]=ue_joint_center(j,a) or_return
        } else if len(j.source)>0 && len(j.target)==0 {
            if !ue_valid(j.source) {return .Invalid_Geometry}
            center:V3
            for p in j.source {center+=p}
            r:=ue_grid_row(center/f32(len(j.source)),lo,step,n)
            for v,k in r.id {out[i]+=offset[v]*r.w[k]}
        } else if len(j.target)>0 {
            if !ue_valid(j.source) || !ue_valid(j.target) {return .Invalid_Geometry}
            for w in j.weights {if !(w>=0 && w<=1) {return .Invalid_Model}}
            fit,ok:=rigid_fit(j.source,j.target,j.weights)
            if !ok {return .Invalid_Geometry}
            out[i]=rigid_point(&fit,j.rest,fit.scale)
        } else {
            r:=ue_grid_row(j.rest,lo,step,n)
            for v,k in r.id {out[i]+=offset[v]*r.w[k]}
        }
        if !bounded(out[i]) {return .Invalid_Geometry}
    }
    for j,i in joints {
        if !j.copy_delta || j.inactive {continue}
        out[i]=j.rest+(out[j.driver]-joints[j.driver].rest)
        if !bounded(out[i]) {return .Invalid_Geometry}
    }
    return .None
}

// JointTranslationDeltaFromTargetShape. Use a local deterministic stream and solve
// [x y z 1] c = |p|^2 by incremental QR in coordinates relative to the joint.
@(private)
ue_joint_center :: proc(j:UE_Joint,a:mem.Allocator) -> (center:V3,err:Eval_Error) {
    surface:=ue_surface(j.target,j.target_faces,a) or_return
    defer ue_release(&surface,a)
    points:[1500]V3
    distances:[1500]f32
    count:=0
    seed:=u32(1234)
    for _ in 0..<len(points) {
        direction:V3
        for &x in direction {
            seed=seed*196314165+907633515
            x=f32(seed>>8)/8388608-1
        }
        direction=unit(direction)
        ray:=spatial.bvh_ray(&surface.tree,j.rest,direction,400)
        for items in spatial.bvh_ray_next(&ray) {
            for id in items {
                t:=surface.tris[id]
                d,_,hit:=mm.ray_triangle({j.rest,direction},
                                         {j.target[t.x],j.target[t.y],j.target[t.z]})
                if hit && d>0 && d<ray.max_fraction {ray.max_fraction=d}
            }
        }
        if ray.max_fraction<400 {
            points[count]=direction*ray.max_fraction
            distances[count]=ray.max_fraction
            count+=1
        }
    }
    if count<4 {return {},.Invalid_Target}
    slice.sort(distances[:count])
    cutoff:=1.4*distances[count/2]
    qr:[4][5]f64
    sum:V3
    kept:=0
    for p in points[:count] {
        if linalg.length(p)>=cutoff {continue}
        sum+=p
        kept+=1
        row:=[5]f64{f64(p.x),f64(p.y),f64(p.z),1,f64(linalg.dot(p,p))}
        for k in 0..<4 {
            x,y:=qr[k][k],row[k]
            d:=math.sqrt(x*x+y*y)
            if d==0 {continue}
            for c in k..<5 {
                u,v:=qr[k][c],row[c]
                qr[k][c],row[c]=(x*u+y*v)/d,(x*v-y*u)/d
            }
        }
    }
    if kept<4 {return {},.Invalid_Target}
    if j.use_centroid {return j.rest+sum/f32(kept),.None}
    solution:[4]f64
    for k:=3;k>=0;k-=1 {
        if abs(qr[k][k])<1e-10 {return {},.Invalid_Target}
        rhs:=qr[k][4]
        for c in k+1..<4 {rhs-=qr[k][c]*solution[c]}
        solution[k]=rhs/qr[k][k]
    }
    return j.rest+0.5*V3{f32(solution.x),f32(solution.y),f32(solution.z)},.None
}
