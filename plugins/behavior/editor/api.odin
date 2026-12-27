package behavior_editor

import "core:fmt"
import "core:math/linalg"
import "mirai:core"
import "mirai:editor"
import "mirai:editor/api"
import "mirai:host"
import "mirai:std/ai"
import "mirai:std/base"
import behavior "plugins:behavior/runtime"
import nav "plugins:navigation/runtime"
import locomotion "plugins:locomotion/runtime"
import phys "plugins:physics/runtime"

@(storage)
Behavior_Api :: struct {provider:editor.Api_Provider}

BEHAVIOR_API_DEFAULT :: Behavior_Api{provider={register=register}}

Entity_Params :: struct {
    entity:editor.Api_Entity_Text `mirai:"text,entity"`,
}

Perception_Params :: struct {
    entity:editor.Api_Entity_Text `mirai:"text,entity"`,
    subject:editor.Api_Entity_Text `mirai:"text,entity,optional,label=A Perceivable to tell why it sees it or not now"`,
}

Inspect_Params :: struct {
    entity:editor.Api_Entity_Text `mirai:"text,entity"`,
    subject:editor.Api_Entity_Text `mirai:"text,entity,optional,label=Check sight and memory"`,
    explain:bool `mirai:"optional,label=Watch this agent and read recent live decisions"`,
}

Query_Params :: struct {
    entity:editor.Api_Entity_Text `mirai:"text,entity,label=The querier"`,
    layout:behavior.Place_Layout `mirai:"optional"`,
    around:editor.Api_Entity_Text `mirai:"text,entity,optional,label=Around this entity; omitted: around the querier, or point"`,
    point:[3]f32 `mirai:"optional"`,
    inner:f32 `mirai:"optional,min=0,unit=m"`,
    outer:f32 `mirai:"optional,min=0,unit=m"`,
    rings:u8 `mirai:"optional,min=1,max=16"`,
    per_ring:u8 `mirai:"optional,min=1,max=64"`,
    arc:f32 `mirai:"optional,min=0,unit=rad,label=Of the rings, centered on where the center faces; 0: all around"`,
    spacing:f32 `mirai:"optional,min=0.1,unit=m"`,
    entities:[behavior.PLACE_ENTITIES]editor.Api_Entity_Text `mirai:"text,entity,optional,label=The candidates of the layout Entities"`,
    teams:behavior.Teams `mirai:"optional,label=The teams whose Perceivables are the candidates of the layouts Perceivables and Remembered"`,
    use:behavior.Smart_Use `mirai:"optional,label=The use whose offers of smart objects are the candidates of the layout Offers"`,
    priority:u8 `mirai:"optional,label=The claim priority the querier takes the offers of the layout Offers at"`,
    from:editor.Api_Entity_Text `mirai:"text,entity,optional,label=Whom the tests measure from; omitted: the querier"`,
    nearer:bool `mirai:"optional,label=Prefer places nearer to the querier"`,
    sight_layers:phys.Collision_Layers `mirai:"optional,label=Collision layers that block sight"`,
    hidden:bool `mirai:"optional,label=Prefer places 'from' does not see (cover by a ray)"`,
    seen:bool `mirai:"optional,label=Prefer places 'from' sees"`,
    covered:bool `mirai:"optional,label=Prefer places the influence maps measure as covered from 'from'"`,
    reachable:bool `mirai:"optional,label=Only places the querier can walk to, nearer by the way first"`,
    threat:behavior.Teams `mirai:"optional,label=Prefer places where the influence of these teams is low"`,
    allies:behavior.Teams `mirai:"optional,label=Prefer places where the influence of these teams is high"`,
    keep:u8 `mirai:"optional,min=1,max=8"`,
    explain:bool `mirai:"optional,label=Also every candidate, with what each test measured and scored and the test that vetoed it"`,
}

Influence_Params :: struct {
    point:[3]f32,
    from:[3]f32 `mirai:"optional,label=Whom the cover is measured from"`,
}

Minds_Result :: struct {minds:[]Mind_Result}
Mind_Result :: struct {
    name:string,
    actions:[]string,
    agents:int `mirai:"label=Mind_Agents of the shown world that run it"`,
}

Navigation_Result :: struct {
    state:string `mirai:"label=The nav.agent path state. Waiting can follow an old path while the new one is pending"`,
    ready:bool `mirai:"label=Whether nav.status has initialized the meshes"`,
    far:bool,
    class:[32]u8 `mirai:"text,optional"`,
    target:base.Entity_Id `mirai:"optional"`,
    goal:[3]f32,
    partial:bool,
    wall_against_motion:bool `mirai:"label=The character touches a wall facing against its requested path velocity"`,
}

