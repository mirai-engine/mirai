package creatures

import "core:math"
import "core:strings"

// Proximal segments have a broad flexor side. Distal segments form narrow
// tarsi in the beetle and paired, pointed walking legs in the crab.
arthropod_limb :: proc(m:^Builder,f:Feature) {
    name:=m.joints[f.joint].name
    beetle:=m.dna.parts["limbs"]=="beetle"
    tip:=strings.contains(name,"propodus")
    tarsus:=strings.contains(name,"tarsus")
    coxa:=strings.contains(name,"_base")
    dir:=unit(f.q-f.p)
    side:=f32(1) if f.p.x>0 else f32(-1)
    axis:=V{0,1,0}
    if abs(dir.y)>0.94 {axis={0,0,1}}
    r:=f.r.x
    c:=V{0.292,0.218,0.044}
    if beetle {c=V{0.009,0.007,0.006}}
    if strings.contains(name,"arm") {c=V{0.176,0.097,0.018}}
    if m.plan.coat=="chitin" {c=mix(m.plan.palette[0],m.plan.palette[1],0.54)}
    tibia:=beetle && strings.contains(name,"femur")
    path:=[11]Station{}
    for &s,i in path {
        t:=clamp((f32(i)-2)/6,0,1)
        w:=0.67+0.33*math.sin(math.PI*t)+0.04*math.sin(3*math.PI*t)
        if tarsus {w=0.77+0.16*math.sin(3*math.PI*t)}
        if tip {w=0.88-0.82*t}
        if coxa {w=0.67+0.26*math.sin(2.83*t)+0.17*math.sin(4.87*t)}
        if tibia {w=0.62+0.49*ease(t*1.28)}
        p:=mix(f.p,f.q,t)
        // Round each end over the joint membrane. Keep the walking tip
        // above the ground, including the samples beyond the distal bone.
        cap:=max(abs(f32(i)-5)-3,0)
        if cap>0 {
            span:=0.57*r
            if tip && i>5 {span=min(0.16,f.q.y*0.36)}
            p+=dir*((-span if i<5 else span)*math.sin(0.76*cap))
            w*=math.cos(0.76*cap)
        }
        arch:=r*math.sin(math.PI*t)
        p.y+=arch*(0.46 if tip else 0.22)
        p.x+=side*arch*(0.32 if coxa else 0.16)
        thickness:=0.79 if beetle else f32(0.736)
        if tarsus {thickness=0.91}
        s={p.x,p.y,p.z,r*w*thickness,r*w}
    }
    detail:=1 if beetle else 2
    sweep(m,path[:],{},white,axis,c,f.joint,"tarsus" if tarsus else "limb",detail)
    if coxa {
        // Overlapping proximal plates turn down onto the ventral sclerites.
        // The pale base meets the darker merus at a rust-coloured joint.
        base:=f.p
        base.x*=0.54
        base.y-=3.29
        end:=f.p+dir*r*1.81
        end.y-=0.78
        color:=V{0.532,0.373,0.169}
        if beetle {color=DARK*1.06}
        solid(m,base,end,r*1.02,r*1.07,0.029,axis,color,f.joint,"chitin")
        if !beetle {
            solid(m,end-dir*r*1.1,end+dir*r*0.27,r*0.83,r*0.94,0.06,axis,
                  {0.237,0.052,0.016},f.joint,"")
        }
    }
    if !tip {
        // Condyles remain visible between the flared margins of each plate.
        solid(m,f.q-dir*r*0.76,f.q+dir*r*0.46,0.68*r,0.71*r,0.09,axis,c*0.34,f.joint,"")
    }
    if tibia {
        // Small outward spines arise along the tibia.
        for i in 0..<4 {
            t:=0.41+0.123*f32(i)
            root:=xyz(path_point(path[:],t))
            end:=root+dir*1.56+V{2.23*side,0.37,0}
            solid(m,root,end,0.43,0.56,0.88,axis,DARK,f.joint,"")
        }
    }
}

tarsal_hooks :: proc(m:^Builder,f:Feature) {
    s:=f32(1) if f.p.z>0 else f32(-1)
    for side in ([2]f32{-1,1}) {
        sweep(m,[]Station{
            {0,0,0,0.42,0.36},{0.42,0.11,0.53,0.29,0.28},
            {0.78,0.036,1.29,0.23,0.22},{0.81,-0.32,1.91,0.12,0.13},
            {0.56,-0.68,2.14,0.019,0.021},
        },f.p,V{side,1,s},{1,0,0},DARK,f.joint,"talon")
    }
}

