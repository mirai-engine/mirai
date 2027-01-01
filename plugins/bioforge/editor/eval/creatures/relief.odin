package creatures

import "core:math"

bulge_at :: proc(p,center,radii:V)->f32 {
    d:=(p-center)/radii
    return math.exp(-dot(d,d))
}

// The projected lips and eyelids must follow the same deformations as
// the carrier surface. Work in the coordinate frame of the donor head.
facial_relief :: proc(m:^Builder, point:V) -> V {
    if m.plan.family!="land" {return point}
    scale:=m.dna.traits["head_size"]
    p:=point
    h:=(p-m.neck)/scale
    h.x=abs(h.x)
    if h.z>2 {
        switch m.dna.parts["head"] {
        case "dog":
            brow:=bulge_at(h,{4.19,10.04,12.71},{2.81,1.45,3.57})
            cheek:=bulge_at(h,{5.94,5.34,9.77},{2.24,3.62,4.14})
            plane:=bulge_at(h,{4.12,8.14,13.78},{2.07,1.41,2.36})
            p.z+=scale*(0.63*brow-0.16*plane)
            p.x*=1+0.074*cheek-0.019*plane
            p.y+=scale*0.28*bulge_at(h,{1.46,7.92,16.31},{1.93,1.31,4.22})
        case "raptor":
            ridge:=bulge_at(h,{4.94,8.21,9.62},{2.79,1.18,4.52})
            fenestra:=bulge_at(h,{3.32,4.51,15.54},{2.31,1.41,3.57})
            p.x*=1+0.089*ridge-0.087*fenestra
            p.y+=scale*ridge*0.42
        case "alien":
            ridge:=bulge_at(h,{6.14,9.78,10.84},{2.62,1.41,4.68})
            fold:=ease((2.03-h.y)/5.12)*ease((15-h.z)/6)*ease((h.z+2)/5)
            p.x*=1+0.083*ridge+0.039*fold*math.sin(2.19*h.y+0.69*h.z)
            p.y-=0.21*fold*math.sin(1.94*h.x+0.31*h.z)
        }
    }
    return p
}

// Low relief precedes painting and grooming. A graft keeps its donor's
// facial planes and folds in the coordinate frame of the neck.
relief :: proc(m:^Builder) {
    breadth:=m.dna.traits["breadth"]
    length:=m.dna.traits["length"]
    for &p in m.points {
        x,y,z:=abs(p.x)/breadth,p.y,p.z/length
        p=facial_relief(m,p)
        switch m.plan.id {
        case "dog":
            // Blend the lumbar and pelvic regions into a sloping topline,
            // then pick out the triceps, brisket and rear thigh.
            cap:=57.39+0.126*z-0.0089*min(z,0)*min(z,0)-0.053*x*x
            influence:=ease((y-cap+5)/4.61)*ease((z+40)/8)*ease((20-z)/12)*ease((11-x)/5)
            p.y+=(cap-y)*0.71*influence
            scapula:=bulge_at({x,y,z},{10.76,42.64,16.74},{3.21,8.85,4.01})
            triceps:=bulge_at({x,y,z},{10.43,33.46,15.21},{2.23,6.76,4.13})
            waist:=bulge_at({x,y,z},{8.73,35.9,-9.21},{4.44,5.37,8.62})
            p.x*=1+0.048*scapula+0.041*triceps-0.075*waist
            p.y+=0.91*waist
            // Foreleg and hind paw pads flatten at contact.
            if y<1.63 && x>4.26 {p.y*=0.32+0.68*ease(y/1.63)}
        case "crab","beetle":
            if y<10.46 {
                d:=ventral_suture(m.plan.id,x,z)
                p.y+=ease((10.46-y)/3.3)*(0.32*math.exp(-3.61*d*d)-0.17*ease(d*1.02))
            }
        case "raptor":
            if y>35 && z< -24 && x<7.31 {
                taper:=ease((-24-z)/18)
                p.x*=1-0.081*taper
            }
        case "alien":
            tendon:=ease((34-y)/9)*ease((y-4)/8)*ease((x-11)/4)
            p.x*=1+0.0094*tendon*math.sin(1.32*z+0.29*y)
            throat:=ease((z-19)/7)*ease((52-y)/4)*ease((y-32)/8)
            p.z+=0.23*throat*math.sin(1.96*y+0.32*x)
        }
    }
}
