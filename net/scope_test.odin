package mirai_net

import "core:math"
import "core:mem"
import "core:testing"
import "mirai:std/base"

// The objects one connection receives, in order, when a tick fits one of them.
@(private)
priority_order :: proc(scale:f32) -> (order:[60]u32) {
    s:=new(Scene);defer free(s)
    scene_init(s,1,{max_objects=8,max_updates=1});defer scene_destroy(s)
    transforms:[3]Test_Transform
    priorities:=[3]f32{3,2,1.5}
    for &transform,i in transforms {
        object_create(s.server,{type=s.tp.prop,sources={0=&transform},poll=true,priority=priorities[i]*scale,owner=i==2?s.on_server[0]:0})
    }
    Seen :: struct {order:[60]u32,count:int}
    seen:Seen
    visit :: proc(client:int,command:^Command,user:rawptr) {
        seen:=(^Seen)(user)
        if (command.kind==.Object_Created || command.kind==.Object_Updated) && seen.count<len(seen.order) {
            seen.order[seen.count]=base.handle_index(base.Handle(command.object))+1
            seen.count+=1
        }
    }
    tick:=u32(0)
    for _ in 0..<80 {
        for &transform in transforms {transform.position.x+=1}
        scene_tick(s,&tick,visit,&seen)
    }
    return seen.order
}

@(test)
priority_orders_the_same_way_at_any_scale :: proc(t:^testing.T) {
    small:=priority_order(1)
    // 2^126: the largest priority, twice for its owner, is close to the largest f32.
    huge:=priority_order(transmute(f32)u32((127+126)<<23))
    sent:[4]int
    for object,i in small {
        sent[object]+=1
        if !testing.expectf(t,huge[i]==object,"update %v went to object %v with huge priorities and to %v with small ones",i,huge[i],object) {return}
    }
    testing.expect(t,sent[1]>0 && sent[2]>0 && sent[3]>0)
    testing.expect(t,sent[1]>sent[2])
}

@(test)
visibility_bits_let_in_only_the_connections_that_share_one :: proc(t:^testing.T) {
    s:=new(Scene);defer free(s)
    scene_init(s,2,{max_objects=8,filter_interval=4});defer scene_destroy(s)
    transform:=Test_Transform{rotation=quaternion(w=1,x=0,y=0,z=0)}
    secret,_:=object_create(s.server,{type=s.tp.prop,sources={0=&transform},filter=.Always,visibility=0b01})
    child,_:=object_create(s.server,{type=s.tp.prop,sources={0=&transform},parent=secret})
    open,_:=object_create(s.server,{type=s.tp.prop,sources={0=&transform},filter=.Always})
    has :: proc(s:^Scene,client:int,object:Object) -> bool {return object_valid(s.clients[client],object)}
    run :: proc(s:^Scene,tick:^u32) {for _ in 0..<12 {scene_tick(s,tick)}}
    tick:=u32(0)
    // The bits of the object, those of each connection, and which of them see it.
    Case :: struct {object:u32,connections:[2]u32,sees:[2]bool}
    cases:=[]Case{
        {0b001,{0,0},{false,false}}, // a connection that arrives has none
        {0b001,{0b001,0b010},{true,false}},
        {0b010,{0b001,0b010},{false,true}},
        {0b011,{0b001,0b010},{true,true}},
        {0b100,{0b011,0b110},{false,true}},
        {0,{0,0b010},{true,true}},   // an object that asks for none
        {1<<31,{max(u32),0},{true,false}},
    }
    for c,index in cases {
        testing.expect_value(t,object_set_visibility(s.server,secret,c.object),Error.None)
        for mask,k in c.connections {testing.expect_value(t,connection_set_visibility(s.server,s.on_server[k],mask),Error.None)}
        run(s,&tick)
        for sees,k in c.sees {
            testing.expectf(t,has(s,k,secret)==sees && has(s,k,child)==sees,"case %d: connection %d sees the object %v and what follows it %v, wanted %v",index,k,has(s,k,secret),has(s,k,child),sees)
            testing.expectf(t,has(s,k,open),"case %d: connection %d lost an object that asks for no bit",index,k)
        }
    }

    // A connection that arrives again, in the same slot, starts with none.
    object_set_visibility(s.server,secret,0b010)
    connection_set_visibility(s.server,s.on_server[1],0b010)
    run(s,&tick)
    testing.expect(t,has(s,1,secret))
    host_disconnect(s.clients[1])
    for _ in 0..<10 {
        tick+=1
        host_publish(s.server,tick)
        test_step(&s.w)
        host_poll(s.server);host_poll(s.clients[0]);host_poll(s.clients[1])
    }
    previous:=s.on_server[1]
    s.on_server[1],s.on_client[1]=test_connect(&s.w,s.server,s.clients[1])
    testing.expect(t,s.on_server[1]!=0 && s.on_server[1]!=previous && base.handle_index(base.Handle(s.on_server[1]))==base.handle_index(base.Handle(previous)))
    run(s,&tick)
    testing.expect(t,!has(s,1,secret) && has(s,1,open),"the bits of a connection that left are not given to the next one")
    testing.expect_value(t,connection_set_visibility(s.server,previous,0b010),Error.None)
    run(s,&tick)
    testing.expect(t,!has(s,1,secret),"a connection that left is no one")

    object_destroy(s.server,child)
    object_destroy(s.server,secret)
    run(s,&tick)
    testing.expect_value(t,object_set_visibility(s.server,secret,1),Error.Invalid)
    testing.expect_value(t,connection_set_visibility(s.server,0,1),Error.Invalid)
    testing.expect_value(t,connection_set_visibility(s.clients[0],s.on_client[0],1),Error.Invalid)
    testing.expect_value(t,object_set_visibility(s.clients[0],open,1),Error.Invalid)
}

