package mirai_physics

import "core:testing"
import math "mirai:std/math"
import "mirai:std/geom"

// Cubes of the given sizes at the given centers, bonded as `connections` say.
@(private="file")
test_bonded_cubes :: proc(w:^World,settings:Breakable_Desc,centers:[]Vec3,connections:[]geom.Fracture_Connection,sizes:[]f32={}) -> (Breakable_Handle,Breakable_Error) {
    f:geom.Fracture;geom.fracture_init(&f);defer geom.fracture_destroy(&f)
    cube:geom.Mesh_Buffer;geom.mesh_buffer_init(&cube);defer geom.mesh_buffer_destroy(&cube)
    geom.cube_build(&cube)
    for center,part in centers {
        size:=len(sizes)>0?sizes[part]:1
        first_vertex,first_index:=u32(len(f.mesh.positions)),u32(len(f.mesh.indices))
        for point in cube.positions {append(&f.mesh.positions,size*point+center)}
        append(&f.mesh.indices,..cube.indices[:])
        for _ in 0..<len(cube.indices)/3 {append(&f.mesh.materials,0)}
        append(&f.pieces,geom.Fracture_Piece{site=u32(part),first_vertex=first_vertex,vertex_count=u32(len(cube.positions)),first_index=first_index,index_count=u32(len(cube.indices)),volume=size*size*size,center=center})
    }
    append(&f.connections,..connections)
    desc:=settings
    if desc.density==0 {desc=BREAKABLE_DESC_DEFAULT}
    desc.fracture=&f
    return breakable_create(w,desc)
}

// A row of `parts` cubes of 1 m, each bonded to the next by a face of 1 m2.
@(private="file")
test_authored_destructible :: proc(w:^World,settings:=Breakable_Desc{},parts:=4) -> (Breakable_Handle,Breakable_Error) {
    centers:=make([]Vec3,parts,context.temp_allocator)
    connections:=make([]geom.Fracture_Connection,parts-1,context.temp_allocator)
    for &center,part in centers {center={(f32(part)-0.5*f32(parts-1))*1.1,3,0}}
    for &connection,part in connections {connection={u32(part),u32(part+1),1}}
    return test_bonded_cubes(w,settings,centers,connections)
}

@(private="file")
break_group_count :: proc(w:^World,h:Breakable_Handle) -> int {
    pieces:[32]Piece_Info
    count:=min(breakable_pieces(w,h,pieces[:]),len(pieces))
    groups:=0
    for piece,at in pieces[:count] {
        if piece.body=={} {continue}
        seen:=false
        for prior in pieces[:at] {seen=seen || prior.body==piece.body}
        if !seen {groups+=1}
    }
    return groups
}

@(test)
strain_breaks_without_launching_and_weakening_waits_for_external_damage :: proc(t:^testing.T) {
    w:World;testing.expect(t,test_destruct_world(&w));defer world_destroy(&w)
    settings:=BREAKABLE_DESC_DEFAULT;settings.gravity_scale=0
    h,_:=test_authored_destructible(&w,settings)
    event,strained:=breakable_weaken(&w,h,{0,3,0},100,20)
    testing.expect(t,strained && event.kind==.Weaken)
    testing.expect_value(t,break_group_count(&w,h),1)
    testing.expect_value(t,breakable_revision(&w,h),u32(0))
    _,broke:=breakable_strain(&w,h,{0,3,0},100,1)
    testing.expect(t,broke)
    testing.expect_value(t,break_group_count(&w,h),4)
    pieces:[4]Piece_Info;breakable_pieces(&w,h,pieces[:])
    for piece in pieces {testing.expect_value(t,body_linear_velocity(&w,piece.body),Vec3{})}
}

