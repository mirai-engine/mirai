package creatures

random_unit :: proc(state:^u32) -> f32 {
    state^=state^*1664525+1013904223
    return f32(state^>>8)/16777216
}

white :: V{1,1,1}

// Curve a bundle through the local hair field. The clump's base is buried
// below the surface and all six vertices inherit the same skin weights.
bundle :: proc(m:^Builder, p,n,flow,c:V, width,length,lift,bend:f32, tile:int,
               ids:[4]u16, weights:[4]f32, feather:bool) {
    u:=unit(cross(flow,n))
    if norm(u)<0.5 {return}
    t:=cross(n,u)
    start:=u32(len(m.points))
    rows:=2 if feather else 4
    for i in 0..=2 {
        s:=f32(i)*0.5
        offset:=s*length*t+n*(s*lift*(1.77-0.77*s)-0.073*(1-s))+u*(s*s*bend)
        w:=width*(1-0.53*s*s)
        if feather {w*=1.07-0.15*s}
        shade:=0.92+0.32*s
        if feather {shade=0.81+0.55*s+0.22*ease(3*s-2)}
        for j in 0..<2 {
            sign:=f32(2*j-1)
            pos:=p+offset+(u+n*(sign*0.11*bend))*w*sign
            // Long guard hairs bend along the ground at the tip of the tail.
            if pos.y<1.1 {pos.y=0.14+0.96*ease((pos.y+1.3)/2.4)}
            idx:=vertex(m,pos,vmin(c*shade,white),0)
            m.uv[idx]={(f32(tile%4)+0.006+0.988*f32(j))/4,(f32(tile/4)+0.006+0.988*s)/f32(rows)}
            m.ids[idx]=ids
            m.weights[idx]=weights
        }
    }
    quad(&m.coat,start,start+1,start+3,start+2)
    quad(&m.coat,start+2,start+3,start+5,start+4)
    append(&m.fibers,Fiber{start,6,n,0.32 if feather else 0.16})
}

groom :: proc(m:^Builder,root:u32,p,n:V,state:^u32) {
    head:=(p-m.neck)/m.dna.traits["head_size"]
    face:=ease((head.z+2.4)/6)*ease((head.y+14)/7)
    feather:=m.plan.coat=="feathers"
    amount:=m.dna.traits["cover"]
    if p.y<1.8 || (feather && p.y<19) {return}
    eye:=m.dna.parts["head"]
    if head.z>5 && head.y> -13 {
        if eye=="dog" {
            if head.z>23 || head.y<0.4 {return}
        } else if eye=="raptor" {
            if head.z>11.73 || head.y<3 {return}
            if norm(V{abs(head.x)-5,head.y-6.41,head.z-9.51})<2.31 {return}
        } else {return}
    }
    if eye=="dog" && head.z>8 {
        orbit:=V{abs(head.x)-4.12,(head.y-8.07)*1.19,(head.z-13.76)*0.57}
        if norm(orbit)<2.08 {return}
    }
    if head.z>5 && eye=="dog" && head.y>11.19 && abs(head.x)>3.5 && head.z<7.5 {return}

    growth:=noise3(p*0.158,u32(m.dna.seed))
    r:=random_unit(state)
    s:=random_unit(state)
    len_scale:=(0.68+0.54*r+0.22*growth)*(0.44+amount*0.67)
    // Throat hairs descend, the saddle sweeps toward the tail, and the short
    // hairs over the stop and forehead point away from the muzzle.
    low:=ease((35-p.y)/12)*max(ease((p.z+44)/8),ease((abs(p.x)-4)/3))
    bib:=ease((p.z-7+growth*2.7)/24)*ease((63-p.y+growth*2.1)/17)*(1-low)
    tail:=ease((-p.z-31*m.dna.traits["length"])/12)*ease((8.31-abs(p.x))/4)
    flow:=V{0.12*growth,-0.39+0.23*growth,-1}
    flow=mix(flow,{0.13*growth,-1,-0.21},low)
    flow=mix(flow,{0.031*p.x,-1,-0.64+0.29*growth},bib)
    flow=mix(flow,{0.03*p.x,-0.84,-1},tail)
    flow=mix(flow,{head.x*0.089,-0.17+0.51*n.y,-1},face*ease((head.y+6)/8))
    if eye=="dog" && head.y>5 {
        flow=mix(flow,V{head.x*0.31,0.57+0.57*n.y,-0.63},face*ease((head.y-4)/5))
    }
    swing:=unit(cross(flow,n))
    flow+=swing*((s-0.5)*0.58+0.23*growth)
    length:=len_scale*(1.99+1.23*bib+2.43*tail-0.86*low)*(1-0.57*face*ease((head.y+3.4)/6.5))
    width:=min(0.157,length*0.127)*(0.71+0.53*random_unit(state))
    lift:=(0.31+0.48*tail+0.27*bib-0.19*low)*(1-0.57*face)*(0.68+0.61*r)*amount
    c:=m.colors[root]*(0.91+random_unit(state)*0.42)
    if feather {
        length=len_scale*(4.2+1.54*tail)*(1-0.71*face)
        width=min(1.09,length*0.34)*(0.82+0.35*s)
        if p.z>16 && p.y>53 {
            width*=0.62
            length*=0.92
        }
        lift=(0.51+0.39*r)*amount*(1-0.66*face)
        c=mix(c,m.plan.palette[2],0.05*ease((s-0.75)*4))
        if p.z>15 && p.y>39 && n.z>0.12 && abs(p.x)<8.14 && s>0.71 {
            c=mix(c,m.plan.palette[1],0.96)
            width*=0.51
            length*=1.14
        }
    } else {
        c=mix(c,m.plan.palette[0],tail*0.047*r)
        c*=1.05+0.16*growth
        if r>0.93 && p.y>36 {c=mix(c,m.plan.palette[2],(r-0.93)*0.28)}
    }
    tile:=int(random_unit(state)*f32(8 if feather else 16))
    bundle(m,p,n,flow,c,width,length,lift,width*(0.55-s)*0.62,tile,m.ids[root],m.weights[root],feather)
}

