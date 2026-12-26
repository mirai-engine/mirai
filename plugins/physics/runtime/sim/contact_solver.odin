package mirai_physics

import "base:intrinsics"
import cmath "core:math"
import "core:simd"
import "core:sync"

// Rigid speculative lift for contacts involving a body clipped by CCD in the previous step: lifts
// shallow contact points slightly above zero separation so the first substep solves them rigidly
// instead of softly sinking, while leaving deeper overlaps soft.
@(private) TOI_RIGID_SEPARATION :: 0.01*LINEAR_SLOP
@(private) TOI_RIGID_SEPARATION_LIMIT :: -2*LINEAR_SLOP

// Contact constraints are solved eight at a time: the manifolds of one graph color share no body they move,
// so each lane of a block holds one of them. The manifolds that found no color share bodies and run in order,
// one per block of a single lane, through the same code. Without AVX2 the compiler makes two halves of each
// operation, with the same bits.
@(private) WIDE :: 8
@(private) Wide :: #simd[WIDE]f32
@(private) Sym3 :: struct($N:int) {xx,yy,zz,xy,xz,yz:#simd[N]f32}

@(private) dot4 :: #force_inline proc "contextless" (a,b:[3]#simd[$N]f32) -> #simd[N]f32 {return a.x*b.x+a.y*b.y+a.z*b.z}
@(private) cross4 :: #force_inline proc "contextless" (a,b:[3]#simd[$N]f32) -> [3]#simd[N]f32 {
    return {a.y*b.z-a.z*b.y,a.z*b.x-a.x*b.z,a.x*b.y-a.y*b.x}
}
@(private) sym_mul4 :: #force_inline proc "contextless" (m:Sym3($N),v:[3]#simd[N]f32) -> [3]#simd[N]f32 {
    return {m.xx*v.x+m.xy*v.y+m.xz*v.z,m.xy*v.x+m.yy*v.y+m.yz*v.z,m.xz*v.x+m.yz*v.y+m.zz*v.z}
}
// v turned by the inverse of the unit quaternion q, given as x, y, z, w.
@(private) rotate_inverse4 :: #force_inline proc "contextless" (q:[4]#simd[$N]f32,v:[3]#simd[N]f32) -> [3]#simd[N]f32 {
    u:=[3]#simd[N]f32{q[0],q[1],q[2]}
    t:=cross4(u,v)
    s:=cross4(u,t)-q[3]*t
    return v+s+s
}

@(private) lane_set :: #force_inline proc "contextless" (v:^#simd[$N]f32,lane:int,x:f32) {(^[N]f32)(v)[lane]=x}
@(private) lane_get :: #force_inline proc "contextless" (v:^#simd[$N]f32,lane:int) -> f32 {return (^[N]f32)(v)[lane]}
@(private) lane_set3 :: #force_inline proc "contextless" (v:^[3]#simd[$N]f32,lane:int,x:Vec3) {
    lane_set(&v[0],lane,x.x);lane_set(&v[1],lane,x.y);lane_set(&v[2],lane,x.z)
}
@(private) lane_get3 :: #force_inline proc "contextless" (v:^[3]#simd[$N]f32,lane:int) -> Vec3 {
    return {lane_get(&v[0],lane),lane_get(&v[1],lane),lane_get(&v[2],lane)}
}
@(private) lane_set_sym :: #force_inline proc "contextless" (m:^Sym3($N),lane:int,x:Mat3) {
    lane_set(&m.xx,lane,x[0,0]);lane_set(&m.yy,lane,x[1,1]);lane_set(&m.zz,lane,x[2,2])
    lane_set(&m.xy,lane,x[0,1]);lane_set(&m.xz,lane,x[0,2]);lane_set(&m.yz,lane,x[1,2])
}

@(private) Point_Wide :: struct($N:int) {
    ra,rb:[3]#simd[N]f32,
    base_separation:#simd[N]f32,
    separation:#simd[N]f32, // at the poses of the substep: the pass without bias, the first after they move, leaves it for the next one
    normal_impulse,total_impulse,normal_mass,lever_arm:#simd[N]f32,
}

// A lane without a manifold has no bodies and zero data, which solves to zero impulses. Every pass reads the block
// up to the points in use; what few contacts need is last.
@(private) Contact_Block :: struct($N:int) {
    a,b:[N]i32,             // solver bodies, -1 when static or asleep
    write_a,write_b:[N]i32, // the same for the bodies the constraint moves, else -1
    count:i32,              // points of the lane that has the most
    bounce:b32,             // some lane has restitution
    rolls:b32,              // some lane has rolling resistance
    yields:b32,             // some lane has a push rule or a surface that moves
    inv_mass_a,inv_mass_b:#simd[N]f32,
    inv_inertia_a,inv_inertia_b:Sym3(N),
    normal:[3]#simd[N]f32,
    bias_rate,mass_scale,impulse_scale:#simd[N]f32, // bias_rate already times mass_scale
    tangent1,tangent2:[3]#simd[N]f32,
    center_a,center_b:[3]#simd[N]f32, // where friction acts
    tangent_mass:[3]#simd[N]f32,      // inverse of the symmetric 2x2: xx, xy, yy
    friction_impulse:[2]#simd[N]f32,
    twist_mass,twist_impulse,friction:#simd[N]f32,
    points:[MANIFOLD_MAX_POINTS]Point_Wide(N),
    restitution:#simd[N]f32,
    relative_velocity,restitution_impulse:[MANIFOLD_MAX_POINTS]#simd[N]f32,
    push_cap:#simd[N]f32,             // N s of each point: a push rule over the substep, else max(f32)
    surface:[3]#simd[N]f32,           // velocity of the surface of B less that of A, along the contact plane
    rolling_mass:Sym3(N),             // inverse of the sum of the inverse inertias
    rolling_impulse:[3]#simd[N]f32,
    rolling_resistance:#simd[N]f32,
    // A single whose side `turn_side` (1: A, 2: B) is a body seen through a twin: its motion turns by `turn`
    // into the frame of the contact (twin.odin).
    turn:Quat,
    turn_side:i32,
}

