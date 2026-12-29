package anim

import "core:mem"

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import erender "mirai:engine/render"
import "mirai:engine/save"
import "mirai:engine/scene"
import "mirai:engine/volume"
import "mirai:host"
import "mirai:std/base"
import lib "mirai:std/anim"
import "mirai:std/serial"
import mm "mirai:std/math"

// Two actions of the walk: attack, in the sections windup and recover, and interrupt. The spans
// of the walk (action_test_spans) place its sections and its window contact.
@(private)
action_test_profile :: proc() -> Action_Profile {
    profile:Action_Profile
    profile.actions=make([]Action_Definition,2);profile.sections=make([]Action_Section,2)
    for &value in profile.actions {value=ACTION_DEFINITION_DEFAULT;value.fade_in,value.fade_out=0,.2;base.text_set(value.clip[:],"walk")}
    base.text_set(profile.actions[0].name[:],"attack");base.text_set(profile.actions[1].name[:],"interrupt");profile.actions[1].priority=1
    profile.sections[0]={action=0,next=1};base.text_set(profile.sections[0].name[:],"windup")
    profile.sections[1]={action=0,next=-1};base.text_set(profile.sections[1].name[:],"recover")
    return profile
}
// The spans of the walk of layer_fixture: windup 0 to .25, contact .1 to .2 and recover 1 to 1.5,
// with markers windup at .1 and recover at 1.1.
@(private)
action_test_spans :: proc(content:^host.Content_Animation) {
    content.lib.markers=make([]lib.Marker,5);content.lib.marker_count=5
    content.lib.markers[0],content.lib.markers[1],content.lib.markers[2]={time=0,id=0,duration=.25},{time=.1,id=0},{time=.1,id=1,duration=.1}
    content.lib.markers[3],content.lib.markers[4]={time=1,id=2,duration=.5},{time=1.1,id=2}
    content.lib.clips[0].marker_count=5;content.lib.clips[3].marker_count=5
    content.markers=make([]host.Content_Marker,3);content.markers[0].name,content.markers[1].name,content.markers[2].name=base.name_hash("windup"),base.name_hash("contact"),base.name_hash("recover")
}
@(private)
action_test_spans_free :: proc(content:^host.Content_Animation) {delete(content.markers);content.markers=nil}
// The .character {3,4} of the actions of profile over the clips {1,2} of layer_fixture.
@(private)
action_test_set :: proc(profile:Action_Profile) -> Character_Set {return {info={animation={1,2}},match={info=MATCH_INFO_DEFAULT},actions=profile,motion={warp=POSE_WARP_PROFILE_DEFAULT}}}

// A tick of the actions and the layers of state over content, as animation_tick runs them, over a
// base whose root motion is base: stack_root blends the layers over it.
@(private="file")
stack_step :: proc(actions:^Action_Runtime,state:^Playing,description:Animation,content:^host.Content_Animation,playback:^Playback,events:^Animation_Events,dt:f32,problems:^core.Problems=nil,base:=ROOT_DELTA_DEFAULT) {
    stack_asks(actions,state,description,content)
    actions_sample(actions,state,description,dt,problems,content,playback,events,1)
    suppression_advance(state.stack,description.weight,dt if description.playing else 0)
    layers_advance(playback,state,content,description,events,dt,problems)
    actions_layer_finish(actions,state)
    state.motion,state.body_motion=base,{}
}

@(private)
action_test_add_state :: proc(runtime:^Action_Runtime,value:Action_State) {
    append(&runtime.states,value)
    index:=core.entity_index(value.entity);resize(&runtime.rows,index+1);runtime.rows[index]=i32(len(runtime.states))
}
// A plan of the runtime as actions_prepare leaves one: its slots and layers resolved.
@(private)
action_test_plan :: proc(runtime:^Action_Runtime,plan:Action_Plan) {
    append(&runtime.plans,plan);action_plan_bind(&runtime.plans[len(runtime.plans)-1],action_test_set(plan.profile))
}
// A second layer for the action that does not take the whole body.
@(private)
action_test_layered :: proc(profile:^Action_Profile,action:int) {
    profile.layers=make([]Stack_Layer,1);profile.layers[0]=STACK_LAYER_DEFAULT
    base.text_set(profile.layers[0].name[:],"second");base.text_set(profile.actions[action].layer[:],"second")
}
// actions_prepare over the events of a tick of its own, as animation_tick clears them.
@(private="file")
prepare :: proc(actions:^Action_Runtime,requests:^Animation_Requests,cache:^Character_Assets,descriptions:^core.Table(Animation),playback:^Playback,events:^Animation_Events,app:^host.App,problems:^core.Problems,remotes:^core.Table(core.Remote,.Read)={},played:^core.Table(Animation_Played)=nil,tick:u64=1,playing:=true) -> bool {
    clear(&events.items)
    unheard:core.Table(Animation_Played);defer core.table_destroy(&unheard)
    local:core.Table(core.Remote);defer core.table_destroy(&local)
    return actions_prepare(actions,requests,cache,core.read(descriptions),playback,events,app,remotes if remotes!=nil else core.read(&local),played if played!=nil else &unheard,{tick=tick,dt=.1,playing=playing},problems)
}
// How many events of a kind the tick left.
@(private)
count :: proc(events:^Animation_Events,kind:Animation_Event_Kind) -> (n:int) {
    for event in events.items {if event.kind==kind {n+=1}}
    return
}

@(test)
action_sets_roundtrip_and_reject_invalid_layers_section_links_and_root_policies :: proc(t:^testing.T) {
    profile:=action_test_profile();defer action_profile_free(&profile)
    for &action in profile.actions {action.clock=.World}
    profile.actions[0].keep_layers={.Aim,.Look}
    profile.layers=make([]Stack_Layer,2)
    profile.layers[0]=test_stack_layer("wave",over="arm",weight=.5,fade=.2,mesh_space=true,name="Arm")
    profile.layers[1]=STACK_LAYER_DEFAULT;base.text_set(profile.layers[1].name[:],"Aim");profile.layers[1].mode=.Additive
    base.text_set(profile.actions[1].layer[:],"Arm");profile.actions[1].entry,profile.actions[1].exit=.Match_Phase,.5;base.text_set(profile.actions[1].exit_marker[:],"release")
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    roundtrip :: proc(t:^testing.T,types:^asset.Types,profile:Action_Profile) -> (view:Action_Profile,file:asset.Asset,ok:bool) {
        doc:asset.Document;defer asset.document_destroy(&doc)
        if !testing.expect_value(t,character_document(&doc,types,{3,4},action_test_set(profile)),asset.Error.None) {return}
        bytes,written:=asset.document_bytes(&doc,context.temp_allocator);testing.expect_value(t,written,asset.Error.None)
        if !testing.expect_value(t,asset.asset_open(&file,bytes,context.temp_allocator),asset.Error.None) {return}
        set,error:=character_view(&file,types)
        return set.actions,file,testing.expect_value(t,error,asset.Error.None)
    }
    view,file,read:=roundtrip(t,&types,profile);defer asset.asset_close(&file)
    if !read {return}
    testing.expect_value(t,view.sections[1],profile.sections[1])
    testing.expect(t,view.actions[0]==profile.actions[0] && view.actions[1]==profile.actions[1] && view.layers[0]==profile.layers[0] && view.layers[1]==profile.layers[1])
    // What a table of cases breaks, each put back: the set is refused with it and taken without.
    Break :: proc(profile:^Action_Profile)
    breaks:=[?]struct {what:string,apply,undo:Break}{
        {"unknown layers to keep",
         proc(p:^Action_Profile) {p.actions[0].keep_layers=transmute(Layer_Suppression)u8(128)},
         proc(p:^Action_Profile) {p.actions[0].keep_layers={}}},
        {"what an action does not hide",
         proc(p:^Action_Profile) {p.actions[0].keep_layers={.IK}},
         proc(p:^Action_Profile) {p.actions[0].keep_layers={}}},
        {"layers to keep in an action of a layer",
         proc(p:^Action_Profile) {p.actions[1].keep_layers={.Look}},
         proc(p:^Action_Profile) {p.actions[1].keep_layers={}}},
        {"a mask the set does not have",proc(p:^Action_Profile) {base.text_set(p.actions[1].mask[:],"Grip")},proc(p:^Action_Profile) {p.actions[1].mask={}}},
        {"a section that goes on to none",proc(p:^Action_Profile) {p.sections[0].next=99},proc(p:^Action_Profile) {p.sections[0].next=1}},
        {"a section that goes on to one of another action",proc(p:^Action_Profile) {p.sections[1].action=1},proc(p:^Action_Profile) {p.sections[1].action=0}},
        {"an action in a layer the set does not have",proc(p:^Action_Profile) {base.text_set(p.actions[0].layer[:],"Leg")},proc(p:^Action_Profile) {p.actions[0].layer={}}},
        {"root motion in a layer over a branch",proc(p:^Action_Profile) {p.actions[1].root_motion=.Extract},proc(p:^Action_Profile) {p.actions[1].root_motion=.None}},
        {"root motion in a layer that adds",proc(p:^Action_Profile) {base.text_set(p.actions[0].layer[:],"Aim");p.actions[0].root_motion=.Extract},proc(p:^Action_Profile) {p.actions[0].layer={};p.actions[0].root_motion=.None}},
        {"an exit of no share of the clip",proc(p:^Action_Profile) {p.actions[0].exit=0},proc(p:^Action_Profile) {p.actions[0].exit=1}},
        {"an exit past the clip",proc(p:^Action_Profile) {p.actions[0].exit=1.5},proc(p:^Action_Profile) {p.actions[0].exit=1}},
        {"two layers of one name",proc(p:^Action_Profile) {p.layers[1].name=p.layers[0].name},proc(p:^Action_Profile) {base.text_set(p.layers[1].name[:],"Aim")}},
        {"a layer with a clip and a space",proc(p:^Action_Profile) {base.text_set(p.layers[0].space[:],"aim")},proc(p:^Action_Profile) {p.layers[0].space={}}},
        {"a layer that keeps the phase of the base with no clip",proc(p:^Action_Profile) {p.layers[1].sync=true},proc(p:^Action_Profile) {p.layers[1].sync=false}},
        {"a layer weight past 1",proc(p:^Action_Profile) {p.layers[0].weight=2},proc(p:^Action_Profile) {p.layers[0].weight=.5}},
        {"a layer weight that is not a number",proc(p:^Action_Profile) {zero:f32;p.layers[0].weight=zero/zero},proc(p:^Action_Profile) {p.layers[0].weight=.5}},
        {"a body that moves without root motion",proc(p:^Action_Profile) {p.actions[0].body_move=.Override},proc(p:^Action_Profile) {p.actions[0].body_move=.None}},
        {"ghosting without a body move",proc(p:^Action_Profile) {p.actions[0].no_collide=true},proc(p:^Action_Profile) {p.actions[0].no_collide=false}},
        {"a vertical without a body move",proc(p:^Action_Profile) {p.actions[0].body_vertical=true},proc(p:^Action_Profile) {p.actions[0].body_vertical=false}},
    }
    for value in breaks {
        value.apply(&profile);testing.expectf(t,!action_profile_check(profile),"%s is refused",value.what)
        value.undo(&profile);testing.expectf(t,action_profile_check(profile),"without %s the set is taken",value.what)
    }
    // An action that takes the whole body moves its body by its root motion, vertical too.
    profile.actions[0].root_motion,profile.actions[0].body_move,profile.actions[0].body_vertical=.In_Place,.Override,true
    testing.expect(t,action_profile_check(profile))
    moved,moving,again:=roundtrip(t,&types,profile);defer asset.asset_close(&moving)
    testing.expect(t,again && moved.actions[0]==profile.actions[0])
}

@(private)
@(test_world)
Actions_World :: struct {
    using world:Test_World,
    descriptions:core.Table(Animation),
    transforms:core.Table(core.Transform),
    played:core.Table(Animation_Played),
    remotes:core.Table(core.Remote),
    shown:core.Table(core.Pose_Target),
    parents:core.Table(core.Parent),
    requests:Animation_Requests,
    events:Animation_Events,
    playback:Playback,
    actions:Action_Runtime,
}

@(private)
Action_Test :: struct {
    using w:Actions_World,
    entity:core.Entity,
    description:Animation,
    state:Playing,
    content:host.Content_Animation,
    cache:Character_Assets,
    app:host.App,
}

@(private)
action_test_init :: proc(t:^testing.T,f:^Action_Test,profile:Action_Profile,loop:=true) -> bool {
    if !test_world_init(t,&f.w) {return false}
    f.entity=core.create(&f.entities)
    f.description=ANIMATION_DEFAULT
    f.description.asset,f.description.loop={3,4},loop
    core.add(&f.descriptions,f.entity,f.description)
    test_world_settle(&f.w)
    f.state=layer_fixture(t,&f.content)
    f.state.entity,f.state.asset=f.entity,f.content.id
    action_test_spans(&f.content)
    test_character_seed(&f.cache,f.description.asset,action_test_set(profile))
    f.app={assets=new(host.Assets),allocator=context.allocator}
    test_character_register(f.app.assets,f.description.asset)
    return true
}

