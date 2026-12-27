package behavior

import "core:math/linalg"
import "mirai:core"
import "mirai:std/ai"
import "mirai:std/base"
import mm "mirai:std/math"
import nav "plugins:navigation/runtime"
import locomotion "plugins:locomotion/runtime"
import phys "plugins:physics/runtime"

// Queries of places: where to take cover, where to flank, where to flee, whom
// to go to, which smart object to use. A query lays out candidates around a
// point (rings, a grid, the points of the navigation mesh joined to it) or
// takes entities or the offers of smart objects as them,
// keeps those on the navigation mesh of the querier, measures each by its
// tests and scores them with their considerations; the best come
// back in the Place_Result of the querier, with the request it answers.
// Queries run in order of arrival; an action that needs its places now runs
// its query itself (place_pick). Both take from Behavior_Settings.queries of
// them a tick. The score is a product, so a ray or a search is spent only on a
// candidate the cheaper measures left above zero that can still be among the
// kept.
//
// A query reads the navigation meshes of the class of its querier, and they
// build only while something asks for them (nav.Nav_Demand). A query of a
// class nothing that lasts asks for asks for it itself, as the game does with
// nav.nav_want, and one that reads where its meshes are still to come is
// answered once they are there (place_waits): Waiting meanwhile, never Empty
// for a mesh that is not built yet.

PLACE_TESTS :: 8
PLACE_CANDIDATES :: 128
PLACE_KEPT :: 8
PLACE_ENTITIES :: 16

Place_Layout :: enum u8 {
    Rings,        // rings from inner to outer around the center
    Grid,         // a square grid of spacing within outer
    Mesh,         // points of the mesh of the querier joined to the center, spacing apart, from inner to outer; a grid in a volume
    Entities,     // the entities of the query
    Perceivables, // the Perceivables of the teams of the query within outer of the center
    Remembered,   // what the querier remembers, where it last perceived it, within outer of the center
    Offers,       // where the users of the offers of `use` stand, within outer of the center, those the querier can take now
}

Place_Measure :: enum u8 {
    Distance, // m from the candidate to the context
    Facing,   // cosine of the angle between where the context faces and the way to the candidate
    Visible,  // 1 when the eyes of the context see the candidate at a body's height, else 0
    Path,     // m of the way the querier walks there; PLACE_NO_PATH without one
    Influence,// of the teams of the test at the candidate (Influence): threat or allies
    Cover,    // 0 to 1, how covered the candidate is from the context (cover_at)
}
PLACE_NO_PATH :: f32(1e6)

// Whom a test measures from: the querier, an entity, or a point.
Place_Context :: enum u8 {Querier,Target,Point}

Place_Test :: struct {
    measure:Place_Measure,
    from:Place_Context,   // whom it measures from
    target:core.Entity,
    point:[3]f32,
    teams:Teams,          // of the measure Influence
    sight_layers:phys.Collision_Layers, // of Visible; zero uses SIGHT_LAYERS_DEFAULT
    min,max:f32,          // of the measure, mapped to 0..1 for the response
    response:ai.Response,
}

Place_Query :: struct {
    querier:core.Entity,
    request:u32,          // place_query writes it: given back in the result
    center:Place_Context, // around whom: the querier, the target or the point
    target:core.Entity,
    point:[3]f32,
    layout:Place_Layout,
    inner,outer:f32,      // m
    rings,per_ring:u8,
    arc:f32,              // radians of the rings, centered on where the center faces; 0: all around
    spacing:f32,          // m, of a grid or of the points of the mesh
    entities:[PLACE_ENTITIES]core.Entity, // of the layout Entities
    entity_count:u8,
    teams:Teams,          // of the Perceivables of the layouts Perceivables and Remembered
    use:Smart_Use,        // of the layout Offers
    priority:u8,          // of the layout Offers: the querier's, as its Smart_User claims them
    tests:[PLACE_TESTS]Place_Test,
    test_count:u8,
    keep:u8,              // best places kept, at most PLACE_KEPT
}

@(storage,queue)
Place_Requests :: struct {
    using queue:core.Queue(Place_Query),
    last:u32, // of the requests asked for so far: never 0
}

// Asks for places for the querier: the number its Place_Result answers with.
place_query :: proc(r:^Place_Requests,query:Place_Query) -> u32 {
    if r==nil || query.querier==core.NONE {return 0}
    r.last+=1
    if r.last==0 {r.last=1}
    query:=query
    query.request=r.last
    if _,err:=append(&r.items,query);err!=nil {return 0}
    return r.last
}