// What the accumulated impulses of a block add to the velocities of its bodies when a substep starts, as rows of
// Solver_Body. Whoever changes the impulses last leaves it ready, so a warm start does not read the block.
@(private) Contact_Warm :: struct($N:int) {
    write_a,write_b:[N]i32,
    add_a,add_b:[N]Lane_Row,
}

// Velocities and motion of the bodies of the lanes. The tails carry what shares a row with a vector.
@(private) Body_Wide :: struct($N:int) {v:[3]#simd[N]f32,v_tail:#simd[N]f32,w:[3]#simd[N]f32,w_tail:#simd[N]f32,dp:[3]#simd[N]f32,dq:[4]#simd[N]f32}

@(private)
rows_transpose :: #force_inline proc "contextless" (r:[WIDE]Wide) -> (c:[WIDE]Wide) #no_bounds_check {
    pairs,fours:[WIDE]Wide=---,---
    #unroll for i in 0..<4 {
        pairs[2*i]=simd.shuffle(r[2*i],r[2*i+1],0,8,1,9,4,12,5,13)
        pairs[2*i+1]=simd.shuffle(r[2*i],r[2*i+1],2,10,3,11,6,14,7,15)
    }
    #unroll for i in 0..<2 {
        fours[4*i]=simd.shuffle(pairs[4*i],pairs[4*i+2],0,1,8,9,4,5,12,13)
        fours[4*i+1]=simd.shuffle(pairs[4*i],pairs[4*i+2],2,3,10,11,6,7,14,15)
        fours[4*i+2]=simd.shuffle(pairs[4*i+1],pairs[4*i+3],0,1,8,9,4,5,12,13)
        fours[4*i+3]=simd.shuffle(pairs[4*i+1],pairs[4*i+3],2,3,10,11,6,7,14,15)
    }
    #unroll for i in 0..<4 {
        c[i]=simd.shuffle(fours[i],fours[i+4],0,1,2,3,8,9,10,11)
        c[i+4]=simd.shuffle(fours[i],fours[i+4],4,5,6,7,12,13,14,15)
    }
    return
}

@(private)
bodies_gather :: #force_inline proc "contextless" (bodies:[]Solver_Body,indices:[$N]i32,rest:^Solver_Body,$MOTION:bool) -> (out:Body_Wide(N)) #no_bounds_check {
    when N==WIDE {
        speeds,motions:[WIDE]Wide=---,---
        #unroll for i in 0..<WIDE {
            p:=indices[i]>=0?&bodies[indices[i]]:rest
            speeds[i]=intrinsics.unaligned_load((^Wide)(&p.v))
            when MOTION {motions[i]=intrinsics.unaligned_load((^Wide)(&p.dp))}
        }
        c:=rows_transpose(speeds)
        out.v,out.v_tail,out.w,out.w_tail={c[0],c[1],c[2]},c[3],{c[4],c[5],c[6]},c[7]
        when MOTION {
            m:=rows_transpose(motions)
            out.dp,out.dq={m[0],m[1],m[2]},{m[4],m[5],m[6],m[7]}
        }
    } else {
        for i in 0..<N {
            p:=indices[i]>=0?&bodies[indices[i]]:rest
            lane_set3(&out.v,i,p.v)
            lane_set3(&out.w,i,p.w)
            when MOTION {
                lane_set3(&out.dp,i,p.dp)
                lane_set(&out.dq[0],i,p.dq.x);lane_set(&out.dq[1],i,p.dq.y);lane_set(&out.dq[2],i,p.dq.z);lane_set(&out.dq[3],i,p.dq.w)
            }
        }
    }
    return
}

// The motion of a body as the frame of a contact sees it, and back.
@(private)
body_turn :: #force_inline proc "contextless" (body:^Body_Wide($N),q:Quat,$MOTION:bool) #no_bounds_check {
    for i in 0..<N {
        lane_set3(&body.v,i,q_rotate(q,lane_get3(&body.v,i)))
        lane_set3(&body.w,i,q_rotate(q,lane_get3(&body.w,i)))
        when MOTION {
            lane_set3(&body.dp,i,q_rotate(q,lane_get3(&body.dp,i)))
            dq:Quat=quaternion(w=lane_get(&body.dq[3],i),x=lane_get(&body.dq[0],i),y=lane_get(&body.dq[1],i),z=lane_get(&body.dq[2],i))
            dq=q*dq*conj(q)
            lane_set(&body.dq[0],i,dq.x);lane_set(&body.dq[1],i,dq.y);lane_set(&body.dq[2],i,dq.z);lane_set(&body.dq[3],i,dq.w)
        }
    }
}
@(private)
body_unturn :: #force_inline proc "contextless" (body:^Body_Wide($N),q:Quat) #no_bounds_check {
    for i in 0..<N {
        lane_set3(&body.v,i,q_inv_rotate(q,lane_get3(&body.v,i)))
        lane_set3(&body.w,i,q_inv_rotate(q,lane_get3(&body.w,i)))
    }
}

@(private)
bodies_scatter :: #force_inline proc "contextless" (bodies:[]Solver_Body,indices:[$N]i32,body:^Body_Wide(N)) #no_bounds_check {
    when N==WIDE {
        rows:=rows_transpose({body.v.x,body.v.y,body.v.z,body.v_tail,body.w.x,body.w.y,body.w.z,body.w_tail})
        #unroll for i in 0..<WIDE {
            if indices[i]>=0 {intrinsics.unaligned_store((^Wide)(&bodies[indices[i]].v),rows[i])}
        }
    } else {
        for i in 0..<N {
            if indices[i]<0 {continue}
            target:=&bodies[indices[i]]
            target.v=lane_get3(&body.v,i)
            target.w=lane_get3(&body.w,i)
        }
    }
}