@(private)
action_test_destroy :: proc(f:^Action_Test) {
    test_registry_free(f.app.assets)
    free(f.app.assets)
    character_assets_free(&f.cache)
    action_test_spans_free(&f.content)
    playing_free(&f.state)
    lib.library_destroy(&f.content.lib)
    test_world_destroy(&f.w)
}

@(private)
action_test_prepare :: proc(f:^Action_Test,problems:^core.Problems=nil) -> bool {
    clear(&f.events.items)
    return actions_prepare(&f.actions,&f.requests,&f.cache,core.read(&f.descriptions),&f.playback,
        &f.events,&f.app,core.read(&f.remotes),&f.played,{tick=1,dt=.1,playing=true},problems)
}

// What the end that decides an entity plays reaches the others in its Animation_Played: there it
// plays once, as far into it as that end is, and a copy of the world from before it played (a
// rollback) plays it the same, not again from its start.
@(test)
an_action_another_end_started_plays_once_as_far_into_it_as_that_end_is :: proc(t:^testing.T) {
    w:Actions_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    entity:=core.create(&w.entities)
    description:=ANIMATION_DEFAULT;description.asset={3,4};core.add(&w.descriptions,entity,description);test_world_settle(&w)
    profile:=action_test_profile();defer action_profile_free(&profile)
    cache:Character_Assets;defer character_assets_free(&cache)
    test_character_seed(&cache,description.asset,action_test_set(profile))
    host_assets:host.Assets;app:=host.App{assets=&host_assets,allocator=context.allocator}
    test_character_register(&host_assets,description.asset);defer test_registry_free(&host_assets)
    content:host.Content_Animation;state:=layer_fixture(t,&content);defer lib.library_destroy(&content.lib);defer playing_free(&state);state.entity=entity;state.asset=content.id
    action_test_spans(&content);defer action_test_spans_free(&content)
    playback:Playback;defer playback_free(&playback);events:Animation_Events;defer delete(events.items)
    requests:Animation_Requests;defer core.value_free(&requests,type_info_of(Animation_Requests))
    server,client:Action_Runtime;defer {action_runtime_free(&server);action_runtime_free(&client)}
    // The end that decides it tells the tick it asked for it.
    play(&requests,entity,"attack")
    testing.expect(t,prepare(&server,&requests,&cache,&w.descriptions,&playback,&events,&app,nil,core.read(&w.remotes),&w.played,tick=10))
    test_world_settle(&w)
    record,told:=core.get(&w.played,entity)
    testing.expect(t,told && record.slots[0]==Action_Started{action=base.name_hash("attack"),tick=10,serial=1})
    // Another end, which does not decide it, plays it once from there.
    testing.expect(t,prepare(&client,&requests,&cache,&w.descriptions,&playback,&events,&app,nil,core.read(&w.remotes),&w.played,tick=10))
    core.add(&w.remotes,entity,core.Remote{});test_world_settle(&w)
    before:Action_Runtime;defer action_runtime_free(&before)
    if !testing.expect(t,stack_make(&state)!=nil) {return}
    core.value_copy(&before,&client,type_info_of(Action_Runtime));layers:[STACK_SLOTS]Layer_Playing;copy(layers[:],state.stack.layers[:])
    // Two ticks: it starts as far in as the server is, once, and plays on.
    run :: proc(actions:^Action_Runtime,state:^Playing,description:Animation,content:^host.Content_Animation,playback:^Playback,events:^Animation_Events,w:^Actions_World,requests:^Animation_Requests,cache:^Character_Assets,app:^host.App) -> (time:f32,started:int,ok:bool) {
        for tick in u64(11)..=12 {
            if !prepare(actions,requests,cache,&w.descriptions,playback,events,app,nil,core.read(&w.remotes),&w.played,tick=tick) {return}
            stack_asks(actions,state,description,content);actions_sample(actions,state,description,.1,nil,content,playback,events,1)
            started+=count(events,.Started)
            if tick==11 {time=actions.states[0].slots[0].time}
        }
        return time,started,true
    }
    time,started,ok:=run(&client,&state,description,&content,&playback,&events,&w,&requests,&cache,&app)
    testing.expectf(t,ok && abs(time-.2)<1e-5 && started==1 && client.states[0].slots[0].active,"a tick late it starts a tick in, once: %v %v",time,started)
    // A rollback to before it was heard plays it the same, and does not start it twice.
    after:=client.states[0].slots[0]
    action_runtime_free(&client);core.value_copy(&client,&before,type_info_of(Action_Runtime));copy(state.stack.layers[:],layers[:])
    time,started,ok=run(&client,&state,description,&content,&playback,&events,&w,&requests,&cache,&app)
    testing.expect(t,ok && abs(time-.2)<1e-5 && started==1 && client.states[0].slots[0]==after)
    // A section jump can arrive with the same tick and occurrence.
    core.edit(&w.played,entity).slots[0].section=base.name_hash("windup")
    testing.expect(t,prepare(&client,&requests,&cache,&w.descriptions,&playback,&events,&app,
        nil,core.read(&w.remotes),&w.played,tick=12))
    testing.expect(t,client.states[0].slots[0].section==0 && client.states[0].slots[0].serial==1)
    // A second start and its stop can both have the previously heard tick.
    for stopping in ([2]bool{false,true}) {
        update:=&core.edit(&w.played,entity).slots[0]
        update.serial,update.stop=2,stopping
        testing.expect(t,prepare(&client,&requests,&cache,&w.descriptions,&playback,&events,&app,
            nil,core.read(&w.remotes),&w.played,tick=12))
        slot:=client.states[0].slots[0]
        testing.expect(t,slot.serial==2 && slot.finishing==stopping)
    }
}

// A replica plays an action from the tick it is shown at, as its pose and not ahead of it: one it
// sees as it happens tells the markers and spans its owner told, and who joins later tells none.
@(test)
a_replica_plays_an_action_at_the_tick_it_is_shown_and_tells_a_fresh_one :: proc(t:^testing.T) {
    DT :: f32(.1)
    Case :: struct {
        name:string,
        ahead:u64,   // ticks the client runs past the start when it hears it
        behind:u16,  // ticks it shows the entity behind its own
        markers,begun,ended:int, // told in the tick it hears it
        part:bool,   // it hangs from what is shown behind
    }
    for c in ([]Case{
        {"shown as it happens",20,20,1,2,0,false},
        {"a part of what is shown as it happens",20,20,1,2,0,true},
        {"between two states",21,20,1,2,1,false},
        {"on its own tick",1,0,1,2,1,false},
        {"joined later",24,20,0,0,0,false},
    }) {
        f:Action_Test
        profile:=action_test_profile();defer action_profile_free(&profile)
        defer action_test_destroy(&f)
        if !action_test_init(t,&f,profile) {return}
        core.add(&f.remotes,f.entity,core.Remote{})
        shown:=f.entity
        if c.part {
            shown=core.create(&f.entities)
            core.add(&f.parents,f.entity,core.Parent{entity=shown})
        }
        core.add(&f.shown,shown,core.Pose_Target{follow=true,behind=c.behind,rotation=1,scale=1})
        played:Animation_Played
        played.slots[0]={action=base.name_hash("interrupt"),tick=100,serial=1}
        core.add(&f.played,f.entity,played)
        test_world_settle(&f.w)
        for i in 0..<3 {
            clear(&f.events.items)
            time:=core.Time{tick=100+c.ahead+u64(i),dt=DT,playing=true}
            if !testing.expect(t,actions_prepare(&f.actions,&f.requests,&f.cache,core.read(&f.descriptions),
                &f.playback,&f.events,&f.app,core.read(&f.remotes),&f.played,time,nil,shown=core.read(&f.shown),parents=core.read(&f.parents))) {return}
            stack_step(&f.actions,&f.state,f.description,&f.content,&f.playback,&f.events,DT)
            slot:=f.actions.states[0].slots[0]
            want:=DT*f32(c.ahead-u64(c.behind)+u64(i)+1)
            testing.expectf(t,slot.active && abs(slot.time-want)<1e-4,"%s, tick %d: at %v, its owner at %v",c.name,i,slot.time,want)
            markers,begun,ended:=count(&f.events,.Marker),count(&f.events,.Span_Begin),count(&f.events,.Span_End)
            if i==0 {
                testing.expectf(t,markers==c.markers && begun==c.begun && ended==c.ended,
                    "%s: %d markers and %d spans begun and %d ended, not %v",c.name,markers,begun,ended,c)
            } else {
                testing.expectf(t,markers==0 && begun==0,"%s, tick %d: told again",c.name,i)
            }
        }
    }
}

// An action whose body_move is not None gives its body the share of the root delta of the tick it
// has, and not what the base keeps; without one the body is left to its locomotion.
@(test)
an_action_that_moves_its_body_gives_it_its_share_of_the_root_delta :: proc(t:^testing.T) {
    w:Actions_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    entity:=core.create(&w.entities)
    description:=ANIMATION_DEFAULT;description.asset={3,4};core.add(&w.descriptions,entity,description);test_world_settle(&w)
    profile:=action_test_profile();profile.actions[0].weight=.75
    for &action in profile.actions {action.root_motion=.In_Place;action.body_move=.Additive}
    cache:Character_Assets;defer character_assets_free(&cache);defer action_profile_free(&profile)
    test_character_seed(&cache,{3,4},action_test_set(profile))
    host_assets:host.Assets;app:=host.App{assets=&host_assets,allocator=context.allocator}
    test_character_register(&host_assets,{3,4});defer test_registry_free(&host_assets)
    content:host.Content_Animation;defer lib.library_destroy(&content.lib)
    playback:Playback;defer playback_free(&playback)
    append(&playback.states,layer_fixture(t,&content));resize(&playback.rows,core.entity_index(entity)+1);playback.rows[core.entity_index(entity)]=1
    action_test_spans(&content);defer action_test_spans_free(&content)
    state:=&playback.states[0];state.entity,state.asset,state.seen=entity,content.id,playback.frame
    content.roots=make([]asset.Animation_Root,3);defer delete(content.roots);base.text_set(content.roots[0].bone[:],"hip");content.roots[0].translation=true
    requests:Animation_Requests;defer core.value_free(&requests,type_info_of(Animation_Requests));actions:Action_Runtime;defer action_runtime_free(&actions)
    events:Animation_Events;defer delete(events.items)
    play(&requests,entity,"attack")
    if !testing.expect(t,prepare(&actions,&requests,&cache,&w.descriptions,&playback,&events,&app,nil)) {return}
    stack_step(&actions,state,description,&content,&playback,&events,.2,base={translation={.1,0,0},rotation=1});stack_root(state,&content,description)
    body,moving:=animation_body_motion(core.ref(&playback),entity)
    testing.expectf(t,moving && body.move==.Additive && !body.vertical && abs(body.translation.x-.15)<1e-5 && abs(state.motion.translation.x-.175)<1e-5,"the action has .75 of .2 and the base the rest of .1: %v %v",body,state.motion)
    state.stack.layers[0].body=.None;state.motion={translation={.1,0,0},rotation=1};stack_root(state,&content,description)
    _,moving=animation_body_motion(core.ref(&playback),entity)
    testing.expect(t,!moving && abs(state.motion.translation.x-.175)<1e-5)
}

