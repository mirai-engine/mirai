package mirai_physics

import cmath "core:math"
import "mirai:std/base"

// Minimum dot product between the suspension axis and the contact normal; bounds slope compression amplification.
TIRE_MIN_COSINE :: f32(0.25)

// Description of a solver-native single-body tire constraint joining ground body_a and chassis body_b.
// frame_b is in body_b's local space with +Y along suspension up, +X along the wheel axle (lateral right),
// and -Z along rolling forward.
Tire_Joint_Desc :: struct {
    body_a,body_b:Body_Handle,
    local_point_a:Vec3,      // contact point in body_a's local frame (m)
    normal:Vec3,             // unit contact normal in world space, pointing out of body_a
    frame_b:Transform,       // wheel mount and orientation in body_b's local frame; zero rotation means identity
    radius,half_width:f32,   // wheel radius and half tread width (m)
    max_length,rest_length:f32, // max suspension travel and unloaded spring rest length (m)
    hertz:f32,               // suspension natural frequency (Hz)
    damping_ratio:f32,       // rebound damping ratio (extension, vn >= 0)
    bump_damping_ratio:f32,  // compression damping ratio (bump, vn < 0)
    max_suspension_force:f32, // maximum upward suspension force (N)
    stop_hertz:f32,          // soft bottom-out bump stop frequency (Hz); 0 uses hard contact stop
    stop_damping_ratio:f32,  // soft bottom-out damping ratio
    lateral_friction:f32,    // lateral grip coefficient
    rolling_friction:f32,    // longitudinal grip coefficient
    rolling_resistance:f32,  // rolling resistance coefficient (drag force / normal force)
    drive_force:f32,         // signed propulsion force along rolling forward (N)
    brake_force:f32,         // non-negative braking force opposing rolling speed (N)
    anti_roll_force:f32,     // signed anti-roll bar normal force bias on chassis (N)
    force_height:f32,        // height above contact point along normal where tire friction acts on chassis (m)
    // Optional warm-start impulses carried over across a ground body swap (N s).
    suspension_impulse,stop_impulse,lateral_impulse,rolling_impulse:f32,
}

TIRE_JOINT_DESC_DEFAULT :: Tire_Joint_Desc{
    normal={0,1,0},
    frame_b=TRANSFORM_IDENTITY,
    radius=0.35,
    half_width=0.11,
    max_length=0.30,
    rest_length=0.30,
    hertz=1.8,
    damping_ratio=0.8,
    bump_damping_ratio=0.25,
    max_suspension_force=20000,
    stop_hertz=8,
    stop_damping_ratio=1,
    lateral_friction=1.1,
    rolling_friction=1.0,
    rolling_resistance=0.015,
    force_height=0.15,
}

// Persistent state of a tire joint. Plain copyable data without padding or pointers.
Tire_Joint :: struct {
    body_a,body_b:i32,
    generation:u32,
    saturated:b32,
    local_point_a:Vec3,
    local_normal_a:Vec3,
    frame_b:Transform,
    radius,half_width:f32,
    max_length,rest_length:f32,
    hertz,damping_ratio,bump_damping_ratio,max_suspension_force:f32,
    stop_hertz,stop_damping_ratio:f32,
    lateral_friction,rolling_friction,rolling_resistance:f32,
    drive_force,brake_force,anti_roll_force,force_height:f32,
    suspension_impulse,stop_impulse,lateral_impulse,rolling_impulse:f32,
    suspension_length:f32,
}
#assert(size_of(Tire_Joint)==156)

// Read-only telemetry of a tire joint from the last solved step.
Tire_Joint_State :: struct {
    body_b:Body_Handle, // chassis
    suspension_length:f32, // m
    normal_force,lateral_force,rolling_force:f32, // N
    suspension_impulse,stop_impulse,lateral_impulse,rolling_impulse:f32, // N s
    saturated:bool,
}