stag_mandible :: proc(m:^Builder,f:Feature) {
    k:=m.dna.traits["head_size"]
    side:=f32(-1) if f.p.x<0 else f32(1)
    size:=V{side*k,k,k}
    color:=V{0.087,0.011,0.007}
    y:=V{0,1,0}
    sweep(m,[]Station{
        {-2.13,-0.32,-2.21,2.59,3.21},{-0.74,0.38,0.69,2.74,3.49},
        {1.32,0.68,2.36,2.64,3.21},
        {4.16,1.23,5.14,2.14,2.36},{6.11,2.15,10.23,1.79,1.91},
        {6.17,2.86,15.43,1.61,1.83},{5.61,3.17,18.29,1.41,1.56},
        {4.54,3.29,21.14,0.94,1.06},{3.71,3.34,22.84,0.53,0.63},
        {3.26,3.54,24.31,0.076,0.072},
    },f.p,size,y,color,f.joint,"chitin",2)
    sweep(m,[]Station{
        {5.84,2.53,16.94,1.08,1.71},{3.69,2.61,17.43,1.13,1.49},
        {1.09,2.83,17.82,0.61,0.73},{-0.43,3.07,18.24,0.051,0.044},
    },f.p,size,y,color*0.8,f.joint,"chitin",2)
    for i in 0..<6 {
        t:=f32(i)
        z:=9.79+t*1.036
        height:=2.11+0.132*t
        root:=f.p+V{4.88,height,z}*size
        end:=f.p+V{3.97+0.26*math.sin(2.38*t),height+0.29,z+0.41}*size
        solid(m,root,end,0.38*k,0.44*k,0.57,y,color*0.34,f.joint,"")
    }
    sweep(m,[]Station{
        {5.23,3.11,20.43,0.79,1.17},{3.89,3.33,20.81,0.91,1.19},
        {2.34,3.53,20.61,0.44,0.57},{1.04,3.68,20.54,0.079,0.074},
    },f.p,size,y,color*0.76,f.joint,"chitin")
}

feelers :: proc(m:^Builder,f:Feature) {
    k:=m.dna.traits["head_size"]
    side:=f32(-1) if f.p.x<0 else f32(1)
    size:=V{side*k,k,k}
    axis:=V{0,1,0}
    if f.kind=="club" {
        sweep(m,[]Station{
            {-0.68,0,-1.17,0.69,0.71},{1.06,0.27,1.22,0.44,0.47},
            {4.44,1.04,1.81,0.27,0.31},{6.35,1.73,2.02,0.43,0.47},
            {8.92,2.16,3.41,0.27,0.28},{11.41,2.41,5.81,0.27,0.31},
            {12.84,2.19,7.12,0.53,0.51},
        },f.p,size,axis,DARK*1.18,f.joint,"limb")
        for i in 0..<4 {
            t:=f32(i)
            root:=f.p+V{10.89+t*0.63,2.24,5.42+t*0.57}*size
            end:=root+V{-0.96,1.11,1.97+0.11*t}*size
            solid(m,root,end,0.34*k,0.4*k,0.16,axis,DARK*1.32,f.joint,"")
        }
    } else if f.kind=="palp" {
        sweep(m,[]Station{
            {0,0,-1.41,0.54,0.57},{0.21,0,0.76,0.33,0.31},
            {1.81,-0.23,3.71,0.22,0.19},{3.11,0.34,4.83,0.18,0.14},
            {2.76,0.16,8.61,0.079,0.081},
        },f.p,size,axis,DARK,f.joint,"")
        for i in 0..<11 {
            a:=f32(i)*1.86
            end:=f.p+V{-0.43+0.54*math.sin(a),0.38*math.cos(a),2.41+0.51*math.sin(a*1.72)}*size
            solid(m,f.p-V{0,0,k},end,0.14*k,0.18*k,0.62,axis,V{0.58,0.235,0.053},f.joint,"")
        }
    } else {
        sweep(m,[]Station{
            {0,0,-1,0.49,0.51},{0.39,0.64,1.28,0.33,0.37},
            {1.24,1.63,2.97,0.12,0.11},{3.41,2.41,8.36,0.022,0.021},
        },f.p,size,axis,V{0.186,0.073,0.024},f.joint,"")
    }
}