// The friction and restitution of a manifold: those of its contact, or, on a surface of a heightfield
// that has a rule, those of the rule mixed with shape B as two shapes mix (contact_mix_material).
@(private)
manifold_material :: #force_inline proc "contextless" (w:^World,contact:^Contact,a,b:^Shape,surface:u32) -> (friction,restitution:f32) #no_bounds_check {
    friction,restitution=contact.friction,contact.restitution
    if w.surface_rule_count==0 || a.type!=.Heightfield {return}
    key:=heightfield_surface(&w.heightfields[a.resource].field,surface)
    if key=={} {return}
    for rule in w.surface_rules[:w.surface_rule_count] {
        if rule.surface!=key {continue}
        return cmath.sqrt(rule.friction*b.friction),max(rule.restitution,b.restitution)
    }
    return
}

// A rolling contact follows the support of the round surface. Rotate its center
// with the body, leaving the radial offset along the normal. This leaves the
// normal torque unchanged. Friction still acts at the full contact lever arm.
@(private)
contact_radius :: proc "contextless" (shape:^Shape,rotation:Quat,n:Vec3) -> f32 {
    if shape.type==.Sphere || shape.type==.Capsule {return shape.size.x}
    if shape.type==.Cylinder && abs(dot(q_rotate(rotation,UP),n))<CYLINDER_FLAT {
        return shape.size.x
    }
    return 0
}

@(private) Lane_Row :: [8]f32
@(private,rodata) LANE_EMPTY:=Lane_Row{}

// The rows of the lanes, turned: the k-th float of every row in out[k].
@(private)
rows_load :: #force_inline proc "contextless" (rows:[$N]^Lane_Row) -> (out:[8]#simd[N]f32) #no_bounds_check {
    when N==WIDE {
        loaded:[WIDE]Wide=---
        #unroll for i in 0..<WIDE {loaded[i]=intrinsics.unaligned_load((^Wide)(rows[i]))}
        return rows_transpose(loaded)
    } else {
        for row,lane in rows {
            for k in 0..<8 {lane_set(&out[k],lane,row[k])}
        }
        return
    }
}
// Writes the lanes back as rows, but for the nil ones.
@(private)
rows_store :: #force_inline proc "contextless" (rows:[$N]^Lane_Row,lanes:[8]#simd[N]f32) #no_bounds_check {
    when N==WIDE {
        turned:=rows_transpose(lanes)
        #unroll for i in 0..<WIDE {
            if rows[i]!=nil {intrinsics.unaligned_store((^Wide)(rows[i]),turned[i])}
        }
    } else {
        lanes:=lanes
        for row,lane in rows {
            if row==nil {continue}
            for k in 0..<8 {row[k]=lane_get(&lanes[k],lane)}
        }
    }
}

// perp in lanes.
@(private)
perp4 :: #force_inline proc "contextless" (n:[3]#simd[$N]f32) -> [3]#simd[N]f32 {
    zero:#simd[N]f32=0
    flat:=simd.lanes_lt(simd.abs(n.x),0.57735027)
    side:=[3]#simd[N]f32{simd.select(flat,zero,n.y),simd.select(flat,n.z,-n.x),simd.select(flat,-n.y,zero)}
    return side*(1/simd.sqrt(simd.max(dot4(side,side),1e-30)))
}

// What a contact with a Special shape, a character on both sides or the rules of the world change in its lane.
@(private)
Contact_Lane :: struct {
    ma,mb:f32,
    ia,ib:Mat3,
    v_a,w_a,v_b,w_b,center_a,center_b:Vec3,
    radius_a,radius_b:f32, // contact_radius
    surface:Vec3,
    push:f32, // N, zero for a rigid contact
    friction,restitution:f32,
    turn:Quat,
    turn_side:i32,
}

@(private)
contact_lane_adjust :: proc(w:^World,contact:^Contact,manifold:^Manifold,l:^Contact_Lane) #no_bounds_check {
    shape_a,shape_b:=&w.shapes[contact.shape_a],&w.shapes[contact.shape_b]
    body_a,body_b:=&w.bodies[contact.body_a],&w.bodies[contact.body_b]
    rotation_a:=body_a.rotation*shape_a.local.q
    rotation_b:=body_b.rotation*shape_b.local.q
    l.turn=QUAT_IDENTITY
    // Only singles have bodies that turn: the others turn a static or sleeping side, which does not move.
    if .Twin in (shape_a.flags+shape_b.flags) {
        to:=xf_inv(contact_through(w,contact))
        l.center_a=xf_point(to,xf_point(twin_through(w,shape_a),l.center_a))
        l.center_b=xf_point(to,xf_point(twin_through(w,shape_b),l.center_b))
        l.turn,l.turn_side=contact_turn(w,contact)
        if l.turn_side==1 {
            l.v_a,l.w_a=q_rotate(l.turn,l.v_a),q_rotate(l.turn,l.w_a)
            l.ia=mat3_rotate(l.turn,l.ia)
            rotation_a=l.turn*rotation_a
        } else if l.turn_side==2 {
            l.v_b,l.w_b=q_rotate(l.turn,l.v_b),q_rotate(l.turn,l.w_b)
            l.ib=mat3_rotate(l.turn,l.ib)
            rotation_b=l.turn*rotation_b
        }
    }
    if l.ma>0 && l.mb>0 {
        if w.push_rule_count>0 {l.push=push_force_of(w,shape_a.filter.layers,shape_b.filter.layers)}
        if l.push==0 && .Character in (body_a.flags&body_b.flags) {l.push=w.character_push_force}
        // Between two dynamic bodies the shape of more dominance is not moved by the contact.
        if shape_a.dominance>shape_b.dominance {l.ma,l.ia=0,{}}
        if shape_a.dominance<shape_b.dominance {l.mb,l.ib=0,{}}
    }
    normal:=manifold.normal
    if shape_a.surface_speed!={} || shape_b.surface_speed!={} {
        surface:=q_rotate(rotation_b,shape_b.surface_speed)-q_rotate(rotation_a,shape_a.surface_speed)
        l.surface=surface-normal*dot(surface,normal)
    }
    l.friction,l.restitution=manifold_material(w,contact,shape_a,shape_b,manifold.surface)
    l.radius_a,l.radius_b=contact_radius(shape_a,rotation_a,normal),contact_radius(shape_b,rotation_b,normal)
}