@(test)
polled_objects_are_read_on_their_turns_spread_over_the_interval :: proc(t:^testing.T) {
    s:=new(Scene);defer free(s)
    scene_init(s,1,{max_objects=16});defer scene_destroy(s)
    transforms:[7]Test_Transform
    objects:[7]Object
    for &object,i in objects[:6] {
        error:Error
        object,error=object_create(s.server,{type=s.tp.prop,sources={0=&transforms[i]},poll=true,poll_interval=3})
        testing.expect_value(t,error,Error.None)
    }
    marked,_:=object_create(s.server,{type=s.tp.prop,sources={0=&transforms[6]},poll=true,poll_interval=1000})
    Seen :: struct {updates:[16]int,position:f32}
    seen:Seen
    visit :: proc(client:int,command:^Command,user:rawptr) {
        if command.kind!=.Object_Updated {return}
        seen:=(^Seen)(user)
        seen.updates[base.handle_index(base.Handle(command.object))]+=1
    }
    tick:=u32(0)
    for _ in 0..<10 {scene_tick(s,&tick,visit,&seen)}
    seen={}
    for _ in 0..<30 {
        // Each tick one third of them is due: the reads are spread instead of all landing on one tick.
        due:=0
        for object in objects[:6] {due+=int(object_poll_due(s.server,object,tick+1))}
        testing.expect_value(t,due,2)
        for &transform in transforms[:6] {transform.position.x+=1}
        scene_tick(s,&tick,visit,&seen)
    }
    for object in objects[:6] {
        testing.expect_value(t,seen.updates[base.handle_index(base.Handle(object))],10)
        testing.expect_value(t,object_poll_interval(s.server,object),3)
    }
    // A mark does not wait for the turn.
    transforms[6].position.x=7
    object_mark_dirty(s.server,marked)
    scene_tick(s,&tick,visit,&seen)
    scene_tick(s,&tick,visit,&seen)
    testing.expect_value(t,seen.updates[base.handle_index(base.Handle(marked))],1)
    // Back to every tick.
    testing.expect_value(t,object_set_poll_interval(s.server,objects[0],0),Error.None)
    testing.expect_value(t,object_poll_interval(s.server,objects[0]),1)
    seen={}
    for _ in 0..<6 {
        transforms[0].position.x+=1
        scene_tick(s,&tick,visit,&seen)
    }
    testing.expect_value(t,seen.updates[base.handle_index(base.Handle(objects[0]))],6)
    testing.expect_value(t,object_set_poll_interval(s.server,objects[0],-1),Error.Invalid)
    _,error:=object_create(s.server,{type=s.tp.prop,poll_interval=-2})
    testing.expect_value(t,error,Error.Invalid)
}

