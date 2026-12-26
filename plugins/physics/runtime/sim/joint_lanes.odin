package mirai_physics

import cmath "core:math"
import "core:simd"

// Joints of every kernel but General are solved eight at a time, like contacts: a block holds joints of one
// kernel and one graph color. The joints without color share bodies and run in order on blocks of one lane.
// General joints go through joint_solve, one at a time.
@(private) LANE_JOINT_KERNELS :: int(Joint_Kernel.General)

@(private) Joint_Block :: struct($N:int) {
    a,b:[N]i32,             // solver bodies, as in Contact_Block
    joint:[N]i32,           // slot of the joint, -1 in an empty lane
    kernel:Joint_Kernel,
    flags:Joint_Flags,      // of all the lanes
    _:[2]u32,
    // At the poses of the substep, which only the passes with Step.moved_bodies find changed: the anchors from the
    // centers of mass, the way from one to the other, and the inverse of the mass that resists moving them apart.
    anchor_a,anchor_b,apart:[3]#simd[N]f32,
    point_mass:Sym3(N),
    ma,mb:#simd[N]f32,
    ia,ib:Sym3(N),
    linear:[3]#simd[N]f32,
    ra,rb:[3]#simd[N]f32,   // anchors from the centers of mass at the start of the step, world axes
    dc:[3]#simd[N]f32,      // center of B less center of A at the start of the step
    // A joint that only holds a point reads nothing from here on.
    frame_a,frame_b:[4]#simd[N]f32, // at the poses of the substep
    qa,qb:[4]#simd[N]f32,   // world rotation of the frames at the start of the step: x, y, z, w
    angular:[3]#simd[N]f32,
    angular_mass:Sym3(N),   // inverse of ia+ib
    lower,upper,cone,length:#simd[N]f32,
    target,drive_speed,max_drive_impulse:#simd[N]f32, // of the drive: position, velocity and force times the substep
    drive_bias,drive_mass,drive_decay:#simd[N]f32,    // softness of the drive: rigid without a position
    target_q:[4]#simd[N]f32,                          // target relative quaternion for 3D spherical drive: x, y, z, w
    drive_omega:[3]#simd[N]f32,                       // target angular velocity in frame A for 3D spherical drive
    limit,drive,coned,drive_pos:#simd[N]u32,          // lanes that have each option
    lower_impulse,upper_impulse,drive_impulse,cone_impulse:#simd[N]f32,
}

