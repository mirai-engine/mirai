package creatures

import "core:math"

// Positions run from tail to snout. The two meridians and the transverse
// half-width are independent to accommodate a flat, asymmetric rostrum.
Profile :: [5]f32 // z, ventral y, dorsal y, half width, transverse skew

slope :: proc(a,b,c:Profile,j:int) -> f32 {
    v:=(b[j]-a[j])/(b[0]-a[0])
    w:=(c[j]-b[j])/(c[0]-b[0])
    if v*w<=0 {return 0}
    return 2*v*w/(v+w)
}

// Shape-preserving Hermite interpolation keeps the narrow tail stock and
// the blunt ends from ringing, even with unequally spaced stations.
profile_at :: proc(m:^Builder,z:f32) -> Profile {
    rows:=m.profile[:]
    last:=len(rows)-1
    i:=0
    for i<last-1 && z>rows[i+1][0] {i+=1}
    a,b:=rows[i],rows[i+1]
    length:=b[0]-a[0]
    t:=clamp((z-a[0])/length,0,1)
    s:=1-t
    p:=a+(b-a)*ease(t)
    p[0]=z
    for j in 1..<5 {
        u,v:=b[j]-a[j],b[j]-a[j]
        if i>0 {u=length*slope(rows[i-1],a,b,j)}
        if i<last-1 {v=length*slope(a,b,rows[i+2],j)}
        p[j]+=s*t*(u*s-v*t)
    }
    return p
}

profile_distance :: proc(m:^Builder,p:V)->f32 {
    if p.z<m.profile[0][0] || p.z>m.profile[len(m.profile)-1][0] {return 100}
    s:=profile_at(m,p.z)
    height:=max(0.001,(s[2]-s[1])*0.5)
    y:=(p.y-(s[1]+s[2])*0.5)/height
    radius:=max(0.001,s[3]*(1+s[4]*clamp(y,-1,1)))
    x:=p.x/radius
    return (math.sqrt(x*x+y*y)-1)*min(height,radius)
}

section_point :: proc(s:Profile,angle:f32)->V {
    v:= -math.cos(angle)
    return {s[3]*math.sin(angle)*(1+s[4]*v),0.5*(s[2]+s[1]+v*(s[2]-s[1])),s[0]}
}

// Scale the three axial modules around their own sockets. Width and
// meridians transition to the receiver over the adjoining donor stations.
join_profiles :: proc(m:^Builder,lib:Library) {
    traits:=m.dna.traits
    scale:=traits["head_size"]
    body:=m.plan.body.profile
    tail:=lib[m.dna.parts["tail"]].tail.profile
    head:=lib[m.dna.parts["head"]].head.profile
    b:=Profile{traits["length"],1,1,traits["breadth"],1}
    front:=body[len(body)-1]*b
    rear:=body[0]*b
    // A short peduncle can end inside the transition zone. Leave the
    // donor pole intact (zero height and width) regardless of body breadth.
    transition:=min(9,-tail[0][0])
    for r in tail[:len(tail)-1] {
        v:=r
        v[0]=rear[0]+r[0]*traits["tail_length"]
        for j in 1..<5 {
            v[j]+=(rear[j]-tail[len(tail)-1][j])*ease(1+r[0]/transition)
        }
        append(&m.profile,v)
    }
    for r in body {append(&m.profile,r*b)}
    for r in head[1:] {
        v:=r
        v[0]=front[0]+r[0]*scale
        for j in 1..<5 {
            q:=scale if j!=4 else f32(1)
            v[j]=r[j]*q+(front[j]-head[0][j]*q)*ease(1-r[0]/11)
        }
        append(&m.profile,v)
    }
    m.profiled=true
}

// Map each ring to adjacent spinal joints. Keep the lower jaw independent
// from the upper skull, including when the head comes from another plan.
bind_ring :: proc(m:^Builder,z:f32)->(u16,u16,f32,u16) {
    left,right,jaw:=0,0,0
    lo,hi:=f32(-1e6),f32(1e6)
    for joint,i in m.joints {
        if joint.name=="jaw" || joint.name=="chin" {
            if jaw==0 || z>=joint.position.z {jaw=i}
            continue
        }
        if joint.position.x!=0 {continue}
        center:=joint.position.z
        if center<=z && center>lo {left=i;lo=center}
        if center>=z && center<hi {right=i;hi=center}
    }
    if lo< -1e5 {left=right}
    if hi>1e5 {right=left}
    t:=f32(0)
    if left!=right {t=ease((z-lo)/(hi-lo))}
    return u16(left),u16(right),t,u16(jaw)
}

