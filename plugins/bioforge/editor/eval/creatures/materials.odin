package creatures

import "core:math"

Fiber :: struct {first:u32, count:u32, normal:V, weight:f32}

// Pigment and local occlusion live on the vertices. Only the repeatable
// detail and the cutout contours use a material map.
detail_map :: proc(m:^Builder,name:string) -> Detail_Maps {
    switch name {
    case "Surface":
        coat:=m.plan.coat
        if m.plan.family=="marine" && coat=="scales" {coat="scale"}
        switch coat {
        case "fur","feathers":
            return {albedo=#load("maps/underfur.png"),normal=#load("maps/underfur-n.png"),roughness=#load("maps/underfur-r.png"),strength=0.64}
        case "scales":
            return {albedo=#load("maps/scute.png"),normal=#load("maps/scute-n.png"),roughness=#load("maps/scute-r.png"),strength=0.76}
        case "scale":
            return {albedo=#load("maps/scale.png"),normal=#load("maps/scale-n.png"),roughness=#load("maps/scale-r.png"),strength=0.46}
        case "smooth":
            return {albedo=#load("maps/dermis.png"),normal=#load("maps/dermis-n.png"),roughness=#load("maps/dermis-r.png"),strength=0.28}
        case "shell","chitin":
            return {albedo=#load("maps/cuticle.png"),normal=#load("maps/cuticle-n.png"),roughness=#load("maps/cuticle-r.png"),strength=0.43}
        }
    case "Rostrum":
        if m.dna.parts["head"]=="whale" {
            return {albedo=#load("maps/dermis.png"),normal=#load("maps/dermis-n.png"),roughness=#load("maps/dermis-r.png"),strength=0.33}
        }
        return {albedo=#load("maps/scute.png"),normal=#load("maps/scute-n.png"),roughness=#load("maps/scute-r.png"),strength=0.29}
    case "Carapace":
        if m.plan.family=="land" {
            return {albedo=#load("maps/scute.png"),normal=#load("maps/scute-n.png"),roughness=#load("maps/scute-r.png"),strength=0.52}
        }
        return {albedo=#load("maps/cuticle.png"),normal=#load("maps/cuticle-n.png"),roughness=#load("maps/cuticle-r.png"),strength=0.56}
    case "Features":
        if m.plan.family=="shell" {
            return {albedo=#load("maps/cuticle.png"),normal=#load("maps/cuticle-n.png"),roughness=#load("maps/cuticle-r.png"),strength=0.51}
        }
        if m.plan.id=="whale" {
            return {albedo=#load("maps/dermis.png"),normal=#load("maps/dermis-n.png"),roughness=#load("maps/dermis-r.png"),strength=0.29}
        }
        return {albedo=#load("maps/hide.png"),normal=#load("maps/hide-n.png"),roughness=#load("maps/hide-r.png"),strength=0.32}
    case "Cover":
        if m.plan.coat=="feathers" {return {albedo=#load("maps/vane.png"),cutoff=0.44}}
        return {albedo=#load("maps/tuft.png"),cutoff=0.49}
    case "Flight":
        return {albedo=#load("maps/vane.png"),cutoff=0.47}
    }
    return {}
}

// Keep one UV coordinate per vertex. Duplicate only across changes of
// projection plane. Both copies retain the welded normals and rig weights.
map_body :: proc(m:^Builder,normals:[]V) {
    if m.profiled {return}
    count:=len(m.points)
    index:=make([][6]u32,count)
    defer delete(index)
    for i:=0;i<len(m.skin);i+=3 {
        a,b,c:=m.skin[i],m.skin[i+1],m.skin[i+2]
        n:=normals[a]+normals[b]+normals[c]
        axis:=0
        if abs(n.y)>abs(n.x) {axis=1}
        if abs(n.z)>abs(n[axis]) {axis=2}
        haired:=m.plan.coat=="fur" || m.plan.coat=="feathers"
        if haired {
            center:=(m.points[a]+m.points[b]+m.points[c])/3
            if axis==0 {
                if center.y<32 && abs(center.x)>5 {axis=3}
                else if center.z>m.neck.z-10 && center.y>30 && center.y<m.neck.y+2 {axis=4}
                else if center.z< -36 && abs(center.x)<6 {axis=5}
            }
        }
        for &j in m.skin[i:i+3] {
            if index[j][axis]!=0 {j=index[j][axis]-1;continue}
            v:=j
            p:=m.points[j]
            if index[j]!={} {
                v=vertex(m,p,m.colors[j],0)
                m.ids[v]=m.ids[j]
                m.weights[v]=m.weights[j]
                append(&m.base_normals,normals[j])
            }
            index[j][axis]=v+1
            h:=p.y
            u,w:=h,-p.z
            if axis==1 {u=p.x}
            if axis==2 {u=p.x;w= -h}
            if haired {
                // In each chart U runs across the hairs, V runs along them.
                // Break the chart rather than shearing UVs through a joint.
                switch axis {
                case 0: u=h-0.23*p.z; w= -p.z-0.23*h
                case 3: u=p.z+0.047*h; w= -h
                case 4: u=p.z-0.59*h; w= -h-0.59*p.z
                case 5: u=h-1.61*p.z; w= -1.61*h-p.z
                }
                u+=0.19*noise3(p*0.23,67)
                m.uv[v]={u/17.6,w/17.91}
            } else {
                m.uv[v]={w/19,u/17}
            }
            j=v
        }
    }
}

coated_normals :: proc(m:^Builder,normals:[]V) {
    copy(normals,m.base_normals[:])
    for f in m.fibers {
        for &n in normals[f.first:f.first+f.count] {
            n=unit(mix(f.normal,n,f.weight))
        }
    }
}

// Smooth lattice noise at several scales avoids regular stripes and the
// identical pigment on opposite sides of the animal.
grain_at :: proc(i,j,k:int,seed:u32)->f32 {
    h:=u32(i)*0x8da6b343 ~ u32(j)*0xd8163841 ~ u32(k)*0xcb1ab31f ~ seed*0x9e3779b9
    h=(h ~ (h>>16))*0x7feb352d
    h=(h ~ (h>>15))*0x846ca68b
    return f32((h ~ (h>>16))>>8)*(2.0/16777216.0)-1
}

noise3 :: proc(p:V,seed:u32) -> f32 {
    x,y,z:=int(math.floor(p.x)),int(math.floor(p.y)),int(math.floor(p.z))
    u,v,w:=ease(p.x-f32(x)),ease(p.y-f32(y)),ease(p.z-f32(z))
    g:[4]f32
    for &a,i in g {
        j,k:=y+i%2,z+i/2
        a=grain_at(x,j,k,seed)*(1-u)+grain_at(x+1,j,k,seed)*u
    }
    return (g[0]*(1-v)+g[1]*v)*(1-w)+(g[2]*(1-v)+g[3]*v)*w
}

mottle :: proc(p:V,seed:u32) -> f32 {
    return 0.56*noise3(p,seed)+0.27*noise3(p*2.19,seed+3)+0.17*noise3(p*4.07,seed+7)
}