// Groups of a quarter of the breakable each are no debris: they never expire, whatever debris_ticks says.
@(test)
detached_groups_keep_gravity_surface_and_filter_take_a_new_filter_and_never_expire :: proc(t:^testing.T) {
    w:World;testing.expect(t,test_destruct_world(&w));defer world_destroy(&w)
    settings:=BREAKABLE_DESC_DEFAULT
    settings.gravity_scale,settings.friction,settings.restitution=0,0.25,0.7
    settings.filter={layers=4,block=8,overlap=16,group=2}
    settings.debris_ticks=2
    h,error:=test_authored_destructible(&w,settings)
    testing.expect_value(t,error,Breakable_Error.None)
    breakable_strain(&w,h,{0,3,0},100,20)
    pieces:[4]Piece_Info;breakable_pieces(&w,h,pieces[:])
    for piece in pieces {
        _,restitution:=shape_material(&w,piece.shape)
        testing.expect_value(t,restitution,f32(0.7))
        testing.expect_value(t,shape_filter(&w,piece.shape),settings.filter)
        testing.expect_value(t,body_gravity_scale(&w,piece.body),f32(0))
        testing.expect(t,.Debris not_in piece.flags)
    }
    moved:=Filter{layers=2,block=2}
    breakable_set_filter(&w,h,moved)
    for piece in pieces {testing.expect_value(t,shape_filter(&w,piece.shape),moved)}
    for _ in 0..<4 {
        world_step(&w,1.0/60)
        testing.expect_value(t,len(world_events(&w).breaks),0)
    }
    testing.expect_value(t,break_group_count(&w,h),4)
}

@(test)
an_explicit_removal_takes_a_detached_group_and_replays_after_a_restore :: proc(t:^testing.T) {
    w:World;testing.expect(t,test_destruct_world(&w));defer world_destroy(&w)
    settings:=BREAKABLE_DESC_DEFAULT;settings.gravity_scale=0
    h,_:=test_authored_destructible(&w,settings)
    breakable_strain(&w,h,{0,3,0},100,20)
    pieces:[4]Piece_Info;breakable_pieces(&w,h,pieces[:])
    representative:i32=-1
    for piece in pieces {
        _,expires:=breakable_body_remaining_ticks(&w,h,piece.body)
        testing.expect(t,!expires)
        if piece.group==0 {
            _,removed:=breakable_remove_body(&w,h,piece.id)
            testing.expect(t,!removed)
            testing.expect(t,!break_event_apply(&w,{breakable=h,piece=piece.id,kind=.Remove}))
            continue
        }
        representative=piece.id
    }
    snapshot:World;defer world_destroy(&snapshot)
    saved:=test_keep(&snapshot,&w);testing.expect(t,saved)
    test_steps(&w,5)
    testing.expect_value(t,break_group_count(&w,h),4)
    event,removed:=breakable_remove_body(&w,h,representative)
    testing.expect(t,removed && event.kind==.Remove)
    testing.expect_value(t,break_group_count(&w,h),3)
    final:=world_hash(&w)
    testing.expect(t,test_restore(&w,&snapshot))
    test_steps(&w,5)
    testing.expect(t,break_event_apply(&w,event))
    testing.expect_value(t,world_hash(&w),final)
}

// Single cubes of a row of 24 are debris (each is a 24th of it): a state with its debris gives the world that
// takes it the steps they had left, or none when they never expire.
@(test)
a_written_state_keeps_the_finite_or_unlimited_lifetime_of_debris :: proc(t:^testing.T) {
    PARTS :: 24
    for lifetime in ([2]u32{0,4}) {
        a,b:World;testing.expect(t,test_destruct_world(&a));testing.expect(t,test_destruct_world(&b))
        settings:=BREAKABLE_DESC_DEFAULT;settings.gravity_scale=0;settings.debris_ticks=lifetime
        first,_:=test_authored_destructible(&a,settings,PARTS)
        second,_:=test_authored_destructible(&b,settings,PARTS)
        breakable_strain(&a,first,{0,3,0},100,20)
        test_steps(&a,2)
        state:=make([]u8,breakable_state_size(&a,first))
        testing.expect_value(t,breakable_state_write(&a,first,state,true),len(state))
        testing.expect(t,breakable_state_apply(&b,second,state))
        pieces:[PARTS]Piece_Info;breakable_pieces(&b,second,pieces[:])
        debris:=0
        for piece in pieces {
            debris+=int(.Debris in piece.flags)
            ticks,expires:=breakable_body_remaining_ticks(&b,second,piece.body)
            testing.expect_value(t,expires,piece.group!=0 && lifetime!=0)
            if expires {testing.expect_value(t,ticks,u32(2))}
        }
        testing.expect_value(t,debris,PARTS-1)
        testing.expect_value(t,breakable_check(&b,second),breakable_check(&a,first))
        delete(state);world_destroy(&a);world_destroy(&b)
    }
}