Place_Status :: enum u8 {None,Waiting,Found,Empty}

// The answer to the last query of an agent. Behavior is its only writer.
@(component,life="runtime",description="The best places of the last query of places of this agent, best first, with their scores.")
Place_Result :: struct {
    request:u32 `mirai:"readonly,transient"`,
    status:Place_Status `mirai:"readonly,transient"`,
    count:u8 `mirai:"readonly,transient"`,
    points:[PLACE_KEPT][3]f32 `mirai:"readonly,transient"`,
    scores:[PLACE_KEPT]f32 `mirai:"readonly,transient"`,
    entities:[PLACE_KEPT]core.Entity `mirai:"readonly,transient"`, // of each place laid out from an entity; none for a point
    offers:[PLACE_KEPT]i8 `mirai:"readonly,transient"`, // of each place laid out from an offer of a smart object; -1 for others
}

// The completed answer to a request. False while waiting or if superseded.
place_result :: proc "contextless" (
    results:^core.Table(Place_Result,$A),querier:core.Entity,request:u32,
) -> (Place_Result,bool) {
    if results==nil || request==0 {return {},false}
    result,ok:=core.get(results,querier)
    if !ok || result.request!=request || result.status!=.Found && result.status!=.Empty {
        return {},false
    }
    return result,true
}

// Search buffers are rebuilt on demand. Queue order and the shared tick budget roll back.
@(storage,life="world_host",shared,replay_driver)
Places :: struct {
    query:ai.Nav_Query,
    volume_query:ai.Nav_Volume_Query,
    refs:[dynamic]ai.Nav_Ref,
}

@(storage,shared)
Place_Pending :: struct {
    waiting:[dynamic]Place_Query, // from head on, in order of arrival
    head:int,
    tick:u64,                     // of spent
    spent:int,                    // queries run in that tick
    maps:bool,                    // a query measured the influence maps, which are made from then on (Influence_Use.Automatic)
    want:nav.Nav_Spaces,          // spaces whose meshes a query read while nothing lasting asks for them
}

// What a query of places reads, and the search it runs with. Without
// Smart_View.claims: the step that receives it gives its own.
@(params)
Place_World :: struct {
    places:^Places,
    pending:^Place_Pending,
    settings:core.Ref(Behavior_Settings),
    worlds:^core.Table(core.World_Transform,.Read),
    perceivers:^core.Table(Perceiver,.Read),
    perceptions:^core.Table(Perception,.Read),
    perceivables:^core.Table(Perceivable,.Read),
    paths:^core.Table(nav.Nav_Path,.Read),
    agents:^core.Table(nav.Nav_Agent,.Read),
    characters:^core.Table(phys.Character,.Read),
    walks:^core.Table(locomotion.Walk,.Read),
    swims:^core.Table(locomotion.Swim,.Read),
    navigation:core.Ref(nav.Navigation),
    builds:core.Ref(nav.Navigation_Builds),
    physics:core.Ref(phys.Physics_State),
    influence:core.Ref(Influence),
    bodies:Sight_Bodies,
}

places_free :: proc(p:^Places) {
    delete(p.refs)
    ai.nav_query_destroy(&p.query)
    ai.nav_volume_query_destroy(&p.volume_query)
    p^={}
}

