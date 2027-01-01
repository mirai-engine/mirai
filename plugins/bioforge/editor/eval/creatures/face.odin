package creatures

import "core:math"

// Center and radius of the upper iris in MakeHuman's 1024-square brownlight atlas.
RAPTOR_IRIS :: [3]f32{723.0/1024,303.0/1024,117.0/1024}
RAPTOR_IRIS_COLOR :: V{0.32,0.151,0.031}

// The lid aperture isn't circular. Project the atlas on a disk in the gaze plane
// and dilate the pupil without moving the limbus.
iris_projection :: proc(x,y:f32) -> [2]f32 {
    p:=[2]f32{x,-y}
    radius:=math.sqrt(x*x+y*y)
    if radius==0 {return RAPTOR_IRIS.xy}
    PUPIL :: 0.39
    LIMBUS :: 0.82
    ATLAS_PUPIL :: 32.0/117
    r:=ATLAS_PUPIL*radius/PUPIL
    if radius>PUPIL {
        r=ATLAS_PUPIL+(1-ATLAS_PUPIL)*(radius-PUPIL)/(LIMBUS-PUPIL)
    }
    return RAPTOR_IRIS.xy+p*(RAPTOR_IRIS.z*min(r,1)/radius)
}

lid_height :: proc(x,y,corner,tilt:f32,raptor:bool) -> f32 {
    opening:=y*(0.84-0.13*y) if raptor else y
    return opening*(1-corner*x*x)+tilt*x
}

// Opposite orbits can land on different triangle diagonals of a coarse
// skull. Average the two surface hits in the same frame so the paired
// corneas keep their authored symmetry as the skin resolution changes.
orbit_surface :: proc(m:^Builder,origin,dir:V,low,high:f32) -> V {
    hit:=project(m,origin,dir,low,high)
    if m.plan.family!="land" {return hit}
    mirror:=V{-1,1,1}
    other:=project(m,origin*mirror,dir*mirror,low,high)
    return (hit+other*mirror)*0.5
}