// Fills the lanes of a block from the manifolds that `refs` names; a lane whose contact is -1 stays empty: it has
// no bodies and no mass, which solves to zero impulses.
@(private)
contact_block_prepare :: #force_inline proc(w:^World,c:^Contact_Block($N),warm:^Contact_Warm(N),refs:[]Constraint_Ref) #no_bounds_check {
    F :: #simd[N]f32
    st:=&w.step
    zero,one:F=0,1
    empty:=(^Lane_Row)(&LANE_EMPTY)
    heads,points_01,points_23,solved,masses_a,masses_b,bodies_a,bodies_b,centers_a,centers_b:[N]^Lane_Row=---,---,---,---,---,---,---,---,---,---
    friction,restitution,rolling,radius_a,radius_b,push:F
    surface:[3]F
    adjusted:[N]Contact_Lane=---
    adjust:=w.push_rule_count>0 || w.surface_rule_count>0
    lanes_adjusted:=false
    counts:[N]i32
    c.count,c.bounce,c.rolls,c.yields=0,false,false,false
    c.turn,c.turn_side=QUAT_IDENTITY,0
    for lane in 0..<N {
        ref:=refs[lane]
        if ref.contact<0 {
            c.a[lane],c.b[lane],c.write_a[lane],c.write_b[lane]=-1,-1,-1,-1
            heads[lane],points_01[lane],points_23[lane],solved[lane]=empty,empty,empty,empty
            masses_a[lane],masses_b[lane],bodies_a[lane],bodies_b[lane]=empty,empty,empty,empty
            centers_a[lane],centers_b[lane]=empty,empty
            continue
        }
        contact:=&w.contacts[ref.contact]
        manifold:=ref.manifold==0?&w.manifolds[ref.contact]:&w.extra_manifolds[contact.extra][ref.manifold-1]
        state:=ref.manifold==0?&contact.manifold:&w.blocks[contact.extra].manifolds[ref.manifold-1]
        body_a,body_b:=&w.bodies[contact.body_a],&w.bodies[contact.body_b]
        a,b:=ref.a,ref.b
        c.a[lane],c.b[lane]=a,b
        heads[lane]=(^Lane_Row)(manifold)
        points_01[lane],points_23[lane]=(^Lane_Row)(&manifold.points[0]),(^Lane_Row)(&manifold.points[2])
        solved[lane]=(^Lane_Row)(state)
        masses_a[lane]=a>=0?(^Lane_Row)(&st.masses[a]):empty
        masses_b[lane]=b>=0?(^Lane_Row)(&st.masses[b]):empty
        bodies_a[lane]=a>=0?(^Lane_Row)(&st.bodies[a]):empty
        bodies_b[lane]=b>=0?(^Lane_Row)(&st.bodies[b]):empty
        centers_a[lane],centers_b[lane]=(^Lane_Row)(&body_a.center),(^Lane_Row)(&body_b.center)
        counts[lane]=manifold.count
        c.count=max(c.count,manifold.count)
        if contact.rolling_resistance>0 {
            c.rolls=true
            lane_set(&rolling,lane,contact.rolling_resistance)
        }
        if adjust || .Special in contact.flags || .Character in (body_a.flags&body_b.flags) {
            l:=&adjusted[lane]
            l^={center_a=body_a.center,center_b=body_b.center}
            if a>=0 {l.ma,l.ia,l.v_a,l.w_a=st.params[a].inv_mass,st.params[a].inv_inertia,st.bodies[a].v,st.bodies[a].w}
            if b>=0 {l.mb,l.ib,l.v_b,l.w_b=st.params[b].inv_mass,st.params[b].inv_inertia,st.bodies[b].v,st.bodies[b].w}
            contact_lane_adjust(w,contact,manifold,l)
            lane_set(&friction,lane,l.friction)
            lane_set(&restitution,lane,l.restitution)
            lane_set(&radius_a,lane,l.radius_a)
            lane_set(&radius_b,lane,l.radius_b)
            lane_set(&push,lane,l.push)
            lane_set3(&surface,lane,l.surface)
            if l.restitution!=0 {c.bounce=true}
            if l.push>0 || l.surface!={} {c.yields=true}
            counts[lane]|=1<<8 // adjusted
            lanes_adjusted=true
        } else {
            lane_set(&friction,lane,contact.friction)
            lane_set(&restitution,lane,contact.restitution)
            if contact.restitution!=0 {c.bounce=true}
        }
    }
    head,impulses:=rows_load(heads),rows_load(solved)
    mass_a,mass_b:=rows_load(masses_a),rows_load(masses_b)
    body_a,body_b:=rows_load(bodies_a),rows_load(bodies_b)
    place_a,place_b:=rows_load(centers_a),rows_load(centers_b)
    ma,mb:=mass_a[6],mass_b[6]
    ia:=Sym3(N){mass_a[0],mass_a[1],mass_a[2],mass_a[3],mass_a[4],mass_a[5]}
    ib:=Sym3(N){mass_b[0],mass_b[1],mass_b[2],mass_b[3],mass_b[4],mass_b[5]}
    v_a,w_a:=[3]F{body_a[0],body_a[1],body_a[2]},[3]F{body_a[4],body_a[5],body_a[6]}
    v_b,w_b:=[3]F{body_b[0],body_b[1],body_b[2]},[3]F{body_b[4],body_b[5],body_b[6]}
    origin_a,origin_b:=[3]F{place_a[0],place_a[1],place_a[2]},[3]F{place_b[0],place_b[1],place_b[2]}
    if lanes_adjusted {
        for &l,lane in adjusted {
            if counts[lane]&(1<<8)==0 {continue}
            counts[lane]&~=1<<8
            lane_set(&ma,lane,l.ma);lane_set(&mb,lane,l.mb)
            lane_set_sym(&ia,lane,l.ia);lane_set_sym(&ib,lane,l.ib)
            lane_set3(&v_a,lane,l.v_a);lane_set3(&w_a,lane,l.w_a)
            lane_set3(&v_b,lane,l.v_b);lane_set3(&w_b,lane,l.w_b)
            lane_set3(&origin_a,lane,l.center_a);lane_set3(&origin_b,lane,l.center_b)
            c.turn,c.turn_side=l.turn,l.turn_side
        }
    }
    n:=[3]F{head[0],head[1],head[2]}
    tangent1:=perp4(n)
    tangent2:=cross4(tangent1,n)
    c.normal,c.tangent1,c.tangent2=n,tangent1,tangent2
    c.inv_mass_a,c.inv_mass_b,c.inv_inertia_a,c.inv_inertia_b=ma,mb,ia,ib
    c.friction,c.restitution,c.surface=friction,restitution,surface
    moves_a,moves_b:=simd.lanes_gt(ma,zero),simd.lanes_gt(mb,zero)
    both:=simd.bit_and(moves_a,moves_b)
    for lane in 0..<N {
        c.write_a[lane]=lane_get(&ma,lane)>0?c.a[lane]:-1
        c.write_b[lane]=lane_get(&mb,lane)>0?c.b[lane]:-1
    }
    contact_soft,static_soft:=st.contact_softness,st.static_softness
    c.bias_rate=simd.select(both,F(contact_soft.mass_scale*contact_soft.bias_rate),F(static_soft.mass_scale*static_soft.bias_rate))
    c.mass_scale=simd.select(both,F(contact_soft.mass_scale),F(static_soft.mass_scale))
    c.impulse_scale=simd.select(both,F(contact_soft.impulse_scale),F(static_soft.impulse_scale))
    count:=(#simd[N]i32)(intrinsics.unaligned_load((^#simd[N]i32)(&counts)))
    c.push_cap=simd.select(simd.lanes_gt(push,zero),push*st.h/simd.max((F)(count),one),F(max(f32)))
    flags:=simd.bit_or(transmute(#simd[N]u32)body_a[3],transmute(#simd[N]u32)body_b[3])
    held:=simd.lanes_ne(simd.bit_and(flags,(#simd[N]u32)(BODY_FLAG_TOI_BIT)),(#simd[N]u32)(0))
    offset_a,offset_b:=radius_a*n,radius_b*n
    pairs:[2][8]F=---
    pairs[0]=rows_load(points_01)
    if c.count>2 {pairs[1]=rows_load(points_23)}
    m:=ma+mb
    center_a,center_b,linear,angular_a,angular_b:[3]F
    total_weight:F
    for i in 0..<int(c.count) {
        row:=pairs[i>>1][(i&1)*4:]
        used:=transmute(#simd[N]u32)simd.lanes_gt(count,(#simd[N]i32)(i32(i)))
        place:=[3]F{row[0],row[1],row[2]}
        separation:=row[3]
        ra,rb:=place-origin_a,place-origin_b
        rna,rnb:=cross4(ra,n),cross4(rb,n)
        k:=m+dot4(rna,sym_mul4(ia,rna))+dot4(rnb,sym_mul4(ib,rnb))
        // Points that only speculate weigh little in the place where friction acts.
        weight:=simd.select(used,simd.clamp(2-separation/SPECULATIVE_DISTANCE,F(1e-10),one),zero)
        center_a+=weight*ra
        center_b+=weight*rb
        total_weight+=weight
        lift:=simd.bit_and(held,simd.lanes_gt(separation,F(TOI_RIGID_SEPARATION_LIMIT)))
        separation=simd.select(lift,simd.max(separation,F(TOI_RIGID_SEPARATION)),separation)
        point:=&c.points[i]
        // The distance to where friction acts, once known, takes the place of the anchor without its offset.
        point.lever_arm=zero
        ra-=offset_a
        rb+=offset_b
        point.ra,point.rb=ra,rb
        point.base_separation=separation-dot4(rb-ra,n)
        c.relative_velocity[i]=dot4(n,v_b+cross4(w_b,rb)-v_a-cross4(w_a,ra))
        point.normal_impulse=simd.select(used,impulses[i],zero)
        point.normal_mass=simd.select(simd.bit_and(used,simd.lanes_gt(k,zero)),1/simd.max(k,F(1e-30)),zero)
        point.separation=separation
        point.total_impulse,c.restitution_impulse[i]=zero,zero
        pressed:=point.normal_impulse*n
        linear+=pressed
        angular_a+=cross4(ra,pressed)
        angular_b+=cross4(rb,pressed)
    }
    scale:=1/simd.max(total_weight,F(1e-30))
    center_a*=scale
    center_b*=scale
    c.center_a,c.center_b=center_a,center_b
    for i in 0..<int(c.count) {
        point:=&c.points[i]
        arm:=point.ra+offset_a-center_a
        point.lever_arm=simd.select(transmute(#simd[N]u32)simd.lanes_gt(count,(#simd[N]i32)(i32(i))),simd.sqrt(dot4(arm,arm)),zero)
    }
    rta1,rta2:=cross4(center_a,tangent1),cross4(center_a,tangent2)
    rtb1,rtb2:=cross4(center_b,tangent1),cross4(center_b,tangent2)
    ia_rta2,ib_rtb2:=sym_mul4(ia,rta2),sym_mul4(ib,rtb2)
    kxx:=m+dot4(rta1,sym_mul4(ia,rta1))+dot4(rtb1,sym_mul4(ib,rtb1))
    kyy:=m+dot4(rta2,ia_rta2)+dot4(rtb2,ib_rtb2)
    kxy:=dot4(rta1,ia_rta2)+dot4(rtb1,ib_rtb2)
    det:=kxx*kyy-kxy*kxy
    inv_det:=simd.select(simd.lanes_ne(det,zero),1/det,zero)
    c.tangent_mass={kyy*inv_det,-kxy*inv_det,kxx*inv_det}
    old_friction:=[3]F{impulses[5],impulses[6],impulses[7]}
    c.friction_impulse={dot4(old_friction,tangent1),dot4(old_friction,tangent2)}
    kt:=dot4(n,sym_mul4(sym_add4(ia,ib),n))
    c.twist_mass=simd.select(simd.lanes_gt(kt,zero),1/simd.max(kt,F(1e-30)),zero)
    c.twist_impulse=impulses[4]
    c.rolling_resistance,c.rolling_mass,c.rolling_impulse=rolling,{},{}
    if c.rolls {
        c.rolling_mass=sym_inverse4(sym_add4(ia,ib))
        for lane in 0..<N {
            ref:=refs[lane]
            if ref.contact<0 {continue}
            contact:=&w.contacts[ref.contact]
            if contact.rolling_resistance<=0 {continue}
            state:=ref.manifold==0?&contact.manifold:&w.blocks[contact.extra].manifolds[ref.manifold-1]
            lane_set3(&c.rolling_impulse,lane,state.rolling_impulse)
        }
    }
    warm.write_a,warm.write_b=c.write_a,c.write_b
    contact_block_warm(c,warm,linear,angular_a,angular_b)
}

// Leaves the warm start of a block ready, from the sum of its normal impulses and of their moments.
@(private)
contact_block_warm :: #force_inline proc "contextless" (c:^Contact_Block($N),warm:^Contact_Warm(N),linear,angular_a,angular_b:[3]#simd[N]f32) #no_bounds_check {
    slide:=c.friction_impulse[0]*c.tangent1+c.friction_impulse[1]*c.tangent2
    twist:=c.twist_impulse*c.normal
    if c.rolls {twist+=c.rolling_impulse}
    p:=linear+slide
    v_a,v_b:=-c.inv_mass_a*p,c.inv_mass_b*p
    w_a:=-sym_mul4(c.inv_inertia_a,angular_a+cross4(c.center_a,slide)+twist)
    w_b:=sym_mul4(c.inv_inertia_b,angular_b+cross4(c.center_b,slide)+twist)
    when N==WIDE {
        warm.add_a=transmute([WIDE]Lane_Row)rows_transpose({v_a.x,v_a.y,v_a.z,{},w_a.x,w_a.y,w_a.z,{}})
        warm.add_b=transmute([WIDE]Lane_Row)rows_transpose({v_b.x,v_b.y,v_b.z,{},w_b.x,w_b.y,w_b.z,{}})
    } else {
        for i in 0..<N {
            add :: #force_inline proc "contextless" (v,w:Vec3) -> Lane_Row {return {v.x,v.y,v.z,0,w.x,w.y,w.z,0}}
            va,wa,vb,wb:=lane_get3(&v_a,i),lane_get3(&w_a,i),lane_get3(&v_b,i),lane_get3(&w_b,i)
            if c.turn_side==1 {va,wa=q_inv_rotate(c.turn,va),q_inv_rotate(c.turn,wa)}
            if c.turn_side==2 {vb,wb=q_inv_rotate(c.turn,vb),q_inv_rotate(c.turn,wb)}
            warm.add_a[i],warm.add_b[i]=add(va,wa),add(vb,wb)
        }
    }
}

@(private)
contact_warm_apply :: #force_inline proc "contextless" (st:^Step,warm:^Contact_Warm($N)) #no_bounds_check {
    // Between the velocities of a body are its flags, which are not a number: a sum would lose them.
    apply :: #force_inline proc "contextless" (body:^Solver_Body,add:^Lane_Row) {
        row:=intrinsics.unaligned_load((^Wide)(&body.v))
        sum:=row+intrinsics.unaligned_load((^Wide)(add))
        intrinsics.unaligned_store((^Wide)(&body.v),simd.shuffle(sum,row,0,1,2,11,4,5,6,15))
    }
    #unroll for i in 0..<N {
        if warm.write_a[i]>=0 {apply(&st.bodies[warm.write_a[i]],&warm.add_a[i])}
        if warm.write_b[i]>=0 {apply(&st.bodies[warm.write_b[i]],&warm.add_b[i])}
    }
}

// One Gauss-Seidel pass. With the bias it pushes penetration out softly; without it (relax) it removes
// the velocity the push added and applies friction.
@(private)
contact_block_solve :: #force_inline proc "contextless" (st:^Step,c:^Contact_Block($N),warm:^Contact_Warm(N),contact_speed:f32,$USE_BIAS:bool) #no_bounds_check {
    F :: #simd[N]f32
    rest:=SOLVER_BODY_REST
    inv_h:F=st.inv_h
    push:F=-contact_speed
    zero,one:F=0,1
    a:=bodies_gather(st.bodies,c.a,&rest,!USE_BIAS)
    b:=bodies_gather(st.bodies,c.b,&rest,!USE_BIAS)
    when N==1 {contact_turn_in(c,&a,&b,!USE_BIAS)}
    n:=c.normal
    ma,mb:=c.inv_mass_a,c.inv_mass_b
    when !USE_BIAS {
        // The anchors turned with their bodies: measured against the normal turned the other way.
        na:=rotate_inverse4(a.dq,n)
        nb:=rotate_inverse4(b.dq,n)
        travel:=dot4(b.dp-a.dp,n)
        angular_a,angular_b:[3]F
    }
    approach:=dot4(b.v-a.v,n)
    total_normal,twist_limit:=zero,zero
    for &point in c.points[:c.count] {
        ra,rb:=point.ra,point.rb
        when !USE_BIAS {point.separation=travel+dot4(rb,nb)-dot4(ra,na)+point.base_separation}
        s:=point.separation
        // Speculative: allow exactly the approach that closes the gap in this substep.
        speculative:=simd.lanes_gt(s,zero)
        rna,rnb:=cross4(ra,n),cross4(rb,n)
        vn:=approach+dot4(b.w,rnb)-dot4(a.w,rna)
        old:=point.normal_impulse
        new:F
        when USE_BIAS {
            bias:=simd.select(speculative,s*inv_h,simd.max(c.bias_rate*s,push))
            new=old-point.normal_mass*(simd.select(speculative,one,c.mass_scale)*vn+bias)-simd.select(speculative,zero,c.impulse_scale)*old
        } else {
            new=old-point.normal_mass*(vn+simd.max(s*inv_h,zero))
        }
        new=simd.max(new,zero)
        if c.yields {new=simd.min(new,c.push_cap)}
        impulse:=new-old
        point.normal_impulse=new
        when !USE_BIAS {
            total_normal+=new
            twist_limit+=point.lever_arm*new
            point.total_impulse+=new
            angular_a+=new*rna
            angular_b+=new*rnb
        }
        da:=ma*impulse
        db:=mb*impulse
        a.v-=da*n
        a.w-=sym_mul4(c.inv_inertia_a,impulse*rna)
        b.v+=db*n
        b.w+=sym_mul4(c.inv_inertia_b,impulse*rnb)
        approach+=da+db
    }
    when !USE_BIAS {
    if c.rolls {
        // Rolling resistance: an angular impulse against the relative spin, bounded by the pressure.
        old:=c.rolling_impulse
        spin:=b.w-a.w
        impulse:=old-sym_mul4(c.rolling_mass,spin)
        limit:=c.rolling_resistance*total_normal
        l2:=dot4(impulse,impulse)
        impulse*=simd.select(simd.lanes_gt(l2,limit*limit),limit/simd.sqrt(simd.max(l2,1e-30)),one)
        c.rolling_impulse=impulse
        delta:=impulse-old
        a.w-=sym_mul4(c.inv_inertia_a,delta)
        b.w+=sym_mul4(c.inv_inertia_b,delta)
    }
        // Friction against spinning about the normal, bounded by the pressure and its lever arm.
        {
            limit:=c.friction*twist_limit
            impulse:=simd.clamp(c.twist_impulse-c.twist_mass*dot4(n,b.w-a.w),-limit,limit)
            delta:=(impulse-c.twist_impulse)*n
            c.twist_impulse=impulse
            a.w-=sym_mul4(c.inv_inertia_a,delta)
            b.w+=sym_mul4(c.inv_inertia_b,delta)
        }
        // Friction against sliding, as one 2D impulse at the center of pressure.
        {
            ra,rb:=c.center_a,c.center_b
            vr:=b.v+cross4(b.w,rb)-a.v-cross4(a.w,ra)
            if c.yields {vr+=c.surface}
            vt0,vt1:=dot4(vr,c.tangent1),dot4(vr,c.tangent2)
            f0:=c.friction_impulse[0]-(c.tangent_mass[0]*vt0+c.tangent_mass[1]*vt1)
            f1:=c.friction_impulse[1]-(c.tangent_mass[1]*vt0+c.tangent_mass[2]*vt1)
            limit:=c.friction*total_normal
            l2:=f0*f0+f1*f1
            scale:=simd.select(simd.lanes_gt(l2,limit*limit),limit/simd.sqrt(l2),one)
            f0*=scale
            f1*=scale
            p:=(f0-c.friction_impulse[0])*c.tangent1+(f1-c.friction_impulse[1])*c.tangent2
            c.friction_impulse={f0,f1}
            a.v-=ma*p
            a.w-=sym_mul4(c.inv_inertia_a,cross4(ra,p))
            b.v+=mb*p
            b.w+=sym_mul4(c.inv_inertia_b,cross4(rb,p))
        }
        contact_block_warm(c,warm,total_normal*n,angular_a,angular_b)
    }
    when N==1 {contact_turn_out(c,&a,&b)}
    bodies_scatter(st.bodies,c.write_a,&a)
    bodies_scatter(st.bodies,c.write_b,&b)
}

// Bounce: points that approached faster than the threshold and carried compression impulse leave with the
// restitution speed, capped by restitution * compression_impulse so multi-iteration restitution in elastic
// stacks or chains cannot inject energy.
@(private)
contact_block_restitution :: #force_inline proc "contextless" (st:^Step,c:^Contact_Block($N),restitution_threshold:f32) #no_bounds_check {
    if !c.bounce {return}
    rest:=SOLVER_BODY_REST
    inv_h:#simd[N]f32=st.inv_h
    threshold:#simd[N]f32=-restitution_threshold
    zero:#simd[N]f32=0
    a:=bodies_gather(st.bodies,c.a,&rest,true)
    b:=bodies_gather(st.bodies,c.b,&rest,true)
    when N==1 {contact_turn_in(c,&a,&b,true)}
    n:=c.normal
    na:=rotate_inverse4(a.dq,n)
    nb:=rotate_inverse4(b.dq,n)
    travel:=dot4(b.dp-a.dp,n)
    approach:=dot4(b.v-a.v,n)
    bouncy:=simd.lanes_gt(c.restitution,zero)
    for &point,i in c.points[:c.count] {
        ra,rb:=point.ra,point.rb
        s:=travel+dot4(rb,nb)-dot4(ra,na)+point.base_separation
        compression:=point.total_impulse-c.restitution_impulse[i]
        armed:=simd.bit_and(bouncy,simd.bit_and(simd.lanes_le(c.relative_velocity[i],threshold),simd.lanes_gt(compression,zero)))
        spec_bias:=simd.max(zero,s*inv_h)
        velocity_bias:=simd.select(armed,c.restitution*c.relative_velocity[i],spec_bias)
        rna,rnb:=cross4(ra,n),cross4(rb,n)
        vn:=approach+dot4(b.w,rnb)-dot4(a.w,rna)
        normal_mass:=simd.select(bouncy,point.normal_mass,zero)
        old:=point.normal_impulse
        new:=simd.max(old-normal_mass*(vn+velocity_bias),zero)
        if c.yields {new=simd.min(new,c.push_cap)}
        impulse:=simd.select(bouncy,new-old,zero)
        approach_impulse:=simd.min(simd.max(-normal_mass*vn,zero),simd.max(impulse,zero))
        allowance:=c.restitution*(compression+approach_impulse)-c.restitution_impulse[i]
        max_impulse:=approach_impulse+simd.max(allowance,zero)
        impulse=simd.select(armed,simd.min(impulse,max_impulse),impulse)
        point.normal_impulse=old+impulse
        c.restitution_impulse[i]=simd.max(c.restitution_impulse[i]+(impulse-approach_impulse),zero)
        point.total_impulse+=impulse
        da:=c.inv_mass_a*impulse
        db:=c.inv_mass_b*impulse
        a.v-=da*n
        a.w-=sym_mul4(c.inv_inertia_a,impulse*rna)
        b.v+=db*n
        b.w+=sym_mul4(c.inv_inertia_b,impulse*rnb)
        approach+=da+db
    }
    when N==1 {contact_turn_out(c,&a,&b)}
    bodies_scatter(st.bodies,c.write_a,&a)
    bodies_scatter(st.bodies,c.write_b,&b)
}

@(private)
contact_turn_in :: #force_inline proc "contextless" (c:^Contact_Block($N),a,b:^Body_Wide(N),$MOTION:bool) {
    if c.turn_side==1 {body_turn(a,c.turn,MOTION)} else if c.turn_side==2 {body_turn(b,c.turn,MOTION)}
}
@(private)
contact_turn_out :: #force_inline proc "contextless" (c:^Contact_Block($N),a,b:^Body_Wide(N)) {
    if c.turn_side==1 {body_unturn(a,c.turn)} else if c.turn_side==2 {body_unturn(b,c.turn)}
}