// Per-step solver scratch for one active tire joint.
@(private)
Tire_Solver :: struct {
    slot:i32,
    a,b:i32, // solver indices, -1 when static or asleep
    ma,mb:f32,
    ia,ib:Mat3,
    origin_a,mount_b,delta_center:Vec3,
    normal,lateral_axis,rolling_axis:Vec3,
    anchor_a,anchor_b,friction_anchor_b:Vec3,
    cosine,contact_radius:f32,
    normal_mass,lateral_mass,rolling_mass:f32,
    spring_softness,bump_softness,stop_softness:Softness,
    max_length,rest_length,hertz,max_suspension_force,stop_hertz:f32,
    lateral_friction,rolling_friction,rolling_resistance:f32,
    drive_force,brake_force,anti_roll_force:f32,
    suspension_impulse,stop_impulse,lateral_impulse,rolling_impulse:f32,
    suspension_length:f32,
    saturated:bool,
}

@(private) tire_joint_handle :: #force_inline proc "contextless" (w:^World,index:i32) -> Tire_Joint_Handle {
    return Tire_Joint_Handle(base.handle_make(u32(index),w.tire_joints[index].generation))
}

@(private)
tire_joint_read :: #force_inline proc "contextless" (w:^World,h:Tire_Joint_Handle) -> (^Tire_Joint,i32) {
    index:=base.handle_index(base.Handle(h))
    generation:=base.handle_generation(base.Handle(h))
    if index>=u32(w.tire_joint_high) || generation&1==0 || w.tire_joints[index].generation!=generation {return nil,-1}
    return &w.tire_joints[index],i32(index)
}

@(private)
tire_joint_get :: #force_inline proc "contextless" (w:^World,h:Tire_Joint_Handle) -> (^Tire_Joint,i32) {
    tire,index:=tire_joint_read(w,h)
    if tire!=nil {stamp(w,.Tire_Joints,index)}
    return tire,index
}

tire_joint_valid :: proc(w:^World,h:Tire_Joint_Handle) -> bool {
    tire,_:=tire_joint_read(w,h)
    return tire!=nil
}

// Effective wheel radius from hub to contact plane accounting for lateral lean.
@(private)
tire_contact_radius :: #force_inline proc "contextless" (radius,half_width:f32,normal,axle:Vec3) -> f32 {
    lean:=dot(normal,axle)
    upright:=cmath.sqrt(max(f32(0),1-lean*lean))
    return (radius-half_width)*upright+half_width
}

@(private)
tire_axial_mass :: #force_inline proc "contextless" (ma,mb:f32,ia,ib:Mat3,ra,rb,axis:Vec3) -> f32 {
    rna,rnb:=cross(ra,axis),cross(rb,axis)
    k:=ma+mb+dot(rna,ia*rna)+dot(rnb,ib*rnb)
    return k>0?1/k:0
}

@(private)
tire_desc_valid :: proc "contextless" (desc:Tire_Joint_Desc) -> bool {
    if !finite(desc.local_point_a,desc.normal) || !finite(desc.frame_b) {return false}
    if !finite(desc.radius,desc.half_width,desc.max_length,desc.rest_length) {return false}
    if !finite(desc.hertz,desc.damping_ratio,desc.bump_damping_ratio,desc.max_suspension_force) {return false}
    if !finite(desc.stop_hertz,desc.stop_damping_ratio,desc.lateral_friction,desc.rolling_friction,desc.rolling_resistance) {return false}
    if !finite(desc.drive_force,desc.brake_force,desc.anti_roll_force,desc.force_height) {return false}
    if !finite(desc.suspension_impulse,desc.stop_impulse,desc.lateral_impulse,desc.rolling_impulse) {return false}
    if length2(desc.normal)<1e-12 {return false}
    if desc.radius<=0 || desc.half_width<0 || desc.half_width>desc.radius {return false}
    if desc.max_length<0 || desc.rest_length<0 || desc.hertz<0 || desc.damping_ratio<0 || desc.bump_damping_ratio<0 {return false}
    if desc.max_suspension_force<0 || desc.stop_hertz<0 || desc.stop_damping_ratio<0 {return false}
    if desc.lateral_friction<0 || desc.rolling_friction<0 || desc.rolling_resistance<0 || desc.brake_force<0 {return false}
    return true
}

