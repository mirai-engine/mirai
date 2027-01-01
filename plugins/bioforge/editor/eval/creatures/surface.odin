package creatures

// Sample only the narrow box occupied by each muscle or bone envelope.
// The metric follows the ellipsoid, including tapered links between joints.
distance :: proc(f:Envelope,p:V) -> (f32,f32) {
    if f.parent==f.joint {
        return (norm((p-f.a)/f.ra)-1)*min(f.ra.x,f.ra.y,f.ra.z),0
    }
    inv:=V{2,2,2}/(f.ra+f.rb)
    axis:=(f.b-f.a)*inv
    t:=clamp(dot((p-f.a)*inv,axis)/max(1e-8,dot(axis,axis)),0,1)
    // Minimize the local squared radius of a point along a tapered sweep.
    // A projection onto the axis alone puts a crease at each end cap.
    for _ in 0..<2 {
        r:=f.ra+(f.rb-f.ra)*t
        offset:=(p-f.a-(f.b-f.a)*t)/r
        tangent:=(f.b-f.a+offset*(f.rb-f.ra))/r
        t=clamp(t+dot(offset,tangent)/max(dot(tangent,tangent),0.001),0,1)
    }
    radius:=f.ra+(f.rb-f.ra)*t
    return (norm((p-f.a-(f.b-f.a)*t)/radius)-1)*min(radius.x,radius.y,radius.z),t
}

smooth_min :: proc(prev,d,k:f32) -> f32 {
    h:=max(k-abs(d-prev),0)/k
    return min(prev,d)-0.25*k*h*h
}

softness :: proc(f:Envelope) -> f32 {
    return min(2.65,0.38*min(f.rb.x,f.rb.y,f.rb.z))
}

skin_distance :: proc(m:^Builder,p:V) -> f32 {
    if m.profiled {return profile_distance(m,p)}
    d:=f32(100)
    for env in m.fields {
        dist,_:=distance(env,p)
        d=smooth_min(d,dist,softness(env))
    }
    return d
}

// The skin grid, smoothing and relief can move a thin lip farther than
// its radius. Index just the front of the finished mesh in head coordinates.
// A transverse probe then visits a single narrow band of triangles.
face_cell :: proc(m:^Builder,z:f32)->int {
    return clamp(int((z-m.neck.z)/m.dna.traits["head_size"]+6),0,len(m.face_cells)-1)
}

index_face :: proc(m:^Builder) {
    if m.plan.family!="land" {return}
    for i:=0;i<len(m.skin);i+=3 {
        a,b,c:=m.points[m.skin[i]],m.points[m.skin[i+1]],m.points[m.skin[i+2]]
        last:=face_cell(m,max(a.z,b.z,c.z))
        if last==0 {continue}
        for j in face_cell(m,min(a.z,b.z,c.z))..=last {append(&m.face_cells[j],u32(i))}
    }
}

intersect_face :: proc(m:^Builder,origin,dir:V,low,high:f32) -> (V,bool) {
    a,b:=origin.z+low*dir.z,origin.z+high*dir.z
    farthest:=low
    found:=false
    for j in face_cell(m,min(a,b))..=face_cell(m,max(a,b)) {
        for i in m.face_cells[j] {
            p:=m.points[m.skin[i]]
            u:=m.points[m.skin[i+1]]-p
            v:=m.points[m.skin[i+2]]-p
            h:=cross(dir,v)
            det:=dot(u,h)
            if det>= -1e-8 {continue}
            s:=origin-p
            x:=dot(s,h)/det
            if x< -1e-5 || x>1.00001 {continue}
            q:=cross(s,u)
            y:=dot(dir,q)/det
            if y< -1e-5 || x+y>1.00001 {continue}
            t:=dot(v,q)/det
            if t>=farthest && t<=high {
                farthest=t
                found=true
            }
        }
    }
    return origin+dir*farthest,found
}

project :: proc(m:^Builder,origin,dir:V,low,high:f32) -> V {
    if m.plan.family=="land" {
        if hit,ok:=intersect_face(m,origin,dir,low,high);ok {return hit}
    }
    // Analytic fallback also serves the smooth marine profiles.
    a,b:=low,high
    for _ in 0..<12 {
        t:=(a+b)*0.5
        if skin_distance(m,origin+dir*t)<0 {a=t} else {b=t}
    }
    return facial_relief(m,origin+dir*a)
}