@(private) Joint_Row :: struct($N:int) {lin,ang_a,ang_b:[3]#simd[N]f32,mass:#simd[N]f32}

// Constants of a pass, in every lane.
@(private) Joint_Pass :: struct($N:int) {bias_rate,mass_scale,impulse_scale,inv_h,zero,one:#simd[N]f32,warm,use_bias:bool}

@(private) lane_mask_set :: #force_inline proc "contextless" (m:^#simd[$N]u32,lane:int,on:bool) {(^[N]u32)(m)[lane]=on?~u32(0):0}

@(private) quat_conj4 :: #force_inline proc "contextless" (q:[4]#simd[$N]f32) -> [4]#simd[N]f32 {return {-q[0],-q[1],-q[2],q[3]}}
// Product of quaternions given as x, y, z, w.
@(private)
quat_mul4 :: #force_inline proc "contextless" (a,b:[4]#simd[$N]f32) -> [4]#simd[N]f32 {
    return {
        a[3]*b[0]+a[0]*b[3]+a[1]*b[2]-a[2]*b[1],
        a[3]*b[1]-a[0]*b[2]+a[1]*b[3]+a[2]*b[0],
        a[3]*b[2]+a[0]*b[1]-a[1]*b[0]+a[2]*b[3],
        a[3]*b[3]-a[0]*b[0]-a[1]*b[1]-a[2]*b[2],
    }
}
@(private)
rotate4 :: #force_inline proc "contextless" (q:[4]#simd[$N]f32,v:[3]#simd[N]f32) -> [3]#simd[N]f32 {
    u:=[3]#simd[N]f32{q[0],q[1],q[2]}
    t:=cross4(u,v)
    s:=cross4(u,t)+q[3]*t
    return v+s+s
}
// Axis X, Y or Z of the frame that q turns to.
@(private)
quat_axis4 :: #force_inline proc "contextless" (q:[4]#simd[$N]f32,$AXIS:int) -> [3]#simd[N]f32 {
    x,y,z,w:=q[0],q[1],q[2],q[3]
    one:#simd[N]f32=1
    two:#simd[N]f32=2
    when AXIS==0 {
        return {one-two*(y*y+z*z),two*(x*y+w*z),two*(x*z-w*y)}
    } else when AXIS==1 {
        return {two*(x*y-w*z),one-two*(x*x+z*z),two*(y*z+w*x)}
    } else {
        return {two*(x*z+w*y),two*(y*z-w*x),one-two*(x*x+y*y)}
    }
}
// Zero for a vector too short to give a direction.
@(private)
normalize_length4 :: #force_inline proc "contextless" (v:[3]#simd[$N]f32) -> (n:[3]#simd[N]f32,l:#simd[N]f32) {
    zero:#simd[N]f32=0
    l=simd.sqrt(dot4(v,v))
    long:=simd.lanes_ge(l,1e-20)
    s:=simd.select(long,1/simd.max(l,1e-20),zero)
    return v*s,simd.select(long,l,zero)
}
@(private)
atan2_lanes :: #force_inline proc "contextless" (y,x:#simd[$N]f32) -> (out:#simd[N]f32) {
    y,x:=y,x
    for i in 0..<N {lane_set(&out,i,cmath.atan2(lane_get(&y,i),lane_get(&x,i)))}
    return
}
// Angle of a revolute joint or twist of a spherical one, in (-pi,pi].
@(private)
twist_angle4 :: #force_inline proc "contextless" (qa,qb:[4]#simd[$N]f32) -> #simd[N]f32 {
    rel:=quat_mul4(quat_conj4(qa),qb)
    zero:#simd[N]f32=0
    x:=simd.select(simd.lanes_lt(rel[3],zero),-rel[0],rel[0])
    return 2*atan2_lanes(x,simd.abs(rel[3]))
}
@(private) sym_add4 :: #force_inline proc "contextless" (a,b:Sym3($N)) -> Sym3(N) {
    return {a.xx+b.xx,a.yy+b.yy,a.zz+b.zz,a.xy+b.xy,a.xz+b.xz,a.yz+b.yz}
}
// The inverse of symmetric k; zero in the lanes where k is singular, with the tolerance of mat3_inverse.
@(private)
sym_inverse4 :: #force_inline proc "contextless" (k:Sym3($N)) -> Sym3(N) {
    zero:#simd[N]f32=0
    largest:#simd[N]f32=max(f32)
    scale:=simd.max(simd.max(simd.max(simd.abs(k.xx),simd.abs(k.yy)),simd.max(simd.abs(k.zz),simd.abs(k.xy))),simd.max(simd.abs(k.xz),simd.abs(k.yz)))
    valid:=simd.bit_and(simd.lanes_ge(scale,1.1754944e-38),simd.lanes_le(scale,largest))
    inv:=simd.select(valid,1/scale,zero)
    xx,yy,zz,xy,xz,yz:=inv*k.xx,inv*k.yy,inv*k.zz,inv*k.xy,inv*k.xz,inv*k.yz
    c_xx:=yy*zz-yz*yz
    c_xy:=xz*yz-xy*zz
    c_xz:=xy*yz-xz*yy
    c_yy:=xx*zz-xz*xz
    c_yz:=xy*xz-xx*yz
    c_zz:=xx*yy-xy*xy
    det:=xx*c_xx+xy*c_xy+xz*c_xz
    s:=inv/det
    ok:=simd.bit_and(simd.bit_and(valid,simd.lanes_ge(simd.abs(det),MAT3_SINGULAR)),simd.lanes_le(simd.abs(s),largest))
    s=simd.select(ok,s,zero)
    return {s*c_xx,s*c_yy,s*c_zz,s*c_xy,s*c_xz,s*c_yz}
}
// (ma+mb) I - [ra]x Ia [ra]x - [rb]x Ib [rb]x: the mass that resists moving the anchors apart.
@(private)
point_mass4 :: #force_inline proc "contextless" (jb:^Joint_Block($N),ra,rb:[3]#simd[N]f32) -> (k:Sym3(N)) {
    zero:#simd[N]f32=0
    m:=jb.ma+jb.mb
    k.xx,k.yy,k.zz=m,m,m
    add :: #force_inline proc "contextless" (k:^Sym3($N),i:Sym3(N),r:[3]#simd[N]f32) {
        zero:#simd[N]f32=0
        c0:=cross4(sym_mul4(i,[3]#simd[N]f32{zero,r.z,-r.y}),r)
        c1:=cross4(sym_mul4(i,[3]#simd[N]f32{-r.z,zero,r.x}),r)
        c2:=cross4(sym_mul4(i,[3]#simd[N]f32{r.y,-r.x,zero}),r)
        k.xx+=c0.x;k.xy+=c1.x;k.xz+=c2.x
        k.yy+=c1.y;k.yz+=c2.y;k.zz+=c2.z
    }
    add(&k,jb.ia,ra)
    add(&k,jb.ib,rb)
    return
}

@(private)
joint_row4 :: #force_inline proc "contextless" (jb:^Joint_Block($N),lin,ang_a,ang_b:[3]#simd[N]f32) -> (row:Joint_Row(N)) {
    zero:#simd[N]f32=0
    k:=dot4(lin,lin)*(jb.ma+jb.mb)+dot4(ang_a,sym_mul4(jb.ia,ang_a))+dot4(ang_b,sym_mul4(jb.ib,ang_b))
    row.lin=lin
    row.ang_a=ang_a
    row.ang_b=ang_b
    row.mass=simd.select(simd.lanes_gt(k,zero),1/simd.max(k,1e-30),zero)
    return
}
@(private)
row_speed4 :: #force_inline proc "contextless" (row:^Joint_Row($N),a,b:^Body_Wide(N)) -> #simd[N]f32 {
    return dot4(row.lin,b.v-a.v)+dot4(row.ang_b,b.w)-dot4(row.ang_a,a.w)
}
@(private)
row_apply4 :: #force_inline proc "contextless" (jb:^Joint_Block($N),row:^Joint_Row(N),a,b:^Body_Wide(N),impulse:#simd[N]f32) {
    a.v-=(jb.ma*impulse)*row.lin
    a.w-=sym_mul4(jb.ia,impulse*row.ang_a)
    b.v+=(jb.mb*impulse)*row.lin
    b.w+=sym_mul4(jb.ib,impulse*row.ang_b)
}

// Soft TGS unilateral limit: speculative when c > 0, compliant with mass_scale and impulse_scale when violated.
@(private)
row_limits4 :: #force_inline proc "contextless" (jb:^Joint_Block($N),row:^Joint_Row(N),a,b:^Body_Wide(N),pass:^Joint_Pass(N),position:#simd[N]f32,lanes:#simd[N]u32) {
    for is_upper in ([2]bool{false,true}) {
        c:=is_upper?jb.upper-position:position-jb.lower
        speculative:=simd.lanes_gt(c,pass.zero)
        bias:=simd.select(speculative,c*pass.inv_h,pass.bias_rate*c)
        mass_scale:=simd.select(speculative,pass.one,pass.mass_scale)
        impulse_scale:=simd.select(speculative,pass.zero,pass.impulse_scale)
        accumulated:=is_upper?&jb.upper_impulse:&jb.lower_impulse
        speed:=row_speed4(row,a,b)
        impulse:=-mass_scale*row.mass*((is_upper?-speed:speed)+bias)-impulse_scale*accumulated^
        next:=simd.max(accumulated^+impulse,pass.zero)
        impulse=simd.select(lanes,next-accumulated^,pass.zero)
        accumulated^+=impulse
        row_apply4(jb,row,a,b,is_upper?-impulse:impulse)
    }
}