tire_joint_create :: proc(w:^World,desc:Tire_Joint_Desc) -> Tire_Joint_Handle {
    if !tire_desc_valid(desc) {return {}}
    body_a,index_a:=body_get(w,desc.body_a)
    body_b,index_b:=body_get(w,desc.body_b)
    if body_a==nil || body_b==nil || index_a==index_b {return {}}
    index:=w.tire_joint_free
    if index>=0 {
        w.tire_joint_free=w.tire_joints[index].body_a
    } else if int(w.tire_joint_high)<len(w.tire_joints) {
        index=w.tire_joint_high
        w.tire_joint_high+=1
    } else {
        w.stats.tire_joint_capacity_exhausted+=1
        return {}
    }
    w.tire_joint_count+=1
    tire:=&w.tire_joints[index]
    stamp(w,.Tire_Joints,index)
    normal_w:=normalize(desc.normal)
    tire^={
        body_a=index_a,body_b=index_b,generation=tire.generation+1,
        local_point_a=desc.local_point_a,
        local_normal_a=q_inv_rotate(body_a.rotation,normal_w),
        frame_b={desc.frame_b.p,q_normalize(desc.frame_b.q)},
        radius=desc.radius,half_width=desc.half_width,
        max_length=desc.max_length,rest_length=desc.rest_length,
        hertz=desc.hertz,damping_ratio=desc.damping_ratio,bump_damping_ratio=desc.bump_damping_ratio,
        max_suspension_force=desc.max_suspension_force,
        stop_hertz=desc.stop_hertz,stop_damping_ratio=desc.stop_damping_ratio,
        lateral_friction=desc.lateral_friction,rolling_friction=desc.rolling_friction,rolling_resistance=desc.rolling_resistance,
        drive_force=desc.drive_force,brake_force=desc.brake_force,anti_roll_force=desc.anti_roll_force,force_height=desc.force_height,
        suspension_impulse=max(desc.suspension_impulse,0),stop_impulse=max(desc.stop_impulse,0),
        lateral_impulse=desc.lateral_impulse,rolling_impulse=desc.rolling_impulse,
        suspension_length=desc.max_length,
    }
    body_wake(w,index_a)
    body_wake(w,index_b)
    island_link(w,index_a,index_b)
    return tire_joint_handle(w,index)
}

tire_joint_destroy :: proc(w:^World,h:Tire_Joint_Handle) {
    tire,index:=tire_joint_get(w,h)
    if tire!=nil {tire_joint_destroy_index(w,index)}
}

@(private)
tire_joint_destroy_index :: proc(w:^World,index:i32) {
    tire:=&w.tire_joints[index]
    stamp(w,.Tire_Joints,index)
    island_unlink(w,tire.body_a,tire.body_b)
    body_wake(w,tire.body_a)
    body_wake(w,tire.body_b)
    tire^={generation=tire.generation+1,body_a=w.tire_joint_free}
    w.tire_joint_free=index
    w.tire_joint_count-=1
}

@(private)
tire_joints_on_body_destroy :: proc(w:^World,body_index:i32) {
    if w.tire_joint_count==0 {return}
    for i in 0..<w.tire_joint_high {
        tire:=&w.tire_joints[i]
        if tire.generation&1==0 {continue}
        if tire.body_a==body_index || tire.body_b==body_index {tire_joint_destroy_index(w,i)}
    }
}

// Updates the ground body, contact point (in body_a local space) and world normal. When body_a changes,
// all warm-start impulses carry over seamlessly so the wheel does not drop across ground boundaries.
tire_joint_set_contact :: proc(w:^World,h:Tire_Joint_Handle,body_a:Body_Handle,local_point_a,normal:Vec3) -> bool {
    if !finite(local_point_a,normal) || length2(normal)<1e-12 {return false}
    tire,index:=tire_joint_read(w,h)
    if tire==nil {return false}
    ground,index_a:=body_read(w,body_a)
    if ground==nil || index_a==tire.body_b {return false}
    local_normal:=q_inv_rotate(ground.rotation,normalize(normal))
    if index_a==tire.body_a && tire.local_point_a==local_point_a && tire.local_normal_a==local_normal {return true}
    stamp(w,.Tire_Joints,index)
    if index_a!=tire.body_a {
        island_unlink(w,tire.body_a,tire.body_b)
        tire.body_a=index_a
        body_wake(w,index_a)
        island_link(w,index_a,tire.body_b)
    }
    tire.local_point_a=local_point_a
    tire.local_normal_a=local_normal
    return true
}