Inspect_Result :: struct {
    navigation:Navigation_Result `mirai:"optional"`,
    perception:Perception_Result `mirai:"optional"`,
    perceiver:bool,
    sequence:Sequence_Result `mirai:"optional"`,
    explain:Decision_Explain_Result `mirai:"optional"`,
    mind:string,
    note:string `mirai:"optional,label=Why nothing else is told"`,
    ticks:u64 `mirai:"optional"`,
    running:Frame_Result `mirai:"optional,label=The action it runs; left out with none"`,
    step:Frame_Result `mirai:"optional,label=The step of the action it runs; left out with none"`,
    score,commit:f32 `mirai:"optional"`,
    proposals:[]Proposal_Result `mirai:"optional,label=The best of its last decision"`,
    exits:[]Exit_Result `mirai:"optional,label=Its last exits, the most recent first"`,
}
Sequence_Result :: struct {
    index:int `mirai:"label=Current step, starting at zero"`,
    count:int,
    steps:[]string,
}
Decision_Explain_Result :: struct {
    tick:u64,
    chosen:string,
    standing,keep_margin,commit,threshold:f32,
    interrupted:bool,
    proposals:[]Decision_Proposal_Result,
    recent:[]Recent_Decision `mirai:"label=Live decisions, newest first"`,
}
Recent_Decision :: struct {
    tick:u64,
    chosen:string,
    score,threshold:f32,
    interrupted:bool,
    alternative:Proposal_Result `mirai:"optional"`,
}
Decision_Proposal_Result :: struct {
    action:string,
    score:f32,
    factors:[]Factor_Result,
}
Factor_Result :: struct {
    name:string,
    input,score:f32,
}
Frame_Result :: struct {
    action:string,
    stage:int,
    seconds,stage_seconds:f32 `mirai:"unit=s"`,
    holds:Holds_Result `mirai:"optional,label=What it holds of the claims"`,
}
Holds_Result :: struct {
    target:base.Entity_Id,
    what:int,
}
Proposal_Result :: struct {
    action:string,
    score:f32,
}
Exit_Result :: struct {
    action,cause:string,
    interrupted_by:string `mirai:"optional"`,
    step:bool,
    seconds:f32 `mirai:"unit=s,label=Since it exited"`,
    tick:u64 `mirai:"label=It exited at"`,
}

Perception_Result :: struct {
    remembers:[]Perceived_Result,
    subject:Subject_Result `mirai:"optional,label=Why it sees the subject or not, with subject"`,
}
Subject_Result :: struct {
    sight:string `mirai:"label=Seen (in its cone), Aware (outside its cone, within aware), Out_Of_Range, Out_Of_Cone, Team (one it does not notice), Blocked, No_Rays (Behavior_Settings.rays is 0) or Unseeable (not a placed Perceivable, or itself)"`,
    blocker:base.Entity_Id `mirai:"optional,label=What the ray from its eyes hits first, when Blocked"`,
    distance:f32 `mirai:"unit=m,label=From its eyes to the point of the subject"`,
    angle:f32 `mirai:"unit=rad,label=Between where it faces and the way to the subject"`,
    remembered:bool,
    senses:string `mirai:"optional,label=By which it perceived it the last time"`,
}
Perceived_Result :: struct {
    subject:base.Entity_Id,
    position:[3]f32,
    senses:string,
    confidence:f32,
    seconds:f32 `mirai:"unit=s,label=Since it first perceived it"`,
    last_seconds:f32 `mirai:"unit=s,label=Since it last perceived it"`,
}

Offers_Result :: struct {offers:[]Offer_Result}
Offer_Result :: struct {
    offer,use:int,
    at:[3]f32,
    users,uses,used:int,
    cooldown:f32 `mirai:"unit=s"`,
    ready_seconds:f32 `mirai:"unit=s,label=Until it is offered again"`,
    held:int `mirai:"optional,label=Users that hold it now"`,
}

Influence_Result :: struct {
    note:string `mirai:"optional,label=Why there is no value"`,
    teams:[]f32 `mirai:"optional,label=The influence of each team at the point"`,
    cover:f32 `mirai:"optional"`,
    passes:u64 `mirai:"optional"`,
}