@(test)
actions_segment_sections_and_windows_copy_state_and_obey_cancellation_without_stable_allocations :: proc(t:^testing.T) {
    profile:=action_test_profile();defer action_profile_free(&profile)
    f:Action_Test
    if !action_test_init(t,&f,profile,loop=false) {return}
    defer action_test_destroy(&f)
    problems:core.Problems
    play(&f.requests,f.entity,"attack")
    initial_request:=f.requests.plays.items[0];initial_context:=context;context.allocator=runtime.nil_allocator();context.temp_allocator=runtime.nil_allocator();f.app.allocator=context.allocator
    prepared:=action_test_prepare(&f)
    context=initial_context;f.app.allocator=initial_context.allocator
    testing.expect(t,!prepared && len(f.requests.plays.items)==1 && f.requests.plays.items[0]==initial_request && len(f.actions.states)==0 && len(f.events.items)==0)
    testing.expect(t,action_test_prepare(&f))
    // It tells it started when it plays, in the sample of the tick.
    testing.expect(t,len(f.requests.plays.items)==0 && f.actions.states[0].slots[0].active && len(f.events.items)==0)
    stack_asks(&f.actions,&f.state,f.description,&f.content);actions_sample(&f.actions,&f.state,f.description,.4,nil,&f.content,&f.playback,&f.events,1)
    layers_advance(&f.playback,&f.state,&f.content,f.description,&f.events,.4,nil);actions_layer_finish(&f.actions,&f.state)
    testing.expect(t,abs(f.state.stack.layers[0].player.time-1.15)<1e-5)
    // One queue, in the order it happened: the markers of its clip between what the action tells.
    kinds:=[?]Animation_Event_Kind{.Started,.Section,.Marker,.Span_Begin,.Span_End,.Section,.Marker}
    names:=[?]string{"windup","windup","windup","contact","contact","recover","recover"}
    testing.expect_value(t,len(f.events.items),len(kinds))
    for event,i in f.events.items {
        if i>=len(kinds) {break}
        testing.expectf(t,event.kind==kinds[i] && event.name==base.name_hash(names[i]) && event.action==base.name_hash("attack") && event.entity==f.entity,"event %d is %v '%s' of the attack, not %v",i,kinds[i],names[i],event)
    }
    testing.expect(t,abs(f.events.items[2].fraction-.25)<1e-5 && abs(f.events.items[6].fraction-.875)<1e-5)
    copied:Action_Runtime;core.value_copy(&copied,&f.actions,type_info_of(Action_Runtime));defer action_runtime_free(&copied)
    copied.states[0].slots[0].time=7;copied.plans[0].profile.actions[0].priority=99
    testing.expect(t,f.actions.states[0].slots[0].time!=7 && f.actions.plans[0].profile.actions[0].priority!=99)
    profile.actions[0].cancel=.Finish_Section;f.actions.plans[0].profile.actions[0].cancel=.Finish_Section
    stop(&f.requests,f.entity,"attack");testing.expect(t,action_test_prepare(&f))
    testing.expect(t,f.actions.states[0].slots[0].cancel_pending && !f.actions.states[0].slots[0].finishing && len(f.events.items)==0,"a stop of Finish_Section waits for the end of the section")
    saved:=context;context.allocator=runtime.nil_allocator();context.temp_allocator=runtime.nil_allocator();f.app.allocator=context.allocator
    okay:=action_test_prepare(&f)
    stack_asks(&f.actions,&f.state,f.description,&f.content);actions_sample(&f.actions,&f.state,f.description,.5,nil,&f.content,&f.playback,&f.events,1);layers_advance(&f.playback,&f.state,&f.content,f.description,&f.events,.5,nil);actions_layer_finish(&f.actions,&f.state)
    context=saved;f.cache.allocator=saved.allocator
    testing.expect(t,okay && f.actions.states[0].slots[0].finishing && count(&f.events,.Interrupted)==1 && count(&f.events,.Ended)==0)
    play(nil,f.entity,"attack");play(&f.requests,core.NONE,"attack");stop(&f.requests,f.entity,"")
    stop(&f.requests,f.entity,"0123456789012345678901234567890123456789012345678901234567890123",1)
    testing.expect_value(t,f.requests.plays.refused,3)
    f.cache.contents[0].revision+=1
    before:=f.actions.states[0].slots[0];revision:=f.actions.plans[0].revision
    saved=context;context.allocator=runtime.nil_allocator();context.temp_allocator=runtime.nil_allocator();f.app.allocator=context.allocator
    owner:=f.actions.plans.allocator
    f.actions.plans.allocator=runtime.nil_allocator()
    okay=action_test_prepare(&f)
    f.actions.plans.allocator=owner
    context=saved;f.cache.allocator=saved.allocator;f.app.allocator=saved.allocator
    testing.expect(t,okay && len(f.actions.states)==1 && f.actions.states[0].slots[0]==before && f.actions.plans[0].revision==revision)
    f.cache.contents[0].revision=revision
    clear(&f.requests.plays.items);for _ in 0..=cap(f.requests.plays.items) {play(&f.requests,f.entity,"attack")};testing.expect_value(t,f.requests.plays.dropped,1)
}

// A driven action is where its driver says, played there tick by tick or sought there: across the
// jump between its sections its clip shows the same time; paused it stays, sent back it goes back,
// and sought past its end nothing of it shows. A seek tells nothing.
@(test)
a_driven_action_shows_the_time_of_its_driver_played_or_sought :: proc(t:^testing.T) {
    Drive :: struct {at:f32,seek:bool}
    Seen :: struct {time,clip,weight:f32,section:i16,finishing:bool,events:int}
    drive :: proc(t:^testing.T,drives:[]Drive) -> (seen:Seen) {
        profile:=action_test_profile();defer action_profile_free(&profile)
        f:Action_Test
        if !action_test_init(t,&f,profile) {return}
        defer action_test_destroy(&f)
        for value in drives {
            serial:=play_at(&f.requests,f.entity,"attack",value.at,value.seek)
            testing.expect_value(t,serial,u64(1))
            testing.expect(t,action_test_prepare(&f))
            stack_step(&f.actions,&f.state,f.description,&f.content,&f.playback,&f.events,.1)
            seen.events+=len(f.events.items)
        }
        slot:=f.actions.states[0].slots[0]
        seen.time,seen.clip,seen.weight,seen.section,seen.finishing=slot.time,f.state.stack.layers[0].player.time,f.state.stack.layers[0].weight,slot.section,slot.finishing
        return
    }
    played:=drive(t,{{0,false},{.1,false},{.2,false},{.3,false},{.35,false}})
    sought:=drive(t,{{.35,true}})
    testing.expectf(t,abs(played.time-1.1)<1e-5 && played.section==1 && played.events>0,"played: a quarter second of windup, then a tenth of recover: %v",played)
    testing.expectf(t,abs(sought.time-played.time)<1e-5 && abs(sought.clip-played.clip)<1e-5 && sought.section==played.section && sought.weight==played.weight && sought.events==0,"sought %v, played %v",sought,played)
    paused:=drive(t,{{.35,true},{.35,false},{.35,false}})
    testing.expectf(t,abs(paused.time-1.1)<1e-5 && paused.events==0,"paused it stays: %v",paused)
    back:=drive(t,{{.35,true},{.1,false}})
    testing.expectf(t,abs(back.time-.1)<1e-5 && back.section==0 && back.events==0,"sent back it goes back: %v",back)
    past:=drive(t,{{2,true}})
    testing.expectf(t,past.finishing && past.weight==0 && past.events==0,"sought past its end nothing of it shows: %v",past)
    requests:Animation_Requests;defer core.value_free(&requests,type_info_of(Animation_Requests))
    nan:=f32(0h7fc00000)
    play_at(&requests,core.entity_make(1,1),"attack",-1);play_at(&requests,core.entity_make(1,1),"attack",nan);play_at(&requests,core.NONE,"attack",0);play_at(nil,core.entity_make(1,1),"attack",0)
    testing.expect(t,requests.plays.refused==3 && len(requests.plays.items)==0)
}

@(private)
@(test_world)
Preview_World :: struct {
    using world:Test_World,
    descriptions:core.Table(Animation),
    played:core.Table(Animation_Played),
    progress:core.Table(Animation_Progress),
    requests:Animation_Requests,
    actions:Action_Runtime,
    playback:Playback,
    modifiers:Modifier_Runtime,
    motion:Motion_Runtime,
}

// What the editor played while the world did not play is its preview: an actor a scrubbed timeline
// drove to the middle of its action, and the head the timeline was sought to, do not reach the copy
// Play starts from. There the actor plays nothing until the game asks, then starts from the
// beginning; and the scrub wrote nothing a save keeps.
@(test)
the_preview_of_the_editor_does_not_travel_into_a_play :: proc(t:^testing.T) {
    edit:=new(Preview_World);defer free(edit)
    if !test_world_init(t,edit) {return}
    defer test_world_destroy(edit)
    entity:=core.create(&edit.entities)
    description:=ANIMATION_DEFAULT;description.asset={3,4};core.add(&edit.descriptions,entity,description);test_world_settle(edit)
    content:host.Content_Animation;fixture:=layer_fixture(t,&content);defer lib.library_destroy(&content.lib);fixture.entity,fixture.asset=entity,content.id
    append(&edit.playback.states,fixture)
    action_test_spans(&content);defer action_test_spans_free(&content)
    profile:=action_test_profile();defer action_profile_free(&profile)
    cache:Character_Assets;defer character_assets_free(&cache)
    test_character_seed(&cache,description.asset,action_test_set(profile))
    host_assets:host.Assets;app:=host.App{assets=&host_assets,allocator=context.allocator}
    test_character_register(&host_assets,description.asset);defer test_registry_free(&host_assets)
    events:Animation_Events;defer delete(events.items)
    tick :: proc(w:^Preview_World,cache:^Character_Assets,app:^host.App,content:^host.Content_Animation,events:^Animation_Events,playing:bool) -> bool {
        animation_requests_serve(&w.requests,ANIMATION_SETTINGS_DEFAULT,nil,&w.playback,&w.actions,{playing=playing},
            events,&w.modifiers,core.ref(cache),&w.motion,core.read(&w.descriptions))
        if !prepare(&w.actions,&w.requests,cache,&w.descriptions,&w.playback,events,app,nil,played=&w.played,playing=playing) {return false}
        description,_:=core.get(&w.descriptions,w.playback.states[0].entity)
        stack_step(&w.actions,&w.playback.states[0],description,content,&w.playback,events,.1)
        return true
    }
    // In the editor the timeline drives the attack to .3 s, every frame, and its head is sought.
    for _ in 0..<3 {
        play_at(&edit.requests,entity,"attack",.3,true)
        testing.expect(t,tick(edit,&cache,&app,&content,&events,false))
    }
    testing.expect(t,edit.actions.states[0].slots[0].active && abs(edit.actions.states[0].slots[0].time-1.05)<1e-5,"the scrub drove the attack")
    play_at(&edit.requests,entity,"attack",.3,true);animation_command(&edit.requests,entity,.Seek,.3)
    testing.expect(t,core.count(&edit.played)==0 && core.count(&edit.progress)==0,"the scrub wrote nothing a save keeps")
    // Play starts from a copy of the edited world.
    play:=new(Preview_World);defer free(play)
    if !test_world_init(t,play) {return}
    defer test_world_destroy(play)
    testing.expect(t,test_world_copy(play,edit))
    testing.expect(t,tick(play,&cache,&app,&content,&events,true))
    testing.expect(t,!play.actions.states[0].slots[0].active && len(play.requests.timeline.items)==0,"the actor plays nothing the editor left")
    // A tool can also start the playing clock on the very world it scrubbed.
    testing.expect(t,tick(edit,&cache,&app,&content,&events,true))
    testing.expect(t,!edit.actions.states[0].slots[0].active && len(edit.requests.timeline.items)==0,
        "an in-place start drops the preview action and seek")
    play_at(&play.requests,entity,"attack",0)
    testing.expect(t,tick(play,&cache,&app,&content,&events,true))
    slot:=play.actions.states[0].slots[0]
    testing.expectf(t,slot.active && slot.time==0 && slot.section==0 && count(&events,.Started)==1,"asked by the game it starts from its beginning: %v",slot)
}

@(test)
action_root_motion_uses_section_segments_and_its_weight_from_its_start_and_exposes_a_continuous_warp_clock :: proc(t:^testing.T) {
    content:host.Content_Animation;state:=layer_fixture(t,&content);defer lib.library_destroy(&content.lib);defer playing_free(&state);state.asset={1,2}
    action_test_spans(&content);defer action_test_spans_free(&content)
    content.roots=make([]asset.Animation_Root,3);defer delete(content.roots);base.text_set(content.roots[0].bone[:],"hip");content.roots[0].translation=true
    actions:=Action_Runtime{};defer action_runtime_free(&actions)
    profile:=action_test_profile();profile.actions[0].root_motion=.In_Place;profile.actions[0].weight=.75
    profile.actions[0].body_move,profile.actions[0].no_collide=.Override,true
    profile.actions[1].root_motion=.In_Place
    action_test_plan(&actions,Action_Plan{asset={3,4},profile=profile});action_test_add_state(&actions,Action_State{entity=state.entity,plan=0})
    actions.states[0].slots[0]={active=true,starting=true,seeking=true,action=0,section=0}
    description:=ANIMATION_DEFAULT;description.asset=state.asset
    playback:Playback;defer playback_free(&playback);events:Animation_Events;defer delete(events.items)
    stack_step(&actions,&state,description,&content,&playback,&events,.2,base={translation={.1,0,0},rotation=1})
    leading,share:=stack_root(&state,&content,description)
    testing.expect(t,abs(state.motion.translation.x-.175)<1e-5 && state.root.translation && state.root.in_place && leading==0)
    clock:=action_clock(&actions,&state,&content,leading,share);testing.expect(t,clock.active && clock.from==0 && abs(clock.to-.2)<1e-5 && clock.weight==.75)
    // A jump from windup to recover keeps the root motion before it.
    stack_step(&actions,&state,description,&content,&playback,&events,.2);leading,share=stack_root(&state,&content,description)
    testing.expect(t,!action_clock(&actions,&state,&content,leading,share).active && abs(state.motion.translation.x-.2*.75)<1e-5)
    // The last continuous interval still warps, then the fade releases movement.
    stack_step(&actions,&state,description,&content,&playback,&events,.5)
    leading,share=stack_root(&state,&content,description)
    clock=action_clock(&actions,&state,&content,leading,share)
    testing.expect(t,clock.active && clock.to==1.5 && state.body_motion.no_collide)
    stack_step(&actions,&state,description,&content,&playback,&events,.01)
    leading,share=stack_root(&state,&content,description)
    testing.expect(t,!action_clock(&actions,&state,&content,leading,share).active &&
        state.body_motion=={})
    // The pose blends over fade_in; the root moves by its clip from the first tick.
    profile.actions[0].fade_in=1
    actions.states[0].slots[0]={active=true,starting=true,seeking=true,action=0,section=0};state.stack.layers[0]={}
    stack_step(&actions,&state,description,&content,&playback,&events,.1)
    leading,share=stack_root(&state,&content,description)
    testing.expect(t,abs(state.motion.translation.x-.1*.75)<1e-5 && state.stack.blend.durations[0]==1)
    // A set whose action names another clip binds its plan again, as a new revision of it does.
    base.text_set(profile.actions[0].clip[:],"missing");action_plan_bind(&actions.plans[0],action_test_set(profile))
    problems:core.Problems
    stack_asks(&actions,&state,description,&content);actions_sample(&actions,&state,description,.1,&problems,&content,&playback,&events,1)
    testing.expect(t,core.problem_find(&problems,state.entity,"animation.action_clip")!=nil && actions.states[0].slots[0].finishing && state.stack.asked[0].clip==0 && state.stack.asked[0].weight==0)
    clock=action_clock(&actions,&state,&content,leading,share)
    testing.expect(t,!clock.active && clock.player.clip!=0)
}