// Drive and limits along one row, as axis_solve does them; `position` is the angle, translation or length along
// it.
@(private)
row_solve4 :: #force_inline proc "contextless" (jb:^Joint_Block($N),row:^Joint_Row(N),a,b:^Body_Wide(N),pass:^Joint_Pass(N),position:#simd[N]f32,flags:Joint_Flags) {
    if pass.warm {
        row_apply4(jb,row,a,b,jb.drive_impulse+jb.lower_impulse-jb.upper_impulse)
        return
    }
    if .Drive in flags {
        speed:=jb.drive_speed
        if .Limit in flags {
            up_cap:=(jb.upper-position)*pass.inv_h
            lo_cap:=(jb.lower-position)*pass.inv_h
            capped:=simd.select(simd.lanes_gt(speed,pass.zero),simd.min(speed,up_cap),simd.select(simd.lanes_lt(speed,pass.zero),simd.max(speed,lo_cap),speed))
            speed=simd.select(jb.limit,capped,speed)
        }
        impulse:=-row.mass*jb.drive_mass*(row_speed4(row,a,b)-speed+(position-jb.target)*jb.drive_bias)-jb.drive_decay*jb.drive_impulse
        next:=simd.clamp(jb.drive_impulse+impulse,-jb.max_drive_impulse,jb.max_drive_impulse)
        impulse=simd.select(jb.drive,next-jb.drive_impulse,pass.zero)
        jb.drive_impulse+=impulse
        row_apply4(jb,row,a,b,impulse)
    }
    if .Limit in flags {row_limits4(jb,row,a,b,pass,position,jb.limit)}
}

// The anchors coincide.
@(private)
joint_point4 :: #force_inline proc "contextless" (jb:^Joint_Block($N),a,b:^Body_Wide(N),pass:^Joint_Pass(N),ra,rb,d:[3]#simd[N]f32) {
    impulse:=jb.linear
    if !pass.warm {
        speed:=b.v+cross4(b.w,rb)-a.v-cross4(a.w,ra)
        impulse=-pass.mass_scale*sym_mul4(jb.point_mass,speed+pass.bias_rate*d)-pass.impulse_scale*jb.linear
        jb.linear+=impulse
    }
    a.v-=jb.ma*impulse
    a.w-=sym_mul4(jb.ia,cross4(ra,impulse))
    b.v+=jb.mb*impulse
    b.w+=sym_mul4(jb.ib,cross4(rb,impulse))
}

