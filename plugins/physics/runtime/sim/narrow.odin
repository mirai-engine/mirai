package mirai_physics

import "base:intrinsics"
import "core:simd"

// The narrow phase of a step. Most contacts carry what the last one found, so they are looked at eight at a time:
// those that barely moved take their manifolds along, and those proved farther apart than they moved since stay
// apart. The rest go through contact_update, one at a time.

@(private) NARROW_GRAIN :: 32 // contacts, whole groups of lanes

// What the step still needs of a contact it updated, without going back to the contact.
@(private)
Narrow_Result :: struct {
    body_a,body_b:i32,
    flags:Contact_Flags,
    manifolds,points:u8, // points: of the first manifold
    wakes:u8,            // 1: body A, 2: body B, asleep, is to wake
}
#assert(size_of(Narrow_Result)==16)

@(private)
narrow_result :: #force_inline proc "contextless" (w:^World,contact:^Contact) -> (r:Narrow_Result) #no_bounds_check {
    r={body_a=contact.body_a,body_b=contact.body_b,flags=contact.flags}
    if contact.flags&{.Touching,.Overlap}!={.Touching} {return}
    r.manifolds,r.points=.Extra in contact.flags?u8(contact.manifold_count):1,u8(contact.manifold.count)
    // A sleeping dynamic body wakes, with its island, when touched by an awake dynamic body or by a kinematic body
    // that moves.
    a,b:=&w.bodies[contact.body_a],&w.bodies[contact.body_b]
    if .Awake in (a.flags&b.flags) {return}
    disturbs :: #force_inline proc "contextless" (other,body:^Body) -> bool {
        if body.type!=.Dynamic || .Awake in body.flags || .Awake not_in other.flags {return false}
        return other.type==.Dynamic || other.linear_velocity!={} || other.angular_velocity!={}
    }
    if disturbs(b,a) {r.wakes=1} else if disturbs(a,b) {r.wakes=2}
    return
}

@(private)
narrow_task :: #force_inline proc(data:rawptr,first,last,worker:int) #no_bounds_check {
    w:=(^World)(data)
    st:=&w.step
    for start:=first;start<last;start+=WIDE {
        ids:=st.active[start:min(start+WIDE,last)]
        // The first line of a contact ahead, and then the ones that only those with points need.
        for i in st.active[min(start+3*WIDE,last):min(start+4*WIDE,last)] {intrinsics.prefetch_read_data(&w.contacts[i],3)}
        for i in st.active[min(start+WIDE,last):min(start+2*WIDE,last)] {
            contact:=&w.contacts[i]
            if .Touching not_in contact.flags {continue}
            intrinsics.prefetch_read_data(&contact.manifold.points[0],3)
            intrinsics.prefetch_read_data(&contact.manifold.normal,3)
            intrinsics.prefetch_write_data(&w.manifolds[i],3)
            intrinsics.prefetch_write_data(&w.manifolds[i].points[2],3)
        }
        settled,seen:u8
        if w.cut_count==0 {settled,seen=narrow_group(w,ids)}
        for i,lane in ids {
            contact:=&w.contacts[i]
            if settled&(1<<uint(lane))==0 {contact_update(w,i,seen&(1<<uint(lane))==0)}
            st.narrowed[start+lane]=narrow_result(w,contact)
        }
    }
}