// A held connection sees nothing, whatever the filter, until it is let go;
// held again, what it saw leaves it.
@(test)
a_held_connection_sees_no_object_until_it_is_let_go :: proc(t:^testing.T) {
    s:=new(Scene);defer free(s)
    scene_init(s,0,{max_objects=8,filter_interval=2});defer scene_destroy(s)
    s.server.desc.hold=true
    scene_join(s);scene_join(s)
    transform:=Test_Transform{rotation=quaternion(w=1,x=0,y=0,z=0)}
    object,_:=object_create(s.server,{type=s.tp.prop,sources={0=&transform},filter=.Always})
    has :: proc(s:^Scene,client:int,object:Object) -> bool {return object_valid(s.clients[client],object)}
    run :: proc(s:^Scene,tick:^u32) {for _ in 0..<12 {scene_tick(s,tick)}}
    tick:=u32(0)
    run(s,&tick)
    testing.expect(t,!has(s,0,object) && !has(s,1,object),"a connection that arrives is held")
    testing.expect_value(t,connection_hold(s.server,s.on_server[0],false),Error.None)
    run(s,&tick)
    testing.expect(t,has(s,0,object) && !has(s,1,object))
    connection_hold(s.server,s.on_server[0],true)
    run(s,&tick)
    testing.expect(t,!has(s,0,object),"held again, what it saw leaves it")
    testing.expect_value(t,connection_hold(s.clients[0],s.on_client[0],false),Error.Invalid)
}

// An object of a group reaches a connection only while that connection has
// the group, whatever its filter, and so do its children; a connection that
// loses the group, or all of them, loses what it saw of it.
@(test)
a_connection_sees_the_objects_of_a_group_only_while_it_has_it :: proc(t:^testing.T) {
    s:=new(Scene);defer free(s)
    scene_init(s,2,{max_objects=8,filter_interval=2,groups=4});defer scene_destroy(s)
    transform:=Test_Transform{rotation=quaternion(w=1,x=0,y=0,z=0)}
    grouped,_:=object_create(s.server,{type=s.tp.prop,sources={0=&transform},filter=.Always,groups={3,0,0,0}})
    child,_:=object_create(s.server,{type=s.tp.prop,sources={0=&transform},parent=grouped})
    free_one,_:=object_create(s.server,{type=s.tp.prop,sources={0=&transform},filter=.Always})
    has :: proc(s:^Scene,client:int,object:Object) -> bool {return object_valid(s.clients[client],object)}
    run :: proc(s:^Scene,tick:^u32) {for _ in 0..<12 {scene_tick(s,tick)}}
    tick:=u32(0)
    run(s,&tick)
    testing.expect(t,!has(s,0,grouped) && !has(s,0,child) && !has(s,1,grouped),"a connection that arrives has no group")
    testing.expect(t,has(s,0,free_one) && has(s,1,free_one))
    testing.expect_value(t,connection_set_group(s.server,s.on_server[0],3,true),Error.None)
    run(s,&tick)
    testing.expect(t,has(s,0,grouped) && has(s,0,child) && !has(s,1,grouped) && !has(s,1,child))
    connection_set_group(s.server,s.on_server[0],3,false)
    run(s,&tick)
    testing.expect(t,!has(s,0,grouped) && !has(s,0,child),"what it lost the group of leaves it")
    connection_set_group(s.server,s.on_server[1],3,true)
    connection_set_group(s.server,s.on_server[1],2,true)
    run(s,&tick)
    testing.expect(t,has(s,1,grouped) && has(s,1,child))
    testing.expect_value(t,connection_clear_groups(s.server,s.on_server[1]),Error.None)
    run(s,&tick)
    testing.expect(t,!has(s,1,grouped) && has(s,1,free_one))
    // Out of its group, it is seen as its filter says.
    testing.expect_value(t,object_set_groups(s.server,grouped,{}),Error.None)
    run(s,&tick)
    testing.expect(t,has(s,0,grouped) && has(s,1,grouped) && has(s,1,child))
    testing.expect_value(t,object_set_groups(s.server,grouped,{0,5,0,0}),Error.Invalid)
    testing.expect_value(t,connection_set_group(s.server,s.on_server[0],0,true),Error.Invalid)
    testing.expect_value(t,connection_set_group(s.server,s.on_server[0],5,true),Error.Invalid)
    testing.expect_value(t,connection_set_group(s.clients[0],s.on_client[0],1,true),Error.Invalid)
    _,error:=object_create(s.server,{type=s.tp.prop,sources={0=&transform},groups={5,0,0,0}})
    testing.expect_value(t,error,Error.Invalid)
}