// The frames keep their relative rotation.
@(private)
joint_lock4 :: #force_inline proc "contextless" (jb:^Joint_Block($N),a,b:^Body_Wide(N),pass:^Joint_Pass(N),qa,qb:[4]#simd[N]f32) {
    impulse:=jb.angular
    if !pass.warm {
        rel:=quat_mul4(qb,quat_conj4(qa))
        two:#simd[N]f32=2
        sign:=simd.select(simd.lanes_lt(rel[3],pass.zero),-two,two)
        c:=[3]#simd[N]f32{sign*rel[0],sign*rel[1],sign*rel[2]}
        impulse=-pass.mass_scale*sym_mul4(jb.angular_mass,b.w-a.w+pass.bias_rate*c)-pass.impulse_scale*jb.angular
        jb.angular+=impulse
    }
    a.w-=sym_mul4(jb.ia,impulse)
    b.w+=sym_mul4(jb.ib,impulse)
}

// Two coupled rows along the Y and Z axes of frame A; `error` is their position error.
@(private)
joint_pair4 :: #force_inline proc "contextless" (jb:^Joint_Block($N),a,b:^Body_Wide(N),pass:^Joint_Pass(N),row_y,row_z:^Joint_Row(N),kyy,kzz,kyz,error_y,error_z:#simd[N]f32,impulse:^[2]#simd[N]f32) {
    applied:=impulse^
    if !pass.warm {
        rhs_y:=row_speed4(row_y,a,b)+pass.bias_rate*error_y
        rhs_z:=row_speed4(row_z,a,b)+pass.bias_rate*error_z
        det:=kyy*kzz-kyz*kyz
        inv:=simd.select(simd.lanes_ne(det,pass.zero),1/det,pass.zero)
        applied[0]=-pass.mass_scale*(kzz*rhs_y-kyz*rhs_z)*inv-pass.impulse_scale*impulse[0]
        applied[1]=-pass.mass_scale*(kyy*rhs_z-kyz*rhs_y)*inv-pass.impulse_scale*impulse[1]
        impulse[0]+=applied[0]
        impulse[1]+=applied[1]
    }
    row_apply4(jb,row_y,a,b,applied[0])
    row_apply4(jb,row_z,a,b,applied[1])
}