@(private)
contact_block_store :: #force_inline proc(w:^World,c:^Contact_Block($N),refs:[]Constraint_Ref) #no_bounds_check {
    F :: #simd[N]f32
    states,results:[N]^Lane_Row
    for lane in 0..<N {
        ref:=refs[lane]
        if ref.contact<0 {continue}
        contact:=&w.contacts[ref.contact]
        manifold:=ref.manifold==0?&w.manifolds[ref.contact]:&w.extra_manifolds[contact.extra][ref.manifold-1]
        state:=ref.manifold==0?&contact.manifold:&w.blocks[contact.extra].manifolds[ref.manifold-1]
        states[lane],results[lane]=(^Lane_Row)(state),(^Lane_Row)(&manifold.impulses)
        if c.rolls {state.rolling_impulse=lane_get3(&c.rolling_impulse,lane)}
    }
    zero:F=0
    solved,out:[8]F
    #unroll for i in 0..<MANIFOLD_MAX_POINTS {
        if i<int(c.count) {
            point:=&c.points[i]
            solved[i]=simd.max(point.normal_impulse-c.restitution_impulse[i],zero)
            out[i],out[4+i]=point.total_impulse,-c.relative_velocity[i]
        }
    }
    friction:=c.friction_impulse[0]*c.tangent1+c.friction_impulse[1]*c.tangent2
    solved[4],solved[5],solved[6],solved[7]=c.twist_impulse,friction.x,friction.y,friction.z
    rows_store(states,solved)
    rows_store(results,out)
}