// After the build of the meshes: a query reads what the tick built, and what it asks for is
// taken by the build of the next.
@(step="fixed",stage="react",server,after="navigation_build")
places_run :: proc(
    requests:^Place_Requests,results:^core.Table(Place_Result),w:Place_World,
    offers:Smart_Offers,claims:core.Ref(Claims),wants:^nav.Nav_Build_Requests,
    problems:^core.Problems,
) {
    pending:=w.pending
    if pending==nil {return}
    // What the queries of the tick, these and those of the actions, read that nothing else asks for.
    defer if pending.want!={} && wants!=nil {
        nav.nav_want(wants,pending.want)
        pending.want={}
    }
    if len(requests.queue.items)==0 && len(pending.waiting)==0 {return}
    for query in core.take(&requests.queue) {
        if _,err:=append(&pending.waiting,query);err!=nil {
            core.report(problems,query.querier,"behavior.memory","No memory to queue a place query; free memory")
            continue
        }
        result:=core.staged(results,query.querier)
        if result==nil {
            core.add(results,query.querier,Place_Result{request=query.request,status=.Waiting})
        } else {result^={request=query.request,status=.Waiting}}
    }
    // One that waits for its meshes goes behind those that came after it: each is looked at once a tick.
    arrived:=len(pending.waiting)
    for pending.head<arrived {
        query:=pending.waiting[pending.head]
        // A querier destroyed while it waited gets no answer.
        if _,alive:=core.get(w.worlds,query.querier);!alive {
            pending.head+=1
            continue
        }
        // Only the last query of a querier is answered: one asked after it waits in its row.
        row:=core.staged(results,query.querier)
        if row!=nil && row.request!=query.request {
            pending.head+=1
            continue
        }
        if !place_spend(w,offers.time.tick) {break}
        pending.head+=1
        result:=place_answer(w,{offers=offers,claims=claims},query,problems)
        if result.status==.Waiting {
            // Waiting for meshes did not run candidate tests: keep the tick budget for ready queries.
            pending.spent=max(pending.spent-1,0)
            if _,err:=append(&pending.waiting,query);err==nil {continue}
            core.report(problems,query.querier,"behavior.memory","No memory to keep a place query that waits for its navigation meshes: it finds no places; free memory")
            result.status=.Empty
        }
        if row!=nil {row^=result}
    }
    if pending.head==len(pending.waiting) {
        clear(&pending.waiting)
        pending.head=0
    } else if pending.head>=64 && pending.head*2>=len(pending.waiting) {
        copy(pending.waiting[:],pending.waiting[pending.head:])
        base.truncate(&pending.waiting,len(pending.waiting)-pending.head)
        pending.head=0
    }
}

// Runs a query of places for the agent of an action now, when the queries of
// the tick (Behavior_Settings.queries, shared with those that wait) are not
// spent: its best places, Found or Empty, without a request. Waiting when they
// are, or while the meshes it reads are still to come: it asks again at the
// next tick. The querier is the agent.
place_pick :: proc(a:^$T,w:Place_World,query:Place_Query) -> (result:Place_Result) {
    smart:=mind_smart_view(a)
    if !place_spend(w,smart.time.tick) {
        result.status,result.offers=.Waiting,-1
        return
    }
    query:=query
    query.querier,query.request=agent(a),0
    result=place_answer(w,smart,query,world_of(a).problems)
    if result.status==.Waiting && w.pending.spent>0 {w.pending.spent-=1}
    return
}

// Takes one of the queries of the tick; false when they are spent.
@(private)
place_spend :: proc "contextless" (w:Place_World,tick:u64) -> bool {
    pending:=w.pending
    if pending==nil {return false}
    if pending.tick!=tick {pending.tick,pending.spent=tick,0}
    budget:=int(w.settings.ptr.queries) if w.settings.ptr!=nil else 4
    if pending.spent>=budget {return false}
    pending.spent+=1
    return true
}

// The answer to a query, as the querier walks and with the claims given.
@(private)
place_answer :: proc(
    w:Place_World,smart:Smart_View,query:Place_Query,problems:^core.Problems,
) -> (result:Place_Result) {
    filter:=place_filter(w.navigation,query.querier,w.paths,w.agents,w.characters,w.walks,w.swims,w.physics)
    _,memory:=place_run(
        w.places,query,&result,w.worlds,w.perceivers,w.perceptions,w.perceivables,
        w.paths,w.navigation,w.physics,&filter,smart,w.agents,w.influence.ptr,
        builds=w.builds,pending=w.pending,bodies=w.bodies,
    )
    if !memory {
        core.report(problems,query.querier,"behavior.memory","no memory for the path search of a place query: its Path tests find no path to any place; free memory")
    }
    return
}

// What the querier walks and crosses, for the Path measure: as navigation moves it.
place_filter :: proc(navigation:core.Ref(nav.Navigation),querier:core.Entity,paths:^core.Table(nav.Nav_Path,$A),agents:^core.Table(nav.Nav_Agent,$B),characters:^core.Table(phys.Character,$E),walks:^core.Table(locomotion.Walk,$C),swims:^core.Table(locomotion.Swim,$D),physics:core.Ref(phys.Physics_State)) -> (result:ai.Nav_Filter) {
    if navigation.ptr==nil || !navigation.ready || navigation.count==0 {return}
    class:=0
    if p,found:=core.get(paths,querier);found && p.class>=0 && int(p.class)<navigation.count {class=int(p.class)}
    agent,_:=core.get(agents,querier)
    walk,_:=core.get(walks,querier)
    return nav.agent_filter(navigation.ptr,class,agent,walk,core.has(swims,querier),nav.agent_gravity(physics,querier,characters))
}

Place_Tests :: bit_set[0..<PLACE_TESTS;u8]