// One pass over a block. `warm` applies the accumulated impulses; otherwise each constraint is solved in turn,
// softly against its position error when `use_bias` is set.
@(private)
joint_block_solve :: #force_inline proc "contextless" (st:^Step,jb:^Joint_Block($N),warm:bool) #no_bounds_check {
    rest:=SOLVER_BODY_REST
    a,b:Body_Wide(N)
    if st.moved_bodies {
        a=bodies_gather(st.bodies,jb.a,&rest,true)
        b=bodies_gather(st.bodies,jb.b,&rest,true)
        jb.anchor_a,jb.anchor_b=rotate4(a.dq,jb.ra),rotate4(b.dq,jb.rb)
        jb.apart=b.dp-a.dp+jb.dc+jb.anchor_b-jb.anchor_a
        if jb.kernel!=.Spherical || jb.flags!={} {jb.frame_a,jb.frame_b=quat_mul4(a.dq,jb.qa),quat_mul4(b.dq,jb.qb)}
        if jb.kernel==.Fixed || jb.kernel==.Revolute || jb.kernel==.Spherical {jb.point_mass=sym_inverse4(point_mass4(jb,jb.anchor_a,jb.anchor_b))}
    } else {
        a=bodies_gather(st.bodies,jb.a,&rest,false)
        b=bodies_gather(st.bodies,jb.b,&rest,false)
    }
    use_bias:=st.use_bias && !warm
    soft:=use_bias?st.joint_softness:Softness{0,1,0}
    pass:=Joint_Pass(N){soft.bias_rate,soft.mass_scale,soft.impulse_scale,st.inv_h,0,1,warm,use_bias}
    ra,rb,d:=jb.anchor_a,jb.anchor_b,jb.apart
    if jb.kernel==.Spherical && jb.flags=={} {
        joint_point4(jb,&a,&b,&pass,ra,rb,d)
        bodies_scatter(st.bodies,jb.a,&a)
        bodies_scatter(st.bodies,jb.b,&b)
        return
    }
    qa,qb:=jb.frame_a,jb.frame_b
    ax:=quat_axis4(qa,0)
    switch jb.kernel {
    case .Fixed:
        joint_lock4(jb,&a,&b,&pass,qa,qb)
        joint_point4(jb,&a,&b,&pass,ra,rb,d)
    case .Revolute:
        if jb.flags&{.Drive,.Limit}!={} {
            row:=joint_row4(jb,{},ax,ax)
            position:=pass.zero
            if !warm {position=twist_angle4(qa,qb)}
            row_solve4(jb,&row,&a,&b,&pass,position,jb.flags&{.Drive,.Limit})
        }
        // The X axes stay aligned: no rotation about the Y and Z axes of frame A.
        ay,az:=quat_axis4(qa,1),quat_axis4(qa,2)
        row_y,row_z:=joint_row4(jb,{},ay,ay),joint_row4(jb,{},az,az)
        inertia:=sym_add4(jb.ia,jb.ib)
        error:=cross4(ax,quat_axis4(qb,0))
        impulse:=[2]#simd[N]f32{jb.angular.y,jb.angular.z}
        joint_pair4(jb,&a,&b,&pass,&row_y,&row_z,dot4(ay,sym_mul4(inertia,ay)),dot4(az,sym_mul4(inertia,az)),dot4(ay,sym_mul4(inertia,az)),dot4(ay,error),dot4(az,error),&impulse)
        jb.angular.y,jb.angular.z=impulse[0],impulse[1]
        joint_point4(jb,&a,&b,&pass,ra,rb,d)
    case .Prismatic:
        if jb.flags&{.Drive,.Limit}!={} {
            row:=joint_row4(jb,ax,cross4(d+ra,ax),cross4(rb,ax))
            row_solve4(jb,&row,&a,&b,&pass,dot4(d,ax),jb.flags&{.Drive,.Limit})
        }
        joint_lock4(jb,&a,&b,&pass,qa,qb)
        // No translation across the axis.
        ay,az:=quat_axis4(qa,1),quat_axis4(qa,2)
        row_y:=joint_row4(jb,ay,cross4(d+ra,ay),cross4(rb,ay))
        row_z:=joint_row4(jb,az,cross4(d+ra,az),cross4(rb,az))
        kyy:=simd.select(simd.lanes_gt(row_y.mass,pass.zero),1/simd.max(row_y.mass,1e-30),pass.zero)
        kzz:=simd.select(simd.lanes_gt(row_z.mass,pass.zero),1/simd.max(row_z.mass,1e-30),pass.zero)
        kyz:=dot4(row_y.ang_a,sym_mul4(jb.ia,row_z.ang_a))+dot4(row_y.ang_b,sym_mul4(jb.ib,row_z.ang_b))
        impulse:=[2]#simd[N]f32{jb.linear.y,jb.linear.z}
        joint_pair4(jb,&a,&b,&pass,&row_y,&row_z,kyy,kzz,kyz,dot4(d,ay),dot4(d,az),&impulse)
        jb.linear.y,jb.linear.z=impulse[0],impulse[1]
    case .Spherical:
        bx:=quat_axis4(qb,0)
        if .Drive in jb.flags {
            if warm {
                applied:=[3]#simd[N]f32{
                    simd.select(jb.drive,jb.angular.x,pass.zero),
                    simd.select(jb.drive,jb.angular.y,pass.zero),
                    simd.select(jb.drive,jb.angular.z,pass.zero),
                }
                a.w-=sym_mul4(jb.ia,applied)
                b.w+=sym_mul4(jb.ib,applied)
            } else {
                // 3D quaternion drive: shortest geodesic error from desired world frame qa*target_q to qb.
                q_desired:=quat_mul4(qa,jb.target_q)
                err_q:=quat_mul4(qb,quat_conj4(q_desired))
                v:=[3]#simd[N]f32{err_q[0],err_q[1],err_q[2]}
                axis_e,sine_e:=normalize_length4(v)
                neg_w:=simd.lanes_lt(err_q[3],pass.zero)
                angle_e:=2*atan2_lanes(sine_e,simd.abs(err_q[3]))
                signed_angle:=simd.select(neg_w,-angle_e,angle_e)
                small:=simd.lanes_lt(sine_e,1e-6)
                two:#simd[N]f32=2
                sign2:=simd.select(neg_w,-two,two)
                c:=[3]#simd[N]f32{
                    simd.select(jb.drive_pos,simd.select(small,sign2*v.x,signed_angle*axis_e.x),pass.zero),
                    simd.select(jb.drive_pos,simd.select(small,sign2*v.y,signed_angle*axis_e.y),pass.zero),
                    simd.select(jb.drive_pos,simd.select(small,sign2*v.z,signed_angle*axis_e.z),pass.zero),
                }
                cdot:=b.w-a.w-rotate4(qa,jb.drive_omega)
                rhs:=[3]#simd[N]f32{cdot.x+jb.drive_bias*c.x,cdot.y+jb.drive_bias*c.y,cdot.z+jb.drive_bias*c.z}
                delta:=-jb.drive_mass*sym_mul4(jb.angular_mass,rhs)-jb.drive_decay*jb.angular
                next:=jb.angular+delta
                l2:=dot4(next,next)
                cap:=jb.max_drive_impulse
                over:=simd.lanes_gt(l2,cap*cap)
                scale:=simd.select(over,cap/simd.sqrt(simd.max(l2,1e-30)),pass.one)
                next={next.x*scale,next.y*scale,next.z*scale}
                applied:=[3]#simd[N]f32{
                    simd.select(jb.drive,next.x-jb.angular.x,pass.zero),
                    simd.select(jb.drive,next.y-jb.angular.y,pass.zero),
                    simd.select(jb.drive,next.z-jb.angular.z,pass.zero),
                }
                jb.angular={jb.angular.x+applied.x,jb.angular.y+applied.y,jb.angular.z+applied.z}
                a.w-=sym_mul4(jb.ia,applied)
                b.w+=sym_mul4(jb.ib,applied)
            }
        }
        if .Cone in jb.flags {
            // The swing between the X axes stays inside the cone.
            axis,sine:=normalize_length4(cross4(ax,bx))
            along:=dot4(ax,bx)
            // Folded exactly back the swing has no side of its own: it opens about the Y axis of frame A.
            back:=simd.bit_and(simd.lanes_le(sine,1e-6),simd.lanes_lt(along,pass.zero))
            ay:=quat_axis4(qa,1)
            axis={simd.select(back,ay.x,axis.x),simd.select(back,ay.y,axis.y),simd.select(back,ay.z,axis.z)}
            swings:=simd.bit_and(jb.coned,simd.bit_or(simd.lanes_gt(sine,1e-6),back))
            row:=joint_row4(jb,{},axis,axis)
            impulse:=jb.cone_impulse
            if !warm {
                c:=jb.cone-atan2_lanes(sine,along)
                speculative:=simd.lanes_gt(c,pass.zero)
                bias:=simd.select(speculative,c*pass.inv_h,pass.bias_rate*c)
                mass_scale:=simd.select(speculative,pass.one,pass.mass_scale)
                impulse_scale:=simd.select(speculative,pass.zero,pass.impulse_scale)
                next:=simd.max(jb.cone_impulse-mass_scale*row.mass*(bias-row_speed4(&row,&a,&b))-impulse_scale*jb.cone_impulse,pass.zero)
                impulse=next-jb.cone_impulse
                jb.cone_impulse=simd.select(swings,next,simd.select(jb.coned,pass.zero,jb.cone_impulse))
            }
            row_apply4(jb,&row,&a,&b,-simd.select(swings,impulse,pass.zero))
        }
        if .Limit in jb.flags {
            twist,length:=normalize_length4(ax+bx)
            straight:=simd.lanes_eq(length,pass.zero)
            twist={simd.select(straight,ax.x,twist.x),simd.select(straight,ax.y,twist.y),simd.select(straight,ax.z,twist.z)}
            row:=joint_row4(jb,{},twist,twist)
            position:=pass.zero
            if !warm {position=twist_angle4(qa,qb)}
            row_solve4(jb,&row,&a,&b,&pass,position,{.Limit})
        }
        joint_point4(jb,&a,&b,&pass,ra,rb,d)
    case .Distance:
        axis,distance:=normalize_length4(d)
        near:=simd.lanes_lt(distance,1e-6)
        axis={simd.select(near,ax.x,axis.x),simd.select(near,ax.y,axis.y),simd.select(near,ax.z,axis.z)}
        row:=joint_row4(jb,axis,cross4(ra,axis),cross4(rb,axis))
        // Driven or free between the limits, or rigid at its length.
        springy:=simd.bit_or(jb.drive,jb.limit)
        if warm {
            row_apply4(jb,&row,&a,&b,simd.select(springy,jb.drive_impulse+jb.lower_impulse-jb.upper_impulse,jb.linear.x))
        } else {
            if jb.flags&{.Drive,.Limit}!={} {row_solve4(jb,&row,&a,&b,&pass,distance,jb.flags&{.Drive,.Limit})}
            impulse:=-row.mass*pass.mass_scale*(row_speed4(&row,&a,&b)+pass.bias_rate*(distance-jb.length))-pass.impulse_scale*jb.linear.x
            impulse=simd.select(springy,pass.zero,impulse)
            jb.linear.x+=impulse
            row_apply4(jb,&row,&a,&b,impulse)
        }
    case .General:
    }
    bodies_scatter(st.bodies,jb.a,&a)
    bodies_scatter(st.bodies,jb.b,&b)
}