@(test)
cutting_a_detached_group_keeps_its_mass_never_expires_and_replays :: proc(t:^testing.T) {
    w:World;testing.expect(t,test_destruct_world(&w));defer world_destroy(&w)
    settings:=BREAKABLE_DESC_DEFAULT;settings.gravity_scale=0
    h,_:=test_authored_destructible(&w,settings)
    breakable_strain(&w,h,{0,3,0},100,20)
    test_steps(&w,2)
    pieces:[16]Piece_Info
    count:=min(breakable_pieces(&w,h,pieces[:]),len(pieces))
    target:Piece_Info
    for piece in pieces[:count] {if piece.group!=0 {target=piece;break}}
    if !testing.expect(t,target.body!=0) {return}
    mass:=breakable_mass(&w,h)
    snapshot:World;defer world_destroy(&snapshot)
    saved:=test_keep(&snapshot,&w);testing.expect(t,saved)
    pose:=body_transform(&w,target.body)
    event,cut:=breakable_slice_body(&w,h,target.id,xf_point(pose,target.center),{0,1,0})
    if !testing.expect(t,cut) {return}
    _,expires:=breakable_body_remaining_ticks(&w,h,target.body)
    testing.expect(t,!expires)
    test_steps(&w,2)
    testing.expect(t,body_valid(&w,target.body),"the retained half of a detached group stays alive")
    testing.expect_value(t,break_group_count(&w,h),5)
    testing.expect(t,abs(breakable_mass(&w,h)-mass)<0.01)
    final:=world_hash(&w)
    testing.expect(t,test_restore(&w,&snapshot))
    testing.expect(t,break_event_apply(&w,event))
    test_steps(&w,2)
    testing.expect_value(t,world_hash(&w),final)
    state:=make([]u8,breakable_state_size(&w,h));defer delete(state)
    testing.expect_value(t,breakable_state_write(&w,h,state),len(state))
    b:World;testing.expect(t,test_destruct_world(&b));defer world_destroy(&b)
    other,_:=test_authored_destructible(&b,settings)
    testing.expect(t,breakable_state_apply(&b,other,state))
    testing.expect_value(t,breakable_check(&b,other),breakable_check(&w,h))
    count=min(breakable_pieces(&b,other,pieces[:]),len(pieces))
    for piece in pieces[:count] {
        if piece.body==0 {continue}
        _,expires=breakable_body_remaining_ticks(&b,other,piece.body)
        testing.expect(t,!expires)
    }
}

@(test)
authored_piece_bond_hull_and_shape_capacity_failures_leave_no_live_destructible :: proc(t:^testing.T) {
    for failure in 0..<4 {
        desc:=world_desc_default();desc.body_capacity,desc.shape_capacity,desc.contact_capacity,desc.joint_capacity=8,8,16,0
        desc.hull_capacity=8
        desc.breakable_capacity,desc.piece_capacity,desc.bond_capacity=1,8,8
        if failure==0 {desc.piece_capacity=3}
        if failure==1 {desc.bond_capacity=2}
        if failure==2 {desc.hull_capacity=3}
        if failure==3 {desc.shape_capacity=3}
        w:World;testing.expect(t,world_init(&w,desc))
        h,error:=test_authored_destructible(&w)
        testing.expectf(t,error==.Capacity,"failure %v: %v",failure,error)
        testing.expect_value(t,h,Breakable_Handle(0))
        testing.expect_value(t,w.body_count,i32(0));testing.expect_value(t,w.shape_count,i32(0))
        testing.expect_value(t,w.breakable_count,i32(0));testing.expect_value(t,w.piece_count,i32(0));testing.expect_value(t,w.bond_count,i32(0))
        world_destroy(&w)
    }
}