// What became of a candidate of a query.
Place_Fate :: enum u8 {
    Off_Mesh, // not on the navigation of the querier
    Vetoed,   // a test scored it 0: the tests it had not taken were not measured
    Below,    // the best score its measured tests allow stays below the kept: the rest were not measured
    Scored,   // measured, not among the best
    Kept,     // among the best
}

Place_Explained :: struct {
    point:[3]f32,
    entity:core.Entity, // it was laid out from; none for a point
    offer:i8,           // of the smart object it was laid out from; -1 for none
    fate:Place_Fate,
    veto:i8,            // the first test that scored it 0; -1 for none
    measured:Place_Tests,
    inputs,responses:[PLACE_TESTS]f32, // of each test measured
    score:f32,          // when Scored or Kept
}

// Every candidate of one query with what each test measured and scored:
// place_run fills it when it is given one, for whoever asks why.
Place_Explain :: struct {
    candidates:[PLACE_CANDIDATES]Place_Explained,
    count:int,
}

// The candidates of a query, laid one after another.
@(private)
Place_Candidates :: struct {
    points:[PLACE_CANDIDATES]mm.Vec3,
    refs:[PLACE_CANDIDATES]ai.Nav_Ref,
    sources:[PLACE_CANDIDATES]core.Entity, // the entity a candidate was laid out from
    offers:[PLACE_CANDIDATES]i8,           // and its offer
    inputs:[PLACE_CANDIDATES*PLACE_TESTS]f32, // the measures of each, stride apart
    count,stride:int,
}