// An object of several groups (what is in sections that overlap) reaches a
// connection that has any of them, once: a single creation and a single
// update for each change, however many of its groups the connection has; it
// leaves only when the connection has none of them.
@(test)
an_object_of_several_groups_reaches_a_connection_that_has_any_of_them_once :: proc(t:^testing.T) {
    s:=new(Scene);defer free(s)
    scene_init(s,3,{max_objects=8,filter_interval=2,groups=4});defer scene_destroy(s)
    transform:=Test_Transform{rotation=quaternion(w=1,x=0,y=0,z=0)}
    object,_:=object_create(s.server,{type=s.tp.prop,sources={0=&transform},filter=.Always,groups={2,3,0,0}})
    has :: proc(s:^Scene,client:int,object:Object) -> bool {return object_valid(s.clients[client],object)}
    run :: proc(s:^Scene,tick:^u32) {for _ in 0..<12 {scene_tick(s,tick)}}
    tick:=u32(0)
    connection_set_group(s.server,s.on_server[0],2,true)
    connection_set_group(s.server,s.on_server[1],2,true)
    connection_set_group(s.server,s.on_server[1],3,true)
    connection_set_group(s.server,s.on_server[2],1,true)
    run(s,&tick)
    testing.expect(t,has(s,0,object) && has(s,1,object) && !has(s,2,object),"it reaches who has any of its groups, and nobody else")
    stats:=&s.server.back.repl.type_stats[s.tp.prop]
    testing.expect_value(t,stats.creates,2)
    transform.position={1,0,0}
    object_mark_dirty(s.server,object)
    run(s,&tick)
    testing.expect_value(t,stats.updates,2)
    connection_set_group(s.server,s.on_server[1],2,false)
    run(s,&tick)
    testing.expect(t,has(s,1,object),"with one of its groups left, it stays")
    testing.expect_value(t,stats.destroys,0)
    connection_set_group(s.server,s.on_server[1],3,false)
    run(s,&tick)
    testing.expect(t,!has(s,1,object) && has(s,0,object),"with none, it leaves")
    testing.expect_value(t,object_set_groups(s.server,object,{0,0,3,1}),Error.None)
    run(s,&tick)
    testing.expect(t,!has(s,0,object) && has(s,2,object),"its groups change what reaches whom")
}

// A held connection hears only the events registered Held: what a session
// says while the world is not theirs yet; the rest, once it is let go.
@(test)
a_held_connection_hears_only_the_events_registered_held :: proc(t:^testing.T) {
    s:=new(Scene);defer free(s)
    scene_init(s,0,{max_objects=8});defer scene_destroy(s)
    s.server.desc.hold=true
    scene_join(s);scene_join(s)
    Heard :: struct {hits,notices:[2]int,s:^Scene}
    heard:Heard
    heard.s=s
    visit :: proc(client:int,command:^Command,user:rawptr) {
        heard:=(^Heard)(user)
        if command.kind!=.Event {return}
        if command.event==heard.s.tp.hit {heard.hits[client]+=1}
        if command.event==heard.s.tp.notice {heard.notices[client]+=1}
    }
    hit:Test_Hit
    tick:=u32(0)
    testing.expect_value(t,connection_hold(s.server,s.on_server[0],false),Error.None)
    for _ in 0..<4 {scene_tick(s,&tick,visit,&heard)}
    event_send(s.server,s.tp.hit,0,&hit)
    event_send(s.server,s.tp.notice,0,&hit)
    event_send(s.server,s.tp.hit,0,&hit,s.on_server[1])
    for _ in 0..<8 {scene_tick(s,&tick,visit,&heard)}
    testing.expect_value(t,heard.hits,[2]int{1,0})
    testing.expect_value(t,heard.notices,[2]int{1,1})
    connection_hold(s.server,s.on_server[1],false)
    for _ in 0..<4 {scene_tick(s,&tick,visit,&heard)}
    event_send(s.server,s.tp.hit,0,&hit)
    for _ in 0..<8 {scene_tick(s,&tick,visit,&heard)}
    testing.expect_value(t,heard.hits,[2]int{2,1})
}