// A crack runs along the bonds: a strain at the free end of a beam anchored at the other, or an impact on
// its last piece, breaks it at the anchor only while what a bond leaves over goes on, and a replay
// repeats where it stopped. Along the beam each bond takes brittleness*(strain-strength) of the one before:
// with a strength of 8, 38 m/s at brittleness 1 breaks 38, 30, 22 and 14 and stops at 6, and 100 at 0.5
// breaks 100, 46 and 19 and stops at 5.5.
@(test)
a_crack_runs_along_the_bonds_by_the_brittleness :: proc(t:^testing.T) {
    PARTS :: 10
    anchors:[PARTS]bool
    anchors[0]=true
    Case :: struct {brittleness,strain:f32,anchor_breaks:bool,groups:int,impact:bool}
    cases:=[?]Case{{0,20,false,2,false},{1,100,true,PARTS,false},{1,38,false,5,false},{0.5,100,false,4,false},{0,20,false,2,true},{1,100,true,PARTS,true},{1,38,false,5,true}}
    for c in cases {
        w,kept:World;testing.expect(t,test_destruct_world(&w))
        settings:=BREAKABLE_DESC_DEFAULT;settings.gravity_scale,settings.brittleness,settings.piece_anchors=0,c.brittleness,anchors[:]
        h,error:=test_authored_destructible(&w,settings,PARTS)
        testing.expect_value(t,error,Breakable_Error.None)
        testing.expect(t,test_keep(&kept,&w))
        // Only the bond between the last two pieces is in the region, and the last piece has no other.
        event:Break_Event
        broke:bool
        if c.impact {
            pieces:[PARTS]Piece_Info
            breakable_pieces(&w,h,pieces[:])
            event,broke,_=break_apply(&w,{breakable=h,piece=pieces[PARTS-1].id,vector={0,0,-1000},strain=c.strain,kind=.Impact})
        } else {
            event,broke=breakable_strain(&w,h,{0.5*PARTS*1.1-1.1,3,0},0.3,c.strain)
        }
        bonds:[PARTS-1]Bond_Info
        breakable_bonds(&w,h,bonds[:])
        testing.expectf(t,broke && bonds[PARTS-2].broken && bonds[0].broken==c.anchor_breaks && break_group_count(&w,h)==c.groups,"%v: the anchor bond broke %v, %v groups",c,bonds[0].broken,break_group_count(&w,h))
        testing.expect(t,test_restore(&w,&kept) && break_event_apply(&w,event))
        breakable_bonds(&w,h,bonds[:])
        testing.expectf(t,bonds[0].broken==c.anchor_breaks && break_group_count(&w,h)==c.groups,"%v: the replay differs",c)
        world_destroy(&kept);world_destroy(&w)
    }
    w:World;testing.expect(t,test_destruct_world(&w));defer world_destroy(&w)
    for brittleness in ([?]f32{-0.1,1.5,transmute(f32)u32(0x7fc00000),transmute(f32)u32(0x7f800000)}) {
        settings:=BREAKABLE_DESC_DEFAULT;settings.brittleness=brittleness
        _,error:=test_authored_destructible(&w,settings,PARTS)
        testing.expectf(t,error==.Invalid_Desc,"brittleness %v: %v",brittleness,error)
    }
}

