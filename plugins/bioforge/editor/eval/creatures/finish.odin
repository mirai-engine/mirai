package creatures

import "core:math"

DARK :: V{0.012,0.008,0.006}
LIGHT :: V{0.92,0.86,0.70}
mix :: proc(a,b:V,t:f32)->V {return a+(b-a)*clamp(t,0,1)}

ease :: proc(x:f32) -> f32 {
    t:=clamp(x,0,1)
    return t*t*(3-2*t)
}

// Pigment follows the local anatomy. Head markings move with the head
// socket, scaling with the donor even on a different torso.
paint :: proc(m:^Builder,p,n:V)->V {
    pal:=m.plan.palette
    k:=m.dna.traits["pattern"]
    x,y,z:=abs(p.x),p.y,p.z
    seed:=f32(m.dna.seed%1000)*0.061
    grain:=math.sin(x*2.06+y*2.42+z*1.45+seed)*math.sin(z*2.55-y*1.71)
    noise:=grain*0.37+0.48*math.sin(z*1.1+math.sin(y*1.7))*math.sin(y*0.63+x*0.72)
    head:=(p-m.neck)/m.dna.traits["head_size"]
    head.x=abs(head.x)
    mask:=ease((head.z+1)*0.29)*ease((head.y+14)/7)
    shade:=mix(pal[0],pal[1],0.22+0.37*n.y)
    shade=mix(shade,pal[2],-1.37*n.y-0.35)
    if m.plan.coat=="scale" {
        band:=math.sin(0.42*z+0.17*x+0.23*y+noise*0.72)
        shade=mix(shade,pal[1],k*ease((band-0.18)*2.1))
        shade=mix(shade,pal[3],k*ease(1-abs(band-0.22)*6)*0.68)
    }
    if m.plan.coat=="chitin" {
        violet:=ease(0.43+0.46*n.x*n.x+0.24*math.sin(z*0.58+y*0.23)+0.18*noise)
        shade=mix(pal[0],pal[1],violet)
        shade=mix(shade,pal[3],k*ease((math.cos(0.87*z+0.21*y)-0.94)*17)*0.52)
    }
    switch m.plan.id {
    case "dog":
        shade=shepherd_coat(m,p,n,k)
    case "whale","fish":
        shade=marine_color(m,p,n,head,k)
    case "alien":
        shade=vesper_color(m,p,n,k)
    case "raptor":
        shade=raptor_coat(m,p,n,k)
    case "crab":
        shade=mix(pal[0],pal[1],ease((y-15+noise*3)/11))
        shade=mix(shade,pal[2],ease((15-y)/6))
        shade=mix(shade,pal[3],ease(noise*1.5-0.22)*k)
        shade=ventral_tint(m,p,n,shade)
    case "beetle":
        shade=mix(pal[1],pal[0],ease((n.y+0.06)*1.2)*ease((10-z)/4))
        shade=mix(shade,pal[2],0.053*ease(0.7+math.sin(x*3.7))*ease((8-z)/4))
        shade=mix(shade,pal[1],ease(1.25-x*1.72)+ease(1.2-abs(z-8)))
        shade=ventral_tint(m,p,n,shade)
    }
    if mask>0 && m.plan.family=="land" {
        cheek:=mix(pal[0],pal[2],ease((3.2-head.y)/3.6))
        // Phased marks around the orbit and a mask that follows the muzzle.
        if m.dna.parts["head"]=="dog" {
            cheek=shepherd_face(m,p,head,k)
        } else {
            if m.dna.parts["head"]=="raptor" {
                cheek=raptor_face(m,p,head,k)
            } else {
                cheek=vesper_face(m,p,head,k)
            }
        }
        shade=mix(shade,cheek,mask)
    }
    // Approximate local occlusion by the projected solid angles of
    // nearby volumes in front of the tangent plane.
    occlusion:f32
    for env in m.fields {
        delta:=env.b-p
        front:=dot(n,delta)
        if front<=0 {continue}
        r:=min(env.rb.x,env.rb.y,env.rb.z)
        d2:=dot(delta,delta)+0.01
        occlusion+=front/math.sqrt(d2)*r*r/(d2+r*r)
    }
    if m.profiled {occlusion=0.11;noise*=0.44}
    factor:=(1+0.17*noise+0.05*grain)/(1+min(0.95,occlusion*0.68))
    return vmin(white,vmax(V{},shade*factor))
}