// Runs one query into a result; evals counts the rays and searches it took.
// With explain, every candidate goes there too, with what became of it.
// Waiting, with nothing measured, while the meshes it reads are still to come
// (place_waits, with the builds of the world); pending.want when it reads
// meshes the caller is to ask navigation for.
place_run :: proc(
    places:^Places,query:Place_Query,result:^Place_Result,
    worlds:^core.Table(core.World_Transform,$A),perceivers:^core.Table(Perceiver,$B),
    perceptions:^core.Table(Perception,$F),perceivables:^core.Table(Perceivable,$C),
    paths:^core.Table(nav.Nav_Path,$D),navigation:core.Ref(nav.Navigation),
    physics:core.Ref(phys.Physics_State),filter:^ai.Nav_Filter,smart:Smart_View,
    agents:^core.Table(nav.Nav_Agent,$E),influence:^Influence,explain:^Place_Explain=nil,
    builds:core.Ref(nav.Navigation_Builds)={},pending:^Place_Pending=nil,bodies:Sight_Bodies={},
) -> (evals:int,memory:bool) {
    query:=query
    memory=true
    result^={request=query.request,status=.Empty,offers=-1}
    if explain!=nil {explain.count=0}
    at_context :: proc(worlds:^core.Table(core.World_Transform,$A),querier:core.Entity,from:Place_Context,target:core.Entity,point:[3]f32) -> (pose:mm.Transform,ok:bool) {
        switch from {
        case .Querier: if p,found:=core.get(worlds,querier);found {return p.transform,true}
        case .Target: if p,found:=core.get(worlds,target);found {return p.transform,true}
        case .Point: return {position=point,rotation=1,scale=1},true
        }
        return
    }
    center:=at_context(worlds,query.querier,query.center,query.target,query.point) or_return
    tests:=query.tests[:min(int(query.test_count),PLACE_TESTS)]
    if pending!=nil {
        for test in tests {pending.maps|=test.measure==.Influence || test.measure==.Cover}
    }
    // A test measured from an entity that is gone has nothing to measure: no place is good.
    froms:[PLACE_TESTS]mm.Transform
    for test,k in tests {froms[k]=at_context(worlds,query.querier,test.from,test.target,test.point) or_return}
    mesh:^ai.Nav_Mesh
    volume:^ai.Nav_Volume
    class:=0
    if p,found:=core.get(paths,query.querier);found && p.class>=0 {class=int(p.class)}
    if navigation.ptr!=nil && builds.ptr!=nil && physics.ptr!=nil && physics.ready && (!navigation.ready || navigation.behind) {
        // Nothing asked for the meshes until now: they are not made, or are of the world as it was before.
        if pending!=nil {pending.want+={navigation.classes[class].class.space if class<navigation.count else .Surface}}
        result.status=.Waiting
        return
    }
    if navigation.ptr!=nil && navigation.ready && class<navigation.count {
        if nav.class_in_volume(navigation.ptr,class) {volume=&navigation.ptr.classes[class].volume} else {mesh=&navigation.ptr.classes[class].mesh}
    }
    c:Place_Candidates
    c.stride=max(len(tests),1)
    for &o in c.offers {o=-1}
    add :: proc(c:^Place_Candidates,at:mm.Vec3,source:core.Entity,offer:i8=-1) {
        if c.count>=PLACE_CANDIDATES {return}
        c.points[c.count],c.sources[c.count],c.offers[c.count]=at,source,offer
        c.count+=1
    }
    switch query.layout {
    case .Rings: c.count=ai.places_rings(center.position,query.inner,query.outer,int(query.rings),int(query.per_ring),c.points[:],mm.quat_forward(center.rotation),query.arc)
    case .Grid: c.count=ai.places_grid(center.position,query.outer,query.spacing,c.points[:])
    case .Mesh:
        if mesh==nil {
            c.count=ai.places_grid(center.position,query.outer,query.spacing,c.points[:])
            break
        }
        from,_,on:=ai.nav_find_nearest_any(mesh,center.position,{0.5,2,0.5})
        if !on || len(places.query.points)==0 && !ai.nav_query_init(&places.query,4096) {break}
        c.count=ai.places_mesh(&places.query,mesh,from,center.position,query.inner,query.outer,query.spacing,filter,c.points[:])
    case .Entities:
        for e in query.entities[:min(int(query.entity_count),PLACE_ENTITIES)] {
            if pose,found:=core.get(worlds,e);found {add(&c,pose.position,e)}
        }
    case .Perceivables:
        for row in 0..<core.count(perceivables) {
            e:=core.entity_at(perceivables,row)
            if e==query.querier || u32(query.teams)&(1<<u32(perceivables.values[row].team))==0 {continue}
            pose,found:=core.get(worlds,e)
            if !found || linalg.length(pose.position-center.position)>query.outer {continue}
            add(&c,pose.position,e)
        }
    case .Remembered:
        for o in perceived(perceptions,query.querier) {
            e:=core.Entity(o.subject)
            if e==query.querier {continue}
            if p,perceivable:=core.get(perceivables,e);perceivable && u32(query.teams)&(1<<u32(p.team))==0 {continue}
            if !(linalg.length(o.position-center.position)<=query.outer) {continue}
            add(&c,o.position,e)
        }
    case .Offers:
        user:=Smart_User{entity=query.querier,priority=query.priority}
        if p,found:=core.get(perceivables,query.querier);found {user.team=p.team}
        if a,found:=core.get(agents,query.querier);found {user.abilities=a.abilities}
        for entry in smart_entries(smart.index.ptr,query.use) {
            offer,open:=smart_offer_at(smart,entry.object,int(entry.offer),user,query.use)
            if !open || linalg.length(mm.Vec3(offer.at)-center.position)>query.outer {continue}
            add(&c,offer.at,offer.object,i8(offer.offer))
            if c.count==PLACE_CANDIDATES {break}
        }
    }
    // Onto the mesh of the querier's class, or into its volume when it flies; those off it go.
    keep:[PLACE_CANDIDATES]bool
    if volume!=nil || mesh!=nil {
        origins:[PLACE_TESTS+1]mm.Vec3
        origins[0]=center.position
        reads:=1
        for test,k in tests {
            if test.measure!=.Path {continue}
            origins[reads]=froms[k].position
            reads+=1
        }
        around:=query.outer if query.layout==.Mesh && mesh!=nil else 0
        if place_waits(pending,navigation.ptr,nav.builds_tracking(builds.ptr,smart.time),class,origins[:reads],
            around,c.points[:c.count]) {
            result.status=.Waiting
            return
        }
        for i in 0..<c.count {
            at:mm.Vec3
            if volume!=nil {_,at,keep[i]=ai.nav_volume_find_nearest(volume,c.points[i],{0.5,1,0.5})}
            if mesh!=nil {c.refs[i],at,keep[i]=ai.nav_find_nearest_any(mesh,c.points[i],{0.5,2,0.5})}
            if keep[i] {c.points[i]=at}
        }
        place_explain_dropped(explain,&c,keep[:],nil,{},.Off_Mesh)
        place_sift(&c,keep[:])
    }
    considerations:[PLACE_TESTS]ai.Consideration
    for test,i in tests {considerations[i]={input=u16(i),min=test.min,max=test.max,response=test.response}}
    rule:=considerations[:len(tests)]
    // A ray, or a search through a volume, is one for each candidate; the
    // other measures read numbers, and the search over a mesh serves all.
    costly:[PLACE_TESTS]bool
    measured:Place_Tests
    expensive:=false
    for test,k in tests {
        costly[k]=test.measure==.Visible || test.measure==.Path && volume!=nil
        if costly[k] {expensive=true}
    }
    // First what reads numbers, then the search over the mesh: a candidate one
    // of them vetoes is not kept, whatever the rest measure.
    for search in ([]bool{false,true}) {
        for test,k in tests {
            if costly[k] || (test.measure==.Path)!=search || c.count==0 {continue}
            measured+={k}
            if test.measure!=.Path {
                for i in 0..<c.count {c.inputs[i*c.stride+k]=place_measure(test,froms[k],c.points[i],query.querier,perceivers,physics,influence,bodies)}
                continue
            }
            if mesh!=nil {evals+=1}
            if !place_paths(places,froms[k].position,c.points[:c.count],c.refs[:c.count],mesh,nil,filter,c.inputs[k:],c.stride) {memory=false}
        }
        for i in 0..<c.count {keep[i]=place_bound(rule,measured,c.inputs[i*c.stride:][:c.stride])>0}
        place_explain_dropped(explain,&c,keep[:],rule,measured,.Vetoed)
        place_sift(&c,keep[:])
    }
    // Then the costly ones, candidate by candidate from the highest score the
    // others allow down, until no candidate left can be among the kept.
    wanted:=clamp(int(query.keep),1,PLACE_KEPT)
    if expensive && c.count>0 {
        bounds:[PLACE_CANDIDATES]f32
        order:[PLACE_CANDIDATES]u8
        for i in 0..<c.count {
            bounds[i]=place_bound(rule,measured,c.inputs[i*c.stride:][:c.stride])
            at:=i
            for at>0 && bounds[order[at-1]]<bounds[i] {order[at]=order[at-1];at-=1}
            order[at]=u8(i)
        }
        keep={}
        top:[PLACE_KEPT]f32
        tops:=0
        candidates: for o,n in order[:c.count] {
            i:=int(o)
            if tops==wanted && place_below(bounds[i],top[wanted-1]) {
                for below in order[n:c.count] {place_explain_add(explain,&c,int(below),rule,measured,.Below)}
                break
            }
            row:=c.inputs[i*c.stride:][:c.stride]
            taken:=measured
            for measure in ([]Place_Measure{.Visible,.Path}) {
                for test,k in tests {
                    if !costly[k] || test.measure!=measure {continue}
                    evals+=1
                    if measure==.Path {
                        if !place_paths(places,froms[k].position,c.points[i:][:1],c.refs[i:][:1],nil,volume,filter,row[k:],c.stride) {memory=false}
                    } else {row[k]=place_measure(test,froms[k],c.points[i],query.querier,perceivers,physics,influence,bodies)}
                    taken+={k}
                    if !(ai.consideration_score(rule[k],row)>0) {
                        place_explain_add(explain,&c,i,rule,taken,.Vetoed)
                        continue candidates
                    }
                }
            }
            keep[i]=true
            score:=ai.score_considerations(rule,1,row)
            if tops<wanted {tops+=1} else if !(score>top[wanted-1]) {continue}
            at:=tops-1
            for at>0 && top[at-1]<score {top[at]=top[at-1];at-=1}
            top[at]=score
        }
        place_sift(&c,keep[:])
    }
    best:[PLACE_KEPT]ai.Place_Score
    kept:=ai.places_best(rule,c.inputs[:c.count*c.stride],c.stride,best[:wanted])
    for score,i in best[:kept] {
        result.points[i]=c.points[score.index]
        result.scores[i]=score.score
        result.entities[i]=c.sources[score.index]
        result.offers[i]=c.offers[score.index]
    }
    if explain!=nil {
        chosen:[PLACE_CANDIDATES]bool
        for score in best[:kept] {chosen[score.index]=true}
        for i in 0..<c.count {place_explain_add(explain,&c,i,rule,~Place_Tests{},.Kept if chosen[i] else .Scored)}
    }
    result.count=u8(kept)
    result.status=.Found if kept>0 else .Empty
    return
}