// Fills the lanes of a block from the joints of `slots`; a lane whose slot is -1 stays empty.
@(private)
joint_block_prepare :: #force_inline proc(w:^World,jb:^Joint_Block($N),slots:[]i32) #no_bounds_check {
    F :: #simd[N]f32
    #assert(offset_of(Joint,frame_b)==offset_of(Joint,frame_a)+28 && offset_of(Joint,angular_impulse)==offset_of(Joint,linear_impulse)+12)
    #assert(offset_of(Joint,lower_impulse)==offset_of(Joint,linear_impulse)+24)
    st:=&w.step
    empty:=(^Lane_Row)(&LANE_EMPTY)
    poses_a,poses_b,centers_a,centers_b,origins_a,origins_b,masses_a,masses_b,frames_01,frames_12,impulses:[N]^Lane_Row=---,---,---,---,---,---,---,---,---,---,---
    jb.kernel,jb.flags=.Spherical,{}
    for lane in 0..<N {
        index:=slots[lane]
        jb.joint[lane]=index
        if index<0 {
            jb.a[lane],jb.b[lane]=-1,-1
            poses_a[lane],poses_b[lane],centers_a[lane],centers_b[lane],origins_a[lane],origins_b[lane]=empty,empty,empty,empty,empty,empty
            masses_a[lane],masses_b[lane],frames_01[lane],frames_12[lane],impulses[lane]=empty,empty,empty,empty,empty
            continue
        }
        joint:=&w.joints[index]
        body_a,body_b:=&w.bodies[joint.body_a],&w.bodies[joint.body_b]
        a,b:=body_a.solver_index,body_b.solver_index
        jb.kernel=joint.kernel
        jb.flags+=joint.flags
        jb.a[lane]=a<0 || st.masses[a].inv_mass>0?a:a|BODY_FIXED
        jb.b[lane]=b<0 || st.masses[b].inv_mass>0?b:b|BODY_FIXED
        poses_a[lane],poses_b[lane]=(^Lane_Row)(&body_a.position),(^Lane_Row)(&body_b.position)
        centers_a[lane],centers_b[lane]=(^Lane_Row)(&body_a.center),(^Lane_Row)(&body_b.center)
        origins_a[lane],origins_b[lane]=(^Lane_Row)(&body_a.local_center),(^Lane_Row)(&body_b.local_center)
        masses_a[lane]=a>=0?(^Lane_Row)(&st.masses[a]):empty
        masses_b[lane]=b>=0?(^Lane_Row)(&st.masses[b]):empty
        frames_01[lane],frames_12[lane]=(^Lane_Row)(&joint.frame_a),(^Lane_Row)(&joint.frame_b.p.y)
        impulses[lane]=(^Lane_Row)(&joint.linear_impulse)
    }
    pose_a,pose_b,center_a,center_b:=rows_load(poses_a),rows_load(poses_b),rows_load(centers_a),rows_load(centers_b)
    origin_a,origin_b,mass_a,mass_b:=rows_load(origins_a),rows_load(origins_b),rows_load(masses_a),rows_load(masses_b)
    f,g,impulse:=rows_load(frames_01),rows_load(frames_12),rows_load(impulses)
    q_a,q_b:=[4]F{pose_a[3],pose_a[4],pose_a[5],pose_a[6]},[4]F{pose_b[3],pose_b[4],pose_b[5],pose_b[6]}
    jb.ma,jb.mb=mass_a[6],mass_b[6]
    jb.ia={mass_a[0],mass_a[1],mass_a[2],mass_a[3],mass_a[4],mass_a[5]}
    jb.ib={mass_b[0],mass_b[1],mass_b[2],mass_b[3],mass_b[4],mass_b[5]}
    jb.ra=rotate4(q_a,[3]F{f[0]-origin_a[0],f[1]-origin_a[1],f[2]-origin_a[2]})
    jb.rb=rotate4(q_b,[3]F{f[7]-origin_b[0],g[0]-origin_b[1],g[1]-origin_b[2]})
    jb.dc={center_b[0]-center_a[0],center_b[1]-center_a[1],center_b[2]-center_a[2]}
    jb.linear={impulse[0],impulse[1],impulse[2]}
    if jb.kernel==.Spherical && jb.flags=={} {return}
    jb.angular={impulse[3],impulse[4],impulse[5]}
    jb.lower_impulse,jb.upper_impulse=impulse[6],impulse[7]
    jb.qa=quat_mul4(q_a,[4]F{f[3],f[4],f[5],f[6]})
    jb.qb=quat_mul4(q_b,[4]F{g[2],g[3],g[4],g[5]})
    if jb.kernel==.Fixed || jb.kernel==.Prismatic || jb.kernel==.Spherical && .Drive in jb.flags {jb.angular_mass=sym_inverse4(sym_add4(jb.ia,jb.ib))}
    jb.drive_impulse,jb.cone_impulse={},{}
    jb.lower,jb.upper,jb.cone,jb.length,jb.target,jb.drive_speed,jb.max_drive_impulse={},{},{},{},{},{},{}
    jb.drive_bias,jb.drive_mass,jb.drive_decay={},{},{}
    jb.target_q,jb.drive_omega={},{}
    jb.limit,jb.drive,jb.coned,jb.drive_pos={},{},{},{}
    for lane in 0..<N {
        index:=slots[lane]
        if index<0 {continue}
        joint:=&w.joints[index]
        axes:=&w.joint_axes[index]
        axis:=joint_kernel_axis(joint.kernel,axes.linear_axes,axes.angular_axes)
        lane_set(&jb.lower,lane,axis.lower)
        lane_set(&jb.upper,lane,axis.upper)
        lane_set(&jb.cone,lane,axes.angular_axes[1].upper)
        lane_set(&jb.length,lane,axis.lower)
        target:=.Limit in joint.flags?clamp(axis.position,axis.lower,axis.upper):axis.position
        lane_set(&jb.target,lane,target)
        lane_set(&jb.drive_speed,lane,.Velocity in axis.drive?axis.velocity:0)
        lane_set(&jb.max_drive_impulse,lane,axis.max_force*st.h)
        drive:=.Position in axis.drive?soft_make(min(axis.hertz,0.25*st.inv_h),axis.damping_ratio,st.h):Softness{0,1,0}
        lane_set(&jb.drive_bias,lane,drive.bias_rate)
        lane_set(&jb.drive_mass,lane,drive.mass_scale)
        lane_set(&jb.drive_decay,lane,drive.impulse_scale)
        tq:=QUAT_IDENTITY
        if joint.kernel==.Spherical && .Drive in joint.flags {
            if .Position in axis.drive {
                rv:=Vec3{axes.angular_axes[0].position,axes.angular_axes[1].position,axes.angular_axes[2].position}
                if angle:=length(rv);angle>1e-6 {tq=q_axis_angle(rv/angle,angle)}
            }
            omega:=.Velocity in axis.drive?Vec3{axes.angular_axes[0].velocity,axes.angular_axes[1].velocity,axes.angular_axes[2].velocity}:Vec3{}
            lane_set3(&jb.drive_omega,lane,omega)
        }
        lane_set(&jb.target_q[0],lane,tq.x);lane_set(&jb.target_q[1],lane,tq.y);lane_set(&jb.target_q[2],lane,tq.z);lane_set(&jb.target_q[3],lane,tq.w)
        lane_mask_set(&jb.limit,lane,.Limit in joint.flags)
        lane_mask_set(&jb.drive,lane,.Drive in joint.flags)
        lane_mask_set(&jb.coned,lane,.Cone in joint.flags)
        lane_mask_set(&jb.drive_pos,lane,.Drive in joint.flags && .Position in axis.drive)
        lane_set(&jb.drive_impulse,lane,joint.drive_impulse)
        lane_set(&jb.cone_impulse,lane,joint.cone_impulse)
    }
}

