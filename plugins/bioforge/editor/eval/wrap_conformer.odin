package eval

import "core:math"
import "core:math/linalg"
import mm "mirai:std/math"
import "mirai:std/spatial"

// CharacterMeshConformer, WrapConformerFarField. Columns store source and target
// singular vectors. Completing both bases by cross product rejects reflections.
Rigid_Fit :: struct {source,target:V3, u,v:[3]V3, scale:f32}

rigid_point :: proc(f:^Rigid_Fit,p:V3,scale:f32=1) -> V3 {
    q:=f.target
    for i in 0..<3 {q+=f.u[i]*(scale*linalg.dot(p-f.source,f.v[i]))}
    return q
}

rigid_fit :: proc(src,dst:[]V3,weights:[]f32) -> (fit:Rigid_Fit,ok:bool) {
    if len(src)!=len(dst) || len(src)!=len(weights) {return}
    total:f32
    for w,i in weights {
        if w<=0 {continue}
        fit.source+=src[i]*w
        fit.target+=dst[i]*w
        total+=w
    }
    if !(total>0) {return}
    fit.source/=total
    fit.target/=total
    variance:f32
    for w,i in weights {
        if w<=0 {continue}
        x,y:=src[i]-fit.source,dst[i]-fit.target
        variance+=w*linalg.dot(x,x)
        for k in 0..<3 {fit.u[k]+=y*(w*x[k])}
    }
    for i in 0..<3 {fit.v[i][i]=1}
    // One-sided Jacobi SVD of sum(w * y * transpose(x)).
    for sweep in 0..<10 {
        changed:=false
        for i in 0..<3 {
            for j in i+1..<3 {
                x,y:=fit.u[i],fit.u[j]
                a,b,c:=linalg.dot(x,x),linalg.dot(y,y),linalg.dot(x,y)
                if abs(c)<=1e-7*math.sqrt(a*b) {continue}
                theta:=0.5*math.atan2(2*c,b-a)
                s,h:=math.sin(theta),math.cos(theta)
                for basis in ([2]^[3]V3{&fit.u,&fit.v}) {
                    basis[i],basis[j]=h*basis[i]-s*basis[j],s*basis[i]+h*basis[j]
                }
                changed=true
            }
        }
        if !changed {break}
    }
    for i in 0..<2 {
        for j in i+1..<3 {
            if linalg.length(fit.u[j])>linalg.length(fit.u[i]) {
                fit.u[i],fit.u[j]=fit.u[j],fit.u[i]
                fit.v[i],fit.v[j]=fit.v[j],fit.v[i]
            }
        }
    }
    a,b:=linalg.length(fit.u[0]),linalg.length(fit.u[1])
    if !(a>1e-12 && b>=a*1e-4) {return}
    fit.u[0],fit.u[1]=fit.u[0]/a,fit.u[1]/b
    n:=linalg.cross(fit.u[0],fit.u[1])
    sign:=linalg.dot(fit.v[2],linalg.cross(fit.v[0],fit.v[1]))
    fit.scale=(a+b+sign*linalg.dot(fit.u[2],n))/variance
    fit.u[2],fit.v[2]=n,linalg.cross(fit.v[0],fit.v[1])
    return fit,true
}

Wrap_Surface :: struct {pos:[]V3, tris:[]Tri, tree:spatial.Bvh}
Wrap_Binding :: struct {tri:Tri, bary,offset:V3, distance:f32}

surface_init :: proc(s:^Wrap_Surface,pos:[]V3,tris:[]Tri) -> Eval_Error {
    if len(tris)==0 {return .Invalid_Geometry}
    s.pos,s.tris=pos,tris
    ids:=([^]u32)(raw_data(tris))[:3*len(tris)]
    if !spatial.bvh_build_triangles(&s.tree,pos,ids,{allocator=context.allocator}) {
        return .Invalid_Geometry
    }
    return .None
}

bary_point :: #force_inline proc(pos:[]V3,b:Wrap_Binding) -> V3 {
    return pos[b.tri[0]]*b.bary.x+pos[b.tri[1]]*b.bary.y+pos[b.tri[2]]*b.bary.z
}

wrap_frame :: proc(pos:[]V3,t:Tri) -> [3]V3 {
    edge:=pos[t[1]]-pos[t[0]]
    x:=unit(edge)
    z:=unit(linalg.cross(edge,pos[t[2]]-pos[t[0]]))
    return {x,linalg.cross(z,x),z}
}

wrap_bind :: proc(s:^Wrap_Surface,p:V3) -> (binding:Wrap_Binding,ok:bool) {
    // Once the closest point is inside the query sphere no omitted box can be closer.
    for radius:=f32(0.008); radius<=512; radius*=2 {
        q:=spatial.bvh_query(&s.tree,{p-radius,p+radius})
        best:=radius*radius
        for {
            items,more:=spatial.bvh_query_next(&q)
            if !more {break}
            for id in items {
                t:=s.tris[id]
                a,b,c:=s.pos[t[0]],s.pos[t[1]],s.pos[t[2]]
                closest:=mm.closest_point_triangle(p,{a,b,c})
                d:=p-closest
                dist:=linalg.dot(d,d)
                if dist>=best {continue}
                n:=linalg.cross(b-a,c-a)
                area:=linalg.dot(n,n)
                if area<1e-20 {continue}
                u:=linalg.dot(linalg.cross(closest-a,c-a),n)/area
                v:=linalg.dot(linalg.cross(b-a,closest-a),n)/area
                binding.tri,binding.bary=t,{1-u-v,u,v}
                for axis,k in wrap_frame(s.pos,t) {binding.offset[k]=linalg.dot(axis,d)}
                best,ok=dist,true
            }
        }
        if ok {binding.distance=math.sqrt(best);return}
    }
    return
}

wrap_point :: proc(b:Wrap_Binding,dst:[]V3,far:V3,inner,outer:f32) -> V3 {
    local:=bary_point(dst,b)
    for axis,k in wrap_frame(dst,b.tri) {local+=axis*b.offset[k]}
    t:=clamp((b.distance-inner)/(outer-inner),0,1)
    return local+(far-local)*(t*t*(3-2*t))
}