Grid :: struct {
    base:V,
    step:f32,
    size:[3]int,
    stride:[3]int,
    field:[]f32,
    nearest:[]u16,
}

grid :: proc(m:^Builder) -> Grid {
    lo,hi:=m.fields[0].a,m.fields[0].a
    for f in m.fields {
        lo=vmin(lo,vmin(f.a-f.ra,f.b-f.rb))
        hi=vmax(hi,vmax(f.a+f.ra,f.b+f.rb))
    }
    steps:=[3]f32{1.20,0.78,0.51}
    step:=steps[m.detail]
    if m.plan.family=="shell" {step*=0.71}
    // Blending can expand overlapping envelopes in world units even as
    // the cell size shrinks. Keep a halo on both sides of the sampled field.
    extra:=max(0,int(3.1/step)-2)
    g:=Grid{step=step,base=lo-V{1,1,1}*(step*(3.42+f32(extra)))}
    count:=1
    for &n,i in g.size {
        n=int((hi[i]-lo[i])/step)+9+2*extra
        g.stride[i]=count
        // The distance, nearest-joint and cell buffers consume ten bytes per cell.
        if n<=0 || count>32_000_000/n {return {}}
        count*=n
    }
    g.field=make([]f32,count)
    g.nearest=make([]u16,count)
    for &v in g.field {v=100}
    budget:=64_000_000
    for f,j in m.fields {
        a:=(vmin(f.a-f.ra,f.b-f.rb)-g.base)/step
        b:=(vmax(f.a+f.ra,f.b+f.rb)-g.base)/step
        blend:=softness(f)
        halo:=max(4,1+int(blend/step))
        budget-=(int(b.x)-int(a.x)+2*halo+2)*(int(b.y)-int(a.y)+2*halo+2)*
                (int(b.z)-int(a.z)+2*halo+2)
        if budget<0 {return {}}
        for z:=max(0,int(a.z)-halo); z<=min(g.size.z-1,int(b.z)+halo+1); z+=1 {
            for y:=max(0,int(a.y)-halo); y<=min(g.size.y-1,int(b.y)+halo+1); y+=1 {
                offset:=z*g.stride.z+y*g.stride.y
                for x:=max(0,int(a.x)-halo); x<=min(g.size.x-1,int(b.x)+halo+1); x+=1 {
                    idx:=offset+x
                    d,_:=distance(f,g.base+V{f32(x),f32(y),f32(z)}*step)
                    prev:=g.field[idx]
                    if d<prev {g.nearest[idx]=u16(j)}
                    g.field[idx]=smooth_min(prev,d,blend)
                }
            }
        }
    }
    return g
}

vertex :: proc(m:^Builder,p,color:V,j:int) -> u32 {
    append(&m.points,p)
    append(&m.uv,[2]f32{(p.z+0.47*p.x)*0.127,(p.y-0.61*p.x)*0.127})
    // Procedural pigment and lighting modulation are linear RGB.
    // Clip saturated highlights before they reach COLOR_0.
    append(&m.colors,vmin(white,vmax(V{},color)))
    append(&m.ids,[4]u16{u16(j),0,0,0})
    append(&m.weights,[4]f32{1,0,0,0})
    return u32(len(m.points)-1)
}

quad :: proc(indices:^[dynamic]u32,a,b,c,d:u32) {
    append(indices,a,b,c,a,c,d)
}