@(private)
joint_block_store :: proc(w:^World,jb:^Joint_Block($N)) #no_bounds_check {
    for lane in 0..<N {
        index:=jb.joint[lane]
        if index<0 {continue}
        joint:=&w.joints[index]
        joint.linear_impulse=lane_get3(&jb.linear,lane)
        if jb.kernel==.Spherical && jb.flags=={} {continue}
        joint.angular_impulse=lane_get3(&jb.angular,lane)
        joint.lower_impulse,joint.upper_impulse=lane_get(&jb.lower_impulse,lane),lane_get(&jb.upper_impulse,lane)
        joint.drive_impulse,joint.cone_impulse=lane_get(&jb.drive_impulse,lane),lane_get(&jb.cone_impulse,lane)
    }
}

@(private)
joint_blocks_prepare_task :: #force_inline proc(data:rawptr,first,last,worker:int) #no_bounds_check {
    w:=(^World)(data)
    for index in first..<last {joint_block_prepare(w,&w.step.joint_blocks[index],w.step.joint_lanes[index*WIDE:][:WIDE])}
}

@(private)
joint_singles_prepare_task :: proc(data:rawptr,first,last,worker:int) #no_bounds_check {
    w:=(^World)(data)
    for index in first..<last {joint_block_prepare(w,&w.step.joint_singles[index],w.step.joint_single_slots[index:][:1])}
}

@(private)
joint_blocks :: #force_inline proc(st:^Step,blocks:[]Joint_Block($N)) {
    warm:=st.pass==.Warm_Start
    for &jb in blocks {joint_block_solve(st,&jb,warm)}
}

@(private)
joint_blocks_store_task :: proc(data:rawptr,first,last,worker:int) #no_bounds_check {
    w:=(^World)(data)
    for &jb in w.step.joint_blocks[first:last] {joint_block_store(w,&jb)}
}

@(private)
joint_singles_store_task :: proc(data:rawptr,first,last,worker:int) #no_bounds_check {
    w:=(^World)(data)
    for &jb in w.step.joint_singles[first:last] {joint_block_store(w,&jb)}
}

// A joint of the step and the bucket of its color and type.
@(private) Joint_Lane :: struct {joint,bucket:i32}
