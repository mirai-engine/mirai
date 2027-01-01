package eval

// Adapted from Epic Games' SnapConformer and SnapConformerRigid.
// Copyright Epic Games, Inc. All Rights Reserved. Unreal Engine EULA applies.
import pq "core:container/priority_queue"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import mm "mirai:std/math"

UE_Snap_Stats :: struct {islands,rigid,strips,frames:int}

@(private)
UE_Point :: struct {x:f32,id:int}
@(private)
UE_Link :: struct {id,next:int}
@(private)
UE_Label :: struct {distance:f32,vertex,root,parent:int}
@(private)
UE_Node :: struct {
    parent,head,base,count:int,
    labels:[4]UE_Label,
}
@(private)
UE_Slot :: struct {island,ref,id:int}
@(private)
UE_Motion :: struct {fit:Rigid_Fit,rotates:bool}

@(private)
ue_root :: proc(nodes:[]UE_Node,i:int) -> int {
    v:=i
    for nodes[v].parent!=v {
        nodes[v].parent=nodes[nodes[v].parent].parent
        v=nodes[v].parent
    }
    return v
}

@(private)
ue_connect :: proc(nodes:[]UE_Node,links:[]UE_Link,cursor:^int,i,j:int) {
    x,y:=ue_root(nodes,i),ue_root(nodes,j)
    nodes[x].parent=y
    links[cursor^]={j,nodes[i].head}
    nodes[i].head=cursor^+1
    links[cursor^+1]={i,nodes[j].head}
    nodes[j].head=cursor^+2
    cursor^+=2
}

@(private)
ue_order :: proc(pos:[]V3,order:[]UE_Point) {
    for p,i in pos {order[i]={p.x,i}}
    slice.sort_by(order,proc(a,b:UE_Point)->bool {
        return a.x<b.x || (a.x==b.x && a.id<b.id)
    })
}

@(private)
ue_near :: proc(pos:[]V3,order:[]UE_Point,p:V3) -> int {
    // UE_KINDA_SMALL_NUMBER in cm, converted to Mirai metres.
    eps :: 1e-6
    lo,hi:=0,len(order)
    for lo<hi {
        mid:=(lo+hi)/2
        if order[mid].x<p.x-eps {lo=mid+1} else {hi=mid}
    }
    best,id:=f32(eps*eps),-1
    for v in order[lo:] {
        if v.x>p.x+eps {break}
        d:=pos[v.id]-p
        sq:=linalg.dot(d,d)
        if sq<best || (sq==best && v.id<id) {best,id=sq,v.id}
    }
    return id
}

@(private)
ue_frame :: proc(pos,norm:[]V3,weld:[]int,b:Wrap_Binding) -> (basis:[3]V3,ok:bool) {
    z:V3
    for v,k in b.tri {z+=b.bary[k]*norm[weld[v]]}
    x:=linalg.cross(z,pos[b.tri.z]-pos[b.tri.x])
    if linalg.dot(z,z)<1e-8 || linalg.dot(x,x)<1e-20 {return}
    basis[2],basis[0]=unit(z),unit(x)
    basis[1]=unit(linalg.cross(basis[2],basis[0]))
    return basis,true
}

// For a floating island use the closest pair (island seed, mapped anchor).
// The centroid correction only applies to roots with their own mapped vertices.
@(private)
ue_motion :: proc(group,all:[]UE_Slot,pos,src,dst,sn,dn:[]V3,tris:[]Tri,
                  weld,heads:[]int,adj:[]UE_Link) -> (motion:UE_Motion) {
    f:=&motion.fit
    mapped:=group[0].ref>=0
    center:V3
    candidates:=group
    if mapped {
        for v in group {f.source+=pos[v.id];f.target+=dst[v.ref]}
        f.source/=f32(len(group))
        f.target/=f32(len(group))
        center=f.source
    } else {
        best:=f32(1e30)
        for v in group {
            for anchor,i in all {
                if anchor.ref<0 {continue}
                d:=pos[v.id]-pos[anchor.id]
                sq:=linalg.dot(d,d)
                if sq<best {
                    best,center=sq,pos[v.id]
                    candidates=all[i:i+1]
                    f.source,f.target=pos[anchor.id],dst[anchor.ref]
                }
            }
        }
    }
    if len(tris)==0 {return}
    best:=f32(1e30)
    binding:Wrap_Binding
    for v in candidates {
        for h:=heads[weld[v.ref]];h!=0;h=adj[h-1].next {
            t:=tris[adj[h-1].id]
            a,b,c:=src[t.x],src[t.y],src[t.z]
            q:=mm.closest_point_triangle(center,{a,b,c})
            delta:=center-q
            d:=linalg.dot(delta,delta)
            if d>=best {continue}
            normal:=linalg.cross(b-a,c-a)
            area:=linalg.dot(normal,normal)
            u:=linalg.dot(linalg.cross(q-a,c-a),normal)/area
            w:=linalg.dot(linalg.cross(b-a,q-a),normal)/area
            binding={tri=t,bary={1-u-w,u,w}}
            best=d
        }
    }
    if best==1e30 {return}
    rest,ok:=ue_frame(src,sn,weld,binding)
    driven,valid:=ue_frame(dst,dn,weld,binding)
    if ok && valid {
        motion.rotates=true
        f.v,f.u=rest,driven
        if !mapped {f.source,f.target=bary_point(src,binding),bary_point(dst,binding)}
    }
    return
}