@(private)
contacts_prepare_task :: #force_inline proc(data:rawptr,first,last,worker:int) #no_bounds_check {
    w:=(^World)(data)
    has_restitution:=false
    for index in first..<last {
        block:=&w.step.wide[index]
        contact_block_prepare(w,block,&w.step.wide_warm[index],w.step.refs[index*WIDE:][:WIDE])
        if block.bounce {has_restitution=true}
    }
    if has_restitution {sync.atomic_store(&w.step.any_restitution,1)}
}

@(private)
contacts_singles_prepare_task :: proc(data:rawptr,first,last,worker:int) #no_bounds_check {
    w:=(^World)(data)
    has_restitution:=false
    for index in first..<last {
        block:=&w.step.singles[index]
        contact_block_prepare(w,block,&w.step.singles_warm[index],w.step.ref_scratch[index:][:1])
        if block.bounce {has_restitution=true}
    }
    if has_restitution {sync.atomic_store(&w.step.any_restitution,1)}
}

@(private)
contacts_pass :: #force_inline proc(w:^World,blocks:[]Contact_Block($N),warm:[]Contact_Warm(N)) #no_bounds_check {
    st:=&w.step
    switch st.pass {
    case .Warm_Start: for &row in warm {contact_warm_apply(st,&row)}
    case .Solve:
        if st.use_bias {
            for &c,i in blocks {contact_block_solve(st,&c,&warm[i],w.desc.contact_speed,true)}
        } else {
            for &c,i in blocks {contact_block_solve(st,&c,&warm[i],w.desc.contact_speed,false)}
        }
    case .Restitution: for &c in blocks {contact_block_restitution(st,&c,w.desc.restitution_threshold)}
    }
}

@(private)
contacts_store_task :: #force_inline proc(data:rawptr,first,last,worker:int) #no_bounds_check {
    w:=(^World)(data)
    for index in first..<last {contact_block_store(w,&w.step.wide[index],w.step.refs[index*WIDE:][:WIDE])}
}

@(private)
contacts_singles_store_task :: proc(data:rawptr,first,last,worker:int) #no_bounds_check {
    w:=(^World)(data)
    for index in first..<last {contact_block_store(w,&w.step.singles[index],w.step.ref_scratch[index:][:1])}
}