Query_Result :: struct {
    status:string `mirai:"label=Found, Empty or Waiting: the navigation meshes it reads are still to come, and it was not run"`,
    note:string `mirai:"optional,label=What a Waiting query waits for"`,
    places:[]Place_Result,
    evals:int `mirai:"label=The rays and path searches it took"`,
    candidates:[]Candidate_Result `mirai:"optional,label=With explain: every candidate laid out"`,
}
Candidate_Result :: struct {
    position:[3]f32,
    entity:base.Entity_Id `mirai:"optional"`,
    offer:int `mirai:"label=The offer of the smart object it names; -1 for none"`,
    fate:string `mirai:"label=Off_Mesh (not on the querier's navigation), Vetoed, Below (its best possible score stays below the kept: the rest was not measured), Scored (not among the best) or Kept"`,
    veto:int `mirai:"label=The first test that scored it 0; -1 for none"`,
    score:f32 `mirai:"optional"`,
    tests:[]Candidate_Test `mirai:"label=In the order of the query's tests"`,
}
Candidate_Test :: struct {
    measure:string,
    measured:bool `mirai:"label=False when a cheaper test vetoed it first, or it was Below"`,
    input:f32 `mirai:"optional"`,
    response:f32 `mirai:"optional"`,
}
Place_Result :: struct {
    position:[3]f32,
    score:f32,
    entity:base.Entity_Id `mirai:"optional"`,
    offer:int `mirai:"label=The offer of the smart object it names; -1 for none"`,
}

@(private)
register :: proc(s:^editor.Session) {
    query_defaults:=Query_Params{inner=2,outer=8,rings=3,per_ring=12,spacing=1,keep=5}
    editor.api_method_register(s,{name="behavior.minds",summary="Lists registered minds, their actions and the number of Mind_Agents running each in the shown world.",flags={.Read_Only},result=type_info_of(Minds_Result),run=minds})
    editor.api_method_register(s,{
        name="behavior.inspect",params=type_info_of(Inspect_Params),flags={.Read_Only},
        result=type_info_of(Inspect_Result),run=inspect,
        summary="Shows a mind's action, sequence, proposals, exits, perception, navigation "+
            "and wall contact. Give a subject to check sight and memory. Set explain to watch "+
            "the next live decision and read its factors. See behavior.history for earlier "+
            "decisions and routes.",
    })
    history_register(s)
    editor.api_method_register(s,{name="behavior.perception",summary="What a Perceiver remembers: each subject it saw or heard, where, by which senses this tick, how sure it still is, and the seconds since it first and last perceived it. With subject, also why it sees that one or not now: out of range, out of its cone or within aware, a team it does not notice, or the entity that hides it.",params=type_info_of(Perception_Params),flags={.Read_Only},result=type_info_of(Perception_Result),run=perception})
    editor.api_method_register(s,{name="behavior.offers",summary="The offers of a Smart_Object: each use, where its user stands, who may take it, how many at once, how many times and how often, how many times it was used, when it is offered again and who holds it now.",params=type_info_of(Entity_Params),flags={.Read_Only},result=type_info_of(Offers_Result),run=offers})
    editor.api_method_register(s,{name="behavior.influence",summary="The influence maps at a point of the shown world: the influence of each team there (threat or allies, as an agent reads it) and how covered the point is from 'from'.",params=type_info_of(Influence_Params),flags={.Read_Only},result=type_info_of(Influence_Result),run=influence})
    editor.api_method_register(s,{name="behavior.query",summary="Runs a query of places now, for an agent of the shown world: candidates on rings, a grid or the points of its navigation mesh joined to it (around it, another entity or a point), entities (those given, the Perceivables of some teams, or where it last perceived them) or the offers of a use of smart objects, kept on its navigation mesh and scored by what is asked (nearer, hidden from, seen by or covered from 'from', reachable, low threat, many allies); returns the best with their scores, or Waiting while the navigation meshes it reads build (it asks for them: call again), and with explain every candidate with each test's input and response and the test that vetoed it. What a game asks with behavior.place_query.",params=type_info_of(Query_Params),defaults=&query_defaults,flags={.Read_Only},result=type_info_of(Query_Result),run=query})
}

// The Minds of the application: a storage of Shared, which the world reflection does not give.
@(private)
minds_of :: proc(s:^editor.Session) -> ^behavior.Minds {
    w:=editor.shown_world(s)
    if w.info==nil || s.app==nil || s.app.shared==nil {return nil}
    for &info in w.info.storages {
        if info.type==behavior.Minds && info.place==.Shared {return (^behavior.Minds)(uintptr(s.app.shared)+info.offset)}
    }
    return nil
}

@(private)
entity_of :: proc(s:^editor.Session,call:^api.Call,named:[]u8,$T:typeid,what:string) -> (w:core.World_Ref,e:core.Entity,table:^core.Table(T),ok:bool) {
    w=editor.shown_world(s)
    e=editor.api_call_entity(call,w,named,game=s.mode!=.Edit) or_return
    table=core.world_table_of(w,T)
    if table==nil || !core.has(table,e) {
        api.call_failf(call,api.INVALID_PARAMS,"%s is not an entity with a %s in the shown world",base.text_get(named),what)
        return
    }
    return w,e,table,true
}

@(private)
name_text :: proc(name:behavior.Mind_Name) -> string {
    name:=name
    return fmt.tprintf("%s",base.text_get(name[:]))
}