@(test)
root_actions_can_start_over_an_idle_clip_without_root_channels :: proc(t:^testing.T) {
    content:host.Content_Animation;state:=layer_fixture(t,&content);defer {lib.library_destroy(&content.lib);playing_free(&state)}
    action_test_spans(&content);defer action_test_spans_free(&content)
    content.roots=make([]asset.Animation_Root,3);defer delete(content.roots)
    base.text_set(content.roots[0].bone[:],"hip");content.roots[0].translation=true
    state.asset,state.clip={1,2},1
    profile:=action_test_profile();profile.actions[0].root_motion=.In_Place
    actions:=Action_Runtime{};defer action_runtime_free(&actions)
    action_test_plan(&actions,Action_Plan{profile=profile});action_test_add_state(&actions,{entity=state.entity,plan=0})
    actions.states[0].slots[0]={active=true,starting=true,seeking=true,action=0,section=-1}
    description:=ANIMATION_DEFAULT;description.asset=state.asset;description.root_motion=.In_Place
    problems:core.Problems
    playback:Playback;defer playback_free(&playback);events:Animation_Events;defer delete(events.items)
    stack_asks(&actions,&state,description,&content);actions_sample(&actions,&state,description,.1,&problems,&content,&playback,&events,1)
    testing.expect(t,problems.count==0 && state.stack.layers[0].root_motion==.In_Place && !actions.states[0].slots[0].finishing)
}

@(test)
action_root_projection_preserves_each_base_and_action_contribution_and_validates_active_metadata :: proc(t:^testing.T) {
    content:host.Content_Animation;state:=layer_fixture(t,&content);defer lib.library_destroy(&content.lib);defer playing_free(&state);state.asset={1,2}
    action_test_spans(&content);defer action_test_spans_free(&content)
    content.roots=make([]asset.Animation_Root,3);defer delete(content.roots);base.text_set(content.roots[0].bone[:],"hip");content.roots[0].translation=true
    actions:=Action_Runtime{};defer action_runtime_free(&actions)
    profile:=action_test_profile();profile.actions[0].root_motion=.In_Place;profile.actions[0].weight=.5;action_test_layered(&profile,1);profile.actions[1].root_motion=.Extract;base.text_set(profile.actions[1].clip[:],"run")
    action_test_plan(&actions,Action_Plan{profile=profile});action_test_add_state(&actions,Action_State{entity=state.entity,plan=0})
    playback:Playback;defer playback_free(&playback);testing.expect(t,tracks_bind(&playback,&state,&content));events:Animation_Events;defer delete(events.items)
    w:Actions_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    cache:Modifier_Runtime;defer modifier_runtime_free(&cache)
    // An action kept in place blends the reference of the root bone by its weight, one that extracts
    // its clip: over a base kept in place, the base is at the reference.
    for policy in ([?]Root_Motion_Policy{.In_Place,.Extract}) {
        actions.plans[0].profile.actions[0].root_motion=policy;actions.states[0].slots[0]={active=true,starting=true,seeking=true,action=0,section=-1};if state.stack!=nil {mem.zero_slice(state.stack.layers[:])}
        description:=ANIMATION_DEFAULT;description.asset=state.asset;state.clip=0
        state.root={bone=base.name_hash("hip"),translation=true,in_place=true} if policy==.Extract else {}
        stack_asks(&actions,&state,description,&content);actions_sample(&actions,&state,description,.25,nil,&content,&playback,&events,1);layers_advance(&playback,&state,&content,description,&events,.25,nil);actions_layer_finish(&actions,&state)
        copy(playing_pose(&state,.Local),state.rest[:]);playing_pose(&state,.Local)[1].position.x=1 if policy==.In_Place else 0
        pose_layers(&playback,&state,&content,description,playing_pose(&state,.Local))
        expected:f32=.5 if policy==.In_Place else .125
        testing.expectf(t,state.stack.layers[0].root_motion==policy && abs(playing_pose(&state,.Local)[1].position.x-expected)<1e-5,"%v: %v",policy,playing_pose(&state,.Local)[1].position)
        actions.states[0].slots[0].finishing=true
        description=ANIMATION_DEFAULT;description.asset=state.asset;stack_asks(&actions,&state,description,&content);actions_sample(&actions,&state,description,.01,nil,&content,&playback,&events,1)
        testing.expect(t,state.stack.layers[0].root_motion==.None && state.stack.blend.slots==1,"a finishing action hands its layer back, which moves the root no more")
    }
    // The stack has one root bone: an action whose clip moves another than the base is stopped.
    if state.stack!=nil {mem.zero_slice(state.stack.layers[:])};actions.states[0].slots={};actions.states[0].slots[0]={active=true,starting=true,seeking=true,action=0,section=-1};actions.states[0].slots[1]={active=true,starting=true,seeking=true,action=1,section=-1}
    content.roots[2]=content.roots[0];base.text_set(content.roots[2].bone[:],"spine")
    state.root={bone=base.name_hash("hip"),translation=true}
    problems:core.Problems
    description:=ANIMATION_DEFAULT;description.asset=state.asset;stack_asks(&actions,&state,description,&content);actions_sample(&actions,&state,description,.1,&problems,&content,&playback,&events,1)
    testing.expect(t,problems.count==1 && core.problem_find(&problems,state.entity,"animation.action_clip")!=nil && !actions.states[0].slots[0].finishing && actions.states[0].slots[1].finishing)
}

@(test)
actions_preserve_the_previous_asset_state_when_appending_a_replacement_plan_fails_and_retry :: proc(t:^testing.T) {
    w:Actions_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    entity:=core.create(&w.entities)
    description:=ANIMATION_DEFAULT;description.asset={3,4};core.add(&w.descriptions,entity,description);test_world_settle(&w)
    cache:Character_Assets;defer character_assets_free(&cache)
    profiles:=[2]Action_Profile{action_test_profile(),action_test_profile()};defer for &value in profiles {action_profile_free(&value)}
    test_character_seed(&cache,{3,4},action_test_set(profiles[0]));test_character_seed(&cache,{5,6},action_test_set(profiles[1]))
    host_assets:host.Assets;app:=host.App{assets=&host_assets,allocator=context.allocator}
    test_character_register(&host_assets,{3,4},{5,6});defer test_registry_free(&host_assets)
    playback:Playback;defer playback_free(&playback);requests:Animation_Requests;defer core.value_free(&requests,type_info_of(Animation_Requests));actions:Action_Runtime;defer action_runtime_free(&actions)
    events:Animation_Events;defer delete(events.items)
    play(&requests,entity,"attack");if !testing.expect(t,prepare(&actions,&requests,&cache,&w.descriptions,&playback,&events,&app,nil)) {return}
    previous:=actions.states[0].slots;previous_plan:=actions.plans[0]
    failure:=Runtime_Allocation_Failure{owner=context.allocator,remaining=100};failing:=runtime.Allocator{procedure=runtime_failure_allocator,data=&failure}
    limited:=make([dynamic]Action_Plan,1,1,failing);limited[0]=actions.plans[0];delete(actions.plans);actions.plans=limited
    core.free(&w.descriptions,entity).asset={5,6};failure.remaining,failure.calls=2,0;app.allocator=failing
    problems:core.Problems
    prepared:=prepare(&actions,&requests,&cache,&w.descriptions,&playback,&events,&app,&problems)
    app.allocator=failure.owner
    testing.expect(t,prepared && failure.calls==3 && core.problem_find(&problems,entity,"animation.memory")!=nil && len(actions.plans)==1 && len(actions.states)==1)
    testing.expect(t,actions.states[0].plan==0 && actions.states[0].slots==previous && actions.states[0].seen==actions.frame && actions.plans[0].asset==previous_plan.asset && actions.plans[0].revision==previous_plan.revision && raw_data(actions.plans[0].profile.actions)==raw_data(previous_plan.profile.actions) && len(events.items)==0)
    failure.remaining=100
    testing.expect(t,prepare(&actions,&requests,&cache,&w.descriptions,&playback,&events,&app,nil))
    // The action asked had not played yet: it ends without telling.
    testing.expect(t,len(actions.plans)==2 && actions.plans[1].asset==base.Asset_Id{5,6} && actions.states[0].plan==1 && actions.states[0].slots[0].finishing && len(events.items)==0)
}

@(test)
a_new_actions_asset_or_revision_interrupts_the_playing_action_and_blends_its_layer_back :: proc(t:^testing.T) {
    for change in ([2]string{"another asset","a new revision"}) {
        w:Actions_World
        if !test_world_init(t,&w) {return}
        defer test_world_destroy(&w)
        entity:=core.create(&w.entities)
        description:=ANIMATION_DEFAULT;description.asset={3,4};core.add(&w.descriptions,entity,description);test_world_settle(&w)
        cache:Character_Assets;defer character_assets_free(&cache)
        profiles:=[2]Action_Profile{action_test_profile(),action_test_profile()};defer for &value in profiles {action_profile_free(&value)}
        test_character_seed(&cache,{3,4},action_test_set(profiles[0]));test_character_seed(&cache,{5,6},action_test_set(profiles[1]))
        host_assets:host.Assets;app:=host.App{assets=&host_assets,allocator=context.allocator}
        test_character_register(&host_assets,{3,4},{5,6});defer test_registry_free(&host_assets)
        content:host.Content_Animation;defer lib.library_destroy(&content.lib)
        playback:Playback;defer playback_free(&playback)
        append(&playback.states,layer_fixture(t,&content));resize(&playback.rows,core.entity_index(entity)+1);playback.rows[core.entity_index(entity)]=1
        action_test_spans(&content);defer action_test_spans_free(&content)
        state:=&playback.states[0];state.entity,state.asset=entity,content.id
        events:Animation_Events;defer delete(events.items)
        requests:Animation_Requests;defer core.value_free(&requests,type_info_of(Animation_Requests));actions:Action_Runtime;defer action_runtime_free(&actions)
        tick :: proc(actions:^Action_Runtime,requests:^Animation_Requests,cache:^Character_Assets,descriptions:^core.Table(Animation),playback:^Playback,app:^host.App,content:^host.Content_Animation,events:^Animation_Events,dt:f32) -> bool {
            if !prepare(actions,requests,cache,descriptions,playback,events,app,nil) {return false}
            state:=&playback.states[0];sampled,_:=core.get(descriptions,state.entity)
            stack_asks(actions,state,sampled,content)
            actions_sample(actions,state,sampled,dt,nil,content,playback,events,1);layers_advance(playback,state,content,sampled,events,dt,nil);actions_finish(actions,playback,dt)
            return true
        }
        play(&requests,entity,"attack")
        if !testing.expect(t,tick(&actions,&requests,&cache,&w.descriptions,&playback,&app,&content,&events,.1) && state.stack.layers[0].weight==1) {continue}
        if change=="another asset" {core.free(&w.descriptions,entity).asset={5,6}} else {cache.contents[0].revision+=1}
        ticked:=tick(&actions,&requests,&cache,&w.descriptions,&playback,&app,&content,&events,.05)
        testing.expectf(t,ticked && count(&events,.Interrupted)==1,"%s interrupts the action once",change)
        testing.expectf(t,!actions.states[0].slots[0].active && state.stack.layers[0].weight==0 && state.stack.blend=={slots=1,durations={0=.2}},"%s hands the layer back at once, which blends from the action over fade_out: %v",change,state.stack.blend)
        testing.expect(t,tick(&actions,&requests,&cache,&w.descriptions,&playback,&app,&content,&events,.05) && count(&events,.Interrupted)==0 && state.stack.blend=={})
    }
}