aquatic_surface :: proc(m:^Builder,lib:Library)->string {
    join_profiles(m,lib)
    for row,i in m.profile {
        if i>0 && row[0]<=m.profile[i-1][0] {return "unordered section profile"}
        if row[3]<0 || row[1]>row[2] {return "invalid section dimensions"}
    }
    start,end:=m.profile[0],m.profile[len(m.profile)-1]
    sides:=u32(76+48*m.detail)
    if m.plan.id=="whale" || m.dna.parts["head"]=="whale" {sides+=84+42*u32(m.detail)}
    rings:=247+158*m.detail
    if m.dna.parts["head"]=="whale" {rings+=49+36*m.detail}
    rear,_,_,_:=bind_ring(m,start[0])
    tip:=vertex(m,V{0,start[1],start[0]},{},int(rear))
    fish:=m.plan.id=="fish"
    for i in 1..<rings {
        // Cosine spacing devotes more samples to lips and tail insertions.
        z:=start[0]+(end[0]-start[0])*(0.5-0.5*math.cos(math.PI*f32(i)/f32(rings)))
        s:=profile_at(m,z)
        row:=u32(len(m.points))
        a,b,t,jaw:=bind_ring(m,z)
        for j in 0..=sides {
            v:=f32(j)/f32(sides)
            angle:=2*math.PI*f32(j%sides)/f32(sides)
            p:=section_point(s,angle)
            marine_relief(m,&p,angle)
            idx:=vertex(m,p,{},int(a))
            w:=ease((z-m.neck.z)/6)*ease((math.cos(angle)+0.04)*1.92)
            m.ids[idx]={a,b,jaw,0}
            m.weights[idx]={(1-w)*(1-t),(1-w)*t,w,0}
            if a==b {m.ids[idx][1]=0}
            // Slightly oblique scale rows. Compensate for the increased
            // distance between parallels at the widest point of the flank.
            m.uv[idx]={(-z+0.126*p.y+0.014*p.y*p.y)/21.1,4*v-0.063*math.sin(2*angle)}
            if !fish {m.uv[idx]={-z/25.23,v*3}}
            if j==0 {continue}
            if i==1 {append(&m.skin,tip,idx,idx-1)}
            else {quad(&m.skin,idx-sides-2,idx-sides-1,idx,idx-1)}
        }
        append(&m.ventral_seam,[2]u32{row,row+sides})
    }
    front,_,_,_:=bind_ring(m,end[0])
    pole:=vertex(m,V{0,end[2],end[0]},{},int(front))
    for j in 0..<sides {append(&m.skin,pole-sides-1+j,pole-sides+j,pole)}
    if m.dna.parts["head"]=="whale" {rostral_bumps(m)}
    if fish || m.dna.parts["head"]!=m.plan.id {separate_rostrum(m)}
    return ""
}

whale_lip :: proc(z:f32) -> f32 {
    return 1.01+4.38*ease((z-5.21)/8.43)+0.33*math.sin((z-13.4)*0.184)-0.14*ease((z-30)/3)
}

gill_z :: proc(y:f32)->f32 {
    return 0.69+0.033*(y+3.04)*(y+3.04)+0.48*ease((y-3)/4)+0.34*math.sin(0.56*y)
}

pleat_phase :: proc(theta,z:f32) -> f32 {
    a:=min(theta,2*math.PI-theta)
    return a*(40.5+3.21*ease((z-16)/16))+0.15*math.sin(0.41*z+3.71*a)
}