// The name of a value of the enum of a mind, or its number.
@(private)
action_name :: proc(entry:^behavior.Mind_Entry,action:u16) -> string {
    if name:=behavior.mind_action_name(entry,action);name!="" {return fmt.tprintf("%s",name)}
    return fmt.tprintf("%d",action)
}

@(private)
id_of :: proc(world:core.World_Ref,e:core.Entity) -> base.Entity_Id {
    if ids:=core.world_table_of(world,core.Id);ids!=nil {if value,has:=core.get(ids,e);has {return value.value}}
    return 0
}

@(private)
minds :: proc(s:^editor.Session,call:^api.Call) {
    registry:=minds_of(s)
    shown:=make([dynamic]Mind_Result,call.allocator)
    if registry!=nil {
        agents:=core.world_table_of(editor.shown_world(s),behavior.Mind_Agent)
        for &entry in registry.entries {
            running:=0
            if agents!=nil {for agent in agents.values[:core.count(agents)] {if agent.mind==entry.name {running+=1}}}
            actions:=make([dynamic]string,call.allocator)
            for k in 0..<ai.MIND_ACTIONS {
                if name:=behavior.mind_action_name(&entry,u16(k));name!="" {append(&actions,fmt.tprint(name))}
            }
            append(&shown,Mind_Result{name_text(entry.name),actions[:],running})
        }
    }
    api.call_result(call,Minds_Result).minds=shown[:]
}

// A Nav_Far keeps simulating with its entity disabled. Individually disabled components stay off.
@(private)
observed :: proc(w:core.World_Ref,e:core.Entity,$T:typeid) -> ^T {
    table:=core.world_table_of(w,T)
    row:=behavior.behavior_row(table,e,behavior.far_of(core.world_table_of(w,nav.Nav_Far),e))
    if row<0 || core.row_off(table,row) {return nil}
    return &table.values[row]
}

@(private)
navigation :: proc(w:core.World_Ref,e:core.Entity) -> (r:Navigation_Result) {
    path:=observed(w,e,nav.Nav_Path)
    if path==nil && observed(w,e,nav.Nav_Agent)==nil {return}
    r.far=behavior.far_of(core.world_table_of(w,nav.Nav_Far),e)
    n:=core.world_storage_read_of(core.world_read(w),nav.Navigation).ptr
    r.ready=n!=nil && n.ready
    if path==nil {r.state="Idle";return}
    r.state=fmt.tprintf("%v",path.state)
    r.goal,r.partial=path.goal,path.partial
    if path.target!=core.NONE {r.target=id_of(w,path.target)}
    if n!=nil && path.class>=0 && int(path.class)<n.count {r.class=n.classes[path.class].class.name}
    if !r.far {
        if body:=observed(w,e,phys.Character_State);body!=nil {
            r.wall_against_motion=linalg.dot(body.wall_normal,path.velocity)<0
        }
    }
    return
}

@(private)
inspect :: proc(s:^editor.Session,call:^api.Call) {
    p:=api.call_params(call,Inspect_Params)
    world:=editor.shown_world(s)
    e,ok:=editor.api_call_entity(call,world,p.entity[:],game=s.mode!=.Edit)
    if !ok {return}
    agent:=observed(world,e,behavior.Mind_Agent)
    if agent==nil {api.call_fail(call,api.INVALID_PARAMS,"The entity has no active Mind_Agent");return}
    r:=api.call_result(call,Inspect_Result)
    r.navigation=navigation(world,e)
    r.perceiver=observed(world,e,behavior.Perceiver)!=nil
    if r.perceiver {
        perception_read(s,call,world,e,p.subject[:],&r.perception)
        if call.failed {return}
    }
    state:=observed(world,e,behavior.Mind_State)
    entry:=mind_entry(s,agent,state)
    r.mind=name_text(agent.mind)
    if p.explain && s.app!=nil {
        watch:=host.app_world_storage(s.app,world.data,behavior.Mind_Explain)
        behavior.mind_explain_watch(watch,e)
        if watch!=nil && watch.count>0 && entry!=nil && watch.mind==entry.name {
            r.explain=decision_result(entry,watch,call.allocator)
        } else {
            r.note="Waiting for a live decision. Repeat with explain after the agent thinks."
        }
    }
    if entry==nil {
        r.note="No mind has registered this name. Check the name passed to behavior.minds_run."
        return
    }
    if state==nil {return}
    m:=&state.state
    r.sequence=sequence_result(entry,&m.sequence,call.allocator)
    now:core.Time
    if t:=core.world_storage_read_of(core.world_read(world),core.Time).ptr;t!=nil {now=t^}
    r.ticks=u64(m.ticks)
    r.running,r.step=mind_frames(world,entry,state,now)
    r.score,r.commit=m.score,m.commit
    r.proposals=mind_proposals(entry,m,call.allocator)
    r.exits=mind_exits(entry,m,now,0,call.allocator)
}