// Tiles on each side of the center the points of a mesh are looked for in (the layout Mesh).
PLACE_MESH_TILES :: 8

// Whether a query waits for the meshes of its class, where it reads them: a tile or a zone
// that builds, or waits for a build that comes, is not read yet. While something that lasts
// asks for the meshes of its space (an agent, what the scene is authored with, a source, a
// bake) they are kept as the collision is: the query waits only for a tile never built under
// its center or the origins of its Path tests (origins), as the path of an agent there waits;
// one built before is read while it builds again, as agents walk it, and a candidate on a tile
// still to come is off the mesh. With none of those the query asks for the meshes itself
// (pending.want), and what is marked may have waited for long: every tile it reads, those of
// its candidates and, with around, those within that many metres of the center (whose points
// are its candidates), is read once built again. Without the builds of a world nothing is
// known to come.
@(private)
place_waits :: proc(
    pending:^Place_Pending,n:^nav.Navigation,b:^nav.Build_Tracking,class:int,
    origins:[]mm.Vec3,around:f32,candidates:[]mm.Vec3,
) -> bool {
    if b==nil {return false}
    c:=&n.classes[class]
    demand:=b.demand[c.class.space]
    kept:=demand&{.Agents,.Authored,.Sources,.Bakes}!={}
    candidates,around:=candidates,around
    if kept {candidates,around=nil,0} else if pending!=nil {pending.want+={c.class.space}}
    // None of its tiles builds or can start a build: those marked wait for their collision to load.
    if c.pending==c.loading {return false}
    coming :: proc "contextless" (n:^nav.Navigation,b:^nav.Build_Tracking,class:int,key:u64,built,kept:bool) -> bool {
        c:=&n.classes[class]
        mark:=base.hash_map_ptr(&c.marks,key)
        if mark==nil || built && kept {return false}
        if mark.building {return true}
        return mark.dirty && !mark.unloaded && nav.builds_in_reach(n,b,class,key)
    }
    if c.class.space!=.Surface {
        for points in ([2][]mm.Vec3{origins,candidates}) {
            for point in points {
                zone:=ai.nav_volume_coord(&c.volume,point)
                if coming(n,b,class,nav.zone_key(zone),ai.nav_volume_zone_at(&c.volume,zone)!=nil,kept) {return true}
            }
        }
        return false
    }
    for points in ([2][]mm.Vec3{origins,candidates}) {
        for point in points {
            coord:=ai.nav_mesh_coord(&c.mesh,point)
            if coming(n,b,class,nav.coord_key(coord),ai.nav_mesh_tile_at(&c.mesh,coord)!=nil,kept) {return true}
        }
    }
    if !(around>0) {return false}
    middle:=ai.nav_mesh_coord(&c.mesh,origins[0])
    low,high:=ai.nav_mesh_coord(&c.mesh,origins[0]-{around,0,around}),ai.nav_mesh_coord(&c.mesh,origins[0]+{around,0,around})
    low,high=linalg.max(low,middle-PLACE_MESH_TILES),linalg.min(high,middle+PLACE_MESH_TILES)
    for z in low.y..=high.y {
        for x in low.x..=high.x {
            if coming(n,b,class,nav.coord_key({x,z}),ai.nav_mesh_tile_at(&c.mesh,{x,z})!=nil,kept) {return true}
        }
    }
    return false
}