// Settles the contacts of a group that carry their manifolds or stay apart, and returns their lanes, and those
// it looked at: the others among them moved too far to carry anything.
@(private)
narrow_group :: #force_inline proc "contextless" (w:^World,ids:[]i32) -> (settled,lanes:u8) #no_bounds_check {
    F :: Wide
    empty:=(^Lane_Row)(&LANE_EMPTY)
    fats_a,fats_b,frames_a,frames_b,poses_a,poses_b,olds:[WIDE]^Lane_Row=---,---,---,---,---,---,---
    #unroll for lane in 0..<WIDE {
        fats_a[lane],fats_b[lane],frames_a[lane],frames_b[lane]=empty,empty,empty,empty
        poses_a[lane],poses_b[lane],olds[lane]=empty,empty,empty
    }
    carried:u8
    special,still:u8 // still: without points
    for i,lane in ids {
        contact:=&w.contacts[i]
        if contact.flags&{.Overlap,.Extra}!={} {continue}
        a,b:=&w.shapes[contact.shape_a],&w.shapes[contact.shape_b]
        body_a,body_b:=&w.bodies[contact.body_a],&w.bodies[contact.body_b]
        if a.type>=.Mesh || (a.flags+b.flags)&{.One_Way,.Twin}!={} || .Character in (body_a.flags+body_b.flags) {continue}
        bit:=u8(1)<<uint(lane)
        lanes|=bit
        if .Special in (a.flags+b.flags) {special|=bit}
        if .Touching not_in contact.flags {still|=bit}
        fats_a[lane],fats_b[lane]=(^Lane_Row)(&a.fat),(^Lane_Row)(&b.fat)
        frames_a[lane],frames_b[lane]=(^Lane_Row)(&a.local.p.z),(^Lane_Row)(&b.local.p.z)
        poses_a[lane],poses_b[lane]=(^Lane_Row)(&body_a.position),(^Lane_Row)(&body_b.position)
        olds[lane]=(^Lane_Row)(&contact.relative)
    }
    if lanes==0 {return}
    fat_a,fat_b:=rows_load(fats_a),rows_load(fats_b)
    meet:=simd.lanes_ge(fat_b[3],fat_a[0])&simd.lanes_ge(fat_b[4],fat_a[1])&simd.lanes_ge(fat_b[5],fat_a[2])&
          simd.lanes_le(fat_b[0],fat_a[3])&simd.lanes_le(fat_b[1],fat_a[4])&simd.lanes_le(fat_b[2],fat_a[5])
    frame_a,frame_b:=rows_load(frames_a),rows_load(frames_b)
    pose_a,pose_b:=rows_load(poses_a),rows_load(poses_b)
    old:=rows_load(olds)
    turn_a,turn_b:=[4]F{pose_a[3],pose_a[4],pose_a[5],pose_a[6]},[4]F{pose_b[3],pose_b[4],pose_b[5],pose_b[6]}
    p_a:=rotate4(turn_a,[3]F{fat_a[6],fat_a[7],frame_a[0]})+[3]F{pose_a[0],pose_a[1],pose_a[2]}
    p_b:=rotate4(turn_b,[3]F{fat_b[6],fat_b[7],frame_b[0]})+[3]F{pose_b[0],pose_b[1],pose_b[2]}
    q_a:=quat_mul4(turn_a,[4]F{frame_a[1],frame_a[2],frame_a[3],frame_a[4]})
    q_b:=quat_mul4(turn_b,[4]F{frame_b[1],frame_b[2],frame_b[3],frame_b[4]})
    p:=rotate_inverse4(q_a,p_b-p_a)
    q:=quat_mul4(quat_conj4(q_a),q_b)
    old_p,old_q:=[3]F{old[0],old[1],old[2]},[4]F{old[3],old[4],old[5],old[6]}
    cosine:=simd.abs(q[0]*old_q[0]+q[1]*old_q[1]+q[2]*old_q[2]+q[3]*old_q[3])
    // How far any point of B went in the frame of A since its last narrow phase: as the center of its fat box did,
    // and by the turn about it.
    half:=[3]F{0.5*(fat_b[3]-fat_b[0]),0.5*(fat_b[4]-fat_b[1]),0.5*(fat_b[5]-fat_b[2])}
    center:=rotate_inverse4(q_b,[3]F{fat_b[0],fat_b[1],fat_b[2]}+half-p_b)
    travel:=(rotate4(q,center)+p)-(rotate4(old_q,center)+old_p)
    sine:=simd.sqrt(simd.max(1-cosine*cosine,F(0)))
    reach:=simd.sqrt(dot4(travel,travel))+2*sine*simd.sqrt(dot4(half,half))
    valid:=meet&simd.lanes_ge(cosine,F(CARRY_COS))
    carried=transmute(u8)simd.extract_msbs(valid&simd.lanes_lt(reach,F(CARRY_DISTANCE)))&lanes&~special
    if special!=0 {
        moved:=p-old_p
        near:=valid&simd.lanes_le(dot4(moved,moved),F(CARRY_ROUND_DISTANCE*CARRY_ROUND_DISTANCE))&simd.lanes_ge(cosine,F(CARRY_ROUND_COS))
        carried|=transmute(u8)simd.extract_msbs(near)&special
    }
    // Those whose gap was wider than they went are still apart.
    apart:=transmute(u8)simd.extract_msbs(valid&simd.lanes_gt(old[7]-1.0001*reach,F(SPECULATIVE_DISTANCE+0.1*LINEAR_SLOP)))&still&lanes
    settled=carried|apart
    if rest:=still&lanes&~settled&transmute(u8)simd.extract_msbs(meet);rest!=0 {settled|=hulls_apart(w,ids,rest,p,q)}
    if settled==0 {return}
    moving:=carried&~still
    if moving!=0 {
        points_01,points_23,heads:[WIDE]^Lane_Row=---,---,---
        world_heads,world_01,world_23,world_solved:[WIDE]^Lane_Row
        #unroll for lane in 0..<WIDE {points_01[lane],points_23[lane],heads[lane]=empty,empty,empty}
        most:i32
        for bits:=moving;bits!=0;bits&=bits-1 {
            lane:=intrinsics.count_trailing_zeros(bits)
            state,manifold:=&w.contacts[ids[lane]].manifold,&w.manifolds[ids[lane]]
            points_01[lane],points_23[lane],heads[lane]=(^Lane_Row)(&state.points[0]),(^Lane_Row)(&state.points[2]),(^Lane_Row)(&state.normal)
            world_heads[lane],world_01[lane],world_23[lane]=(^Lane_Row)(&manifold.normal),(^Lane_Row)(&manifold.points[0]),(^Lane_Row)(&manifold.points[2])
            world_solved[lane]=(^Lane_Row)(&manifold.impulses)
            most=max(most,state.count)
        }
        // Each point keeps its place on A and its place on B moves with B, so the separation follows the motion
        // along the normal, as in manifolds_carry.
        back:=quat_conj4(old_q)
        step_p:=rotate4(q,rotate4(back,-old_p))+p
        step_q:=quat_mul4(q,back)
        head:=rows_load(heads)
        n:=[3]F{head[0],head[1],head[2]}
        for pair in 0..<(most>2?2:1) {
            rows:=rows_load(pair==0?points_01:points_23)
            #unroll for k in 0..<2 {
                at:=[3]F{rows[4*k],rows[4*k+1],rows[4*k+2]}
                half:=(0.5*rows[4*k+3])*n
                on_a,on_b:=at-half,rotate4(step_q,at+half)+step_p
                middle:=rotate4(q_a,0.5*(on_a+on_b))+p_a
                rows[4*k],rows[4*k+1],rows[4*k+2],rows[4*k+3]=middle.x,middle.y,middle.z,dot4(on_b-on_a,n)
            }
            rows_store(pair==0?world_01:world_23,rows)
        }
        out:=rotate4(q_a,n)
        // The count goes along as bits. Only the triangles of a mesh, which are not here, have a surface.
        rows_store(world_heads,{out.x,out.y,out.z,head[3],{},{},{},{}})
        rows_store(world_solved,{})
    }
    for bits:=settled;bits!=0;bits&=bits-1 {
        lane:=intrinsics.count_trailing_zeros(bits)
        index:=ids[lane]
        contact:=&w.contacts[index]
        flags:=contact.flags-{.Started,.Stopped,.Disjoint,.Special,.Carried}
        if special&(1<<uint(lane))!=0 {flags+={.Special}}
        if carried&(1<<uint(lane))!=0 {flags+={.Carried}}
        // The solver writes the impulses of those that touch.
        if flags==contact.flags && .Touching not_in flags {continue}
        stamp(w,.Contacts,index)
        contact.flags=flags
    }
    return
}