// A corneal cap and a recessed rim share their last ring. Project an outer
// contour onto the donor's skull so the lids follow its local curvature.
eye :: proc(m:^Builder,f:Feature,pigment:V) {
    iris:=pigment
    species:=m.dna.parts["head"]
    dir:=unit(f.q-f.p)
    right:=unit(cross({0,1,0},dir))
    up:=cross(dir,right)
    side:=f32(1) if f.p.x>0 else f32(-1)
    rx,ry:=f.r.x,f.r.y
    cant,corner,bulge:=f32(0),f32(0),f32(0.46)
    pupil:=f32(0.53)
    fold:=m.plan.palette[1]
    switch species {
    case "dog":
        cant=0.132;corner=0.34;bulge=0.206;pupil=0.394
        iris={0.181,0.056,0.013}
    case "whale":
        corner=0.36;bulge=0.27;pupil=0.74
        iris={0.078,0.046,0.031}
    case "fish":
        corner=0.081;bulge=0.32;pupil=0.59
        iris={0.049,0.187,0.331}
    case "raptor":
        corner=0.17;cant=0.105;bulge=0.28
        iris=RAPTOR_IRIS_COLOR
    case "alien":
        cant=0.14;corner=0.295;bulge=0.37
        iris={0.561,0.371,0.058}
    case "mantis":
        pupil=0.22;bulge=0.86
    case "beetle","crab":
        iris=m.plan.palette[1];pupil=0.96;bulge=0.92
    }
    compound:=m.plan.family=="shell"
    raptor:=species=="raptor"
    center:=f.p
    if !compound {center=orbit_surface(m,f.p,dir,-rx*1.7,rx*1.7)}
    count:=u32(32+m.detail*12)
    apex:=bulge if compound else bulge+0.084
    pole:=vertex(m,center+dir*(rx*apex),DARK*0.12,f.joint)
    if raptor {
        m.colors[pole]=white
        m.uv[pole]=iris_projection(0,0)
    }
    outer:=make([]f32,count)
    defer delete(outer)
    for j in 0..<count {
        a:=2*math.PI*f32(j)/f32(count)
        x,y:=math.cos(a),math.sin(a)
        y=lid_height(x,y,corner,side*cant,raptor)
        edge:=center+(right*(x*rx)+up*(y*ry))*1.38
        if compound {outer[j]= -rx*0.55}
        else {outer[j]=dot(orbit_surface(m,edge,dir,-1.8*rx,rx*1.15)-center,dir)}
    }
    for s,i in ([?]f32{0.12,0.25,0.36,0.46,0.52,0.59,0.65,0.71,0.8,0.88,0.93,1.0,1.06,1.12,1.17,1.23,1.29,1.34,1.38}) {
        row:=u32(len(m.points))
        for j in 0..<count {
            a:=2*math.PI*f32(j)/f32(count)
            x,y:=math.cos(a),math.sin(a)
            u:=s*x
            v:=s*lid_height(x,y,corner,side*cant,raptor)
            p:=center+right*(rx*u)+up*(ry*v)
            // A sloped orbit gives a first-order depth term. Keep it
            // independent from curvature to avoid burying the inner canthus.
            ratio:=s/1.38
            tilt:=0.5*(outer[j]-outer[(j+count/2)%count])
            depth:=tilt*ratio+(outer[j]-tilt)*ratio*ratio
            if species=="dog" || species=="alien" || species=="raptor" {
                // Only the eyelids follow the full slope of the orbit. Keep
                // the optical axis of the cornea close to the authored gaze.
                depth*=0.54+0.46*ease((s-0.66)/0.68)
            }
            d:=bulge*(1-s*s)+0.084
            if s>0.89 {d=0.09+0.12*math.sin(8*(s-0.9))}
            if s>1.2 {d= -0.16}
            if species=="dog" && s>0.93 {
                d=0.092+0.16*ease(y+0.27)-0.38*ease((s-1.09)*3.73)
            }
            if species=="raptor" && s>=1 {
                // The lower lid meets the globe. The upper fold overlaps the iris.
                d=0.105+0.19*ease(y+0.18)-0.31*ease((s-1.01)/0.37)
            } else if species=="alien" && s>=1 {
                // Two pleats turn into the brow and carry smaller scales
                // around the lower lid.
                pleat:=0.049*math.cos(42*(s-1.05)+0.18*math.sin(7*a))
                d=0.127+0.061*ease(y+0.13)+pleat-0.34*ease((s-1.25)*7.77)
            }
            if compound {d=bulge*(1-s*s*0.74)}
            if raptor && s<=0.93 {
                d=apex-bulge*(u*u+v*v*ry*ry/(rx*rx))
            }
            p+=dir*(depth+rx*d)
            radial:=math.sqrt(u*u+v*v*ry*ry/(rx*rx))
            if species=="dog" {radial=math.sqrt(u*u+v*v*0.466)}
            if species=="alien" || species=="snake" {radial=math.sqrt(2.4*u*u+0.38*v*v)}
            ray:=0.79+0.11*math.sin(19*a)+0.08*math.sin(37*a)
            c:=mix(DARK*0.12,iris*ray,(radial-pupil+0.04)*13)
            c=mix(c,DARK*0.42,(s-0.76)*6.5)
            c*=0.8-0.19*y
            if species=="dog" && s<0.93 {
                // Dark upper lid and a soft reflection on the upper cornea.
                c*=1-0.82*ease(1.53*v+0.32)
                glint:=V{u+0.235,v-0.343,0}
                c+=V{0.36,0.403,0.42}*math.exp(-123*dot(glint,glint))
            }
            if species=="fish" {
                c=mix(c,V{0.201,0.44,0.683},ease(1.21-abs(radial-0.59)*22)*0.89)
                c=mix(c,V{0.174,0.313,0.501},ease(1-abs(s-0.91)*16))
                fold={0.205,0.247,0.231}
            }
            if s>=1 {
                c=mix(DARK*0.62,fold,(s-1)*4.6)
                if species=="raptor" {
                    head:=(p-m.neck)/m.dna.traits["head_size"]
                    head.x=abs(head.x)
                    orbit:=raptor_face(m,p,head,m.dna.traits["pattern"])
                    c=mix(DARK,orbit,ease((s-1)/0.22))
                } else if species=="alien" {
                    line:=0.5+0.5*math.cos(21*a+0.51)
                    c=mix(c,m.plan.palette[0],ease((s-1.02)*4.81))
                    c=mix(c,iris,(0.13+0.33*line)*ease((s-1)*5.6))
                    c*=0.76+0.21*math.cos(42*(s-1.05))
                }
            }
            idx:=vertex(m,p,c,f.joint)
            if raptor && s<=0.93 {
                // The upper lid occludes more of the ambient light than the lower lid.
                border:=ease((s-0.71)/0.22)
                shade:=(1-0.90*border)*(1-0.51*ease((v-0.13)/0.52))
                m.colors[idx]=V{1,0.92,0.72}*shade
                m.uv[idx]=iris_projection(u,v*ry/rx)
            }
            next:=row+(j+1)%count
            if i==0 {append(&m.glass,pole,idx,next)}
            else if s<=0.93 {quad(&m.glass,idx-count,idx,next,next-count)}
            else {quad(&m.trim,idx-count,idx,next,next-count)}
        }
    }
}