tire_joint_set_frame_b :: proc(w:^World,h:Tire_Joint_Handle,frame_b:Transform) -> bool {
    if !finite(frame_b) {return false}
    tire,index:=tire_joint_read(w,h)
    if tire==nil {return false}
    next:=Transform{frame_b.p,q_normalize(frame_b.q)}
    if tire.frame_b==next {return true}
    stamp(w,.Tire_Joints,index)
    tire.frame_b=next
    return true
}

tire_joint_set_controls :: proc(w:^World,h:Tire_Joint_Handle,drive_force,brake_force,anti_roll_force:f32) -> bool {
    if !finite(drive_force,brake_force,anti_roll_force) || brake_force<0 {return false}
    tire,index:=tire_joint_read(w,h)
    if tire==nil {return false}
    if tire.drive_force==drive_force && tire.brake_force==brake_force && tire.anti_roll_force==anti_roll_force {return true}
    stamp(w,.Tire_Joints,index)
    tire.drive_force=drive_force
    tire.brake_force=brake_force
    tire.anti_roll_force=anti_roll_force
    return true
}

tire_joint_set_tuning :: proc(w:^World,h:Tire_Joint_Handle,desc:Tire_Joint_Desc) -> bool {
    if !tire_desc_valid(desc) {return false}
    tire,index:=tire_joint_read(w,h)
    if tire==nil {return false}
    next:=tire^
    next.radius,next.half_width=desc.radius,desc.half_width
    next.max_length,next.rest_length=desc.max_length,desc.rest_length
    next.hertz,next.damping_ratio,next.bump_damping_ratio=desc.hertz,desc.damping_ratio,desc.bump_damping_ratio
    next.max_suspension_force=desc.max_suspension_force
    next.stop_hertz,next.stop_damping_ratio=desc.stop_hertz,desc.stop_damping_ratio
    next.lateral_friction,next.rolling_friction,next.rolling_resistance=desc.lateral_friction,desc.rolling_friction,desc.rolling_resistance
    next.force_height=desc.force_height
    if next==tire^ {return true}
    stamp(w,.Tire_Joints,index)
    tire^=next
    body_wake(w,tire.body_b)
    return true
}

tire_joint_state :: proc(w:^World,h:Tire_Joint_Handle) -> (state:Tire_Joint_State,ok:bool) {
    tire,_:=tire_joint_read(w,h)
    if tire==nil {return}
    inv_h:=w.step.inv_h
    return {
        body_b=body_handle(w,tire.body_b),
        suspension_length=tire.suspension_length,
        normal_force=inv_h*(tire.suspension_impulse+tire.stop_impulse),
        lateral_force=inv_h*tire.lateral_impulse,
        rolling_force=inv_h*tire.rolling_impulse,
        suspension_impulse=tire.suspension_impulse,
        stop_impulse=tire.stop_impulse,
        lateral_impulse=tire.lateral_impulse,
        rolling_impulse=tire.rolling_impulse,
        saturated=bool(tire.saturated),
    },true
}

// Current geometric suspension length (m) from body transforms.
tire_joint_suspension_length :: proc(w:^World,h:Tire_Joint_Handle) -> f32 {
    tire,_:=tire_joint_read(w,h)
    if tire==nil {return 0}
    a,b:=&w.bodies[tire.body_a],&w.bodies[tire.body_b]
    pa:=xf_point(body_transform_of(a),tire.local_point_a)
    mount:=xf_point(body_transform_of(b),tire.frame_b.p)
    normal:=q_rotate(a.rotation,tire.local_normal_a)
    frame_qb:=b.rotation*tire.frame_b.q
    axis:=q_rotate(frame_qb,{0,1,0})
    axle:=q_rotate(frame_qb,{1,0,0})
    cosine:=max(dot(axis,normal),TIRE_MIN_COSINE)
    clearance:=dot(mount-pa,normal)-tire_contact_radius(tire.radius,tire.half_width,normal,axle)
    return clearance/cosine
}