// The large palm is continuous with the fixed finger. Its base overlaps
// the carpal condyle. The upper finger has an independent hinge and bite.
chela :: proc(m:^Builder,f:Feature) {
    s:=f32(-1) if f.p.x<0 else f32(1)
    t:=m.dna.traits
    k:=m.plan.body.nodes[0].radius.x/18.2
    size:=V{t["stance"]*k*s,1,t["length"]}
    axis:=V{0,1,0}
    w:=f32(0.917) if s<0 else f32(1.09)
    if f.kind=="chela" {
        sweep(m,[]Station{
            {10.1,0.84,-8.72,2.01*w,2.06*w},{9.42,0.89,-6.21,3.38*w,3.82*w},
            {7.52,0.66,-4.21,3.93*w,3.89*w},{4.58,0.72,-1.71,4.41*w,3.91*w},
            {1.41,0.29,-0.37,4.76*w,3.82*w},{-1.03,-0.39,0.63,4.01*w,3.39*w},
            {-2.84,-1.63,1.13,2.31*w,2.42*w},{-5.26,-2.38,1.94,1.51*w,1.83*w},
            {-8.48,-2.72,2.53,1.21*w,1.24*w},{-11.13,-2.71,2.95,0.87,0.84},
            {-13.32,-2.53,2.99,0.52,0.51},{-14.71,-2.03,2.83,0.1,0.081},
        },f.p,size,axis,V{0.324,0.137,0.031},f.joint,"chela",2)
        for i in 0..<8 {
            u:=f32(i)
            root:=f.p+V{-4.21-1.15*u,-1.84-0.12*u,1.62+0.21*u}*size
            end:=root+V{-0.26,1.97-u*0.139,-0.04}*size
            solid(m,root,end,0.72-0.052*u,0.81-0.051*u,0.34,{1,0,0},V{0.46,0.319,0.181},f.joint,"")
        }
    } else {
        open:=1.64 if s<0 else f32(0)
        sweep(m,[]Station{
            {1.66,-0.91,-0.53,1.73*w,2.11*w},{0.12,0.07,0.27,1.96*w,1.92*w},
            {-2.23,0.41+0.17*open,1.03,1.53*w,1.61*w},{-5.94,-0.06+0.52*open,1.61,1.29,1.41},
            {-8.26,-0.67+0.74*open,1.87,1.07,1.17},{-10.44,-1.69+open,2.11,0.68,0.79},
            {-12.03,-3.21+open,2.09,0.13,0.15},
        },f.p,size,axis,V{0.152,0.217,0.191},f.joint,"dactyl",2)
    }
}

// Paired outer mouthparts, antennules and the exposed branch of the palp.
maxilliped :: proc(m:^Builder,f:Feature) {
    side:=f32(-1) if f.p.x<0 else f32(1)
    k:=m.dna.traits["head_size"]
    size:=V{side*k,k,k}
    amber:=V{0.641,0.341,0.049}
    sweep(m,[]Station{
        {1.52,-4.63,-3.61,0.49,0.82},{0.57,-3.38,-1.67,1.44,1.62},
        {-0.14,-2.01,-0.11,2.11,1.72},{-0.36,0.66,0.41,2.15,1.72},
        {-0.63,1.39,0.73,1.87,1.23},{-0.58,1.81,0.44,0.63,0.57},
    },f.p,size,{1,0,0},amber,f.joint,"chitin")
    solid(m,f.p+V{0.7,0.49,-0.67}*size,f.p+V{-0.19,3.42,0.77}*size,
          2.08*k,1.59*k,0.11,{1,0,0},amber*0.88,f.joint,"")
    solid(m,f.p+V{1.41,-3.16,-1.22}*size,f.p+V{2.47,2.97,0.38}*size,
          0.63*k,0.89*k,0.04,{1,0,0},amber*0.86,f.joint,"")
    sweep(m,[]Station{
        {-1.98,2.21,-0.31,0.72,0.74},{-1.39,3.24,0.38,0.69,0.84},
        {0.18,3.72,1.41,0.61,0.62},{1.07,3.24,1.95,0.27,0.32},
    },f.p,size,{0,1,0},DARK*2.62,f.joint,"chitin")
}

scutellum :: proc(m:^Builder,f:Feature) {
    // Tuck the small triangular sclerite under the rear of the pronotum
    // and into the basal notch between the hardened forewings.
    sweep(m,[]Station{
        {0,-0.78,0.94,1.92,1.42},{0,-0.23,0.18,2.64,1.86},
        {0,0.43,-0.73,2.48,1.83},{0,1.63,-2.14,1.69,1.55},
        {0,2.31,-3.57,0.64,0.72},{0,2.59,-4.11,0.09,0.11},
    },f.p,{m.dna.traits["breadth"],1,m.dna.traits["length"]},{1,0,0},DARK,f.joint,"chitin",2)
}