@(test)
actions_discover_changed_components_retry_requests_and_compact_generational_rows_through_world_copies :: proc(t:^testing.T) {
    w:Actions_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    first,second,plain:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    for entity in ([3]core.Entity{first,second,plain}) {core.add(&w.descriptions,entity,ANIMATION_DEFAULT)}
    test_world_settle(&w)
    cache:Character_Assets;defer character_assets_free(&cache)
    profiles:=[2]Action_Profile{action_test_profile(),action_test_profile()};defer for &value in profiles {action_profile_free(&value)}
    test_character_seed(&cache,{3,4},action_test_set(profiles[0]));test_character_seed(&cache,{5,6},action_test_set(profiles[1]))
    host_assets:host.Assets;app:=host.App{assets=&host_assets,allocator=context.allocator}
    test_character_register(&host_assets,{3,4},{5,6});defer test_registry_free(&host_assets)
    playback:Playback;defer playback_free(&playback);requests:Animation_Requests;defer core.value_free(&requests,type_info_of(Animation_Requests))
    actions:Action_Runtime;defer action_runtime_free(&actions)
    events:Animation_Events;defer delete(events.items)
    reserve(&events.items,EVENT_BATCH)
    saved:=context;context.allocator=runtime.nil_allocator();context.temp_allocator=context.allocator;app.allocator=context.allocator
    empty:=prepare(&actions,&requests,&cache,&w.descriptions,&playback,&events,&app,nil)
    context=saved;app.allocator=saved.allocator
    testing.expect(t,empty && len(actions.states)==0 && len(events.items)==0)
    core.edit(&w.descriptions,first).asset={3,4};core.edit(&w.descriptions,second).asset={5,6}
    play(&requests,first,"attack")
    observed:=actions.animations_seen
    context.allocator=runtime.nil_allocator();context.temp_allocator=context.allocator;app.allocator=context.allocator
    prepared:=prepare(&actions,&requests,&cache,&w.descriptions,&playback,&events,&app,nil)
    context=saved;app.allocator=saved.allocator
    testing.expect(t,!prepared && len(requests.plays.items)==1 && len(actions.states)==0 && actions.animations_seen==observed)
    testing.expect(t,prepare(&actions,&requests,&cache,&w.descriptions,&playback,&events,&app,nil) && len(actions.states)==2 && action_state(&actions,first).slots[0].active)
    copied:Action_Runtime;core.value_copy(&copied,&actions,type_info_of(Action_Runtime));defer action_runtime_free(&copied)
    first_state:=action_state(&copied,first);first_state.slots[0].time=9
    testing.expect(t,action_state(&actions,first).slots[0].time!=9)
    core.edit(&w.descriptions,first).asset={5,6}
    core.edit(&w.descriptions,plain).weight=.4
    context.allocator=runtime.nil_allocator();context.temp_allocator=context.allocator;app.allocator=context.allocator
    prepared=prepare(&actions,&requests,&cache,&w.descriptions,&playback,&events,&app,nil)
    context=saved;app.allocator=saved.allocator;cache.allocator=saved.allocator
    testing.expect(t,prepared && actions.plans[action_state(&actions,first).plan].asset==base.Asset_Id{5,6} && len(actions.states)==2)
    core.remove(&w.descriptions,first);test_world_settle(&w)
    testing.expect(t,prepare(&actions,&requests,&cache,&w.descriptions,&playback,&events,&app,nil) && action_state(&actions,first)==nil && action_state(&actions,second)!=nil && len(actions.states)==1)
    old:=second;index:=core.entity_index(second)
    core.destroy(&w.entities,second);test_world_settle(&w)
    second=core.create(&w.entities);core.add(&w.descriptions,second,Animation{asset={3,4}});test_world_settle(&w)
    context.allocator=runtime.nil_allocator();context.temp_allocator=context.allocator;app.allocator=context.allocator
    prepared=prepare(&actions,&requests,&cache,&w.descriptions,&playback,&events,&app,nil)
    context=saved;app.allocator=saved.allocator;cache.allocator=saved.allocator
    testing.expect(t,prepared && core.entity_index(second)==index && second!=old && action_state(&actions,old)==nil && action_state(&actions,second)!=nil && len(actions.states)==1)
}

@(test)
actions_retry_a_first_fire_when_profile_preparation_has_no_memory :: proc(t:^testing.T) {
    profile:=action_test_profile();defer action_profile_free(&profile)
    f:Action_Test
    if !action_test_init(t,&f,profile) {return}
    defer action_test_destroy(&f)
    reserve(&f.events.items,EVENT_BATCH)
    testing.expect(t,actions_discover(&f.actions,&f.descriptions,&f.playback,&f.events,f.app.assets,nil))
    play(&f.requests,f.entity,"attack")
    saved:=context;context.allocator=runtime.nil_allocator();context.temp_allocator=context.allocator;f.app.allocator=context.allocator
    prepared:=action_test_prepare(&f)
    context=saved;f.app.allocator=saved.allocator;f.cache.allocator=saved.allocator
    testing.expect(t,prepared && len(f.requests.plays.items)==1 && len(f.actions.plans)==0 && !action_state(&f.actions,f.entity).slots[0].active)
    testing.expect(t,action_test_prepare(&f) && len(f.requests.plays.items)==0 && action_state(&f.actions,f.entity).slots[0].active)
}

@(test)
action_playing_answers_while_an_action_plays_and_a_section_asked_of_it_moves_it_there :: proc(t:^testing.T) {
    profile:=action_test_profile();defer action_profile_free(&profile)
    f:Action_Test
    if !action_test_init(t,&f,profile) {return}
    defer action_test_destroy(&f)
    problems:core.Problems
    _,_,playing:=action_playing({&f.actions},f.entity,"attack");testing.expect(t,!playing)
    first:=play(&f.requests,f.entity,"attack")
    testing.expect(t,action_test_prepare(&f,&problems))
    stack_step(&f.actions,&f.state,f.description,&f.content,&f.playback,&f.events,0)
    time,section,ok:=action_playing({&f.actions},f.entity,"attack")
    testing.expect(t,problems.count==0 && ok && time==0 && section==base.name_hash("windup"))
    _,_,playing=action_playing({&f.actions},f.entity,"interrupt");testing.expect(t,!playing)
    _,_,playing=action_playing({&f.actions},core.NONE,"attack");testing.expect(t,!playing)
    // A section asked of it while it plays moves it there, and does not start it again.
    testing.expect_value(t,play(&f.requests,f.entity,"attack","recover"),first)
    testing.expect(t,action_test_prepare(&f,&problems))
    stack_step(&f.actions,&f.state,f.description,&f.content,&f.playback,&f.events,0)
    time,section,ok=action_playing({&f.actions},f.entity,"attack");testing.expect(t,ok && time==1 && section==base.name_hash("recover"))
    testing.expect(t,count(&f.events,.Section)==1 && count(&f.events,.Started)==0 && count(&f.events,.Interrupted)==0 && f.events.items[0].name==base.name_hash("recover"))
    for event in f.events.items {testing.expect_value(t,event.serial,first)}
    play(&f.requests,f.entity,"attack","missing")
    testing.expect(t,action_test_prepare(&f,&problems) && core.problem_find(&problems,f.entity,"animation.action_section")!=nil && len(f.events.items)==0)
    // Stopped, it fades out and no longer plays.
    stop(&f.requests,f.entity,serial=first)
    testing.expect(t,action_test_prepare(&f,&problems))
    for event in f.events.items {testing.expect_value(t,event.serial,first)}
    _,_,playing=action_playing({&f.actions},f.entity,"attack");testing.expect(t,!playing && f.actions.states[0].slots[0].finishing && count(&f.events,.Interrupted)==1)
}

@(test)
a_world_action_plays_at_its_speed_while_its_entity_is_slowed :: proc(t:^testing.T) {
    for clock in Action_Clock {
        profile:=action_test_profile();defer action_profile_free(&profile);profile.actions[0].clock=clock
        f:Action_Test
        if !action_test_init(t,&f,profile,loop=false) {return}
        defer action_test_destroy(&f)
        play(&f.requests,f.entity,"attack")
        testing.expect(t,action_test_prepare(&f))
        // A tick of 0.2 s of the world while the f.entity runs at half pace: 0.1 s of its own time.
        stack_asks(&f.actions,&f.state,f.description,&f.content);actions_sample(&f.actions,&f.state,f.description,.1,nil,&f.content,&f.playback,&f.events,.5)
        want:=f32(.2) if clock==.World else .1
        testing.expectf(t,abs(f.actions.states[0].slots[0].time-want)<1e-5,"%v: the action is at %v s of its clip, want %v",clock,f.actions.states[0].slots[0].time,want)
        layers_advance(&f.playback,&f.state,&f.content,f.description,&f.events,.1,nil);actions_layer_finish(&f.actions,&f.state)
        testing.expectf(t,abs(f.state.stack.layers[0].player.time-want)<1e-5,"%v: the pose is at %v s of its clip, want %v",clock,f.state.stack.layers[0].player.time,want)
    }
}

// What a whole tick of the animation of a rig reads and writes, for a test that plays its actions
// and looks as a game asks for them.
@(private)
Played_Host :: struct {
    problems:core.By_World(core.Problems),
    poses:core.By_World(Rig_Poses),
    characters:Character_Assets,
    skeletons:Skeleton_Assets,
    libraries:Source_Assets,
    skin:Skin_Runtime,
}

@(private)
@(test_world,shared="Played_Host",steps="animation_requests_serve animation_serials_restore animation_poses_sync animation_prepare animation_sample animation_fields animation_constraints animation_place animation_morph")
Played_World :: struct {
    using world:Test_World,
    transforms:core.Table(core.Transform),parents:core.Table(core.Parent),names:core.Table(core.Name),
    meshes:core.Table(erender.Mesh_Renderer),sources:core.Table(Pose_Source),animations:core.Table(Animation),targets:core.Table(Animation_Target),
    progress:core.Table(Animation_Progress),attachments:core.Table(Bone_Attachment),worlds:core.Table(core.World_Transform),
    played:core.Table(Animation_Played),remotes:core.Table(core.Remote),
    clips:core.Table(Clip_Played),
    sockets:core.Table(Attachment_Socket),
    shown:core.Table(core.Pose_Target),
    requests:Animation_Requests,events:Animation_Events,playback:Playback,
    modifiers:Modifier_Runtime,actions:Action_Runtime,motion:Motion_Runtime,
    saved_actions:core.Table(Action_Progress),
    synced:core.Table(Synced_Rig),
    lamps:core.Table(Timeline_Lamp),
    lives:core.Table(erender.Material_Live),
    hiddens:core.Table(erender.Hidden),
    paces:core.Table(core.Own_Pace),
    verticals:core.Table(core.Vertical),
    zone_sets:core.Table(Hit_Zone_Set),
    zone_poses:core.Table(Hit_Zone_Pose),
    reads:core.Table(Pose_Read),
    drivers:core.Table(Camera_Bone_Driver),
    eyes:core.Table(Viewmodel_Eye),
    winds:core.Table(volume.Wind),
    volumes:core.Table(volume.Volume),
    sections:core.Table(scene.Scene_Reference),
    splines:core.Table(volume.Spline),
    morphs:core.Table(Morph_Weights),
    morph_playback:Morph_Playback,
    fields:Field_Playback,
    hierarchy:core.Hierarchy,
    simulation:scene.Simulation_Sources,
    queries:core.World_Queries,
    places:core.Places,
    id:core.World_Id,
    time:core.Time,
    frame:core.Frame_Time,
    clock:core.Clock,
    budget:Animation_Budget_Config,
    settings:Animation_Settings,
}