@(private)
ue_move :: proc(m:^UE_Motion,p:V3) -> V3 {
    if m.rotates {return rigid_point(&m.fit,p)}
    return p+(m.fit.target-m.fit.source)
}

@(private)
ue_seen :: proc(v:^UE_Node,root:int) -> bool {
    if v.count==4 {return true}
    for l in v.labels[:v.count] {if l.root==root {return true}}
    return false
}

// Settle up to four geodesic labels. The fourth sets the compact support radius of
// the other three. Past half the median root spacing inherit the parent's base.
@(private)
ue_strip :: proc(group:[]UE_Slot,roots:[]UE_Motion,nodes:[]UE_Node,links:[]UE_Link,
                 pos,out:[]V3,a:mem.Allocator) -> Eval_Error {
    spacing:=ue_alloc(f32,len(roots),a) or_return
    defer delete(spacing,a)
    for root,i in roots {
        spacing[i]=1e30
        for other,j in roots {
            if j!=i {
                spacing[i]=min(spacing[i],linalg.length(root.fit.source-other.fit.source))
            }
        }
    }
    slice.sort(spacing)
    radius:=0.5*spacing[len(roots)/2]
    queue:pq.Priority_Queue(UE_Label)
    less:=proc(x,y:UE_Label)->bool {
        return x.distance<y.distance || (x.distance==y.distance && x.root<y.root)
    }
    if pq.init(&queue,less,pq.default_swap_proc(UE_Label),len(group),a)!=nil {
        return .Out_Of_Memory
    }
    defer pq.destroy(&queue)
    id:=-1
    for v,i in group {
        if v.ref<0 {break}
        if i==0 || group[i-1].ref!=v.ref {id+=1}
        if pq.push(&queue,{0,v.id,id,-1})!=nil {return .Out_Of_Memory}
    }
    for pq.len(queue)>0 {
        l:=pq.pop(&queue)
        v:=&nodes[l.vertex]
        if ue_seen(v,l.root) {continue}
        if v.count==0 {
            v.base=l.vertex
            if l.parent>=0 && l.distance>radius {v.base=nodes[l.parent].base}
        }
        v.labels[v.count]=l
        v.count+=1
        for h:=v.head;h!=0;h=links[h-1].next {
            j:=links[h-1].id
            if ue_seen(&nodes[j],l.root) {continue}
            d:=l.distance+linalg.length(pos[j]-pos[l.vertex])
            if pq.push(&queue,{d,j,l.root,l.vertex})!=nil {return .Out_Of_Memory}
        }
    }
    for slot in group {
        if slot.ref>=0 {continue}
        base:=&nodes[nodes[slot.id].base]
        count:=min(3,base.count)
        if count==0 {return .Invalid_Geometry}
        cutoff:=base.count>3 ? base.labels[3].distance : 1.5*base.labels[count-1].distance+1e-6
        weights:[3]f32
        total:=f32(0)
        for l,k in base.labels[:count] {
            d:=max(l.distance,1e-6)
            w:=max(cutoff-d,0)/max(cutoff*d,1e-20)
            weights[k]=w*w
            total+=weights[k]
        }
        out[slot.id]={}
        for l,k in base.labels[:count] {
            w:=total>0 ? weights[k]/total : 1/f32(count)
            out[slot.id]+=w*ue_move(&roots[l.root],pos[slot.id])
        }
    }
    return .None
}