// A crack that branches: A-B, B-C and B-D (2 m2), an impact on A at brittleness 0.5 and strength 8. A-B
// breaks at S and leaves 0.5*(S-8) over the 3 m2 B still holds: B-C takes a third, B-D two. If B-D breaks
// too, what it leaves goes to B-C alone, A and D holding no other bond. Worked by hand for each S.
@(test)
a_crack_shares_what_a_bond_leaves_over_by_area_through_every_branch :: proc(t:^testing.T) {
    centers:=[4]Vec3{{-1.1,3,0},{0,3,0},{1.1,3,0},{0,3,1.1}}
    connections:=[3]geom.Fracture_Connection{{0,1,1},{1,2,1},{1,3,2}}
    Case :: struct {strain:f32,broken:[3]bool,strains:[3]f32,groups:int}
    for c in ([?]Case{
        {20,{true,false,false},{20,2,4},2},   // 6 over 3 m2: B-C 2, B-D 4
        {41,{true,false,true},{41,7,11},3},   // B-C 5.5, B-D 11 breaks and gives B-C 1.5 more
        {47,{true,true,true},{47,9,13},4},    // B-C 6.5, B-D 13 breaks and gives B-C 2.5 more: 9
    }) {
        w:World;testing.expect(t,test_destruct_world(&w))
        settings:=BREAKABLE_DESC_DEFAULT;settings.gravity_scale,settings.brittleness=0,0.5
        h,error:=test_bonded_cubes(&w,settings,centers[:],connections[:])
        if !testing.expect_value(t,error,Breakable_Error.None) {world_destroy(&w);continue}
        pieces:[4]Piece_Info
        breakable_pieces(&w,h,pieces[:])
        _,broke,_:=break_apply(&w,{breakable=h,piece=pieces[0].id,strain=c.strain,kind=.Impact})
        testing.expect(t,broke)
        bonds:[3]Bond_Info
        testing.expect_value(t,breakable_bonds(&w,h,bonds[:]),3)
        for bond,at in bonds {
            testing.expectf(t,bond.broken==c.broken[at] && abs(bond.strain-c.strains[at])<1e-4,"S %v: bond %v broken %v with %v m/s, not %v with %v",c.strain,at,bond.broken,bond.strain,c.broken[at],c.strains[at])
        }
        testing.expectf(t,break_group_count(&w,h)==c.groups,"S %v: %v groups",c.strain,break_group_count(&w,h))
        world_destroy(&w)
    }
}

// Two balls hit a free beam on its second and fourth cubes in one step. All its hits are applied at once and
// it splits once, into single cubes: the big first cube keeps the body and the other four leave, named in
// the order of the pieces. Applied one by one, the first hit would split the beam and the second split again
// a group that had just left. break_impacts gives an equal world the same from the events of that step.
@(test)
the_hits_of_a_step_on_a_breakable_split_it_once_and_replay_with_break_impacts :: proc(t:^testing.T) {
    a,b,c:World
    testing.expect(t,test_destruct_world(&a) && test_destruct_world(&b) && test_destruct_world(&c))
    defer world_destroy(&a)
    defer world_destroy(&b)
    defer world_destroy(&c)
    sizes:=[5]f32{1.5,1,1,1.2,1}
    centers:=[5]Vec3{{0,3,0},{1.3,3,0},{2.35,3,0},{3.5,3,0},{4.65,3,0}}
    connections:=[4]geom.Fracture_Connection{{0,1,1},{1,2,1},{2,3,1},{3,4,1}}
    walls:[3]Breakable_Handle
    for w,i in ([3]^World{&a,&b,&c}) {
        world_set_gravity(w,{})
        settings:=BREAKABLE_DESC_DEFAULT;settings.strength=0.5
        walls[i],_=test_bonded_cubes(w,settings,centers[:],connections[:],sizes[:])
    }
    h:=walls[0]
    testing.expect(t,walls[1]==h && walls[2]==h)
    test_cannonball(&a,{1.3,3.5+0.75,0},{0,-30,0})
    test_cannonball(&a,{3.5,3.6+0.75,0},{0,-30,0})
    for _ in 0..<30 {
        _,copied:=world_state_copy(&b,&a)
        _,again:=world_state_copy(&c,&a)
        if !testing.expect(t,copied && again) {return}
        bodies,revision:=world_stats(&a).bodies,breakable_revision(&a,h)
        world_step(&a,1.0/60)
        events:=world_events(&a).breaks
        if len(events)==0 {continue}
        pieces:[8]Piece_Info
        count:=breakable_pieces(&a,h,pieces[:])
        hit:[5]bool
        for event in events {
            testing.expect(t,event.kind==.Impact && event.breakable==h)
            for piece,at in pieces[:count] {hit[at]||=piece.id==event.piece}
        }
        if !testing.expectf(t,hit[1] && hit[3],"both balls hit in the step: %v",hit) {return}
        // One split: four groups made, each with one new body, named in the order of the pieces.
        testing.expect_value(t,breakable_revision(&a,h)-revision,u32(4))
        testing.expect_value(t,world_stats(&a).bodies-bodies,4)
        testing.expect_value(t,pieces[0].group,u32(0))
        for piece,at in pieces[1:count] {testing.expectf(t,piece.group==revision+u32(at)+1,"cube %v is group %v",at+1,piece.group)}
        // The world as it was before the step breaks the same from its events.
        testing.expect(t,break_impacts(&b,events))
        testing.expect_value(t,breakable_check(&b,h),breakable_check(&a,h))
        testing.expect_value(t,breakable_revision(&b,h),breakable_revision(&a,h))
        other:[8]Piece_Info
        testing.expect_value(t,breakable_pieces(&b,h,other[:]),count)
        for piece,at in pieces[:count] {
            testing.expect(t,other[at].id==piece.id && other[at].group==piece.group && other[at].flags==piece.flags && (other[at].body=={})==(piece.body=={}))
        }
        // One by one, the same hits name the groups otherwise.
        for event in events {break_apply(&c,event)}
        testing.expect(t,breakable_check(&c,h)!=breakable_check(&a,h),"applied one by one, the hits split the beam twice")
        return
    }
    testing.expect(t,false,"the balls did not break the beam")
}