// During a handoff the old owner still names the actions and steps.
@(private)
mind_entry :: proc(
    s:^editor.Session,agent:^behavior.Mind_Agent,state:^behavior.Mind_State,
) -> ^behavior.Mind_Entry {
    name:=agent.mind
    if state!=nil && state.owner!={} {name=state.owner}
    return behavior.mind_of(minds_of(s),name)
}

@(private)
sequence_result :: proc(
    entry:^behavior.Mind_Entry,s:^ai.Mind_Sequence,allocator:=context.temp_allocator,
) -> (r:Sequence_Result) {
    if s.count>ai.MIND_SEQUENCE || s.index>=s.count {return}
    r.index,r.count=int(s.index),int(s.count)
    steps,err:=make([]string,r.count,allocator)
    if err!=nil {return {}}
    r.steps=steps
    for action,i in s.steps[:s.count] {r.steps[i]=action_name(entry,action)}
    return
}

@(private)
decision_result :: proc(
    entry:^behavior.Mind_Entry,watch:^behavior.Mind_Explain,allocator:=context.temp_allocator,
) -> (r:Decision_Explain_Result) {
    d:=&watch.decision
    r.recent=make([]Recent_Decision,watch.count,allocator)
    for &row,back in r.recent {
        past,_:=behavior.mind_explain_recent(watch,watch.target,back)
        row.tick,row.interrupted=past.tick,past.interrupted
        row.score,row.threshold=past.score,past.threshold
        if past.chosen!=ai.MIND_NONE {row.chosen=action_name(entry,past.chosen)}
        if p:=past.alternative;p.score>0 {row.alternative={action_name(entry,p.action),p.score}}
    }
    r.tick,r.interrupted=d.tick,d.interrupted
    if d.chosen!=ai.MIND_NONE {r.chosen=action_name(entry,d.chosen)}
    r.standing,r.keep_margin,r.commit,r.threshold=d.standing,d.keep_margin,d.commit,d.threshold
    r.proposals=make([]Decision_Proposal_Result,min(int(d.count),len(d.proposals)),allocator)
    for &p,i in d.proposals[:len(r.proposals)] {
        out:=&r.proposals[i]
        out.action,out.score=action_name(entry,p.action),p.score
        out.factors=make([]Factor_Result,min(int(p.count),len(p.factors)),allocator)
        for &f,k in p.factors[:len(out.factors)] {
            out.factors[k]={fmt.tprint(base.text_get(f.name[:])),f.input,f.score}
        }
    }
    return
}

// The action a mind runs and the step of it, each empty without one.
@(private)
mind_frames :: proc(
    world:core.World_Ref,entry:^behavior.Mind_Entry,state:^behavior.Mind_State,now:core.Time,
) -> (running,step:Frame_Result) {
    m:=&state.state
    frame_of :: proc(
        world:core.World_Ref,entry:^behavior.Mind_Entry,action:u16,frame:^ai.Act_Frame,
        refs:^behavior.Mind_Frame_Entities,now:core.Time,
    ) -> (shown:Frame_Result) {
        if action==ai.MIND_NONE {return}
        shown={action=action_name(entry,action),stage=int(frame.stage),seconds=core.elapsed(now,frame.entered),stage_seconds=core.elapsed(now,frame.staged)}
        if refs.gen==frame.gen && refs.reserved!=core.NONE {
            shown.holds={id_of(world,refs.reserved),int(frame.reserved.what)}
        }
        return
    }
    action,stepping:=ai.mind_running(m)
    return frame_of(world,entry,action,&m.main,&state.main,now),
           frame_of(world,entry,stepping,&m.step,&state.step,now)
}

// The best proposals of the last decision of a mind, best first.
@(private)
mind_proposals :: proc(entry:^behavior.Mind_Entry,m:^ai.Mind,allocator:=context.temp_allocator) -> []Proposal_Result {
    proposals:=make([dynamic]Proposal_Result,allocator)
    for proposal in m.proposals {
        if !(proposal.score>0) {break}
        append(&proposals,Proposal_Result{action_name(entry,proposal.action),proposal.score})
    }
    return proposals[:]
}

// The exits a mind remembers from tick since on, the most recent first; since 0: all of them.
@(private)
mind_exits :: proc(entry:^behavior.Mind_Entry,m:^ai.Mind,now:core.Time,since:u64,allocator:=context.temp_allocator) -> []Exit_Result {
    exits:=make([dynamic]Exit_Result,allocator)
    for back in 0..<ai.MIND_TRACE {
        exit,found:=ai.mind_exit_trace(m,back)
        if !found || exit.tick<since {break}
        append(&exits,Exit_Result{action_name(entry,exit.action),fmt.tprintf("%v",exit.cause),exit.by!=ai.MIND_NONE?action_name(entry,exit.by):"",exit.step,core.elapsed(now,exit.tick),exit.tick})
    }
    return exits[:]
}