marine_relief :: proc(m:^Builder,p:^V,theta:f32) {
    k:=m.dna.traits["head_size"]
    h:=(p^-m.neck)/k
    if m.plan.id=="whale" {
        // A muscular shoulder fairs into the leading edge of the flipper.
        local:=V{abs(p.x)/m.dna.traits["breadth"],p.y,p.z/m.dna.traits["length"]}
        shoulder:=bulge_at(local,{8.61,-1.38,15.32},{3.46,3.41,5.43})
        p.x*=1+0.116*shoulder
        a:=min(theta,2*math.PI-theta)
        throat:=ease((1.71-a)*3)*ease((p.z+8)*0.12)*ease((30.4-h.z)*0.19)
        groove:=math.pow(0.5+0.5*math.cos(pleat_phase(theta,p.z)),2)
        p.x-=math.sin(theta)*throat*groove*0.16
        p.y+=math.cos(theta)*throat*groove*0.15
    }
    if m.dna.parts["head"]=="whale" && h.z>3 {
        d:=h.y-whale_lip(h.z)
        // The mandibular shelf projects beyond the upper jaw.
        p.x*=1+(0.043*math.exp(-1.23*(d+0.71)*(d+0.71))-0.027*math.exp(-3.94*d*d))*ease((h.z-4)/3)
        ridge:=math.exp(-0.43*h.x*h.x)*ease((h.z-7.6)/4.79)*ease((32-h.z)/3)
        p.y+=ridge*ease((h.y-4.8)/1.42)*k*0.34
    } else if m.dna.parts["head"]=="fish" && h.z>0 {
        d:=h.z-gill_z(h.y)
        p.x*=1+0.037*math.exp(-1.9*(d-0.45)*(d-0.45))*ease((11-abs(h.y))/2)
    }
}

marine_color :: proc(m:^Builder,p,n,h:V,k:f32)->V {
    pal:=m.plan.palette
    seed:=u32(m.dna.seed)
    noise:=mottle(p*0.41,seed)
    grain:=noise3(p*2.11,seed+72)
    y,z:=p.y,p.z/m.dna.traits["length"]
    x:=abs(p.x)
    if m.plan.id=="whale" {
        silvery:=ease(0.48+0.71*noise+0.38*grain+0.15*math.sin(z*0.23))
        c:=mix(pal[1],pal[0],0.09+0.37*silvery)
        c=mix(c,pal[3],k*ease((0.79*grain+noise-0.54)*3.24)*0.27)
        s:=profile_at(m,p.z)
        lat:=clamp((s[1]+s[2]-2*p.y)/max(0.001,s[2]-s[1]),-1,1)
        pale:=ease((lat-0.69+0.13*noise+0.14*grain+0.07*ease((p.z-3)/11))*3.81)
        c=mix(c,pal[2],pale*(0.79+0.16*noise))
        if p.z> -9 {
            a:=math.acos(lat)
            band:=ease((1.71-a)*3)*ease((p.z+8)*0.12)*ease((30.4-h.z)*0.19)
            c*=1-0.57*band*math.pow(0.5+0.5*math.cos(pleat_phase(a,p.z)),2)
        }
        if h.z>0 {
            edge:=h.y-whale_lip(h.z)
            c=mix(c,DARK*0.12,ease((0.6-abs(edge))*2.8)*ease((h.z-4)/4))
            c=mix(c,pal[2],0.34*ease((0.41-abs(edge+0.51)+0.51*noise)*2.18)*ease((h.z-9)/14))
        }
        return c
    }
    tint:=noise*0.096+grain*0.069
    c:=mix(pal[0],pal[2],ease((-y+4)/12))
    c=mix(c,pal[3],0.96*ease((y-5.93+noise*2.93+grain)*0.24)*ease((z+22)/9))
    c=mix(c,V{0.027,0.111,0.224},0.63*ease((y-14.24+noise)/3.05))
    // Five bars curve around the flank and fade short of the belly.
    centers:=[5]f32{16.42,5.21,-6.06,-15.49,-24.06}
    widths:=[5]f32{2.12,2.91,2.72,2.18,1.61}
    bottom:=[5]f32{-11.04,-13.63,-11.27,-8.82,-4.22}
    for center,i in centers {
        bend:=0.0049*y*y-0.076*y+0.42*noise
        distance:=abs(z-center-bend)-widths[i]+0.49*grain+0.29*noise
        stripe:=ease((0.44-distance)/0.93)*ease((y-bottom[i]+grain)/2.68)
        indigo:=mix(pal[1],V{0.017,0.053,0.156},ease((n.y+0.44)*1.23)*0.54)
        c=mix(c,indigo,stripe*(0.52+0.59*k))
    }
    c=mix(c,V{0.037,0.111,0.167},ease((-z-24.63)/7.82)*0.79)
    lateral:=9.44-0.016*(z-3)*(z-3)+0.16*grain
    c=mix(c,V{0.028,0.079,0.095},ease(1.07-abs(y-lateral)*3.64)*ease((z+15.83)/4)*0.36)
    if h.z> -1.5 {
        cheek:=mix(V{0.079,0.147,0.097},V{0.529,0.679,0.766},ease((4-y)/14.12))
        cheek=mix(cheek,V{0.277,0.379,0.402},0.45*ease(0.5+grain+noise))
        rim:=h.z-gill_z(h.y)
        cheek=mix(cheek,V{0.674,0.537,0.389},ease(1.01-abs(rim-1))*0.51)
        arc:=norm(V{0,(h.y+3.12)*1.09,h.z-10.77})
        cheek=mix(cheek,V{0.772,0.49,0.365},ease(1.25-abs(arc-4.48))*ease((-h.y-3.54)/2.1)*0.56)
        cheek=mix(cheek,V{0.159,0.413,0.571},ease(1.29-abs(rim-2.07))*ease((-h.y+1)/3)*0.58)
        cheek=mix(cheek,pal[1],ease((3.16-arc)*2.83)*0.63)
        c=mix(c,cheek,ease((rim+1.04)/2.79))
        c=mix(c,pal[1],0.69*ease((0.63-abs(rim))*2.41)*ease((12-abs(h.y+1.41))/3))
        lip:=h.y+5.28-0.25*(h.z-17)
        c=mix(c,V{0.302,0.452,0.537},ease((h.z-13.43)/4)*ease((2.41-abs(lip))/1.11))
    }
    if z>11.58 && z<20.58 {
        patch:=norm(V{x-7.12,(y+7.16)*0.84,(z-16.09)*0.72})
        c=mix(c,pal[1],ease(3.34-patch))
    }
    c=mix(c,V{0.354,0.767,0.944},ease((noise+grain-0.49)*4.91)*0.17)
    return c*(1.01+1.83*tint)
}