// Keeps the candidates of keep, in their order.
@(private)
place_sift :: proc(c:^Place_Candidates,keep:[]bool) {
    kept:=0
    for i in 0..<c.count {
        if !keep[i] {continue}
        c.points[kept],c.refs[kept],c.sources[kept],c.offers[kept]=c.points[i],c.refs[i],c.sources[i],c.offers[i]
        copy(c.inputs[kept*c.stride:][:c.stride],c.inputs[i*c.stride:][:c.stride])
        kept+=1
    }
    c.count=kept
}

// The highest score a candidate can reach once the tests not yet measured
// are: theirs taken as 1, since each multiplies it by at most that.
@(private)
place_bound :: proc(rule:[]ai.Consideration,measured:Place_Tests,row:[]f32) -> f32 {
    product:f32=1
    for c,k in rule {if k in measured {product*=ai.consideration_score(c,row)}}
    return ai.score_product(product,len(rule),1)
}

// Into explain, a candidate with the tests measured of it.
@(private)
place_explain_add :: proc(explain:^Place_Explain,c:^Place_Candidates,i:int,rule:[]ai.Consideration,measured:Place_Tests,fate:Place_Fate) {
    if explain==nil || explain.count>=PLACE_CANDIDATES {return}
    row:=c.inputs[i*c.stride:][:c.stride]
    e:=&explain.candidates[explain.count]
    explain.count+=1
    e^={point=c.points[i],entity=c.sources[i],offer=c.offers[i],fate=fate,veto=-1}
    for k in 0..<len(rule) {
        if k not_in measured {continue}
        e.measured+={k}
        e.inputs[k],e.responses[k]=row[k],ai.consideration_score(rule[k],row)
        if e.veto<0 && !(e.responses[k]>0) {e.veto=i8(k)}
    }
    if fate==.Scored || fate==.Kept {e.score=ai.score_considerations(rule,1,row)}
}