@(test)
middle_scope_gates_apply_before_grandchildren_can_queue_creates :: proc(t:^testing.T) {
    s:=new(Scene);defer free(s)
    scene_init(s,1,{max_objects=8,filter_interval=5,max_updates=1});defer scene_destroy(s)
    root,_:=object_create(s.server,{type=s.tp.prop})
    mid,_:=object_create(s.server,{type=s.tp.prop,parent=root,visibility=1,groups={2,0,0,0}})
    leaf,_:=object_create(s.server,{type=s.tp.prop,parent=mid,priority=100})
    tick:=u32(0)
    pr:=&s.server.back.peers[0].repl
    o:=int(base.handle_index(base.Handle(leaf)))
    for mask in ([4]u32{0,1,1,0}) {
        connection_set_visibility(s.server,s.on_server[0],mask)
        allowed:=tick>=12
        connection_set_group(s.server,s.on_server[0],2,allowed)
        for _ in 0..<6 {scene_tick(s,&tick)}
        visible:=allowed && mask!=0
        testing.expect_value(t,object_valid(s.clients[0],leaf),visible)
        testing.expect_value(t,object_valid(s.clients[0],mid),visible)
        testing.expect(t,object_valid(s.clients[0],root))
        testing.expect_value(t,bitset_test(pr.scope,o),visible)
        testing.expect(t,!bitset_test(pr.work,o))
    }
}

@(test)
new_objects_enter_scope_between_grid_queries_without_aging_unrelated_objects :: proc(t:^testing.T) {
    s:=new(Scene);defer free(s)
    scene_init(s,1,{max_objects=32,cell_size=4,filter_interval=100,hysteresis=2});defer scene_destroy(s)
    connection_set_view(s.server,s.on_server[0],{},1)
    low,_:=object_create(s.server,{type=s.tp.prop,filter=.Spatial})
    high,_:=object_create(s.server,{type=s.tp.prop,filter=.Spatial,position={0,32,0}})
    tick:=u32(99)
    scene_tick(s,&tick)
    r:=&s.server.back.repl
    pr:=&s.server.back.peers[0].repl
    testing.expect(t,r.grid.count==2 && r.grid_cell[0]!=r.grid_cell[1])
    testing.expect(t,bitset_test(pr.scope,0) && !bitset_test(pr.scope,1))
    connection_set_view(s.server,s.on_server[0],{0,32,0},1)
    fresh,_:=object_create(s.server,{type=s.tp.prop,filter=.Spatial,position={0,32,0}})
    for _ in 0..<4 {scene_tick(s,&tick)}
    testing.expect(t,object_valid(s.clients[0],fresh) && object_valid(s.clients[0],low))
    testing.expect(t,!object_valid(s.clients[0],high) && pr.away[0]==0)
}

@(test)
deep_families_follow_the_root_and_motion_only_ages_on_filter_ticks :: proc(t:^testing.T) {
    s:=new(Scene);defer free(s)
    scene_init(s,1,{max_objects=32,filter_interval=20,hysteresis=2})
    defer scene_destroy(s)
    connection_set_view(s.server,s.on_server[0],{},1)
    root,_:=object_create(s.server,{type=s.tp.prop,filter=.Spatial})
    leaf:=root
    for _ in 0..<14 {leaf,_=object_create(s.server,{type=s.tp.prop,parent=leaf})}
    tick:=u32(19)
    for _ in 0..<8 {scene_tick(s,&tick)}
    for tick<45 {
        object_set_position(s.server,root,{f32(tick),0,0})
        scene_tick(s,&tick)
    }
    testing.expect(t,object_valid(s.clients[0],leaf) && s.server.back.peers[0].repl.away[0]==1)
    for tick<65 {scene_tick(s,&tick)}
    testing.expect(t,!object_valid(s.clients[0],leaf))
}

