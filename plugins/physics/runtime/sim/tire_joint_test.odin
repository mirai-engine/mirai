package mirai_physics

import "core:testing"
import cmath "core:math"

@(private)
tire_test_chassis :: proc(w:^World,pos:Vec3,rot:Quat=1) -> (ground,chassis:Body_Handle,tires:[4]Tire_Joint_Handle) {
    gd:=BODY_DESC_DEFAULT
    gd.type,gd.position=.Static,{0,-0.5,0}
    ground=body_create(w,gd)
    gs:=SHAPE_DESC_DEFAULT
    gs.geometry=Box{{50,0.5,50}}
    shape_create(w,ground,gs)
    cd:=BODY_DESC_DEFAULT
    cd.type,cd.position,cd.rotation=.Dynamic,pos,rot
    chassis=body_create(w,cd)
    cs:=SHAPE_DESC_DEFAULT
    cs.geometry,cs.density=Box{{0.9,0.25,2.0}},280
    shape_create(w,chassis,cs)
    mounts:=[4]Vec3{{-0.8,-0.1,-1.3},{0.8,-0.1,-1.3},{-0.8,-0.1,1.3},{0.8,-0.1,1.3}}
    for m,i in mounts {
        desc:=TIRE_JOINT_DESC_DEFAULT
        desc.body_a,desc.body_b=ground,chassis
        desc.local_point_a={m.x,0.5,m.z}
        desc.normal={0,1,0}
        desc.frame_b={m,1}
        tires[i]=tire_joint_create(w,desc)
    }
    return
}

@(test)
tire_joint_suspension_equilibrium_and_asymmetric_damping :: proc(t:^testing.T) {
    // Symmetric flat drop settles cleanly to equilibrium height with all 4 tires sharing chassis weight.
    {
        w:World
        testing.expect(t,test_world(&w))
        defer world_destroy(&w)
        _,chassis,tires:=tire_test_chassis(&w,{0,0.75,0})
        mass,_,_:=body_mass_properties(&w,chassis)
        test_steps(&w,180)
        pos:=body_position(&w,chassis)
        vel:=body_linear_velocity(&w,chassis)
        testing.expectf(t,pos.y>0.45 && pos.y<0.75 && length(vel)<0.02,"chassis settled at y=%v v=%v",pos.y,vel)
        total_normal:f32
        for h in tires {
            st,ok:=tire_joint_state(&w,h)
            testing.expect(t,ok && st.normal_force>0)
            total_normal+=st.normal_force
        }
        testing.expectf(t,abs(total_normal-mass*9.81)<mass*0.5,"normal load %v should match weight %v",total_normal,mass*9.81)
    }
    // Asymmetric bump vs rebound damping: higher bump damping slows compression more than lower bump damping.
    drop_peak :: proc(bump_damping:f32) -> f32 {
        w:World
        if !test_world(&w) {return 0}
        defer world_destroy(&w)
        _,chassis,tires:=tire_test_chassis(&w,{0,0.72,0})
        for h in tires {
            d:=TIRE_JOINT_DESC_DEFAULT
            d.bump_damping_ratio=bump_damping
            d.damping_ratio=0.8
            tire_joint_set_tuning(&w,h,d)
        }
        body_set_velocity(&w,chassis,{0,-2.0,0},{})
        min_y:=f32(10)
        for _ in 0..<30 {
            world_step(&w,1.0/60)
            min_y=min(min_y,body_position(&w,chassis).y)
        }
        return min_y
    }
    low_bump_y:=drop_peak(0.1)
    high_bump_y:=drop_peak(1.5)
    testing.expectf(t,high_bump_y>low_bump_y+0.01,"higher bump damping (%v) should compress less than low bump damping (%v)",high_bump_y,low_bump_y)
}

@(test)
tire_joint_slope_cosine_clamp_and_lean_contact_radius :: proc(t:^testing.T) {
    // Lean-aware contact radius smoothly interpolates from radius (upright) to half_width (90 deg lean).
    r_upright:=tire_contact_radius(0.4,0.12,{0,1,0},{1,0,0})
    r_45:=tire_contact_radius(0.4,0.12,{0,1,0},normalize(Vec3{1,1,0}))
    r_flat:=tire_contact_radius(0.4,0.12,{0,1,0},{0,1,0})
    testing.expectf(t,abs(r_upright-0.4)<1e-5,"upright radius %v",r_upright)
    testing.expectf(t,abs(r_flat-0.12)<1e-5,"90 deg lean radius %v",r_flat)
    testing.expectf(t,r_45>r_flat && r_45<r_upright+0.12,"45 deg lean radius %v",r_45)

    // Extreme slope normal (dot < TIRE_MIN_COSINE) stays bounded and never produces NaN or explosive force.
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    gd:=BODY_DESC_DEFAULT;gd.type,gd.position=.Static,{0,-0.5,0}
    ground:=body_create(&w,gd)
    cd:=BODY_DESC_DEFAULT;cd.type,cd.position=.Dynamic,{0,0.6,0}
    chassis:=body_create(&w,cd)
    cs:=SHAPE_DESC_DEFAULT;cs.geometry,cs.density=Box{{0.9,0.25,2.0}},280
    shape_create(w=&w,body_handle=chassis,desc=cs)
    d:=TIRE_JOINT_DESC_DEFAULT
    d.body_a,d.body_b=ground,chassis
    d.local_point_a={0,0.5,0}
    d.normal=normalize(Vec3{0.995,0.1,0}) // dot with +Y is 0.1 < TIRE_MIN_COSINE
    d.frame_b={{0,-0.1,0},1}
    h:=tire_joint_create(&w,d)
    test_steps(&w,10)
    st,ok:=tire_joint_state(&w,h)
    testing.expect(t,ok && finite(st.normal_force,st.suspension_length))
    testing.expectf(t,st.normal_force<=d.max_suspension_force+1,"clamped normal force %v",st.normal_force)
}