// Into explain, the candidates keep drops.
@(private)
place_explain_dropped :: proc(explain:^Place_Explain,c:^Place_Candidates,keep:[]bool,rule:[]ai.Consideration,measured:Place_Tests,fate:Place_Fate) {
    if explain==nil {return}
    for i in 0..<c.count {if !keep[i] {place_explain_add(explain,c,i,rule,measured,fate)}}
}

// Whether a score from a product no greater than that of bound stays below
// top: the f32 rounding of the compensation can lift a lower product by a few
// ulps, relative to the score or, near zero, absolute.
@(private)
place_below :: proc "contextless" (bound,top:f32) -> bool {return bound+bound*1e-5+1e-37<top}

@(private)
place_measure :: proc(test:Place_Test,from:mm.Transform,candidate:mm.Vec3,querier:core.Entity,perceivers:^core.Table(Perceiver,$A),physics:core.Ref(phys.Physics_State),influence:^Influence,bodies:Sight_Bodies={}) -> f32 {
    source,target:=test.from,test.target
    #partial switch test.measure {
    case .Distance:
        return linalg.length(candidate-from.position)
    case .Facing:
        forward:=mm.quat_forward(from.rotation)
        to:=candidate-from.position
        to.y,forward.y=0,0
        if linalg.length(to)<1e-4 || linalg.length(forward)<1e-4 {return 1}
        return linalg.dot(linalg.normalize(to),linalg.normalize(forward))
    case .Visible:
        eyes:=f32(0)
        who:=querier if source==.Querier else target if source==.Target else core.NONE
        if perceivers!=nil && who!=core.NONE {
            if p,found:=core.get(perceivers,who);found {eyes=p.eyes}
        }
        eye:=from.position+{0,sight_height(eyes,SIGHT_EYES,bodies,who,from.scale.y),0}
        point:=candidate+{0,1.2,0}
        to:=point-eye
        distance:=linalg.length(to)
        if distance<1e-4 {return 1}
        if _,blocked:=phys.raycast(physics,eye,to/distance,distance,who,sight_filter(test.sight_layers));blocked {
            return 0
        }
        return 1
    case .Influence:
        return influence_at(influence,candidate,test.teams)
    case .Cover:
        return cover_at(influence,candidate,from.position)
    }
    return 0
}

// The Path measure of every candidate from one origin, into out at the stride:
// on a mesh, one search from where the origin stands to all of them; through
// a volume, a search for each.
@(private)
place_paths :: proc(places:^Places,origin:mm.Vec3,candidates:[]mm.Vec3,refs:[]ai.Nav_Ref,mesh:^ai.Nav_Mesh,volume:^ai.Nav_Volume,filter:^ai.Nav_Filter,out:[]f32,stride:int) -> (memory:bool) {
    for i in 0..<len(candidates) {out[i*stride]=PLACE_NO_PATH}
    if volume!=nil {
        from_ref,start,ok:=ai.nav_volume_find_nearest(volume,origin,{0.5,1,0.5})
        if !ok {return true}
        if len(places.volume_query.points)==0 && !ai.nav_volume_query_init(&places.volume_query,4096) {return false}
        if len(places.refs)==0 && resize(&places.refs,1024)!=nil {return false}
        for candidate,i in candidates {
            to_ref,end,found:=ai.nav_volume_find_nearest(volume,candidate,{0.5,1,0.5})
            if !found {continue}
            _,status,partial:=ai.nav_volume_find_path(&places.volume_query,volume,from_ref,to_ref,start,end,places.refs[:])
            if status==.Found && !partial {out[i*stride]=ai.search_cost(&places.volume_query.search)}
        }
        return true
    }
    if mesh==nil {return true}
    from_ref,start,ok:=ai.nav_find_nearest_any(mesh,origin,{0.5,2,0.5})
    if !ok {return true}
    if len(places.query.points)==0 && !ai.nav_query_init(&places.query,4096) {return false}
    if !ai.nav_costs(&places.query,mesh,from_ref,start,filter,refs) {return true}
    for candidate,i in candidates {
        if cost,found:=ai.nav_cost_to(&places.query,mesh,refs[i],candidate);found {out[i*stride]=cost}
    }
    return true
}