// A body that stands in its idle leans by an action and turns by its look: each fades in and out
// over its own time, the look turns to a new target over its fade too, the pose turns no faster
// than twice what the action alone turns it, and once both let go the body is back at rest.
@(test)
an_action_and_a_look_over_an_idle_body_fade_in_and_back_to_rest :: proc(t:^testing.T) {
    directory:=base.test_folder(t,"played_fades")
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    library,id:=base.Asset_Id{0x11,0xa1},base.Asset_Id{0x11,0xa2}
    side:=mm.Vec3{1,0,0}
    keys:=[]lib.Keyframe{{time=0,value=lib.quat_vec4(1),ease=.Sine_In_Out},{time=.2,value=lib.quat_vec4(mm.quat_axis_angle(side,-.6)),ease=.Sine_In_Out},{time=.5,value=lib.quat_vec4(mm.quat_axis_angle(side,-.6))}}
    rest:=[]lib.Keyframe{{time=0,value=lib.quat_vec4(1)}}
    clips:=[]asset.Animation_Clip_Desc{{name="idle",tracks={{target="Body",property=.Rotation,keys=rest}}},{name="lean",tracks={{target="Body",property=.Rotation,keys=keys}}}}
    if !testing.expect_value(t,asset.animation_save(fmt.tprintf("%s/lean.anim",directory),&types,{id=library,clips=clips}),asset.Error.None) {return}
    actions:=[]Action_Definition{ACTION_DEFINITION_DEFAULT}
    base.text_set(actions[0].name[:],"Lean");base.text_set(actions[0].clip[:],"lean");actions[0].fade_in,actions[0].fade_out=.2,.2
    aim:=LOOK_CONSTRAINT_DEFAULT;aim.bone=bone_ref("Body");aim.enabled=false
    set:=character_set_make(library);set.actions.actions=actions;set.pose.look={aim}
    if !testing.expect_value(t,character_save(fmt.tprintf("%s/lean.character",directory),&types,id,set),asset.Error.None) {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=directory})) {return}
    defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator};defer host.app_content_destroy(&app)
    w:Played_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    shared:Played_Host
    defer core.world_destroy(test_world_info(&w),.Shared,&shared)
    if !played_attach(t,&w,&shared,&app) {return}
    problems:=core.by_world_get(&shared.problems,w.id)
    rig,body:=core.create(&w.entities),core.create(&w.entities)
    core.add(&w.transforms,rig,core.TRANSFORM_IDENTITY);core.add(&w.transforms,body,core.TRANSFORM_IDENTITY)
    target:=Animation_Target{animation=rig};base.text_set(target.path[:],"Body");core.add(&w.targets,body,target)
    animation:=ANIMATION_DEFAULT;animation.asset=id;core.add(&w.animations,rig,animation)
    test_world_settle(&w)
    DT :: f32(1.0/60)
    // The turn of the body in the tick, in radians per second.
    tick :: proc(w:^Played_World,app:^host.App,body:core.Entity) -> f32 {
        before,_:=core.get(core.read(&w.transforms),body)
        played_tick(w,app)
        after,_:=core.get(core.read(&w.transforms),body)
        return mm.quat_angle(before.rotation,after.rotation)/DT
    }
    for _ in 0..<4 {tick(&w,&app,body)}
    if host.content_animation_pending(&app,library) {host.content_animation_wait(&app,library)}
    for _ in 0..<4 {tick(&w,&app,body)}
    // The action alone: its own turn, its fades included.
    play(&w.requests,rig,"Lean")
    alone:f32
    for _ in 0..<60 {alone=max(alone,tick(&w,&app,body))}
    rested,_:=core.get(core.read(&w.transforms),body)
    // With a look, which turns to another target while it plays and lets go after the action ends.
    look(&w.requests,rig,spatial_point({.6,-.2,-1}),name="Body")
    play(&w.requests,rig,"Lean")
    both:f32
    for i in 0..<110 {
        if i==20 {look(&w.requests,rig,spatial_point({-.6,-.2,-1}),name="Body")}
        if i==70 {look(&w.requests,rig,spatial_point({}),0,"Body")}
        both=max(both,tick(&w,&app,body))
    }
    last,_:=core.get(core.read(&w.transforms),body)
    testing.expectf(t,alone>1,"the action turns the body (%.2f rad/s)",alone)
    testing.expectf(t,mm.quat_angle(rested.rotation,1)<1e-3 && mm.quat_angle(last.rotation,1)<1e-3,"the body is back at rest: %v %v",rested.rotation,last.rotation)
    testing.expectf(t,both<=2*alone,"with the look the body turns at most twice as fast as the action alone turns it: %.2f against %.2f rad/s",both,alone)
    testing.expect_value(t,problems.count,0)
}

// Where an action would end (its exit, or the end of its last section) its wrap ends it, plays the
// span it is in again from its start, or keeps its last pose; one that loops or holds plays until a
// stop. interrupt ends at half of its walk (1 s) and attack in its section recover (1 to 1.5 s).
@(test)
an_action_ends_loops_or_holds_where_it_would_end_by_its_wrap :: proc(t:^testing.T) {
    Case :: struct {wrap:Action_Wrap,action,section:string,times:[4]f32,ticks:int,sections:int}
    cases:=[?]Case{
        {.Once,"interrupt","",{.3,.6,.9,1},4,0},
        {.Loop,"interrupt","",{.3,.6,.9,.2},4,0},
        {.Hold,"interrupt","",{.3,.6,.9,1},4,0},
        {.Once,"attack","recover",{1.3,1.5,0,0},2,1},
        {.Loop,"attack","recover",{1.3,1.1,1.4,1.2},4,3},
        {.Hold,"attack","recover",{1.3,1.5,1.5,1.5},4,1},
    }
    for c in cases {
        profile:=action_test_profile();defer action_profile_free(&profile)
        for &action in profile.actions {
            action.wrap=c.wrap
            action.root_motion,action.body_move,action.no_collide=.In_Place,.Override,true
        }
        profile.actions[1].exit=.5
        f:Action_Test
        if !action_test_init(t,&f,profile,loop=false) {return}
        defer action_test_destroy(&f)
        f.content.roots=make([]asset.Animation_Root,1)
        defer delete(f.content.roots)
        base.text_set(f.content.roots[0].bone[:],"hip")
        f.content.roots[0].translation=true
        play(&f.requests,f.entity,c.action,c.section)
        if !testing.expect(t,action_test_prepare(&f)) {return}
        ended,sections:=0,0
        for tick in 0..<c.ticks {
            if tick>0 {clear(&f.events.items)}
            stack_step(&f.actions,&f.state,f.description,&f.content,&f.playback,&f.events,.3)
            stack_root(&f.state,&f.content,f.description)
            held:=tick>0 && c.times[tick]==c.times[tick-1]
            testing.expect_value(t,f.state.body_motion.no_collide,!held)
            ended+=count(&f.events,.Ended);sections+=count(&f.events,.Section)
            slot:=f.actions.states[0].slots[0]
            if slot.finishing {continue}
            testing.expectf(t,abs(slot.time-c.times[tick])<1e-4,"%v %s, tick %d: at %f s, want %f",c.wrap,c.action,tick,slot.time,c.times[tick])
        }
        testing.expectf(t,ended==(1 if c.wrap==.Once else 0) && sections==c.sections,"%v %s: %d ended, %d sections, want %d",c.wrap,c.action,ended,sections,c.sections)
        if c.wrap==.Once {continue}
        // A stop ends one that loops or holds.
        stop(&f.requests,f.entity,c.action)
        testing.expect(t,action_test_prepare(&f))
        stack_step(&f.actions,&f.state,f.description,&f.content,&f.playback,&f.events,.3)
        stack_root(&f.state,&f.content,f.description)
        testing.expect_value(t,f.state.body_motion,Body_Motion{})
        testing.expectf(t,count(&f.events,.Interrupted)+count(&f.events,.Ended)==1,"%v %s: a stop ends it",c.wrap,c.action)
    }
}

@(test)
an_action_of_the_whole_body_hides_what_plays_over_it_but_what_it_keeps_and_other_actions :: proc(t:^testing.T) {
    content:host.Content_Animation
    state:=layer_fixture(t,&content)
    defer lib.library_destroy(&content.lib)
    defer playing_free(&state)
    profile:=action_test_profile()
    delete(profile.sections)
    profile.sections=nil
    profile.layers=make([]Stack_Layer,2)
    profile.layers[0]=test_stack_layer("wave",name="Arm")
    profile.layers[1]=test_stack_layer("wave",name="Coat")
    base.text_set(profile.actions[1].layer[:],"Arm")
    first:=&profile.actions[0]
    first.keep_layers={.Aim}
    first.weight,first.fade_in,first.fade_out,first.wrap=.6,.2,.2,.Hold
    actions:Action_Runtime
    defer action_runtime_free(&actions)
    action_test_plan(&actions,{profile=profile})
    action_test_add_state(&actions,{entity=state.entity,plan=0})
    active:=action_state(&actions,state.entity)
    playback:Playback
    defer playback_free(&playback)
    events:Animation_Events
    defer delete(events.items)
    if !testing.expect(t,action_ask(&actions,active,0,-1,false,0,false,&playback,&events,nil) &&
        action_ask(&actions,active,1,-1,false,0,false,&playback,&events,nil)) {return}
    for want in ([2]f32{.7,.4}) {
        stack_step(&actions,&state,ANIMATION_DEFAULT,&content,&playback,&events,.1)
        for kind in Suppressed_Layer {
            share:=want if kind in (Layer_Suppression{.Layers,.Blend_Spaces,.Look,.Grounding}) else 1
            testing.expect(t,abs(suppression_share(&state,kind)-share)<1e-5)
        }
        testing.expect(t,abs(layer_share(state.stack,0)-first.weight)<1e-5)
        testing.expect_value(t,layer_share(state.stack,1),f32(1))
        testing.expect(t,abs(layer_share(state.stack,2)-want)<1e-5)
        // One that yields is hidden with what the layers play by themselves.
        state.stack.asked[1].yields=true
        testing.expect(t,abs(layer_share(state.stack,1)-want)<1e-5)
        state.stack.asked[1].yields=false
    }
    testing.expect(t,action_ask(&actions,active,0,-1,true,0,false,&playback,&events,nil))
    for want in ([2]f32{.7,1}) {
        stack_step(&actions,&state,ANIMATION_DEFAULT,&content,&playback,&events,.1)
        testing.expect(t,abs(suppression_share(&state,.Look)-want)<1e-5)
        actions_finish(&actions,&playback,.1)
    }
}

@(test)
aim_and_other_spaces_can_be_kept_independently :: proc(t:^testing.T) {
    space:=Blend_Info{}
    base.text_set(space.name[:],"offset")
    layers:=[2]Stack_Layer{{space=space.name,aim=true},{space=space.name}}
    plan:=Action_Plan{profile={layers=layers[:]}}
    testing.expect(t,action_plan_bind(&plan,{spaces={space}}))
    state:Playing;defer playing_free(&state)
    stack:=stack_make(&state)
    for layer,i in plan.layers[:2] {
        stack.asked[i+1]=layer
        stack.layers[i+1].weight=1
    }
    Case :: struct {keep:Layer_Suppression,aim,other,feet:f32}
    for c in ([?]Case{{{.Aim,.Look},1,0,0},{{.Blend_Spaces,.Grounding},0,1,1}}) {
        stack.asked[0]={weight=1,suppress_layers=ACTION_HIDES-c.keep}
        suppression_advance(stack,1,.1)
        testing.expect_value(t,layer_share(stack,1),c.aim)
        testing.expect_value(t,layer_share(stack,2),c.other)
        testing.expect_value(t,stack.suppression[.Grounding],c.feet)
    }
}

@(test)
action_windows_are_sized_from_the_clip_and_copied_for_rollback :: proc(t:^testing.T) {
    content:host.Content_Animation
    state:=layer_fixture(t,&content)
    defer lib.library_destroy(&content.lib)
    defer playing_free(&state)
    profile:=action_test_profile()
    delete(profile.sections)
    profile.sections=nil
    SPANS :: 24
    content.lib.markers=make([]lib.Marker,SPANS)
    content.lib.marker_count=SPANS
    content.lib.clips[0].marker_count=SPANS
    content.markers=make([]host.Content_Marker,SPANS)
    defer delete(content.markers)
    for &marker,i in content.lib.markers {
        marker={time=.1,id=u32(i),duration=.4}
        content.markers[i].name=base.name_hash(fmt.tprintf("window %d",i))
    }
    actions:Action_Runtime
    defer action_runtime_free(&actions)
    action_test_plan(&actions,{profile=profile})
    action_test_add_state(&actions,{entity=state.entity,plan=0})
    active:=action_state(&actions,state.entity)
    playback:Playback
    defer playback_free(&playback)
    events:Animation_Events
    defer delete(events.items)
    testing.expect(t,action_ask(&actions,active,0,-1,false,0,false,&playback,&events,nil))
    stack_step(&actions,&state,ANIMATION_DEFAULT,&content,&playback,&events,.2)
    testing.expect_value(t,count(&events,.Span_Begin),SPANS)
    testing.expect(t,core.value_flat(type_info_of(Action_State)))
    testing.expect(t,core.value_flat(type_info_of(Action_Window)))
    snapshot:Action_Runtime
    defer action_runtime_free(&snapshot)
    if !testing.expect(t,core.value_copy(&snapshot,&actions,type_info_of(Action_Runtime))) {return}
    clear(&events.items)
    tracking:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracking,context.allocator)
    defer mem.tracking_allocator_destroy(&tracking)
    copy:Action_Runtime
    defer action_runtime_free(&copy)
    {
        context.allocator=mem.tracking_allocator(&tracking)
        if !testing.expect(t,action_runtime_copy(&copy,&actions)) {return}
        before:=tracking.total_allocation_count
        for _ in 0..<8 {testing.expect(t,action_runtime_copy(&copy,&actions))}
        testing.expect_value(t,tracking.total_allocation_count,before)
    }
    testing.expect(t,core.value_equal(&copy,&snapshot,type_info_of(Action_Runtime)))
    saved:=context
    context.allocator=runtime.nil_allocator()
    stack_step(&actions,&state,ANIMATION_DEFAULT,&content,&playback,&events,.4)
    context=saved
    testing.expect_value(t,count(&events,.Span_End),SPANS)
    for &marker in content.markers {
        testing.expect(t,span_open(&snapshot,state.entity,marker.name))
        testing.expect(t,!span_open(&actions,state.entity,marker.name))
    }
}