// Place a continuous fold on the lip or opercular margin. At the front of
// the head the two halves meet on the sagittal plane.
fold_point :: proc(m:^Builder,f:Feature,t:f32)->V {
    k:=m.dna.traits["head_size"]
    sign:=f32(1) if f.p.x>0 else f32(-1)
    y,z:f32
    switch f.kind {
    case "operculum":
        y=8.71-21.39*t
        z=gill_z(y)
    case "pleat":
        z=5.21+28.04*(t*(2-t))
        y=whale_lip(z)
    case "mouth":
        z=14.72+3.54*t*(2-t)
        y= -5.86+1.07*t-0.35*math.sin(t*3.14)
    }
    s:=profile_at(m,m.neck.z+k*z)
    y=clamp(m.neck.y+k*y,s[1]+0.01*k,s[2]-0.01*k) if s[2]-s[1]>0.02*k else (s[2]+s[1])*0.5
    v:=(2*y-s[1]-s[2])/max(0.001,s[2]-s[1])
    x:=sign*s[3]*math.sqrt(max(0,1-v*v))*(1+s[4]*v)
    if t>=1 && f.kind!="operculum" {x=0}
    return {x,y,s[0]}
}

marine_fold :: proc(m:^Builder,f:Feature) {
    steps:=70+26*m.detail
    teeth:=u32(16+6*m.detail)
    sign:=f32(1) if f.p.x>0 else f32(-1)
    gill:=f.kind=="operculum"
    whale:=f.kind=="pleat"
    for i in 0..=steps {
        t:=f32(i)/f32(steps)
        a:=fold_point(m,f,t)
        along:=unit(fold_point(m,f,min(t+0.009,1))-fold_point(m,f,max(0,t-0.009)))
        front:=unit(cross(V{0,0,1} if gill else V{0,1,0},along))*sign
        up:=cross(along,front)
        row:=u32(len(m.points))
        w:=0.18+0.82*ease(7.4*t)
        if gill {w*=0.1+0.9*ease((1-t)*6)}
        for j in 0..<teeth {
            theta:=2*math.PI*f32(j)/f32(teeth)
            h:=math.sin(theta)
            crease:=math.exp(-21*h*h)
            depth:=math.cos(theta)*(0.99-0.34*crease)
            p:=a+front*(w*f.r.x*(depth+0.19))+up*(w*f.r.y*h*1.72)
            c:=mix(V{0.006,0.008,0.012},V{0.394,0.431,0.422},ease(abs(h)*1.27))
            if f.kind=="mouth" {
                p+=front*(0.13*w*abs(h)*ease(t*4.3))
                p.y+=0.15*h*sign*w
                c=mix(V{0.014,0.032,0.047},V{0.264,0.353,0.41},ease(1.37*abs(h)))
            }
            if whale {c=mix(DARK*0.14,V{0.113,0.135,0.145},ease(abs(h)*1.4)*0.64)}
            if gill {c=mix(V{0.129,0.212,0.234},V{0.61,0.627,0.47},ease(h*sign*1.45))}
            idx:=vertex(m,p,c,f.joint)
            next:=row+(j+1)%teeth
            if i>0 {quad(&m.trim,idx-teeth,next-teeth,next,idx)}
        }
    }
}