cover :: proc(m:^Builder) -> bool {
    count:=len(m.points)
    normals:=make([]V,count)
    for i:=0;i<len(m.skin);i+=3 {
        a,b,c:=m.skin[i],m.skin[i+1],m.skin[i+2]
        n:=cross(m.points[b]-m.points[a],m.points[c]-m.points[a])
        normals[a]+=n; normals[b]+=n; normals[c]+=n
    }
    for pair in m.ventral_seam {
        n:=normals[pair[0]]+normals[pair[1]]
        normals[pair[0]]=n; normals[pair[1]]=n
    }
    for &n,i in normals {
        n=unit(n)
        append(&m.base_normals,n)
        m.colors[i]=paint(m,m.points[i],n)
    }
    if m.clay || m.dna.traits["cover"]==0 {return true}
    map_body(m,normals)
    if m.plan.coat!="fur" && m.plan.coat!="feathers" {return true}
    state:=u32(m.dna.seed)
    levels:=[3]f32{1.22,3.98,6.92}
    density:=levels[m.detail]*m.dna.traits["cover"]
    if density<=0 {return true}
    if m.plan.coat=="feathers" {density*=0.38}
    // Sample by area in rest space. Random barycentric roots break the
    // regular grid produced by the implicit surface.
    for i:=0;i<len(m.skin);i+=3 {
        a,b,c:=m.skin[i],m.skin[i+1],m.skin[i+2]
        p:=m.points[a]
        u,v:=m.points[b]-p,m.points[c]-p
        local:=density
        if m.plan.coat=="fur" {
            head:=ease((p.y-m.neck.y+15)/15)*ease((p.z-m.neck.z+8)/11)
            local*=1+2.21*head
        }
        samples:=int(0.5*norm(cross(u,v))*local+random_unit(&state))
        if len(m.points)+6*samples>2_000_000 {return false}
        for _ in 0..<samples {
            s,t:=random_unit(&state),random_unit(&state)
            if s+t>1 {s=1-s;t=1-t}
            normal:=unit(m.base_normals[a]*(1-s-t)+m.base_normals[b]*s+m.base_normals[c]*t)
            root:=a
            if s>1-s-t && s>=t {root=b}
            if t>1-s-t && t>s {root=c}
            groom(m,root,p+u*s+v*t,normal,&state)
        }
    }
    return true
}