@(test)
action_snapshots_reuse_plans_even_when_a_revision_change_moves_a_plan :: proc(t:^testing.T) {
    src,dst:Action_Runtime
    defer action_runtime_free(&src)
    defer action_runtime_free(&dst)
    for i in 1..=2 {
        action_test_plan(&src,{asset={0,u64(i)},revision=1,profile=action_test_profile()})
    }
    if !testing.expect(t,action_runtime_copy(&dst,&src)) {return}
    retained:=raw_data(dst.plans[0].profile.actions)
    src.plans[0],src.plans[1]=src.plans[1],src.plans[0]
    src.plans[0].revision+=1
    src.plans[0].profile.actions[0].speed=2
    action_test_add_state(&src,{entity=core.entity_make(1,1),plan=0})
    failure:=Runtime_Allocation_Failure{owner=dst.plans.allocator,remaining=1}
    dst.plans.allocator={procedure=runtime_failure_allocator,data=&failure}
    testing.expect(t,!action_runtime_copy(&dst,&src))
    testing.expect(t,len(dst.states)==0 && len(dst.rows)==0 && len(dst.plans)==2 &&
        raw_data(dst.plans[0].profile.actions)==retained && dst.plans[1].revision==1)
    dst.plans.allocator=failure.owner
    if !testing.expect(t,action_runtime_copy(&dst,&src)) {return}
    testing.expect(t,core.value_equal(&dst,&src,type_info_of(Action_Runtime)))
    testing.expect(t,raw_data(dst.plans[1].profile.actions)==retained)
    testing.expect(t,raw_data(dst.plans[0].profile.actions)!=raw_data(src.plans[0].profile.actions))
}

@(test)
large_action_profiles_bind_only_the_rows_they_author :: proc(t:^testing.T) {
    definitions:=[ACTION_CAPACITY+1]Action_Definition{}
    for &action,i in definitions {
        action=ACTION_DEFINITION_DEFAULT
        base.text_set(action.name[:],fmt.tprintf("action%d",i))
        base.text_set(action.clip[:],"walk")
    }
    for size in ([4]int{1,65,ACTION_CAPACITY,ACTION_CAPACITY+1}) {
        profile:=Action_Profile{actions=definitions[:size]}
        valid:=action_profile_check(profile)
        testing.expect_value(t,valid,size<=ACTION_CAPACITY)
        if !valid {continue}
        plan:=Action_Plan{profile=profile}
        defer {delete(plan.slots);delete(plan.names);delete(plan.sections)}
        if !testing.expect(t,action_plan_bind(&plan,action_test_set(profile))) {continue}
        testing.expect_value(t,len(plan.names),size)
        testing.expect_value(t,len(plan.slots),size)
        testing.expect_value(t,len(plan.sections),0)
        testing.expect_value(t,plan.names[size-1].name,base.name_hash(base.text_get(definitions[size-1].name[:])))
    }
}

// A history keyframe clones the profile slices into its own counted allocator. Destroying
// it under the application allocator must release them through the owner of the copy.
@(test)
action_plans_in_a_keyframe_are_freed_by_the_keyframe :: proc(t:^testing.T) {
    live,saved:Action_Runtime
    defer action_runtime_free(&live)
    append(&live.plans,Action_Plan{profile=action_test_profile()})
    counted:base.Counted
    base.counted_init(&counted,context.allocator)
    {
        context.allocator=base.counted_allocator(&counted)
        testing.expect(t,core.value_copy(&saved,&live,type_info_of(Action_Runtime)))
    }
    testing.expect(t,base.counted_bytes(&counted)>0)
    action_runtime_free(&saved)
    testing.expect_value(t,base.counted_bytes(&counted),i64(0))
}

// The slot carries names across a reordered set. Crossing the end of an
// already open window emits its end exactly once, even with a stop pending.
@(test)
saved_actions_rebind_sections_and_resume_inside_a_window :: proc(t:^testing.T) {
    w:Progress_Save_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    entity:=core.create(&w.entities)
    description:=ANIMATION_DEFAULT
    description.asset={3,4}
    core.add(&w.ids,entity,{7})
    core.add(&w.animations,entity,description)
    test_world_settle(&w)

    profile:=action_test_profile()
    defer action_profile_free(&profile)
    profile.actions[0].cancel=.Finish_Section
    cache:Character_Assets
    defer character_assets_free(&cache)
    test_character_seed(&cache,description.asset,action_test_set(profile))
    assets:host.Assets
    test_character_register(&assets,description.asset)
    defer test_registry_free(&assets)
    app:=host.App{info=&w.made_of,allocator=context.allocator}
    defer delete(app.worlds)
    content:host.Content_Animation
    state:=layer_fixture(t,&content)
    defer lib.library_destroy(&content.lib)
    defer playing_free(&state)
    state.entity,state.asset=entity,content.id
    action_test_spans(&content)
    defer action_test_spans_free(&content)
    requests:Animation_Requests
    defer core.value_free(&requests,type_info_of(Animation_Requests))
    events:Animation_Events
    defer delete(events.items)
    problems:core.Problems
    requests.play_serial=50
    serial_played:=play(&requests,entity,"attack",next_clip="run")
    for tick in 0..<3 {
        clear(&events.items)
        if tick==1 {stop(&requests,entity,"attack")}
        app.assets=&assets
        if !testing.expect(t,actions_prepare(&w.actions,&requests,&cache,core.read(&w.animations),
            &w.playback,&events,&app,core.read(&w.remotes),&w.played,
            {playing=true,dt=.1,tick=u64(tick+1)},&problems,saved=&w.saved_actions)) {return}
        app.assets=nil
        test_world_settle(&w)
        if tick==0 {
            stack_step(&w.actions,&state,description,&content,&w.playback,&events,.1,&problems)
            testing.expect_value(t,count(&events,.Span_Begin),1)
            continue
        }
        if tick==1 {
            out:serial.Writer
            serial.writer_init(&out)
            defer serial.writer_destroy(&out)
            ref:=test_world_ref(&w)
            if !testing.expect_value(t,save.capture(ref,nil,context.allocator,&out),save.Error.None) {return}
            testing.expect(t,!core.has(&w.saved_actions,entity) && core.has(&w.played,entity))
            if !testing.expect_value(t,save.restore(ref,&app,serial.writer_bytes(&out)),save.Error.None) {return}
            entity=core.entity_of(&w.entities,7)
            testing.expect(t,len(w.actions.states)==0 && len(w.actions.plans)==0)
            testing.expect(t,core.has(&w.saved_actions,entity) && !core.has(&w.played,entity))
            core.value_free(&requests,type_info_of(Animation_Requests))
            requests={}
            requests.preview,w.playback.previewed=true,true
            motion:Motion_Runtime
            modifiers:Modifier_Runtime
            animation_requests_serve(&requests,{},&problems,&w.playback,&w.actions,
                {playing=true},&events,&modifiers,core.ref(&cache),&motion,core.read(&w.animations))
            animation_serials_restore(&w.actions,core.read(&w.saved_actions),&requests,&problems)
            testing.expect_value(t,requests.play_serial,serial_played)
            testing.expect_value(t,play_at(&requests,entity,"attack",.1),serial_played)
            fresh:=play(&requests,entity,"interrupt")
            testing.expect(t,fresh>serial_played)
            clear(&requests.plays.items)
            playing_start(&state)
            state.entity=entity
            profile.actions[0],profile.actions[1]=profile.actions[1],profile.actions[0]
            profile.sections[0],profile.sections[1]=profile.sections[1],profile.sections[0]
            for &section in profile.sections {section.action=1}
            profile.sections[1].next=0
            continue
        }
        at,section,ok:=action_playing(core.ref(&w.actions),entity,"attack")
        if !testing.expect(t,ok && at==.1 && section==base.name_hash("windup")) {return}
        testing.expect(t,!core.has(&w.saved_actions,entity))
        slot:=&action_state(&w.actions,entity).slots[0]
        testing.expect_value(t,slot.serial,serial_played)
        testing.expect(t,slot.action==1 && slot.section==1 && slot.origin_section==1)
        testing.expect(t,slot.cancel_pending && slot.next_clip==base.name_hash("run") && slot.elapsed==at)
        stack_step(&w.actions,&state,description,&content,&w.playback,&events,.2,&problems)
        testing.expect_value(t,len(events.items),2)
        testing.expect_value(t,count(&events,.Span_End),1)
        for event in events.items {testing.expect_value(t,event.serial,serial_played)}
        testing.expect_value(t,count(&events,.Interrupted),1)
        testing.expect_value(t,problems.count,0)
    }
}

@(test)
saved_actions_wait_for_the_set_and_reject_stale_names_and_clocks :: proc(t:^testing.T) {
    w:Progress_Save_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    e:=core.create(&w.entities)
    character:=base.Asset_Id{3,4}
    core.add(&w.animations,e,Animation{asset=character})
    action_test_plan(&w.actions,{asset=character,profile=action_test_profile()})
    action_test_add_state(&w.actions,{entity=e,plan=0,retry=true})
    attack:=base.name_hash("attack")
    for slot in ([]Saved_Action{{action=base.name_hash("gone")},
        {action=attack,section=base.name_hash("missing")},{action=attack,time=-1}}) {
        progress:=Action_Progress{character=character}
        progress.slots[0]=slot
        core.add(&w.saved_actions,e,progress)
        test_world_settle(&w)
        problems:core.Problems
        w.actions.states[0].retry=true
        action_progress_resume(&w.actions,&w.saved_actions,core.read(&w.animations),&problems)
        testing.expect(t,core.world_prepare_save(test_world_ref(&w)))
        test_world_settle(&w)
        testing.expect(t,core.has(&w.saved_actions,e) && problems.count==0)
        w.actions.states[0].retry=false
        action_progress_resume(&w.actions,&w.saved_actions,core.read(&w.animations),&problems)
        test_world_settle(&w)
        testing.expect(t,!core.has(&w.saved_actions,e) && !w.actions.states[0].slots[0].active)
        testing.expect(t,core.problem_find(&problems,e,"animation.action_restore")!=nil)
    }
    progress:=Action_Progress{character=character}
    progress.slots[0]={action=attack}
    core.add(&w.saved_actions,e,progress)
    test_world_settle(&w)
    w.actions.serial=17
    action_progress_resume(&w.actions,&w.saved_actions,core.read(&w.animations),nil)
    testing.expect(t,w.actions.serial==18 && w.actions.states[0].slots[0].serial==18)
}

@(test)
an_action_serial_only_stops_its_own_play_and_events_keep_that_serial :: proc(t:^testing.T) {
    profile:=action_test_profile()
    defer action_profile_free(&profile)
    profile.actions[0].keep_layers={.Aim,.Grounding,.Blend_Spaces}
    profile.span_suppressions=make([]Action_Span_Suppression,2)
    for span,i in ([2]string{"windup","contact"}) {
        rule:=&profile.span_suppressions[i]
        base.text_set(rule.span[:],span)
        rule.suppress_layers={.Grounding} if i==0 else {.IK}
    }
    f:Action_Test
    if !action_test_init(t,&f,profile) {return}
    defer action_test_destroy(&f)
    problems:core.Problems
    first:=play(&f.requests,f.entity,"attack")
    next:=play(&f.requests,f.entity,"attack")
    testing.expect(t,first!=0 && next>first)
    stop(&f.requests,f.entity,"attack",first)
    stop(&f.requests,f.entity,"interrupt",next)
    stop(&f.requests,f.entity,serial=first)
    if !testing.expect(t,action_test_prepare(&f,&problems)) {return}
    active,playing:=action_serial(core.ref(&f.actions),f.entity,"attack")
    testing.expect(t,playing && active==next && problems.count==0)
    for want in ([3]Layer_Suppression{{.Layers,.Look,.Grounding,.IK},{.Layers,.Look,.Grounding},{.Layers,.Look}}) {
        stack_step(&f.actions,&f.state,f.description,&f.content,&f.playback,&f.events,.1)
        testing.expect_value(t,f.state.stack.asked[0].suppress_layers,want)
    }
    testing.expect(t,count(&f.events,.Started)==1 && count(&f.events,.Marker)==1)
    for event in f.events.items {testing.expect_value(t,event.serial,next)}
    testing.expect_value(t,play_at(&f.requests,f.entity,"attack",.4),next)
    stop(&f.requests,f.entity,serial=next)
    stop(&f.requests,f.entity,"attack",next)
    testing.expect(t,action_test_prepare(&f,&problems))
    _,still:=action_serial(core.ref(&f.actions),f.entity,"attack")
    testing.expect(t,!still && problems.count==0 && count(&f.events,.Interrupted)==1)
    testing.expect(t,play_at(&f.requests,f.entity,"attack",0)>next)
}