// force_rigid keeps even mapped vertices on a single transform per welded component.
// Default lash behavior snaps every mapped vertex exactly, even on a stretching lid.
ue_snap :: proc(src,dst:[]V3,tris:[]Tri,pos:[]V3,faces:[]Tri,out:[]V3,a:mem.Allocator,
                force_rigid:=false,frame_output:[]Rigid_Fit=nil) ->
                (stats:UE_Snap_Stats,err:Eval_Error) {
    n,m:=len(pos),len(src)
    if !ue_valid(src,tris) || !ue_valid(dst) || !ue_valid(pos,faces) || m!=len(dst) ||
       n!=len(out) || raw_data(pos)==raw_data(out) || raw_data(dst)==raw_data(out) ||
       raw_data(src)==raw_data(out) {return {},.Invalid_Model}
    order:=ue_alloc(UE_Point,max(m,n),a) or_return
    defer delete(order,a)
    ue_order(src,order[:m])
    slots:=ue_alloc(UE_Slot,n,a) or_return
    defer delete(slots,a)
    mapped:=0
    for p,i in pos {
        ref:=ue_near(src,order[:m],p)
        slots[i]={i,ref,i}
        if ref>=0 {mapped+=1;out[i]=dst[ref]}
    }
    if mapped==0 {return {},.Invalid_Target}
    if len(faces)==0 || len(tris)==0 {
        for v in slots {
            if v.ref>=0 {continue}
            motion:=ue_motion(slots[v.id:v.id+1],slots,pos,src,dst,nil,nil,nil,
                              nil,nil,nil)
            out[v.id]=ue_move(&motion,pos[v.id])
        }
        return {islands=n,frames=n},.None
    }
    weld:=ue_alloc(int,m,a) or_return
    defer delete(weld,a)
    heads:=ue_alloc(int,m,a) or_return
    defer delete(heads,a)
    adj:=ue_alloc(UE_Link,3*len(tris),a) or_return
    defer delete(adj,a)
    sn:=ue_alloc(V3,m,a) or_return
    defer delete(sn,a)
    dn:=ue_alloc(V3,m,a) or_return
    defer delete(dn,a)
    for p,i in src {weld[i]=ue_near(src,order[:m],p)}
    for t,i in tris {
        x,y:=src[t.y]-src[t.x],src[t.z]-src[t.x]
        normal:=linalg.cross(x,y)
        if linalg.dot(normal,normal)<=1e-8*linalg.dot(x,x)*linalg.dot(y,y) {continue}
        moved:=linalg.cross(dst[t.y]-dst[t.x],dst[t.z]-dst[t.x])
        for v,k in t {
            j:=weld[v]
            adj[3*i+k]={i,heads[j]}
            heads[j]=3*i+k+1
            sn[j]+=normal
            dn[j]+=moved
        }
    }
    for &v,i in sn {
        if linalg.dot(v,v)>1e-20 {v=unit(v)}
        if linalg.dot(dn[i],dn[i])>1e-20 {dn[i]=unit(dn[i])}
    }
    nodes:=ue_alloc(UE_Node,n,a) or_return
    defer delete(nodes,a)
    links:=ue_alloc(UE_Link,6*len(faces)+2*n,a) or_return
    defer delete(links,a)
    for &v,i in nodes {v.parent=i}
    cursor:=0
    for t in faces {
        for v,k in t {ue_connect(nodes,links,&cursor,int(v),int(t[(k+1)%3]))}
    }
    ue_order(pos,order[:n])
    for p,i in pos {
        j:=ue_near(pos,order[:n],p)
        if j!=i {ue_connect(nodes,links,&cursor,i,j)}
    }
    for &v in slots {v.island=ue_root(nodes,v.id)}
    slice.sort_by(slots,proc(x,y:UE_Slot)->bool {
        if x.island!=y.island {return x.island<y.island}
        if x.ref!=y.ref {return u32(x.ref)<u32(y.ref)}
        return x.id<y.id
    })
    roots:=ue_alloc(UE_Motion,n,a) or_return
    defer delete(roots,a)
    for start:=0;start<n; {
        end:=start+1
        for end<n && slots[end].island==slots[start].island {end+=1}
        group:=slots[start:end]
        stats.islands+=1
        start=end
        count:=0
        center:V3
        low,high:=V3{101,101,101},V3{-101,-101,-101}
        for v in group {
            if v.ref<0 {break}
            p:=pos[v.id]
            center+=p
            count+=1
            for k in 0..<3 {low[k]=min(low[k],p[k]);high[k]=max(high[k],p[k])}
        }
        center/=f32(max(1,count))
        reach:=f32(0)
        for v in group {reach=max(reach,linalg.length(pos[v.id]-center))}
        strip:=!force_rigid && count>1 && group[0].ref!=group[count-1].ref &&
               linalg.length(high-low)>0.5*reach
        frames:=0
        rotates:=false
        for first:=0;first<max(count,1); {
            last:=count==0 ? len(group) : count
            if strip {
                last=first+1
                for last<count && group[last].ref==group[first].ref {last+=1}
            }
            roots[frames]=ue_motion(group[first:last],slots,pos,src,dst,sn,dn,tris,
                                    weld,heads,adj)
            rotates=rotates || roots[frames].rotates
            frames+=1
            first=last
        }
        if len(frame_output)>0 {
            if stats.frames+frames>len(frame_output) {return {},.Invalid_Target}
            for root,i in roots[:frames] {frame_output[stats.frames+i]=root.fit}
        }
        stats.frames+=frames
        if rotates {stats.rigid+=1}
        if strip {
            stats.strips+=1
            ue_strip(group,roots[:frames],nodes,links,pos,out,a) or_return
        } else {
            for v in group {
                if force_rigid || v.ref<0 {out[v.id]=ue_move(&roots[0],pos[v.id])}
            }
        }
    }
    if !ue_valid(out) {return {},.Invalid_Geometry}
    return
}