// Start each whisker a little below the cheek. These hairs bind to the
// muzzle and follow its scale independently of the overall body length.
whiskers :: proc(m:^Builder,nose:Feature) {
    k:=m.dna.traits["head_size"]
    for side in ([2]f32{-1,1}) {
        outward:=V{side,0,0}
        for i in 0..<8 {
            u:=f32(i%4)
            row:=f32(i/4)
            origin:=m.neck+V{0,1.53+row*0.93+u*0.14,16.51+u*1.48+row*0.57}*k
            base:=project(m,origin,outward,0,8*k)
            tip:=base+V{side*(4.42+0.81*u),-1.56+row*1.23+0.18*u,-4.91+1.19*u}*k
            solid(m,base-outward*(0.14*k),base+outward*(0.062*k),0.132*k,0.107*k,0,{0,1,0},DARK*0.16,nose.joint,"")
            solid(m,base-outward*(0.1*k),tip,0.027*k,0.024*k,0.85,{0,1,0},DARK,nose.joint,"whisker")
        }
    }
}

// Follow the two lips in longitudinal sections. Outward normals turn
// around the snout, which prevents the commissure from cutting a straight
// line through a narrow, curved muzzle.
lip :: proc(m:^Builder,f:Feature) {
    side:=f32(-1) if f.p.x<0 else f32(1)
    scale:=m.dna.traits["head_size"]
    dino:=m.dna.parts["head"]=="raptor"
    end:=project(m,V{0,f.q.y,f.p.z},{0,0,1},0,36*scale)
    steps:=72+12*m.detail
    path:=make([]V,steps+1)
    defer delete(path)
    for &p,i in path {
        t:=f32(i)/f32(steps)
        z:=f.p.z+(end.z-f.p.z)*t*(2-t)
        u:=(z-f.p.z)/(end.z-f.p.z)
        y:=f.p.y+(f.q.y-f.p.y)*u
        if dino {y-=scale*0.28*math.sin(u*4.3)*ease((1-u)*5)}
        else {y+=scale*0.34*math.sin(u*6.28)}
        p=project(m,V{0,y,z},{side,0,0},0,13*scale)
    }
    path[steps]=end
    count:=u32(16)
    for center,i in path {
        t:=f32(i)/f32(steps)
        tangent:=unit(path[min(steps,i+1)]-path[max(i-1,0)])
        outward:=unit(cross(V{0,1,0},tangent))*side
        up:=cross(tangent,outward)
        width:=0.31+0.69*ease(t*5.33)
        row:=u32(len(m.points))
        for j in 0..<count {
            a:=2*math.PI*f32(j)/f32(count)
            height:=math.sin(a)
            crease:=math.exp(-11*height*height)
            lateral:=math.cos(a)*(0.88-0.21*crease)
            p:=center+outward*((lateral+0.24)*f.r.x*width)+up*(f.r.y*height*width*1.43)
            c:=mix(DARK*0.084,m.plan.palette[1],height*height)
            c=mix(c,m.plan.palette[2],0.21*ease(-height*side*1.97-0.65))
            idx:=vertex(m,p,c,f.joint)
            next:=row+(j+1)%count
            if i>0 {quad(&m.trim,idx-count,next-count,next,idx)}
        }
    }
}

// A small dark aperture follows the local face. Sample the attachment
// again at the outer rim so the edges sink into a curved snout.
aperture :: proc(m:^Builder,f:Feature) {
    dir:=unit(f.q-f.p)
    u:=unit(cross({0,1,0},dir))
    v:=cross(dir,u)
    h:=m.dna.traits["head_size"]
    point:=project(m,f.p,dir,-2*h,4*h)
    count:=u32(24+4*m.detail)
    shadow:=V{0.003,0.002,0.001}
    ear:=f.kind=="tympanum"
    if ear {shadow=mix(m.plan.palette[0],m.plan.palette[1],0.67)}
    base:=vertex(m,point+dir*(0.076*h),shadow,f.joint)
    for radius,i in ([?]f32{0.38,0.69,0.88,1,1.17,1.38}) {
        first:=u32(len(m.points))
        for j in 0..<count {
            a:=2*math.PI*f32(j)/f32(count)
            off:=u*(f.r.x*math.cos(a))+v*(f.r.y*math.sin(a))
            if ear {off.z+=0.31*off.y}
            root:=project(m,point+off*radius,dir,-2*h,1.3*h)
            lip:=math.exp(-46*(radius-1)*(radius-1))
            pos:=root+dir*((0.076+0.14*lip-0.37*ease((radius-1)*3))*h)
            c:=mix(shadow,m.plan.palette[1]*2.16,ease((radius-0.76)*4.6))
            if ear {
                c=mix(shadow,m.plan.palette[2],0.17*math.sin(a)+0.12*radius)
                c=mix(c,m.plan.palette[1],ease((radius-0.54)*3.36))
                c=mix(c,m.plan.palette[0]*1.18,lip*0.84)
            }
            idx:=vertex(m,pos,c,f.joint)
            next:=first+(j+1)%count
            if i==0 {append(&m.trim,base,idx,next)}
            else {quad(&m.trim,idx-count,idx,next,next-count)}
        }
    }
}