// Of the contacts in `lanes`, those of two hulls that the face of the last search still parts: the box and the ball
// about the other hull are in front of it. As bbox3d keeps the plane between two shapes. p and q are the pose of B
// in the frame of A.
@(private)
hulls_apart :: #force_inline proc "contextless" (w:^World,ids:[]i32,lanes:u8,p:[3]Wide,q:[4]Wide) -> u8 #no_bounds_check {
    F :: Wide
    normal:[3]F
    offset:F
    reaches:[WIDE]^Lane_Row=---
    #unroll for lane in 0..<WIDE {reaches[lane]=(^Lane_Row)(&LANE_EMPTY)}
    known,on_b:u8
    for bits:=lanes;bits!=0;bits&=bits-1 {
        lane:=int(intrinsics.count_trailing_zeros(bits))
        contact:=&w.contacts[ids[lane]]
        if contact.sat.kind!=.Face_A && contact.sat.kind!=.Face_B {continue}
        a,b:=&w.shapes[contact.shape_a],&w.shapes[contact.shape_b]
        if a.type!=.Hull || b.type!=.Hull || a.radius+b.radius>0 || a.size!={1,1,1} || b.size!={1,1,1} {continue}
        hull,other:=&w.hulls[a.resource].hull,&w.hulls[b.resource].hull
        index:=int(contact.sat.index_a)
        if contact.sat.kind==.Face_B {
            hull,other=other,hull
            index=int(contact.sat.index_b)
            on_b|=1<<uint(lane)
        }
        if index>=len(hull.planes) {continue}
        plane:=hull.planes[index]
        lane_set3(&normal,lane,plane.n)
        lane_set(&offset,lane,plane.d)
        reaches[lane]=(^Lane_Row)(&other.reach)
        known|=1<<uint(lane)
    }
    if known==0 {return 0}
    reach:=rows_load(reaches)
    center,half:=[3]F{reach[0],reach[1],reach[2]},[3]F{reach[4],reach[5],reach[6]}
    // The way of the other hull from that of the face, and the normal in its frame, where its box is straight.
    mask:=lanes_mask(on_b)
    back:=quat_conj4(q)
    away,home:=rotate4(q,center)+p,rotate4(back,center-p)
    local_a,local_b:=rotate4(back,normal),rotate4(q,normal)
    way,local:[3]F
    #unroll for k in 0..<3 {way[k],local[k]=simd.select(mask,home[k],away[k]),simd.select(mask,local_b[k],local_a[k])}
    extent:=simd.min(simd.abs(local.x)*half.x+simd.abs(local.y)*half.y+simd.abs(local.z)*half.z,reach[3])
    gap:=dot4(way,normal)-offset-extent
    front:=transmute(u8)simd.extract_msbs(simd.lanes_gt(gap,F(SPECULATIVE_DISTANCE+0.1*LINEAR_SLOP)))&known
    // They are that far apart from here on, which is cheaper to know in the next steps.
    kept:[WIDE]^Lane_Row
    for bits:=front;bits!=0;bits&=bits-1 {
        lane:=intrinsics.count_trailing_zeros(bits)
        stamp(w,.Contacts,ids[lane])
        kept[lane]=(^Lane_Row)(&w.contacts[ids[lane]].relative)
    }
    rows_store(kept,{p.x,p.y,p.z,q.x,q.y,q.z,q.w,gap})
    return front
}

@(private)
lanes_mask :: #force_inline proc "contextless" (bits:u8) -> #simd[WIDE]u32 {
    all:#simd[WIDE]u32=u32(bits)
    return simd.lanes_ne(all&{1,2,4,8,16,32,64,128},(#simd[WIDE]u32)(0))
}