@(test)
tire_joint_soft_bottom_out_and_force_height :: proc(t:^testing.T) {
    // Heavy downward drop engages soft bottom-out bump stop cleanly.
    {
        w:World
        testing.expect(t,test_world(&w))
        defer world_destroy(&w)
        _,chassis,tires:=tire_test_chassis(&w,{0,0.65,0})
        body_set_velocity(&w,chassis,{0,-6.0,0},{})
        hit_stop:=false
        for _ in 0..<30 {
            world_step(&w,1.0/60)
            if st,ok:=tire_joint_state(&w,tires[0]);ok && st.stop_impulse>0 {hit_stop=true}
        }
        testing.expect(t,hit_stop)
        testing.expect(t,finite(body_position(&w,chassis),body_linear_velocity(&w,chassis)))
    }
    // Raising force_height reduces roll angle under a lateral slide.
    lateral_roll :: proc(force_height:f32) -> f32 {
        w:World
        if !test_world(&w) {return 0}
        defer world_destroy(&w)
        _,chassis,tires:=tire_test_chassis(&w,{0,0.65,0})
        for h in tires {
            d:=TIRE_JOINT_DESC_DEFAULT
            d.force_height=force_height
            tire_joint_set_tuning(&w,h,d)
        }
        test_steps(&w,40)
        body_set_velocity(&w,chassis,{8,0,0},{})
        max_roll:f32
        for _ in 0..<25 {
            world_step(&w,1.0/60)
            roll:=abs(q_rotation_vector(body_rotation(&w,chassis)).z)
            max_roll=max(max_roll,roll)
        }
        return max_roll
    }
    low_h_roll:=lateral_roll(0.0)
    high_h_roll:=lateral_roll(0.55)
    testing.expectf(t,high_h_roll<low_h_roll*0.8,"higher force_height roll %v should be lower than low force_height roll %v",high_h_roll,low_h_roll)
}

@(test)
tire_joint_coupled_friction_ellipse_slope_parking_and_ground_swap :: proc(t:^testing.T) {
    // 1. Slope parking with brake holds zero creep on a 15 deg ramp.
    {
        w:World
        testing.expect(t,test_world(&w))
        defer world_destroy(&w)
        slope:=f32(15.0*cmath.PI/180.0)
        q_slope:=q_axis_angle({1,0,0},slope)
        gd:=BODY_DESC_DEFAULT;gd.type,gd.rotation=.Static,q_slope
        ground:=body_create(&w,gd)
        cd:=BODY_DESC_DEFAULT;cd.type,cd.position,cd.rotation=.Dynamic,q_rotate(q_slope,{0,0.65,0}),q_slope
        chassis:=body_create(&w,cd)
        cs:=SHAPE_DESC_DEFAULT;cs.geometry,cs.density=Box{{0.9,0.25,2.0}},280
        shape_create(&w,chassis,cs)
        normal:=q_rotate(q_slope,{0,1,0})
        mounts:=[4]Vec3{{-0.8,-0.1,-1.3},{0.8,-0.1,-1.3},{-0.8,-0.1,1.3},{0.8,-0.1,1.3}}
        for m in mounts {
            d:=TIRE_JOINT_DESC_DEFAULT
            d.body_a,d.body_b=ground,chassis
            d.local_point_a={m.x,0,m.z}
            d.normal=normal
            d.frame_b={m,1}
            d.brake_force=6000
            tire_joint_create(&w,d)
        }
        test_steps(&w,60)
        p0:=body_position(&w,chassis)
        test_steps(&w,180)
        p1:=body_position(&w,chassis)
        drift:=length(p1-p0)
        testing.expectf(t,drift<2e-3,"parked chassis crept %v m on 15 deg slope",drift)
    }
    // 2. Coupled friction ellipse saturation under simultaneous lateral slip + drive force.
    {
        w:World
        testing.expect(t,test_world(&w))
        defer world_destroy(&w)
        _,chassis,tires:=tire_test_chassis(&w,{0,0.65,0})
        test_steps(&w,40)
        for h in tires {tire_joint_set_controls(&w,h,15000,0,0)}
        body_set_velocity(&w,chassis,{10,0,0},{})
        world_step(&w,1.0/60)
        st,ok:=tire_joint_state(&w,tires[0])
        testing.expect(t,ok && st.saturated)
        max_lat:=TIRE_JOINT_DESC_DEFAULT.lateral_friction*st.normal_force
        max_roll:=TIRE_JOINT_DESC_DEFAULT.rolling_friction*st.normal_force
        ratio:=cmath.sqrt((st.lateral_force/max_lat)*(st.lateral_force/max_lat)+(st.rolling_force/max_roll)*(st.rolling_force/max_roll))
        testing.expectf(t,ratio<=1.005,"coupled friction ellipse exceeded 1: %v",ratio)
    }
    // 3. In-place ground body swap carries over impulses seamlessly + world_hash determinism.
    {
        run_swap :: proc() -> (u64,f32,f32) {
            w:World
            if !test_world(&w) {return 0,0,0}
            defer world_destroy(&w)
            ground_a,chassis,tires:=tire_test_chassis(&w,{0,0.65,0})
            ground_b:=body_create(&w,{type=.Static,position={0,-0.5,0}})
            test_steps(&w,90)
            y_before:=body_position(&w,chassis).y
            st_before,_:=tire_joint_state(&w,tires[0])
            mounts:=[4]Vec3{{-0.8,-0.1,-1.3},{0.8,-0.1,-1.3},{-0.8,-0.1,1.3},{0.8,-0.1,1.3}}
            for h,i in tires {
                _=tire_joint_set_contact(&w,h,ground_b,{mounts[i].x,0.5,mounts[i].z},{0,1,0})
            }
            world_step(&w,1.0/60)
            y_after:=body_position(&w,chassis).y
            st_after,_:=tire_joint_state(&w,tires[0])
            _=ground_a
            return world_hash(&w),abs(y_after-y_before),abs(st_after.suspension_impulse-st_before.suspension_impulse)
        }
        h1,dy,di:=run_swap()
        h2,_,_:=run_swap()
        testing.expect_value(t,h1,h2)
        testing.expectf(t,dy<1e-3,"ground swap caused chassis y jump %v m",dy)
        testing.expectf(t,di<1.0,"ground swap dropped suspension impulse by %v N s",di)
    }
}