@(test)
action_replacement_and_a_fresh_world_both_ignore_the_old_serial :: proc(t:^testing.T) {
    f:=new(Played_Fixture)
    defer free(f)
    defer played_fixture_free(f)
    if !played_fixture(t,f,"played_serial") {return}
    first:=play(&f.requests,f.rig,"Climb")
    played_tick(&f.w,&f.app)
    second:=play(&f.requests,f.rig,"Climb")
    played_tick(&f.w,&f.app)
    if !testing.expect(t,first!=0 && second>first) {return}
    // Save preparation writes derived rows only in the snapshot.
    snapshot:Played_World
    if !test_world_init(t,&snapshot) {return}
    defer test_world_destroy(&snapshot)
    if !testing.expect(t,test_world_copy(&snapshot,&f.w) &&
        action_runtime_save_prepare(&snapshot.actions,test_world_ref(&snapshot))) {return}
    test_world_settle(&snapshot)
    progress,saved:=core.get(&snapshot.saved_actions,f.rig)
    if !testing.expect(t,saved && progress.slots[0].serial==second) {return}
    restored:Played_World
    if !test_world_init(t,&restored) {return}
    defer test_world_destroy(&restored)
    restored.id,restored.time,restored.frame={index=1,generation=1},f.time,f.frame
    if !testing.expect(t,core.world_attach(test_world_info(&restored),&restored,&f.shared,context.allocator)) {return}
    e:=core.create(&restored.entities)
    core.add(&restored.transforms,e,core.TRANSFORM_IDENTITY)
    core.add(&restored.meshes,e,{mesh=f.mesh})
    core.add(&restored.animations,e,core.at(&f.animations,0))
    core.add(&restored.saved_actions,e,progress)
    test_world_settle(&restored)
    set(&restored.requests,e,"climbing",1)
    motion_target(&restored.requests,e,"ledge",spatial_point({4,0,0}))
    for w in ([2]^Played_World{&f.w,&restored}) {
        actor:=core.entity_at(&w.animations,0)
        stop(&w.requests,actor,"Climb",first)
        played_tick(w,&f.app)
        serial,active:=action_serial(core.ref(&w.actions),actor,"Climb")
        elapsed,_,playing:=action_playing(core.ref(&w.actions),actor,"Climb")
        testing.expect(t,active && serial==second && playing && elapsed>progress.slots[0].time)
        testing.expect(t,!core.has(&w.saved_actions,actor))
        stop(&w.requests,actor,serial=second)
        played_tick(w,&f.app)
        _,active=action_serial(core.ref(&w.actions),actor,"Climb")
        problems:=core.by_world_get(&f.shared.problems,w.id)
        testing.expectf(t,!active && problems.count==0,"%s",base.text_get(problems.entries[0].text[:]))
        testing.expect(t,play(&w.requests,actor,"Climb")>second)
    }
}

@(test)
a_clip_span_fades_grounding_and_all_ik_solvers_out_and_back :: proc(t:^testing.T) {
    content:host.Content_Animation
    fixture:=layer_fixture(t,&content)
    defer playing_free(&fixture)
    defer lib.library_destroy(&content.lib)
    motion_test_spans(&content,{"lift",.2,.6})
    defer delete(content.markers)
    profile:=action_test_profile()
    delete(profile.sections)
    profile.sections=nil
    profile.actions[0].fade_in,profile.actions[0].keep_layers=.2,ACTION_HIDES
    profile.span_suppressions=make([]Action_Span_Suppression,1)
    rule:=&profile.span_suppressions[0]
    base.text_set(rule.span[:],"lift")
    rule.suppress_layers={.Grounding,.IK}
    actions:Action_Runtime
    defer action_runtime_free(&actions)
    action_test_plan(&actions,{profile=profile})
    rig:=fixture.entity
    action_test_add_state(&actions,{entity=rig,plan=0})
    state:=rig_test_state(rig,4,.5)
    defer playing_free(&state)
    playback:Playback
    defer playback_free(&playback)
    events:Animation_Events
    defer delete(events.items)
    problems:core.Problems
    transforms:core.Table(core.Transform)
    defer core.table_destroy(&transforms)
    core.table_append(&transforms,rig,core.TRANSFORM_IDENTITY)
    ik:=IK_CONSTRAINT_DEFAULT
    ik.root,ik.joint,ik.end=bone_ref("joint1"),bone_ref("joint2"),bone_ref("joint3")
    ik.target=spatial_definition_point({.4,.6,0})
    multi:=MULTI_IK_CONSTRAINT_DEFAULT
    multi.root=ik.root
    effector:=MULTI_IK_EFFECTOR_DEFAULT
    effector.bone,effector.target=ik.end,ik.target
    multi.effectors={effector}
    spline:=rig_shapes_spline({{0,0,0},{.4,.5,0},{.4,1,0},{0,1.5,0}})
    leg:=GROUNDED_LEG_DEFAULT
    leg.hip,leg.knee,leg.foot=ik.root,ik.joint,ik.end
    leg.pole_offset={0,0,1}
    feet:=FOOT_GROUNDING_DEFAULT
    feet.legs,feet.adjust_body,feet.blend_time={leg},false,0
    ground:=Grounding_Inputs{problems=&problems,transforms=core.read(&transforms)}
    ground.ground.probe=proc(user:rawptr,origin,direction:[3]f32,length,radius:f32,
        ignore:core.Entity,mask:u32) -> (core.World_Hit,bool) {
        return {point={0,.9,0},normal={0,1,0}},direction.y== -1
    }
    runtime:Modifier_Runtime
    defer modifier_runtime_free(&runtime)
    cache:Character_Assets
    defer character_assets_free(&cache)
    prepared:=test_modifier_profile(&runtime,&cache,rig,
        {ik={ik},multi_ik={multi},spline_ik={spline},grounding=feet})
    if !testing.expect(t,prepared.row!=nil && action_ask(&actions,&actions.states[0],0,-1,false,
        0,false,&playback,&events,&problems)) {return}
    for want,i in ([?]f32{1,.5,0,0,0,.5,1}) {
        stack_step(&actions,&state,ANIMATION_DEFAULT,&content,&playback,&events,.1,&problems)
        testing.expectf(t,suppression_share(&state,.Grounding)==want &&
            suppression_share(&state,.IK)==want && suppression_share(&state,.Look)==1,"tick %d",i)
        copy(playing_pose(&state,.Local),state.rest[:])
        constraints_apply(&state,&playback,{problems=&problems},&runtime,&transforms,{},.1,ground,
            characters=core.ref(&cache))
        testing.expect_value(t,prepared.grounding[0].record.targets[0].weight,want)
        for valid in ([3]bool{prepared.ik_states[0].diagnostic.valid,
            prepared.multi_states[0].diagnostic.valid,prepared.spline_states[0].diagnostic.valid}) {
            testing.expect_value(t,valid,want>0)
        }
    }
    testing.expectf(t,problems.count==0,"%s",base.text_get(problems.entries[0].text[:]))
}

@(test)
plain_clip_stops_only_its_own_occurrence :: proc(t:^testing.T) {
    f:=new(Played_Fixture)
    defer free(f)
    defer played_fixture_free(f)
    if !played_fixture(t,f,"prop_serial") {return}
    prop:=f.rig
    core.edit(&f.animations,prop).asset=f.walk
    clear(&f.requests.warps.items);clear(&f.requests.values.items)
    for name in ([2]string{"walk",""}) {
        first:=play(&f.requests,prop,"walk")
        played_tick(&f.w,&f.app)
        next:=play(&f.requests,prop,"walk")
        stop(&f.requests,prop,name,first)
        played_tick(&f.w,&f.app)
        state:=constraint_playing(core.ref(&f.playback),prop)
        if !testing.expect(t,state!=nil && state.playing && next>first && state.clip_serial==next) {return}
        testing.expect_value(t,action_requested_serial(&f.requests,prop,base.name_hash("walk")),next)
        stop(&f.requests,prop,"other",next)
        played_tick(&f.w,&f.app)
        testing.expect(t,state.playing && state.time>f.time.dt)
        stop(&f.requests,prop,name,next)
        played_tick(&f.w,&f.app)
        testing.expect(t,!state.playing && state.clip_serial==0 && len(f.requests.playing)==0)
    }
    play(&f.requests,prop,"walk")
    for _ in 0..<62 {played_tick(&f.w,&f.app)}
    testing.expect(t,f.playback.states[0].ended && f.playback.states[0].clip_serial==0 &&
        len(f.requests.playing)==0)
    testing.expect_value(t,core.by_world_get(&f.shared.problems,f.id).count,0)
}

@(test)
interleaved_action_windows_follow_their_owners_on_resize_and_release :: proc(t:^testing.T) {
    actions:Action_Runtime
    defer action_runtime_free(&actions)
    for i in 1..=3 {action_test_add_state(&actions,{entity=core.entity_make(i,1)})}
    Step :: struct {rig,slot,count:int}
    for step in ([]Step{{0,0,2},{1,2,4},{0,1,3},{2,0,2},{1,2,0},{0,0,5},{0,1,1},{0,0,0}}) {
        state:=&actions.states[step.rig]
        slot:=&state.slots[step.slot]
        if !testing.expect(t,action_windows_size(&actions,state,slot,step.count)) {return}
        for &window in actions.windows[slot.window_start:][:slot.window_count] {
            window.name=u64(state.entity)+u64(step.slot)
        }
        for window,i in actions.windows {
            owner:=action_state(&actions,window.entity)
            range:=owner.slots[window.slot]
            testing.expect(t,i>=range.window_start && i<range.window_start+range.window_count &&
                window.name==u64(owner.entity)+u64(window.slot))
        }
    }
}

@(test)
reload_retires_only_missing_windows_and_the_last_sample_keeps_suppression :: proc(t:^testing.T) {
    content:host.Content_Animation
    state:=layer_fixture(t,&content)
    defer lib.library_destroy(&content.lib)
    defer playing_free(&state)
    action_test_spans(&content)
    defer action_test_spans_free(&content)
    profile:=action_test_profile()
    profile.span_suppressions=make([]Action_Span_Suppression,2)
    for &rule,i in profile.span_suppressions {
        rule.action=1
        rule.span=profile.sections[i].name
        rule.suppress_layers={.Grounding}
    }
    testing.expect(t,action_profile_check(profile))
    profile.span_suppressions[1].suppress_layers={}
    testing.expect(t,!action_profile_check(profile))
    profile.span_suppressions[1]=profile.span_suppressions[0]
    testing.expect(t,!action_profile_check(profile))
    profile.span_suppressions[1].span=profile.sections[1].name
    profile.actions[1].exit=.125
    actions:Action_Runtime
    defer action_runtime_free(&actions)
    action_test_plan(&actions,{profile=profile})
    action_test_add_state(&actions,{entity=state.entity,plan=0})
    active:=action_state(&actions,state.entity)
    playback:Playback
    defer playback_free(&playback)
    events:Animation_Events
    defer delete(events.items)
    testing.expect(t,action_ask(&actions,active,1,-1,false,0,false,&playback,&events,nil))
    stack_step(&actions,&state,ANIMATION_DEFAULT,&content,&playback,&events,.15)
    testing.expect_value(t,count(&events,.Span_Begin),2)
    clear(&events.items)
    content.generation+=1
    content.markers[1].name=base.name_hash("renamed")
    stack_step(&actions,&state,ANIMATION_DEFAULT,&content,&playback,&events,0)
    testing.expect(t,count(&events,.Span_End)==1 && count(&events,.Span_Begin)==1 &&
        events.items[0].name==base.name_hash("contact"))
    clear(&events.items)
    content.lib.markers[2].duration=0
    stack_step(&actions,&state,ANIMATION_DEFAULT,&content,&playback,&events,0)
    testing.expect(t,count(&events,.Span_End)==1 && count(&events,.Span_Begin)==0 &&
        events.items[0].name==base.name_hash("renamed"))
    stack_step(&actions,&state,ANIMATION_DEFAULT,&content,&playback,&events,.1)
    testing.expect(t,active.slots[0].finishing && suppression_share(&state,.Grounding)==0)
    stack_step(&actions,&state,ANIMATION_DEFAULT,&content,&playback,&events,.1)
    testing.expect_value(t,suppression_share(&state,.Grounding),f32(.5))
}
