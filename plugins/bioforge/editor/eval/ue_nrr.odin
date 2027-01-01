package eval

// Adapted from Epic Games' ICPConstraints, MeshCorrespondenceSearch and GridDeformation.
// Copyright Epic Games, Inc. All Rights Reserved. Unreal Engine EULA applies.
import "core:math/linalg"
import "core:mem"
import "core:slice"

@(private)
UE_Row :: struct {
    id:[8]int,
    w:[8]f32,
    count:int,
    target,normal:V3,
    weight,plane:f32,
}

@(private)
UE_Edge :: struct {i,j:int,weight:f32}

@(private)
UE_CG :: struct {r,p,ap:V3,diag:f32}

@(private)
ue_project :: proc(r:^UE_Row,x:V3) -> V3 {
    return r.weight*((1-r.plane)*x+r.plane*linalg.dot(r.normal,x)*r.normal)
}

// Matrix-free PCG on A' A. Edges are difference rows and grid samples have eight entries.
// x is displacement from rest, so the edge energy preserves the rest differential.
@(private)
ue_solve :: proc(rows:[]UE_Row,edges:[]UE_Edge,c:[]UE_CG,x:[]V3,iterations:int) -> Eval_Error {
    for &v in c {v={}}
    for &r in rows {
        if r.weight==0 {continue}
        d:=r.target
        for i,k in r.id[:r.count] {d-=r.w[k]*x[i]}
        b:=ue_project(&r,d)
        for i,k in r.id[:r.count] {
            c[i].r+=r.w[k]*b
            c[i].diag+=r.weight*r.w[k]*r.w[k]
        }
    }
    for e in edges {
        delta:=e.weight*(x[e.i]-x[e.j])
        c[e.i].r-=delta
        c[e.j].r+=delta
        c[e.i].diag+=e.weight
        c[e.j].diag+=e.weight
    }
    rho:f64
    for &v in c {
        v.diag=1/max(v.diag,1e-12)
        v.p=v.r*v.diag
        rho+=f64(linalg.dot(v.r,v.p))
    }
    limit:=max(1e-20,rho*1e-12)
    for step in 0..<iterations {
        if rho<=limit {break}
        for &v in c {v.ap={}}
        for &r in rows {
            if r.weight==0 {continue}
            d:V3
            for i,k in r.id[:r.count] {d+=c[i].p*r.w[k]}
            b:=ue_project(&r,d)
            for i,k in r.id[:r.count] {c[i].ap+=b*r.w[k]}
        }
        for e in edges {
            delta:=e.weight*(c[e.i].p-c[e.j].p)
            c[e.i].ap+=delta
            c[e.j].ap-=delta
        }
        denom:f64
        for v in c {denom+=f64(linalg.dot(v.p,v.ap))}
        if !(denom>0) {return .Invalid_Geometry}
        alpha:=f32(rho/denom)
        next:f64
        for &v,i in c {
            x[i]+=alpha*v.p
            v.r-=alpha*v.ap
            next+=f64(linalg.dot(v.r,v.r)*v.diag)
        }
        for &v in c {v.p=v.r*v.diag+f32(next/rho)*v.p}
        rho=next
    }
    for v in x {if !bounded(v,200) {return .Invalid_Geometry}}
    return .None
}

@(private)
ue_normals :: proc(pos:[]V3,tris:[]Tri,normals:[]V3) {
    for &n in normals {n={}}
    for t in tris {
        n:=linalg.cross(pos[t.y]-pos[t.x],pos[t.z]-pos[t.x])
        for i in t {normals[i]+=n}
    }
    for &n in normals {if linalg.dot(n,n)>1e-20 {n=unit(n)}}
}

@(private)
ue_border :: proc(tris:[]Tri,border:[]bool,a:mem.Allocator) -> Eval_Error {
    keys:=ue_alloc(u64,3*len(tris),a) or_return
    defer delete(keys,a)
    for t,i in tris {
        for v,k in t {
            w:=t[(k+1)%3]
            keys[3*i+k]=u64(min(v,w))<<32 | u64(max(v,w))
        }
    }
    slice.sort(keys)
    for key,i in keys {
        if (i>0 && keys[i-1]==key) || (i+1<len(keys) && keys[i+1]==key) {continue}
        border[key>>32],border[u32(key)]=true,true
    }
    return .None
}

// TriangleStrain::EvaluateProjectiveStrain with both singular values clamped to one.
// For a 3x2 gradient, polar(F).x is parallel to F.x + F.y cross normal(F).
// Each pair of rows stores the inverse 2D rest frame applied to vertex differences.
@(private)
ue_strain :: proc(rows:[]UE_Row,src,pos:[]V3,faces:[]Tri,stiffness:f32) {
    for t,i in faces {
        e,f:=src[t.y]-src[t.x],src[t.z]-src[t.x]
        length:=linalg.length(e)
        u:=e/length
        shear:=linalg.dot(u,f)
        ortho:=f-u*shear
        height:=linalg.length(ortho)
        if height<1e-10 {continue}
        v:=ortho/height
        dx:=(pos[t.y]-pos[t.x])/length
        dy:=(pos[t.z]-pos[t.x]-dx*shear)/height
        normal:=linalg.cross(dx,dy)
        x,y:=u,v
        if linalg.dot(normal,normal)>1e-16 {
            z:=unit(normal)
            x=unit(dx+linalg.cross(dy,z))
            y=linalg.cross(z,x)
        }
        weight:=0.5*length*height*stiffness
        ratio:=shear/length
        ids:=[8]int{0=int(t.x),1=int(t.y),2=int(t.z)}
        rows[2*i]={id=ids,w={0=-1/length,1=1/length},count=2,target=x-u,weight=weight}
        rows[2*i+1]={id=ids,w={0=(ratio-1)/height,1=-ratio/height,2=1/height},
                     count=3,target=y-v,weight=weight}
    }
}