@(test)
tire_relaxation_preserves_the_spring_impulse_and_rebound_velocity :: proc(t:^testing.T) {
    w:World
    if !testing.expect(t,test_world(&w)) {return}
    defer world_destroy(&w)
    st:=&w.step
    st.h=1.0/120
    st.inv_h=1/st.h
    st.tire_count=1
    soft:=soft_make(3,0.5,st.h)
    // Isolate a unit mass with no slip, first on its spring and then on its soft stop.
    for stop in ([2]bool{false,true}) {
        ts:=&st.tire_solvers[0]
        ts^={
            a=-1,b=0,mb=1,normal={0,1,0},normal_mass=1,cosine=1,
            delta_center={0,stop? -0.1:0.2,0},rest_length=0.3,max_length=0.4,
            hertz=stop?0:3,max_suspension_force=1000,stop_hertz=3,
            spring_softness=soft,bump_softness=soft,stop_softness=soft,
        }
        b:=&st.bodies[0]
        b^=SOLVER_BODY_REST
        tire_joints_solve(&w,true)
        rebound:=b.v
        impulse:=ts.suspension_impulse+ts.stop_impulse
        testing.expect(t,rebound.y>0 && impulse==rebound.y)
        b.dp=st.h*rebound
        tire_joints_solve(&w,false)
        testing.expect_value(t,b.v,rebound)
        testing.expect_value(t,ts.suspension_impulse+ts.stop_impulse,impulse)

        // A fresh compression after integration cannot add energy during relaxation.
        b.v={}
        ts.suspension_impulse,ts.stop_impulse=0,0
        tire_joints_solve(&w,false)
        testing.expect_value(t,length2(b.v),0)
    }
}

@(test)
tire_suspension_replays_from_a_mid_bounce_snapshot :: proc(t:^testing.T) {
    w,kept:World
    if !testing.expect(t,test_world(&w)) {return}
    defer world_destroy(&w)
    _,chassis,tires:=tire_test_chassis(&w,{0,0.70,0})
    body_set_velocity(&w,chassis,{0,-2,0},{})
    test_steps(&w,3)
    if !testing.expect(t,world_kept_init(&kept,&w,context.allocator)) {return}
    defer world_destroy(&kept)
    _,ok:=world_state_copy(&kept,&w)
    testing.expect(t,ok)
    start:=world_hash(&w)
    for h in tires {testing.expect(t,tire_joint_set_tuning(&w,h,TIRE_JOINT_DESC_DEFAULT))}
    written,copied:=world_state_copy(&kept,&w)
    testing.expect(t,copied && written==0)
    test_steps(&w,30)
    finish:=world_hash(&w)
    _,ok=world_state_copy(&w,&kept)
    testing.expect(t,ok)
    testing.expect_value(t,world_hash(&w),start)
    test_steps(&w,30)
    testing.expect_value(t,world_hash(&w),finish)
}