@(test)
a_strain_in_an_oriented_box_breaks_without_impulse :: proc(t:^testing.T) {
    w:World;testing.expect(t,test_destruct_world(&w));defer world_destroy(&w)
    settings:=BREAKABLE_DESC_DEFAULT;settings.gravity_scale=0
    h,_:=test_authored_destructible(&w,settings)
    region:=Break_Region{point={0,3,0},half_extents={.2,3,.3},rotation=math.quat_axis_angle({0,0,1},PI*.5)}
    event,broke,strained:=breakable_strain_region(&w,h,-1,region,20)
    testing.expect(t,broke && strained)
    testing.expect_value(t,event.vector,Vec3{})
    testing.expect_value(t,break_group_count(&w,h),4)
    pieces:[4]Piece_Info;breakable_pieces(&w,h,pieces[:])
    for piece in pieces {testing.expect_value(t,body_linear_velocity(&w,piece.body),Vec3{})}
}

// A ball of 65 kg at 30 m/s asks of a cube of 1000 kg about 1.7 m/s beyond the speed that does no damage.
@(test)
an_impact_names_the_piece_it_hit_and_breaks_its_bonds :: proc(t:^testing.T) {
    w:World;testing.expect(t,test_destruct_world(&w));defer world_destroy(&w)
    settings:=BREAKABLE_DESC_DEFAULT;settings.gravity_scale=0;settings.strength=1
    h,_:=test_authored_destructible(&w,settings)
    test_cannonball(&w,{0.55,6,0},{0,-30,0})
    found:=false
    for _ in 0..<30 {
        world_step(&w,1.0/60)
        for event in world_events(&w).breaks {
            pieces:[4]Piece_Info
            count:=breakable_pieces(&w,h,pieces[:])
            named:=false
            for piece in pieces[:count] {named||=piece.id==event.piece}
            testing.expect(t,event.kind==.Impact && named && event.strain>settings.strength)
            found=true
        }
        if found {break}
    }
    testing.expect(t,found)
    testing.expect(t,breakable_revision(&w,h)>0 && break_group_count(&w,h)>1)
}

@(test)
a_cut_without_hulls_for_its_halves_is_refused_and_says_so :: proc(t:^testing.T) {
    w:World;testing.expect(t,test_destruct_world(&w,512,5));defer world_destroy(&w)
    settings:=BREAKABLE_DESC_DEFAULT;settings.gravity_scale=0
    h,error:=test_authored_destructible(&w,settings)
    if !testing.expect_value(t,error,Breakable_Error.None) {return}
    _,cut:=breakable_slice(&w,h,{0.6,3,0},{1,0,0})
    testing.expect(t,!cut,"a cut without hulls for its halves does not happen")
    testing.expect_value(t,breakable_pieces(&w,h,nil),4)
    testing.expect_value(t,break_group_count(&w,h),1)
    _,refused:=breakable_shortfall(&w,h)
    testing.expect_value(t,refused,Break_Capacities{.Hulls})
    world_step(&w,1.0/60)
    _,refused=breakable_shortfall(&w,h)
    testing.expect_value(t,refused,Break_Capacities{})
}