UE_Pin :: struct {vertex:int,target:V3,weight:f32}

// Coordinates and correspondence radii in metres. Keep the canonical topology throughout
// the continuation from stiff, wide correspondences to local point-to-plane fitting.
ue_nrr :: proc(src:[]V3,faces:[]Tri,target:[]V3,tris:[]Tri,pins:[]UE_Pin,
               out:[]V3,a:mem.Allocator) -> Eval_Error {
    n:=len(src)
    if n!=len(out) || !ue_valid(src,faces) || len(faces)==0 ||
       raw_data(out)==raw_data(src) || raw_data(out)==raw_data(target) {return .Invalid_Model}
    s:=ue_surface(target,tris,a) or_return
    defer ue_release(&s,a)
    border:=ue_alloc(bool,len(target),a) or_return
    defer delete(border,a)
    ue_border(tris,border,a) or_return
    boundary:=ue_alloc(bool,n,a) or_return
    defer delete(boundary,a)
    ue_border(faces,boundary,a) or_return
    tn:=ue_alloc(V3,len(target),a) or_return
    defer delete(tn,a)
    ue_normals(target,tris,tn)
    sn:=ue_alloc(V3,n,a) or_return
    defer delete(sn,a)
    work:=ue_alloc(UE_CG,n,a) or_return
    defer delete(work,a)
    x:=ue_alloc(V3,n,a) or_return
    defer delete(x,a)
    rows:=ue_alloc(UE_Row,n+len(pins)+2*len(faces),a) or_return
    defer delete(rows,a)
    for pin,k in pins {
        if pin.vertex<0 || pin.vertex>=n || !bounded(pin.target) ||
           !(pin.weight>0 && pin.weight<=1e8) {return .Invalid_Target}
        rows[n+k]={id={0=pin.vertex},w={0=1},count=1,weight=pin.weight,
                   target=pin.target-src[pin.vertex]}
    }
    edges:=ue_alloc(UE_Edge,3*len(faces),a) or_return
    defer delete(edges,a)
    distances:=ue_alloc(f32,n,a) or_return
    defer delete(distances,a)
    copy(out,src)
    Level :: struct {stiffness,radius,plane:f32}
    for level in ([4]Level{{8,0.12,0.25},{1,0.05,0.5},{0.1,0.02,0.8},{0.003,0.005,0.95}}) {
        for t,i in faces {
            for v,k in t {
                u,w:=t[(k+1)%3],t[(k+2)%3]
                d,f:=src[u]-src[v],src[w]-src[v]
                area:=linalg.length(linalg.cross(d,f))
                if area<=1e-12 {return .Invalid_Geometry}
                cot:=clamp(linalg.dot(d,f)/area,0,1e4)
                // Rejected rim samples extrapolate along the rim between pins.
                // Preserve tangential differences when interior stiffness is relaxed.
                if boundary[u] && boundary[w] {cot*=max(1,1/level.stiffness)}
                edges[3*i+k]={int(u),int(w),0.5*level.stiffness*cot}
            }
        }
        for step in 0..<8 {
            ue_normals(out,faces,sn)
            count:=0
            for p,i in out {
                rows[i]={}
                b,ok:=wrap_bind(&s,p)
                if !ok || b.distance>level.radius {continue}
                support:=f32(0)
                for v,k in b.tri {if !border[v] {support+=b.bary[k]}}
                if support<=1e-5 {continue}
                normal:=unit(bary_point(tn,b))
                compat:=max(0,2*linalg.dot(normal,sn[i])-1)
                if compat==0 {continue}
                rows[i]={id={0=i},w={0=1},count=1,weight=support*compat*compat,
                         target=bary_point(target,b)-src[i],normal=normal,plane=level.plane}
                distances[count]=b.distance*b.distance
                count+=1
            }
            if count==0 && len(pins)==0 {return .Invalid_Target}
            if count>0 {
                slice.sort(distances[:count])
                cutoff:=max(f32(5e-5),2*distances[count/2])
                for &r,i in rows[:n] {
                    d:=r.target-x[i]
                    w:=max(0,1-linalg.dot(d,d)/cutoff)
                    r.weight*=w*w
                }
            }
            ue_strain(rows[n+len(pins):],src,out,faces,level.stiffness)
            ue_solve(rows,edges,work,x,100) or_return
            change:=f32(0)
            for &p,i in out {
                q:=src[i]+x[i]
                if !bounded(q) {return .Invalid_Geometry}
                change=max(change,linalg.length(q-p))
                p=q
            }
            if change<1e-6 {break}
        }
    }
    return .None
}