@(private)
tire_joints_prepare :: proc(w:^World) #no_bounds_check {
    st:=&w.step
    st.tire_count=0
    if w.tire_joint_count==0 {return}
    for i in 0..<w.tire_joint_high {
        tire:=&w.tire_joints[i]
        if tire.generation&1==0 {continue}
        body_a,body_b:=&w.bodies[tire.body_a],&w.bodies[tire.body_b]
        a,b:=body_a.solver_index,body_b.solver_index
        if a<0 && b<0 {continue}
        island_constraint(w,tire.body_a,tire.body_b)
        ts:=&st.tire_solvers[st.tire_count]
        st.tire_count+=1
        ma,mb:f32
        ia,ib:Mat3
        if a>=0 {ma,ia=st.masses[a].inv_mass,solver_inv_inertia(&st.masses[a])}
        if b>=0 {mb,ib=st.masses[b].inv_mass,solver_inv_inertia(&st.masses[b])}
        qa,qb:=body_a.rotation,body_b.rotation
        frame_qb:=qb*tire.frame_b.q
        origin_a:=q_rotate(qa,tire.local_point_a-body_a.local_center)
        mount_b:=q_rotate(qb,tire.frame_b.p-body_b.local_center)
        axis:=q_rotate(frame_qb,{0,1,0})
        axle:=q_rotate(frame_qb,{1,0,0})
        delta_center:=body_b.center-body_a.center
        normal:=normalize(q_rotate(qa,tire.local_normal_a))
        cosine:=max(dot(axis,normal),TIRE_MIN_COSINE)
        contact_radius:=tire_contact_radius(tire.radius,tire.half_width,normal,axle)
        separation:=delta_center+mount_b-origin_a
        clearance:=dot(separation,normal)-contact_radius
        length:=clamp(clearance/cosine,0,tire.max_length)
        wheel_contact:=mount_b-length*axis-contact_radius*normal
        anchor_b:=wheel_contact
        contact_from_a:=delta_center+wheel_contact
        height:=dot(contact_from_a-origin_a,normal)
        anchor_a:=contact_from_a-height*normal
        friction_anchor_b:=wheel_contact+tire.force_height*normal
        lateral,lat_len:=normalize_length(axle-dot(axle,normal)*normal)
        if lat_len<0.1 {lateral=perp(normal)}
        rolling:=cross(normal,lateral)
        ts^={
            slot=i,a=a,b=b,ma=ma,mb=mb,ia=ia,ib=ib,
            origin_a=origin_a,mount_b=mount_b,delta_center=delta_center,
            normal=normal,lateral_axis=lateral,rolling_axis=rolling,
            anchor_a=anchor_a,anchor_b=anchor_b,friction_anchor_b=friction_anchor_b,
            cosine=cosine,contact_radius=contact_radius,
            normal_mass=tire_axial_mass(ma,mb,ia,ib,anchor_a,anchor_b,normal),
            lateral_mass=tire_axial_mass(ma,mb,ia,ib,anchor_a,friction_anchor_b,lateral),
            rolling_mass=tire_axial_mass(ma,mb,ia,ib,anchor_a,friction_anchor_b,rolling),
            spring_softness=soft_make(min(tire.hertz,0.25*st.inv_h),tire.damping_ratio,st.h),
            bump_softness=soft_make(min(tire.hertz,0.25*st.inv_h),tire.bump_damping_ratio,st.h),
            stop_softness=soft_make(min(tire.stop_hertz,0.25*st.inv_h),tire.stop_damping_ratio,st.h),
            max_length=tire.max_length,rest_length=tire.rest_length,hertz=tire.hertz,
            max_suspension_force=tire.max_suspension_force,stop_hertz=tire.stop_hertz,
            lateral_friction=tire.lateral_friction,rolling_friction=tire.rolling_friction,rolling_resistance=tire.rolling_resistance,
            drive_force=tire.drive_force,brake_force=tire.brake_force,anti_roll_force=tire.anti_roll_force,
            suspension_impulse=tire.suspension_impulse,stop_impulse=tire.stop_impulse,
            lateral_impulse=tire.lateral_impulse,rolling_impulse=tire.rolling_impulse,
            suspension_length=length,saturated=bool(tire.saturated),
        }
    }
}