// Each spatial object is once where its radius says, linked both ways, and the
// maximum radius of a tier is of those in its cells alone, so it never passes
// one of them.
@(private="file")
grid_consistent :: proc(t:^testing.T,h:^Host,loc:=#caller_location) -> bool {
    r:=&h.back.repl
    cell:=h.desc.replication.cell_size
    widest:[2]f32
    larges:=0
    for o in 0..<r.high {
        place:=Grid_Place.None
        if r.live[o]==1 && r.filter[o]==.Spatial {place=r.radius[o]<=cell?.Cell:r.radius[o]<=8*cell?.Coarse:.Large}
        if !testing.expectf(t,r.grid_place[o]==place,"object %v of radius %v is in %v, not in %v",o,r.radius[o],r.grid_place[o],place,loc=loc) {return false}
        if place==.None {continue}
        head:=r.grid_large
        if place!=.Large {
            tier:=place==.Coarse?1:0
            widest[tier]=max(widest[tier],r.radius[o])
            head,_=base.hash_map_get(&r.grid,grid_position_key(r.position[o],place,cell))
        } else {
            larges+=1
        }
        found,before:=0,i32(-1)
        for at,steps:=head,0;at>=0 && steps<=r.high;at,steps=r.grid_next[at],steps+1 {
            found+=int(at==i32(o))
            if !testing.expectf(t,r.grid_prev[at]==before,"object %v follows %v, not %v",at,before,r.grid_prev[at],loc=loc) {return false}
            before=at
        }
        if !testing.expectf(t,found==1,"object %v is %v times in the list of its %v",o,found,place,loc=loc) {return false}
    }
    listed:=0
    for at:=r.grid_large;at>=0 && listed<=r.high;at=r.grid_next[at] {listed+=1}
    return testing.expect_value(t,listed,larges,loc=loc) && testing.expect_value(t,r.max_radius,widest,loc=loc) && testing.expect(t,r.max_radius[0]<=cell && r.max_radius[1]<=8*cell,loc=loc)
}

