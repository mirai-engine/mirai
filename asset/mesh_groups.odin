package asset


import "mirai:std/geom"
import "core:math/linalg"
import "core:math"



// Partition the body only. The caller marks positions shared by output groups as locked.
@(private)
body_groups :: proc(p:[][3]f32,idx:[]u32) -> (result:[][]u32,ok:bool) {
    if len(idx)==0 || len(idx)%3!=0 {return}
    for x in idx {if int(x)>=len(p) {return}}
    for v in p {for x in v {if !(abs(x)<1e10) {return}}}
    context.allocator=context.temp_allocator
    bound:=geom.meshlets_bound(len(idx),256,42)
    m,e0:=make([]geom.Meshlet,bound)
    v,e1:=make([]u32,len(idx))
    t,e2:=make([]u8,len(idx))
    if e0!=nil || e1!=nil || e2!=nil {return}
    n,e:=geom.meshlets_build(m,v,t,idx,p,256,
        42,128,0,2)
    if e!=.None {return}
    parts,e3:=make([]u32,n)
    sizes,e4:=make([]u32,n)
    remap,e5:=make([]u32,len(p))
    welded,e6:=make([]u32,len(idx))
    if e3!=nil || e4!=nil || e5!=nil || e6!=nil {return}
    if geom.positions_weld(p,0,remap)==0 {return}
    at:=0
    for a,i in m[:n] {
        sizes[i]=3*a.triangle_count
        for local in t[a.triangle_offset:][:sizes[i]] {
            welded[at]=remap[v[a.vertex_offset+u32(local)]]
            at+=1
        }
    }
    count:=1
    if n>8 {
        c,err:=geom.clusters_partition(parts,welded,sizes,p,8)
        if err!=.None {return}
        count=c
    }
    result,e0=make([][]u32,count)
    offsets,e7:=make([]int,count)
    if e0!=nil || e7!=nil {return}
    for k,i in parts {offsets[k]+=int(sizes[i])}
    for &r,i in result {
        r,e0=make([]u32,offsets[i])
        if e0!=nil {return}
        offsets[i]=0
    }
    for a,i in m[:n] {
        k:=parts[i]
        for local in t[a.triangle_offset:][:sizes[i]] {
            result[k][offsets[k]]=v[a.vertex_offset+u32(local)]
            offsets[k]+=1
        }
    }
    return result,true
}

// Keep a cross section at each narrow end of the approximate diameter.
// Three non-collinear witnesses keep a tip from turning into a line.
@(private)
support_lock :: proc(v:[][3]f32, locks:[]geom.Simplify_Vertex) {
    if len(v)<4 {return}
    far :: proc(v:[][3]f32,a:[3]f32) -> (point:[3]f32) {
        best:f32
        point=a
        for b in v {
            d:=linalg.dot(b-a,b-a)
            if d>best {best,point=d,b}
        }
        return
    }
    a:=far(v,v[0])
    b:=far(v,a)
    span:=linalg.length(a-b)
    if span<=1e-8 {return}
    for tip in ([2][3]f32{a,b}) {
        u:=(b-a)/span
        if tip==b {u = -u}
        width:f32
        second,third:=tip,tip
        for p in v {
            if linalg.dot(p-tip,u)>span*0.12 {continue}
            w:=linalg.length(linalg.cross(p-tip,u))
            if w>width {width,second=w,p}
        }
        if width>span*0.24 || width<=0 {continue}
        area:f32
        for p in v {
            if linalg.dot(p-tip,u)>span*0.12 {continue}
            w:=abs(linalg.dot(linalg.cross(p-tip,second-tip),u))
            if w>area {area,third=w,p}
        }
        for p,i in v {if p==tip || p==second || p==third {locks[i]+={.Lock}}}
    }
}

@(private)
grid_point :: proc "contextless" (p:[3]f32,step:f32) -> (result:[3]f32) {
    if step==0 {return p}
    for x,i in p {result[i]=f32(math.round(f64(x)/f64(step)))*step}
    return
}

// Compare multisets of oriented faces, allowing cyclic permutations only.
// Zero step checks exact positions and trims a chain at its first invalid pair.
@(private)
chain_transitions :: proc(chains:[]Chain,step:f32,middle:[3]f32) -> (compatible,ok:bool) {
    V :: [3]f32
    Face :: [3]V
    less :: proc(a,b:V) -> bool {
        for x,i in a {if x!=b[i] {return x<b[i]}}
        return false
    }
    context.allocator=context.temp_allocator
    shared,e0:=make(map[V]int,16)
    targets,e1:=make(map[V]V,16)
    faces,e2:=make(map[Face]int,16)
    if e0!=nil || e1!=nil || e2!=nil {return}
    for c,i in chains {
        for v in c.levels[0].vertices {
            p:=grid_point(v.position,step)
            owner:=shared[p]
            if _,e:=map_insert(&shared,p,i+1 if owner==0 || owner==i+1 else -1);e!=nil {return}
        }
    }
    for &c in chains {
        for j:=0;j+2<len(c.levels);j+=1 {
            clear(&faces)
            clear(&targets)
            valid:=true
            level:=&c.levels[j]
            for v,i in level.vertices {
                a,b:=grid_point(v.position,step),grid_point(level.targets[i].position,step)
                if t,known:=targets[a];known && t!=b || shared[a]==-1 && a!=b {valid=false;break}
                if _,e:=map_insert(&targets,a,b);e!=nil {return}
            }
            for side in 0..<2 {
                l:=c.levels[j+side]
                for i:=0;i<len(l.indices);i+=3 {
                    f:Face
                    for x,k in l.indices[i:i+3] {
                        f[k]=grid_point(l.targets[x].position if side==0 else l.vertices[x].position,step)
                    }
                    if linalg.cross(f[1]-f[0],f[2]-f[0])=={} {continue}
                    if less(f[1],f[0]) && less(f[1],f[2]) {f={f[1],f[2],f[0]}}
                    else if less(f[2],f[0]) {f={f[2],f[0],f[1]}}
                    if _,e:=map_insert(&faces,f,faces[f]+1-2*side);e!=nil {return}
                }
            }
            for _,d in faces {if d!=0 {valid=false;break}}
            if valid {continue}
            if step!=0 {return false,true}
            for &t,i in level.targets {
                t=chain_target_of(level.vertices[i])
                t.position=middle
                if len(level.next)>0 {level.next[i]=NEXT_NONE}
            }
            c.levels[j+1]=c.levels[len(c.levels)-1]
            if resize(&c.levels,j+2)!=nil {return}
            break
        }
    }
    return true,true
}