// Surface nets. Use one vertex per sign-changing cell and one oriented
// quad per crossing edge. Negative offsets only reference completed cells.
surface :: proc(m:^Builder) -> (V,string) {
    g:=grid(m)
    if len(g.field)==0 {return {},"skin grid exceeds cell budget"}
    defer delete(g.field)
    defer delete(g.nearest)
    cells:=make([]u32,len(g.field))
    defer delete(cells)
    sx,sy,sz:=g.stride.x,g.stride.y,g.stride.z
    corners:=[8]int{0,sx,sy,sy+sx,sz,sz+sx,sz+sy,sz+sy+sx}
    center:[3]f64
    volume,moving:f64
    for z in 0..<g.size.z-1 {
        for y in 0..<g.size.y-1 {
            for x in 0..<g.size.x-1 {
                i:=x+y*sy+z*sz
                negative:=g.field[i]<0
                if negative {
                    center+=[3]f64{f64(x),f64(y),f64(z)}
                    volume+=1
                    moving+=f64(stance_weight(g.base.y+f32(y)*g.step))
                }
                active:=false
                for c in corners[1:] {
                    if (g.field[i+c]<0)!=negative {active=true; break}
                }
                if !active {continue}
                if min(x,y,z,g.size.x-2-x,g.size.y-2-y,g.size.z-2-z)==0 {
                    return {},"surface touches grid boundary"
                }
                sum:V
                count:f32
                best:=f32(100)
                nearest:=0
                for c,k in corners {
                    d:=g.field[i+c]
                    if abs(d)<best {best=abs(d); nearest=int(g.nearest[i+c])}
                    for step,axis in g.stride {
                        if k&(1<<uint(axis))!=0 {continue}
                        e:=g.field[i+c+step]
                        if (d<0)==(e<0) {continue}
                        q:=V{f32(k&1),f32(k>>1&1),f32(k>>2)}
                        q[axis]=clamp(d/(d-e),0.015,0.985)
                        sum+=q
                        count+=1
                    }
                }
                p:=g.base+(V{f32(x),f32(y),f32(z)}+sum/count)*g.step
                f:=m.fields[nearest]
                if len(m.points)>=400_000 {return {},"skin exceeds vertex budget"}
                v:=vertex(m,p,{},f.joint)
                if f.parent!=f.joint {
                    _,t:=distance(f,p)
                    m.ids[v][1]=u16(f.parent)
                    // The pivot is at the start of a segment.
                    w:=clamp(2*t-1,0,1)*0.50
                    m.weights[v]={w,1-w,0,0}
                }
                cells[i]=v
                for step,axis in g.stride {
                    if (g.field[i+step]<0)==negative {continue}
                    a,b:=g.stride[(axis+1)%3],g.stride[(axis+2)%3]
                    if !negative {a,b=b,a}
                    quad(&m.skin,v,cells[i-a],cells[i-a-b],cells[i-b])
                }
            }
        }
    }
    if volume==0 {return {},"empty body"}
    if !relax(m) {return {},"disconnected skin, reduce limb span or increase body width"}
    m.moving_fraction=f32(moving/volume)
    return g.base+V(center/volume)*g.step,""
}

// Diffuse bind weights along the actual skin so nearby, separate legs
// never influence one another through space.
relax :: proc(m:^Builder) -> bool {
    n:=len(m.points)
    near:=make([][12]u32,n)
    degree:=make([]int,n)
    for i:=0;i<len(m.skin);i+=6 {
        q:=[4]u32{m.skin[i],m.skin[i+1],m.skin[i+2],m.skin[i+5]}
        for a,j in q {
            b:=q[(j+1)%4]
            if degree[a]<12 {near[a][degree[a]]=b; degree[a]+=1}
            if degree[b]<12 {near[b][degree[b]]=a; degree[b]+=1}
        }
    }
    // Traverse the shared quad graph before adding intentionally separate
    // eyes, claws, coat and rigid plates.
    visited:=make([]bool,n)
    queue:=make([dynamic]u32,0,n)
    append(&queue,0)
    visited[0]=true
    for head:=0;head<len(queue);head+=1 {
        j:=queue[head]
        for k in near[j][:degree[j]] {
            if !visited[k] {visited[k]=true;append(&queue,k)}
        }
    }
    if len(queue)!=n {return false}
    mass:=make([]f32,len(m.joints))
    out_p:=make([]V,n)
    out_w:=make([][4]f32,n)
    out_id:=make([][4]u16,n)
    for pass in 0..<3 {
        for p,i in m.points {
            for &v in mass {v=0}
            for w,k in m.weights[i] {mass[m.ids[i][k]]+=w*2}
            avg:=V{}
            for j in near[i][:degree[i]] {
                avg+=m.points[j]
                for w,k in m.weights[j] {mass[m.ids[j][k]]+=w}
            }
            ratio:=f32(0.48) if pass<2 else -0.35
            out_p[i]=p+(avg/f32(max(degree[i],1))-p)*ratio
            total:f32=0
            for k in 0..<4 {
                best:=0
                for w,j in mass {if w>mass[best] {best=j}}
                out_id[i][k]=u16(best)
                out_w[i][k]=mass[best]
                total+=mass[best]
                mass[best]=0
            }
            out_w[i]/=total
        }
        copy(m.points[:],out_p)
        copy(m.weights[:],out_w)
        copy(m.ids[:],out_id)
    }
    return true
}