@(private)
perception :: proc(s:^editor.Session,call:^api.Call) {
    p:=api.call_params(call,Perception_Params)
    world:=editor.shown_world(s)
    e,ok:=editor.api_call_entity(call,world,p.entity[:],game=s.mode!=.Edit)
    if !ok {return}
    if observed(world,e,behavior.Perceiver)==nil {api.call_fail(call,api.INVALID_PARAMS,"The entity has no active Perceiver");return}
    perception_read(s,call,world,e,p.subject[:],api.call_result(call,Perception_Result))
}

@(private)
perception_read :: proc(
    s:^editor.Session,call:^api.Call,world:core.World_Ref,e:core.Entity,subject_text:[]u8,
    r:^Perception_Result,
) {
    perceivers:=core.world_table_of(world,behavior.Perceiver)
    subject:=core.NONE
    if len(subject_text)>0 && subject_text[0]!=0 {
        named:bool
        subject,named=editor.api_call_entity(call,world,subject_text,"subject",s.mode!=.Edit)
        if !named {return}
    }
    now:core.Time
    if t:=core.world_storage_read_of(core.world_read(world),core.Time).ptr;t!=nil {now=t^}
    remembers:=make([dynamic]Perceived_Result,call.allocator)
    perceptions:=core.world_table_of(world,behavior.Perception)
    empty_perceptions:core.Table(behavior.Perception)
    if perceptions==nil {perceptions=&empty_perceptions}
    mine:=observed(world,e,behavior.Perception)
    if mine!=nil {
        for o in mine.memory.items[:clamp(mine.memory.count,0,ai.PERCEPTION_CAPACITY)] {
            append(&remembers,Perceived_Result{id_of(world,core.Entity(o.subject)),o.position,fmt.tprintf("%v",o.senses),o.confidence,core.elapsed(now,o.first),core.elapsed(now,o.last)})
        }
    }
    r.remembers=remembers[:]
    if subject==core.NONE {return}
    perceivables:=core.world_table_of(world,behavior.Perceivable)
    empty_perceivables:core.Table(behavior.Perceivable)
    fars:=core.world_table_of(world,nav.Nav_Far)
    empty_fars:core.Table(nav.Nav_Far)
    worlds:=core.world_table_of(world,core.World_Transform)
    empty_worlds:core.Table(core.World_Transform)
    why:=behavior.sight_why(perceivers,perceptions,perceivables if perceivables!=nil else &empty_perceivables,worlds if worlds!=nil else &empty_worlds,fars if fars!=nil else &empty_fars,core.world_storage_read_of(core.world_read(world),behavior.Behavior_Settings),core.world_storage_read_of(core.world_read(world),phys.Physics_State),e,subject,sight_bodies(world))
    r.subject={sight=fmt.tprintf("%v",why.reason),distance=why.distance,angle=why.angle}
    if why.blocker!=core.NONE {r.subject.blocker=id_of(world,why.blocker)}
    if mine==nil {return}
    if o:=ai.memory_find(&mine.memory,u64(subject));o!=nil {r.subject.remembered,r.subject.senses=true,fmt.tprintf("%v",o.senses)}
}

@(private)
offers :: proc(s:^editor.Session,call:^api.Call) {
    p:=api.call_params(call,Entity_Params)
    world,e,objects,ok:=entity_of(s,call,p.entity[:],behavior.Smart_Object,"Smart_Object")
    if !ok {return}
    object,_:=core.get(objects,e)
    state:behavior.Smart_State
    if states:=core.world_table_of(world,behavior.Smart_State);states!=nil {state,_=core.get(states,e)}
    claims:=core.world_storage_of(world,behavior.Claims)
    now:core.Time
    if t:=core.world_storage_read_of(core.world_read(world),core.Time).ptr;t!=nil {now=t^}
    shown:=make([dynamic]Offer_Result,call.allocator)
    for offer,i in object.offers {
        if offer.use==behavior.USE_NONE {continue}
        o:=Offer_Result{offer=i,use=int(offer.use),at=offer.at,users=int(max(offer.users,1)),uses=int(offer.uses),used=int(state.used[i]),cooldown=offer.cooldown}
        o.ready_seconds=core.due(now,state.ready[i])?0:core.seconds_of(now,state.ready[i]-now.tick)
        if claims!=nil {o.held=int(ai.reserve_count(&claims.reservations,{u64(e),u16(i+1)},now.tick))}
        append(&shown,o)
    }
    api.call_result(call,Offers_Result).offers=shown[:]
}