// The connection looks from the origin as far as 10 m, over cells of 8 m where the widest small object has 2 m.
@(test)
an_object_of_any_tier_scopes_like_a_small_one_without_widening_the_cells_of_the_rest :: proc(t:^testing.T) {
    s:=new(Scene);defer free(s)
    scene_init(s,1,{max_objects=32,cell_size=8,filter_interval=1,hysteresis=1,leave_margin=-1});defer scene_destroy(s)
    connection_set_view(s.server,s.on_server[0],{},10)
    // Only the first of the small ones is within reach.
    smalls:[8]Object
    for &small,i in smalls {small,_=object_create(s.server,{type=s.tp.prop,filter=.Spatial,position={11+f32(i)*20,0,0},radius=2})}
    chain,_:=object_create(s.server,{type=s.tp.prop,filter=.Spatial,position={500,0,0},radius=200})
    child,_:=object_create(s.server,{type=s.tp.prop,parent=chain})
    other,_:=object_create(s.server,{type=s.tp.prop,filter=.Spatial,position={-900,0,0},radius=300})
    Case :: struct {name:string,x,radius:f32,filter:Filter,visibility:u32,inside:bool,place:Grid_Place,widest:[2]f32}
    cases:=[]Case{
        {"far",500,200,.Spatial,0,false,.Large,{2,0}},
        {"its edge enters",209,200,.Spatial,0,true,.Large,{2,0}},
        {"its edge leaves",211,200,.Spatial,0,false,.Large,{2,0}},
        {"it grows in reach",211,202,.Spatial,0,true,.Large,{2,0}},
        {"it shrinks into a cell, out",211,4,.Spatial,0,false,.Cell,{4,0}},
        {"small, it moves in",13,4,.Spatial,0,true,.Cell,{4,0}},
        {"small, it moves out",15,4,.Spatial,0,false,.Cell,{4,0}},
        {"as wide as a cell",17,8,.Spatial,0,true,.Cell,{8,0}},
        {"just wider than a cell",18.25,8.5,.Spatial,0,true,.Coarse,{2,8.5}},
        {"coarse, it moves out in its cell",19,8.5,.Spatial,0,false,.Coarse,{2,8.5}},
        {"coarse, it grows in reach",19,10,.Spatial,0,true,.Coarse,{2,10}},
        {"coarse, it shrinks out of reach",19,8.5,.Spatial,0,false,.Coarse,{2,8.5}},
        {"coarse, it moves out by cells",300,40,.Spatial,0,false,.Coarse,{2,40}},
        {"coarse, it moves in from another cell",-49,40,.Spatial,0,true,.Coarse,{2,40}},
        {"as wide as a coarse cell",73,64,.Spatial,0,true,.Coarse,{2,64}},
        {"just wider than a coarse cell",74,64.5,.Spatial,0,true,.Large,{2,0}},
        {"coarse from large",74,63,.Spatial,0,false,.Coarse,{2,63}},
        {"small from coarse",12,3,.Spatial,0,true,.Cell,{3,0}},
        {"coarse in the cell at the origin",12,9,.Spatial,0,true,.Coarse,{2,9}},
        {"coarse, of a bit the connection lacks",12,9,.Spatial,1,false,.Coarse,{2,9}},
        {"always from coarse",12,9,.Always,0,true,.None,{2,0}},
        {"coarse from always",12,9,.Spatial,0,true,.Coarse,{2,9}},
        {"back in the same cell",18.25,1,.Spatial,0,false,.Cell,{2,0}},
        {"large and moved at once",-150,200,.Spatial,0,true,.Large,{2,0}},
        {"in reach, of a bit the connection lacks",-150,200,.Spatial,1,false,.Large,{2,0}},
        {"always",-5000,200,.Always,0,true,.None,{2,0}},
        {"spatial again",-5000,200,.Spatial,0,false,.Large,{2,0}},
        {"none",0,200,.None,0,false,.None,{2,0}},
        {"large from none",0,200,.Spatial,0,true,.Large,{2,0}},
        {"always at the view",0,200,.Always,0,true,.None,{2,0}},
        {"small from always",0,1,.Spatial,0,true,.Cell,{2,0}},
        {"the largest radius",1e30,max(f32),.Spatial,0,true,.Large,{2,0}},
        {"no radius that far",1e30,0,.Spatial,0,false,.Cell,{2,0}},
        {"no radius",10,0,.Spatial,0,true,.Cell,{2,0}},
        {"coarse until it is moved",30,24,.Spatial,0,true,.Coarse,{2,24}},
    }
    r:=&s.server.back.repl
    pr:=&s.server.back.peers[0].repl
    index :: proc(object:Object) -> int {return int(base.handle_index(base.Handle(object)))}
    tick:=u32(0)
    before:=cases[0]
    for c in cases {
        // Only what differs is set, so that each change has to move the object by itself.
        if c.x!=before.x {testing.expect_value(t,object_set_position(s.server,chain,{c.x,0,0}),Error.None)}
        if c.radius!=before.radius {testing.expect_value(t,object_set_radius(s.server,chain,c.radius),Error.None)}
        if c.filter!=before.filter {testing.expect_value(t,object_set_filter(s.server,chain,c.filter),Error.None)}
        if c.visibility!=before.visibility {testing.expect_value(t,object_set_visibility(s.server,chain,c.visibility),Error.None)}
        before=c
        for _ in 0..<2 {scene_tick(s,&tick)}
        testing.expectf(t,bitset_test(pr.scope,index(chain))==c.inside && bitset_test(pr.scope,index(child))==c.inside,"%s: in scope %v and its child %v, wanted %v",c.name,bitset_test(pr.scope,index(chain)),bitset_test(pr.scope,index(child)),c.inside)
        testing.expectf(t,r.grid_place[index(chain)]==c.place,"%s: in %v, wanted %v",c.name,r.grid_place[index(chain)],c.place)
        testing.expectf(t,r.max_radius==c.widest,"%s: queries look %v m beyond a view, wanted %v",c.name,r.max_radius,c.widest)
        for small,i in smalls {testing.expectf(t,bitset_test(pr.scope,index(small))==(i==0),"%s: small object %v in scope %v",c.name,i,i!=0)}
        testing.expectf(t,!bitset_test(pr.scope,index(other)),"%s: the other large object is out of reach",c.name)
        if !grid_consistent(t,s.server) {return}
    }
    // Moving a coarse object inside its cell or a large one anywhere touches no cell.
    updates:=r.grid_updates
    for i in 0..<20 {object_set_position(s.server,chain,{10+f32(i),0,0});scene_tick(s,&tick)}
    testing.expect_value(t,r.grid_updates,updates)
    object_set_radius(s.server,chain,200)
    scene_tick(s,&tick)
    testing.expect_value(t,r.grid_updates,updates+1)
    updates=r.grid_updates
    for i in 0..<20 {object_set_position(s.server,chain,{209-f32(i)*8,0,0});scene_tick(s,&tick)}
    testing.expect_value(t,r.grid_updates,updates)
    for _ in 0..<20 {scene_tick(s,&tick)}
    testing.expect(t,object_valid(s.clients[0],chain) && object_valid(s.clients[0],child))
    // Refused, a radius changes nothing.
    for radius in ([]f32{-1,math.nan_f32(),math.inf_f32(1),math.inf_f32(-1)}) {
        testing.expect_value(t,object_set_radius(s.server,chain,radius),Error.Invalid)
        _,error:=object_create(s.server,{type=s.tp.prop,filter=.Spatial,radius=radius})
        testing.expect_value(t,error,Error.Invalid)
    }
    scene_tick(s,&tick)
    testing.expect_value(t,r.radius[index(chain)],f32(200))
    object_destroy(s.server,child)
    object_destroy(s.server,chain)
    for _ in 0..<20 {scene_tick(s,&tick)}
    testing.expect(t,!bitset_test(pr.scope,index(chain)) && !object_valid(s.clients[0],chain))
    testing.expect_value(t,r.grid_large,i32(index(other)))
    object_destroy(s.server,other)
    for _ in 0..<20 {scene_tick(s,&tick)}
    testing.expect_value(t,r.grid_large,i32(-1))
    grid_consistent(t,s.server)
}