@(private)
tire_joints_warm_start :: proc(w:^World) #no_bounds_check {
    st:=&w.step
    for &ts in st.tire_solvers[:st.tire_count] {
        normal_imp:=(ts.suspension_impulse+ts.stop_impulse)*ts.normal
        friction_imp:=ts.lateral_impulse*ts.lateral_axis+ts.rolling_impulse*ts.rolling_axis
        linear_imp:=normal_imp+friction_imp
        if ts.ma>0 {
            ba:=&st.bodies[ts.a]
            ba.v-=ts.ma*linear_imp
            ba.w-=ts.ia*cross(ts.anchor_a,linear_imp)
        }
        if ts.mb>0 {
            bb:=&st.bodies[ts.b]
            bb.v+=ts.mb*linear_imp
            bb.w+=ts.ib*(cross(ts.anchor_b,normal_imp)+cross(ts.friction_anchor_b,friction_imp))
        }
    }
}

@(private)
tire_joints_solve :: proc(w:^World,use_bias:bool) #no_bounds_check {
    st:=&w.step
    for &ts in st.tire_solvers[:st.tire_count] {
        ba:=ts.a>=0?st.bodies[ts.a]:SOLVER_BODY_REST
        bb:=ts.b>=0?st.bodies[ts.b]:SOLVER_BODY_REST
        va,wa,vb,wb:=ba.v,ba.w,bb.v,bb.w
        origin_a:=q_rotate(ba.dq,ts.origin_a)
        mount_b:=q_rotate(bb.dq,ts.mount_b)
        separation:=(bb.dp-ba.dp)+ts.delta_center+(mount_b-origin_a)
        clearance:=dot(separation,ts.normal)-ts.contact_radius
        length:=clearance/ts.cosine
        ts.suspension_length=clamp(length,0,ts.max_length)
        // Spring impulses are physical rebound. A velocity lock here would cancel the bounce.
        if use_bias {
            old:=ts.suspension_impulse
            new_imp:f32
            if ts.hertz>0 && length<=ts.max_length {
                c:=clearance-ts.rest_length*ts.cosine
                vn:=dot((vb+cross(wb,ts.anchor_b))-(va+cross(wa,ts.anchor_a)),ts.normal)
                soft:=vn<0?ts.bump_softness:ts.spring_softness
                arb_imp:=st.h*ts.anti_roll_force
                imp:=-soft.mass_scale*ts.normal_mass*(vn+soft.bias_rate*c)-soft.impulse_scale*(old-arb_imp)
                new_imp=clamp(old+imp,0,st.h*ts.max_suspension_force)
            }
            ts.suspension_impulse=new_imp
            p:=(new_imp-old)*ts.normal
            if ts.ma>0 {va-=ts.ma*p;wa-=ts.ia*cross(ts.anchor_a,p)}
            if ts.mb>0 {vb+=ts.mb*p;wb+=ts.ib*cross(ts.anchor_b,p)}
        }
        // Soft bottom-out bump stop (or hard contact stop when stop_hertz == 0).
        if use_bias || ts.stop_hertz==0 {
            bias,mass_scale,impulse_scale:f32=0,1,0
            active:=true
            if ts.stop_hertz>0 {
                active=clearance<=0
                bias=ts.stop_softness.mass_scale*ts.stop_softness.bias_rate*clearance
                mass_scale=ts.stop_softness.mass_scale
                impulse_scale=ts.stop_softness.impulse_scale
            } else if clearance>0 {
                bias=clearance*st.inv_h
            } else if use_bias {
                soft:=ts.a<0?st.static_softness:st.contact_softness
                bias=max(soft.mass_scale*soft.bias_rate*clearance,-w.desc.contact_speed)
                mass_scale=soft.mass_scale
                impulse_scale=soft.impulse_scale
            }
            vn:=dot((vb+cross(wb,ts.anchor_b))-(va+cross(wa,ts.anchor_a)),ts.normal)
            imp:=-ts.normal_mass*(mass_scale*vn+bias)-impulse_scale*ts.stop_impulse
            new_stop:=active?max(ts.stop_impulse+imp,0):0
            p:=(new_stop-ts.stop_impulse)*ts.normal
            ts.stop_impulse=new_stop
            if ts.ma>0 {va-=ts.ma*p;wa-=ts.ia*cross(ts.anchor_a,p)}
            if ts.mb>0 {vb+=ts.mb*p;wb+=ts.ib*cross(ts.anchor_b,p)}
        }
        // Coupled lateral and longitudinal friction ellipse with drive, braking and rolling resistance.
        {
            normal_imp:=ts.suspension_impulse+ts.stop_impulse
            dv:=(vb+cross(wb,ts.friction_anchor_b))-(va+cross(wa,ts.anchor_a))
            lat_imp:=ts.lateral_impulse-ts.lateral_mass*dot(dv,ts.lateral_axis)
            roll_imp:=ts.rolling_impulse-ts.rolling_mass*dot(dv,ts.rolling_axis)
            max_resist:=st.h*ts.brake_force+ts.rolling_resistance*normal_imp
            drive_imp:=st.h*ts.drive_force
            roll_imp=clamp(roll_imp,drive_imp-max_resist,drive_imp+max_resist)
            max_lat:=ts.lateral_friction*normal_imp
            max_roll:=ts.rolling_friction*normal_imp
            saturated:=false
            if max_lat>0 && max_roll>0 {
                x:=lat_imp/max_lat
                y:=roll_imp/max_roll
                s2:=x*x+y*y
                if s2>1 {
                    s:=1/cmath.sqrt(s2)
                    lat_imp*=s
                    roll_imp*=s
                    saturated=true
                }
            } else {
                lat_imp=clamp(lat_imp,-max_lat,max_lat)
                roll_imp=clamp(roll_imp,-max_roll,max_roll)
            }
            ts.saturated=saturated
            p:=(lat_imp-ts.lateral_impulse)*ts.lateral_axis+(roll_imp-ts.rolling_impulse)*ts.rolling_axis
            ts.lateral_impulse=lat_imp
            ts.rolling_impulse=roll_imp
            if ts.ma>0 {va-=ts.ma*p;wa-=ts.ia*cross(ts.anchor_a,p)}
            if ts.mb>0 {vb+=ts.mb*p;wb+=ts.ib*cross(ts.friction_anchor_b,p)}
        }
        if ts.ma>0 {st.bodies[ts.a].v,st.bodies[ts.a].w=va,wa}
        if ts.mb>0 {st.bodies[ts.b].v,st.bodies[ts.b].w=vb,wb}
    }
}

@(private)
tire_joints_store :: proc(w:^World) #no_bounds_check {
    st:=&w.step
    for &ts in st.tire_solvers[:st.tire_count] {
        tire:=&w.tire_joints[ts.slot]
        if tire.suspension_impulse==ts.suspension_impulse && tire.stop_impulse==ts.stop_impulse &&
           tire.lateral_impulse==ts.lateral_impulse && tire.rolling_impulse==ts.rolling_impulse &&
           tire.suspension_length==ts.suspension_length && tire.saturated==b32(ts.saturated) {continue}
        stamp(w,.Tire_Joints,ts.slot)
        tire.suspension_impulse=ts.suspension_impulse
        tire.stop_impulse=ts.stop_impulse
        tire.lateral_impulse=ts.lateral_impulse
        tire.rolling_impulse=ts.rolling_impulse
        tire.suspension_length=ts.suspension_length
        tire.saturated=b32(ts.saturated)
    }
}