@(test)
a_strain_weighs_as_a_volume_does_whole_inside_and_rising_over_its_blend :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_destruct_world(&w))
    defer world_destroy(&w)
    h:=test_wall(&w)
    bonds:=make([]Bond_Info,breakable_bonds(&w,h,nil));defer delete(bonds)
    // A sphere around the middle of the wall, and a box turned a quarter that crosses it.
    Case :: struct {region:Break_Region,name:string}
    turn:=math.quat_axis_angle({0,0,1},PI*.5)
    for c in ([]Case{
        {{point={0,1,0},radius=1.5},"a sphere without blend"},{{point={0,1,0},radius=1.5,blend=1},"a sphere with blend"},
        {{point={0,1,0},radius=1.5,blend=1.5},"a sphere that blends to its center"},
        {{point={0,1,0},half_extents={1.5,1.2,1},rotation=turn},"a box without blend"},{{point={0,1,0},half_extents={1.5,1.2,1},rotation=turn,blend=.5},"a box with blend"},
    }) {
        region:=c.region
        breakable_bonds(&w,h,bonds)
        before:=make([]f32,len(bonds));defer delete(before)
        for bond,at in bonds {before[at]=bond.strain}
        event,_,strained:=breakable_strain_region(&w,h,-1,region,1,weaken=true)
        testing.expectf(t,strained && event.region==region,"%s strains nothing",c.name)
        breakable_bonds(&w,h,bonds)
        pieces:[64]Piece_Info
        count:=min(breakable_pieces(&w,h,pieces[:]),len(pieces))
        whole,partial:=0,0
        for bond,at in bonds {
            center:Vec3
            for piece in pieces[:count] {
                if piece.id==bond.a || piece.id==bond.b {center+=0.5*(piece.center+Vec3{0,1,0})}
            }
            expected:=break_region_weight(&region,center)
            testing.expectf(t,abs(bond.strain-before[at]-expected)<1e-4,"%s: a bond at %v took %v, not %v",c.name,center,bond.strain-before[at],expected)
            whole+=int(expected==1)
            partial+=int(expected>0 && expected<1)
        }
        testing.expectf(t,whole>0 || region.blend>=region.radius && region.radius>0,"%s holds no bond whole",c.name)
        testing.expectf(t,(partial>0)==(region.blend>0),"%s: %d bonds in its blend",c.name,partial)
    }
    nan:=transmute(f32)u32(0x7fc00000)
    for blend in ([]f32{-1,nan}) {
        _,_,strained:=breakable_strain_region(&w,h,-1,{point={0,1,0},radius=3,blend=blend},1,weaken=true)
        testing.expect(t,!strained)
    }
}

// A piece whose shape does not fit leaves the world alone: the pieces after it in the list still take
// theirs on the body they go to.
@(test)
a_piece_without_room_for_its_shape_leaves_the_world_alone :: proc(t:^testing.T) {
    w:World;testing.expect(t,test_destruct_world(&w));defer world_destroy(&w)
    h,error:=test_authored_destructible(&w)
    testing.expect_value(t,error,Breakable_Error.None)
    d,_:=breakable_read(&w,h)
    if !testing.expect(t,d!=nil) {return}
    first:=d.piece_list
    body:=shape_body(&w,w.pieces[first].shape)
    other:=body_create(&w,BODY_DESC_DEFAULT)
    // The first piece lost its shape, and something else took its room.
    shape_destroy(&w,w.pieces[first].shape,false)
    w.pieces[first].shape={}
    filler:=SHAPE_DESC_DEFAULT
    filler.geometry=Sphere{0.1}
    for shape_create(&w,other,filler)!={} {}
    break_bodies(&w,d)
    w.breaking.body[first]=body
    for slot:=w.pieces[first].next;slot>=0;slot=w.pieces[slot].next {w.breaking.body[slot]=other}
    testing.expect(t,!break_place(&w,d))
    break_settle(&w)
    testing.expect_value(t,w.pieces[first].shape,Shape_Handle{})
    for slot:=w.pieces[first].next;slot>=0;slot=w.pieces[slot].next {
        testing.expectf(t,w.pieces[slot].shape!={} && shape_body(&w,w.pieces[slot].shape)==other,"piece %d is on the body it goes to",slot)
    }
}