// Objects that roam, change size, filter and life on their own leave the lists
// whole and each view with what a test of every object gives it, without
// allocating, and nothing stays allocated after them.
@(test)
roaming_objects_of_any_size_keep_the_grid_whole_and_its_memory_still :: proc(t:^testing.T) {
    track:mem.Tracking_Allocator
    mem.tracking_allocator_init(&track,context.allocator)
    defer mem.tracking_allocator_destroy(&track)
    {
        context.allocator=mem.tracking_allocator(&track)
        s:=new(Scene);defer free(s)
        scene_init(s,2,{max_objects=64,cell_size=8,filter_interval=1,hysteresis=1,leave_margin=-1});defer scene_destroy(s)
        // The first is short enough to look the cells of both tiers up, the second goes over the objects.
        connection_set_view(s.server,s.on_server[0],{200,0,200},4)
        connection_set_view(s.server,s.on_server[1],{0,0,0},60)
        // Below, at and just past a cell of each tier, a chain of conveyors and the largest there is.
        RADII :: [?]f32{0,1,8,8.001,40,64,64.01,200,max(f32)}
        radii:=RADII
        state:=u64(31)
        place :: proc(state:^u64) -> [3]f32 {return {f32(rng_unit(state))*800-400,0,f32(rng_unit(state))*800-400}}
        objects:[40]Object
        r:=&s.server.back.repl
        tick:=u32(0)
        seen:=0
        places:[Grid_Place]int
        allocations:=i64(0)
        for step in 0..<400 {
            for &object in objects {
                pick:=rng_unit(&state)
                radius:=radii[int(rng_unit(&state)*len(radii))%len(radii)]
                switch {
                case object==0:
                    object,_=object_create(s.server,{type=s.tp.prop,filter=.Spatial,position=place(&state),radius=radius})
                case pick<0.02:
                    object_destroy(s.server,object)
                    object=0
                case pick<0.1:
                    object_set_radius(s.server,object,radius)
                case pick<0.14:
                    object_set_filter(s.server,object,rng_unit(&state)<0.7?.Spatial:.Always)
                case pick<0.5:
                    object_set_position(s.server,object,place(&state))
                }
            }
            scene_tick(s,&tick)
            if !grid_consistent(t,s.server) {return}
            for o in 0..<r.high {
                if r.live[o]!=1 || r.filter[o]!=.Spatial {continue}
                places[r.grid_place[o]]+=1
                for &p,i in s.server.back.peers[:2] {
                    inside:=view_reaches(r,&p.repl,o)
                    seen+=int(inside)
                    if !testing.expectf(t,bitset_test(p.repl.scope,o)==inside,"step %v: object %v of radius %v is in the scope of %v: %v, its view reaches it: %v",step,o,r.radius[o],i,!inside,inside) {return}
                }
            }
            // What grows by use has grown by then.
            if step==200 {allocations=track.total_allocation_count}
        }
        testing.expect(t,seen>0 && places[.Cell]>0 && places[.Coarse]>0 && places[.Large]>0)
        testing.expect_value(t,track.total_allocation_count,allocations)
    }
    testing.expect_value(t,len(track.allocation_map),0)
    testing.expect_value(t,len(track.bad_free_array),0)
}