@(private)
influence :: proc(s:^editor.Session,call:^api.Call) {
    p:=api.call_params(call,Influence_Params)
    world:=editor.shown_world(s)
    maps:=core.world_storage_read_of(core.world_read(world),behavior.Influence).ptr
    r:=api.call_result(call,Influence_Result)
    if maps==nil || !ai.influence_ready(&maps.grid) {
        r.note="no influence maps: they are made in Play or Simulate, from the first place query that measures Influence or Cover, or always with Behavior_Settings.influence_maps On, and influence_cell above 0"
        return
    }
    if _,inside:=ai.influence_cell(&maps.grid,p.point);!inside {
        r.note="the point is outside the influence maps: move Behavior_Settings.influence_center or grow influence_size"
        return
    }
    values:=make([]f32,behavior.INFLUENCE_TEAMS,call.allocator)
    for &v,team in values {v=behavior.influence_at(maps,p.point,behavior.Teams(1<<u32(team)))}
    r.teams,r.cover,r.passes=values,behavior.cover_at(maps,p.point,p.from),u64(maps.grid.passes)
}

@(private)
query :: proc(s:^editor.Session,call:^api.Call) {
    p:=api.call_params(call,Query_Params)
    world,e,_,ok:=entity_of(s,call,p.entity[:],core.World_Transform,"place in the world")
    if !ok {return}
    q:=behavior.Place_Query{querier=e,layout=p.layout,inner=p.inner,outer=max(p.outer,p.inner),rings=p.rings,per_ring=p.per_ring,arc=p.arc,spacing=p.spacing,teams=p.teams,use=p.use,priority=p.priority,keep=p.keep}
    for &text,i in p.entities {
        if text[0]==0 {continue}
        candidate,named:=editor.api_call_entity(call,world,text[:],fmt.tprintf("entities[%d]",i),s.mode!=.Edit)
        if !named {return}
        q.entities[q.entity_count]=candidate
        q.entity_count+=1
    }
    switch {
    case p.around[0]!=0:
        around,named:=editor.api_call_entity(call,world,p.around[:],"around",s.mode!=.Edit)
        if !named {return}
        q.center,q.target=.Target,around
    case p.point!={}:
        q.center,q.point=.Point,p.point
    }
    from:=behavior.Place_Context.Querier
    from_entity:=core.NONE
    if p.from[0]!=0 {
        named:bool
        if from_entity,named=editor.api_call_entity(call,world,p.from[:],"from",s.mode!=.Edit);!named {return}
        from=.Target
    }
    if p.layout==.Offers && p.use==behavior.USE_NONE {api.call_fail(call,api.INVALID_PARAMS,"the layout Offers needs the use whose offers it lays out: pass use");return}
    add :: proc(q:^behavior.Place_Query,test:behavior.Place_Test) {
        if int(q.test_count)<behavior.PLACE_TESTS {q.tests[q.test_count]=test;q.test_count+=1}
    }
    falling:=ai.Response{kind=.Linear,slope=-1,shift_y=1}
    rising:=ai.Response{kind=.Linear,slope=1}
    if p.nearer {add(&q,{measure=.Distance,from=.Querier,min=0,max=q.outer*2,response=falling})}
    if p.hidden {add(&q,{measure=.Visible,from=from,target=from_entity,sight_layers=p.sight_layers,min=0,max=1,response=falling})}
    if p.seen {add(&q,{measure=.Visible,from=from,target=from_entity,sight_layers=p.sight_layers,min=0,max=1,response=rising})}
    if p.covered {add(&q,{measure=.Cover,from=from,target=from_entity,min=0,max=1,response={kind=.Linear,slope=0.9,shift_y=0.1}})}
    if p.reachable {add(&q,{measure=.Path,from=.Querier,min=0,max=q.outer*4,response=falling})}
    if p.threat!=0 {add(&q,{measure=.Influence,teams=p.threat,min=0,max=2,response=falling})}
    if p.allies!=0 {add(&q,{measure=.Influence,teams=p.allies,min=0,max=2,response={kind=.Linear,slope=0.9,shift_y=0.1}})}
    if q.test_count==0 {add(&q,{measure=.Distance,from=.Querier,min=0,max=q.outer*2,response=falling})}
    worlds:=core.world_table_of(world,core.World_Transform)
    perceivers:=core.world_table_of(world,behavior.Perceiver)
    paths:=core.world_table_of(world,nav.Nav_Path)
    navigation:=core.world_storage_of(world,nav.Navigation)
    physics:=core.world_storage_of(world,phys.Physics_State)
    empty_perceivers:core.Table(behavior.Perceiver)
    perceptions:=core.world_table_of(world,behavior.Perception)
    empty_perceptions:core.Table(behavior.Perception)
    perceivables:=core.world_table_of(world,behavior.Perceivable)
    empty_perceivables:core.Table(behavior.Perceivable)
    empty_paths:core.Table(nav.Nav_Path)
    objects:=core.world_table_of(world,behavior.Smart_Object)
    empty_objects:core.Table(behavior.Smart_Object)
    states:=core.world_table_of(world,behavior.Smart_State)
    empty_states:core.Table(behavior.Smart_State)
    places:behavior.Places
    defer behavior.places_free(&places)
    result:behavior.Place_Result
    agents:=core.world_table_of(world,nav.Nav_Agent)
    walks:=core.world_table_of(world,locomotion.Walk)
    empty_agents:core.Table(nav.Nav_Agent)
    empty_walks:core.Table(locomotion.Walk)
    swims:=core.world_table_of(world,locomotion.Swim)
    empty_swims:core.Table(locomotion.Swim)
    paths_read:=paths if paths!=nil else &empty_paths
    agents_read:=agents if agents!=nil else &empty_agents
    time:core.Time
    if t:=core.world_storage_read_of(core.world_read(world),core.Time).ptr;t!=nil {time=t^}
    objects_read:=core.read(objects if objects!=nil else &empty_objects)
    index:behavior.Smart_Index
    defer behavior.smart_index_free(&index)
    if q.layout==.Offers && !behavior.smart_index_update(&index,objects_read) {
        api.call_fail(call,api.SERVER_ERROR,"no memory to index smart offers: free memory and ask again")
        return
    }
    smart:=behavior.Smart_View{
        offers={
            objects=objects_read,index=core.ref(&index),worlds=core.read(worlds),time=time,
            states=core.read(states if states!=nil else &empty_states),
        },
        claims=core.ref(core.world_storage_of(world,behavior.Claims)),
    }
    characters:=core.world_table_of(world,phys.Character)
    empty_characters:core.Table(phys.Character)
    filter:=behavior.place_filter(core.ref(navigation),e,paths_read,agents_read,characters if characters!=nil else &empty_characters,walks if walks!=nil else &empty_walks,swims if swims!=nil else &empty_swims,core.ref(physics))
    explain:^behavior.Place_Explain
    if p.explain {
        if explain=new(behavior.Place_Explain,call.allocator);explain==nil {api.call_fail(call,api.SERVER_ERROR,"no memory to explain the query: ask without explain or free memory");return}
    }
    builds:^nav.Navigation_Builds
    if s.app!=nil && world.data!=nil {builds=host.app_world_storage(s.app,world.data,nav.Navigation_Builds)}
    pending:behavior.Place_Pending
    evals,memory:=behavior.place_run(
        &places,q,&result,worlds,perceivers if perceivers!=nil else &empty_perceivers,
        perceptions if perceptions!=nil else &empty_perceptions,
        perceivables if perceivables!=nil else &empty_perceivables,
        paths_read,core.ref(navigation),core.ref(physics),&filter,smart,agents_read,
        core.world_storage_read_of(core.world_read(world),behavior.Influence).ptr,explain,core.ref(builds),&pending,sight_bodies(world),
    )
    // Nothing that lasts asks for the meshes it read: as a tool that reads them, it does.
    if pending.want!={} {nav.builds_want(builds)}
    if !memory {api.call_fail(call,api.SERVER_ERROR,"no memory for the path search of the query: free memory and ask again");return}
    found:=make([]Place_Result,int(result.count),call.allocator)
    for &place,i in found {
        place={position=result.points[i],score=result.scores[i],offer=int(result.offers[i])}
        if result.entities[i]!=core.NONE {place.entity=id_of(world,result.entities[i])}
    }
    r:=api.call_result(call,Query_Result)
    r^={status=fmt.tprintf("%v",result.status),places=found,evals=evals}
    if result.status==.Waiting {
        r.note="the navigation meshes of the querier's class are still to come where the query reads them: call again, or first wait for nav.status to show none of its tiles waiting or building"
        return
    }
    if explain==nil {return}
    tests:=q.tests[:q.test_count]
    r.candidates=make([]Candidate_Result,explain.count,call.allocator)
    for &shown,i in r.candidates {
        e:=&explain.candidates[i]
        shown={position=e.point,offer=int(e.offer),fate=fmt.tprintf("%v",e.fate),veto=int(e.veto),score=e.score}
        if e.entity!=core.NONE {shown.entity=id_of(world,e.entity)}
        shown.tests=make([]Candidate_Test,len(tests),call.allocator)
        for &test,k in shown.tests {
            test={measure=fmt.tprintf("%v",tests[k].measure),measured=k in e.measured}
            if test.measured {test.input,test.response=e.inputs[k],e.responses[k]}
        }
    }
}