// Sort faces without splitting vertices or introducing a hard lighting
// seam. The transition to finer cheek scales runs under the gill cover.
separate_rostrum :: proc(m:^Builder) {
    head:=make([dynamic]u32)
    defer delete(head)
    fish:=m.dna.parts["head"]=="fish"
    k:=m.dna.traits["head_size"]
    body:=0
    for i:=0;i<len(m.skin);i+=3 {
        a,b,c:=m.skin[i],m.skin[i+1],m.skin[i+2]
        p:=((m.points[a]+m.points[b]+m.points[c])/3-m.neck)/k
        edge:=f32(0)
        if fish {
            edge=min(5.31,gill_z(p.y))
            edge+=ease((abs(p.y+1.44)-9.13)/2.15)*mottle(p*0.97,81)
        }
        if p.z>=edge {append(&head,a,b,c)}
        else {
            m.skin[body],m.skin[body+1],m.skin[body+2]=a,b,c
            body+=3
        }
    }
    m.face_start=body
    copy(m.skin[body:],head[:])
}

// Displace the skin itself. Broad roots merge into the rostrum, while the
// narrow, slightly indented tips catch the light. No floating spheres.
rostral_bumps :: proc(m:^Builder) {
    Bump :: struct {p,n:V,w:f32}
    bumps:=[42]Bump{}
    count:=0
    k:=m.dna.traits["head_size"]
    seed:=u32(m.dna.seed)
    for band in -2..=2 {
        jaw:=abs(band)==2
        amount:=9 if jaw else 8
        for i in 0..<amount {
            t:=f32(i)/f32(amount-1)
            z:=(21.52+10.64*t if jaw else 10.36+20.89*t)+0.92*(random_unit(&seed)-0.5)
            s:=profile_at(m,m.neck.z+z*k)
            angle:=math.PI-f32(band)*((0.79+0.37*t) if !jaw else 0.993)
            angle+=0.14*(random_unit(&seed)-0.5)
            p:=section_point(s,angle)
            marine_relief(m,&p,angle)
            normal:=unit(V{math.sin(angle),-math.cos(angle),t*t*0.72})
            w:=k*(0.67+random_unit(&seed)*0.51)*(1-0.33*t)
            if jaw {w*=0.77}
            bumps[count]=Bump{p,normal,w}
            count+=1
        }
    }
    for &p in m.points {
        if p.z<m.neck.z+8*k {continue}
        offset:=V{}
        for bump in bumps[:count] {
            d:=p-bump.p
            r:=dot(d,d)/(bump.w*bump.w)
            if r>3.76 {continue}
            offset+=bump.n*(bump.w*(0.42*math.exp(-1.78*r)-0.089*math.exp(-34*r)))
        }
        p+=offset
    }
}

// A shallow bend through the caudal peduncle, vertical for a cetacean
// and lateral for a fish. Each cross section is rotated as a whole. Bone
// centres and the welded normals at the ventral seam follow the same arc.
rest_arc :: proc(m:^Builder) {
    axis:=0
    radius:=f32(148)
    if m.dna.parts["tail"]=="whale" {axis=1;radius=164}
    hinge:= -11*m.dna.traits["length"]
    radius*=0.53+0.47*m.dna.traits["tail_length"]
    bend :: proc(p:^V,normal:^V,hinge,radius:f32,axis:int) {
        if p.z>=hinge {return}
        a:=(hinge-p.z)/radius
        c,s:=math.cos(a),math.sin(a)
        distance:=radius-p[axis]
        p[axis]=radius-c*distance
        p.z=hinge-s*distance
        if normal!=nil {
            u,v:=normal[axis],normal.z
            normal[axis],normal.z=c*u-s*v,s*u+c*v
        }
    }
    for &p,i in m.points {
        n:^V
        if i<len(m.base_normals) {n=&m.base_normals[i]}
        bend(&p,n,hinge,radius,axis)
    }
    for &joint in m.joints {bend(&joint.position,nil,hinge,radius,axis)}
}