// Axial surfaces with explicit poles, so beaks, claws, flukes and plates
// keep their silhouettes even when thinner than a cell of the skin grid.
solid :: proc(m:^Builder,start,end:V,rx,ry,taper:f32,axis,color:V,joint:int,kind:string) {
    dir:=unit(end-start)
    u:=unit(axis-dir*dot(dir,axis))
    if norm(u)<0.5 {u=unit(cross(dir,V{0,1,0}))}
    if norm(u)<0.5 {u=unit(cross(dir,V{0,0,1}))}
    v:=cross(dir,u)
    rings:=8+4*m.detail
    if kind=="nose" {rings*=3}
    count:=u32(rings*2)
    tip:=vertex(m,start,color,joint)
    for i in 1..<rings {
        a:=math.PI*f32(i)/f32(rings)
        t:=0.5-0.5*math.cos(a)
        s:=math.sin(a)*(1-taper*t)
        row:=u32(len(m.points))
        for j in 0..<count {
            b:=2*math.PI*f32(j)/f32(count)
            dx,dy:=math.cos(b),math.sin(b)
            p:=start+(end-start)*t+(u*(rx*dx)+v*(ry*dy))*s
            c:=color
            switch kind {
            case "nose":
                sx,sy:=dx*s,dy*s
                x:=abs(sx)
                p.x=start.x+(p.x-start.x)*(0.98+0.22*sy)
                p.y=start.y+ry*(sy*(1-0.13*sy)+0.095*sx*sx-0.03)
                // Each naris continues around the lateral wing as a slit.
                u:=(x-0.57)/0.31
                v:=(sy+0.09-0.11*u+0.14*u*u)/0.34
                dip:=ease((1.23-u*u-v*v)*1.52)*ease(t*4-2)
                rim:=math.exp(-5*(u*u+v*v-1.24)*(u*u+v*v-1.24))
                philtrum:=math.exp(-x*x*260)*ease(0.79-sy*1.6)
                p.z+=ry*ease(t*3-1.4)*(0.081*rim-0.53*dip-0.083*philtrum)
                c=mix(V{0.022,0.019,0.018},DARK*0.019,dip*1.6+0.71*philtrum)
                c*=1+0.22*noise3(p*3.61,91)
            case "whisker":
                p.y+=ry*5.4*math.sin(t*math.PI)
                c=mix(color,V{0.15,0.102,0.058},t)
            case "digit":
                c=mix(color,m.plan.palette[0],0.65-0.12*dy)
                c*=0.73+0.23*dy-0.31*abs(dx)+0.11*noise3(p*1.78,12)
                c=mix(c,DARK,0.66*ease((-dy-0.49)*2.11))
            case "claw","tooth":
                bend:=math.sin(t*math.PI)
                if kind=="claw" {p.y+=ry*0.88*bend}
                else {p.z+=rx*0.34*bend}
                c=mix(color,DARK,0.36*(1-t)+0.09*math.sin(56*t))
            }
            vertex(m,p,c,joint)
            next:=(j+1)%count
            if i==1 {append(&m.trim,tip,row+next,row+j)}
            else {quad(&m.trim,row-count+j,row-count+next,row+next,row+j)}
        }
    }
    pole:=vertex(m,end,color,joint)
    for i in 0..<count {append(&m.trim,pole-count+i,pole-count+(i+1)%count,pole)}
}

features :: proc(m:^Builder) {
    for f in m.features {
        p,r,q,j:=f.p,f.r,f.q,f.joint
        c:=m.plan.palette[f.tone] if f.tone>=0 else (DARK if f.tone== -1 else LIGHT)
        x:=V{1,0,0}
        if len(f.rim)>0 {shell_plate(m,f);continue}
        if f.kind=="crest" || f.kind=="crown_fan" || f.kind=="fork" {crest(m,f);continue}
        if f.kind=="ray_fin" {rayed_fin(m,f);continue}
        if len(f.sections)>1 {fin(m,f,c);continue}
        switch f.kind {
        case "primary","secondary","covert","rectrix": flight(m,f)
        case "mouth","operculum","pleat": marine_fold(m,f)
        case "sickle": raptor_foot(m,f)
        case "manual_digit": manual_digit(m,f)
        case "webbed_foot": vesper_toes(m,f)
        case "stag_jaw": stag_mandible(m,f)
        case "club","feelers","palp": feelers(m,f)
        case "hook": tarsal_hooks(m,f)
        case "maxilliped": maxilliped(m,f)
        case "scutellum": scutellum(m,f)
        case "chela","movable": chela(m,f)
        case "naris","tympanum": aperture(m,f)
        case "ear": pinna(m,f)
        case "pant": pant(m,f)
        case "lip": lip(m,f)
        case "eye": eye(m,f,c)
        case "nose","digit":
            solid(m,p-V{0,0,r.z},p+V{0,0,r.z},r.x,r.y,0,x,c,j,f.kind)
            if f.kind=="nose" && m.dna.parts["head"]=="dog" && m.dna.traits["cover"]>0 {whiskers(m,f)}
        case "plate": arthropod_limb(m,f)
        case:
            solid(m,p,q,r.x,r.y,r.z,x,c,j,f.kind)
        }
    }
}