// An impact throws the group it breaks off a body that does not move with its impulse over the mass of the
// group: off a static body or a kinematic one (a destructible an animation carries) alike. Off a dynamic body
// the solver already threw the body it hit, and the group leaves with the velocity it had there.
@(test)
an_impact_throws_what_it_breaks_off_a_body_that_is_not_dynamic :: proc(t:^testing.T) {
    Case :: struct {type:Body_Type,thrown:f32}
    for c in ([?]Case{{.Static,-1},{.Kinematic,-1},{.Dynamic,0}}) {
        w:World;testing.expect(t,test_destruct_world(&w))
        defer world_destroy(&w)
        anchors:=[2]bool{true,false}
        settings:=BREAKABLE_DESC_DEFAULT;settings.gravity_scale=0
        settings.kinematic=c.type==.Kinematic
        if c.type!=.Dynamic {settings.piece_anchors=anchors[:]}
        // Two cubes of 1000 kg bonded by 1 m2; the impact hits the second, which comes off.
        centers:=[2]Vec3{{-0.55,3,0},{0.55,3,0}}
        connections:=[1]geom.Fracture_Connection{{0,1,1}}
        h,error:=test_bonded_cubes(&w,settings,centers[:],connections[:])
        if !testing.expect_value(t,error,Breakable_Error.None) {continue}
        testing.expect_value(t,body_type(&w,breakable_body(&w,h)),c.type)
        pieces:[2]Piece_Info
        breakable_pieces(&w,h,pieces[:])
        _,broke,_:=break_apply(&w,{breakable=h,piece=pieces[1].id,vector={0,0,-1000},strain=20,kind=.Impact})
        breakable_pieces(&w,h,pieces[:])
        if !testing.expectf(t,broke && pieces[1].body!=pieces[0].body,"%v: the hit cube did not come off",c.type) {continue}
        v:=body_linear_velocity(&w,pieces[1].body)
        testing.expectf(t,abs(v.z-c.thrown)<1e-3 && abs(v.x)<1e-3 && abs(v.y)<1e-3,"%v: the cube left at %v m/s, not %v along z",c.type,v,c.thrown)
    }
}

// A cut along a bond, through both of its pieces, leaves a bond on each side with half its area and all of
// the strain it had taken: strain is a speed, not a share of what the bond holds.
@(test)
a_bond_cut_along_its_length_keeps_its_strain_on_each_side :: proc(t:^testing.T) {
    w:World;testing.expect(t,test_destruct_world(&w));defer world_destroy(&w)
    settings:=BREAKABLE_DESC_DEFAULT;settings.gravity_scale=0
    centers:=[2]Vec3{{-0.55,3,0},{0.55,3,0}}
    connections:=[1]geom.Fracture_Connection{{0,1,1}}
    h,error:=test_bonded_cubes(&w,settings,centers[:],connections[:])
    if !testing.expect_value(t,error,Breakable_Error.None) {return}
    _,strained:=breakable_weaken(&w,h,{0,3,0},2,5)
    bonds:[8]Bond_Info
    testing.expect_value(t,breakable_bonds(&w,h,bonds[:]),1)
    before:=bonds[0].strain
    if !testing.expectf(t,strained && before>0 && !bonds[0].broken,"the bond took %v m/s",before) {return}
    _,cut:=breakable_slice(&w,h,{0,3,0},{0,1,0})
    testing.expect(t,cut)
    count:=min(breakable_bonds(&w,h,bonds[:]),len(bonds))
    kept:=0
    for bond in bonds[:count] {
        if bond.broken {continue}
        kept+=1
        testing.expectf(t,abs(bond.area-0.5)<1e-4 && abs(bond.strain-before)<1e-4,"a bond of %v m2 has %v m/s, not 0.5 m2 with %v",bond.area,bond.strain,before)
    }
    testing.expect_value(t,kept,2)
}
