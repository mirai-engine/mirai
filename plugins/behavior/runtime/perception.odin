package behavior

import "base:intrinsics"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "mirai:core"
import "mirai:std/ai"
import mm "mirai:std/math"
import "mirai:std/spatial"
import nav "plugins:navigation/runtime"
import phys "plugins:physics/runtime"

// What agents perceive. A Perceiver sees the Perceivables of the teams it
// notices that are in its cone, or within `aware` of its eyes, and that a ray
// of the physics reaches, and hears the noises the game makes of those teams,
// or of none, within its hearing, or meant for it alone; it remembers each in
// its Perception, surer the more recently it perceived it, and forgets it
// `forget` seconds after it last did, or at once when it is destroyed. Each
// looks only at those around it, found in a grid of their sight points made every
// tick (Sight). The rays of a tick are shared by all perceivers within
// Behavior_Settings.rays, in turns; a perceiver cut short by them goes first
// in the next tick, from where it stopped, so every subject in sight is
// looked at again within as many ticks as there are candidates per ray. What
// a perceiver saw last stays in sight a little farther and wider
// (SIGHT_KEEP), so that at the edge it is not noticed and forgotten in turn.
// A perceiver far from the players (nav.Nav_Far), off with its rows,
// perceives when its brain decides (nav.nav_far_decide), without rays: the
// collision where it is is not loaded.

// A side: a perceiver notices the teams of its mask.
@(names="TEAM_")
Team :: distinct u8
TEAM_NEUTRAL :: Team(0)

@(name_bits="Team")
Teams :: distinct u32

@(component,description="Sees, hears and remembers: the Perceivables of the teams it notices in its cone of sight, or close around it, that nothing hides, and the noises of those teams, or of none, within its hearing.")
Perceiver :: struct {
    sight:f32 `mirai:"min=0,unit=m"`,          // how far it sees
    angle:f32 `mirai:"angle,min=0"`,           // half of the cone it sees, from where its body faces
    eyes:f32 `mirai:"unit=m"`,                 // above its origin; 0: automatic, those of its capsule or collider as it stands now
    hearing:f32 `mirai:"min=0"`,               // times the loudness of a noise, in metres, that it hears
    forget:f32 `mirai:"min=0,unit=s"`,         // after it stops perceiving something
    aware:f32 `mirai:"min=0,unit=m"`,          // of its eyes, within which it sees all around; 0: only its cone
    notices:Teams,
    sight_layers:phys.Collision_Layers,        // zero uses SIGHT_LAYERS_DEFAULT
}
SIGHT_LAYERS_DEFAULT :: phys.COLLISION_LAYERS_ALL
PERCEIVER_DEFAULT :: Perceiver{
    sight=20,angle=1.0472,hearing=1,forget=8,
    notices=Teams(0xffffffff),sight_layers=SIGHT_LAYERS_DEFAULT,
}

@(component,description="Can be seen by Perceivers that notice its team, at the height of its point above its origin.")
Perceivable :: struct {
    team:Team,
    point:f32 `mirai:"unit=m"`, // above its origin, where it is looked at; 0: automatic, the torso of its capsule or collider as it stands now
}
PERCEIVABLE_DEFAULT :: Perceivable{}

// Where the eyes and the torso of a body are, in its height from the feet: those of a person of 1.8 m, whose
// heights an entity without a body takes.
SIGHT_EYES :: f32(1.6/1.8)
SIGHT_TORSO :: f32(1/1.8)
SIGHT_PERSON :: f32(1.8) // m

// The bodies whose height gives the eyes and the points left automatic. Without tables, all are of SIGHT_PERSON.
@(params)
Sight_Bodies :: struct {
    colliders:^core.Table(phys.Collider,.Read),
    character_states:^core.Table(phys.Character_State,.Read),
}

// How high above its origin a perceiver looks from (share SIGHT_EYES) or a subject is looked at (SIGHT_TORSO):
// what its component gives or, at 0, that share of the height of its body now, lower while it crouches.
sight_height :: proc "contextless" (given,share:f32,bodies:Sight_Bodies,e:core.Entity,scale:f32) -> f32 {
    if given!=0 {return given}
    if bodies.character_states!=nil {
        if state,ok:=core.get(bodies.character_states,e);ok && state.height>0 {return state.height*share}
    }
    if bodies.colliders!=nil {
        if collider,ok:=core.get(bodies.colliders,e);ok {
            half:=f32(0)
            #partial switch collider.kind {
            case .Box: half=collider.size.y
            case .Sphere: half=collider.size.x
            case .Capsule: half=collider.size.x+collider.size.y
            case .Cylinder: half=collider.size.y
            }
            if half>0 {return (collider.center.y+half*(2*share-1))*scale}
        }
    }
    return SIGHT_PERSON*share
}

// What a perceiver remembers. Behavior adds it to every Perceiver and is its only writer.
@(component,life="runtime",description="What the perceiver remembers of what it saw and heard, and how sure it still is.")
Perception :: struct {
    memory:ai.Perception_Memory `mirai:"transient,readonly"`,
    next:u32 `mirai:"transient,hidden"`, // row of the Perceivable it looks at first in its next turn
}

// The observations of a perceiver, read-only until the table settles.
perceived :: proc "contextless" (perceptions:^core.Table(Perception,$A),observer:core.Entity) -> []ai.Observation {
    if perceptions==nil {return nil}
    row:=behavior_row(perceptions,observer,true)
    if row<0 || perceptions.off[row] {return nil}
    memory:=&perceptions.values[row].memory
    return memory.items[:clamp(memory.count,0,ai.PERCEPTION_CAPACITY)]
}

perception_best :: proc "contextless" (
    perceptions:^core.Table(Perception,$A),observer:core.Entity,from:mm.Vec3,
) -> (ai.Observation,bool) {
    if perceptions!=nil {
        if row:=behavior_row(perceptions,observer,true);row>=0 && !perceptions.off[row] {
            return ai.memory_best(&perceptions.values[row].memory,from)
        }
    }
    return {},false
}

// Whether the influence maps are made. On is for a game that reads them by itself (influence_at, cover_at).
Influence_Use :: enum u8 {Automatic,On,Off}

// The work of perception, of the queries of places, of the influence maps and
// of the minds in a tick, for all the agents, and where the maps are.
@(storage,life="setting")
Behavior_Settings :: struct {
    rays:i32 `mirai:"min=0,advanced"`,    // of sight
    queries:i32 `mirai:"min=0,advanced"`, // of places
    influence_maps:Influence_Use, // Automatic: from the first place query that measures Influence or Cover
    sight_layers:phys.Collision_Layers, // for influence cover; zero uses SIGHT_LAYERS_DEFAULT
    influence_cell:f32 `mirai:"min=0,unit=m"`,     // across a cell of the influence maps; 0: no maps
    influence_size:i32 `mirai:"min=0,max=1024"`,   // cells on a side; 0: automatic, those that cover where the navigation makes meshes, at most INFLUENCE_MOST
    influence_center:[3]f32 `mirai:"unit=m"`,      // of the maps; its height is where the ground of a cell is looked for from above. Zero with an automatic size: the middle of what they cover
    influence_cells:i32 `mirai:"min=1,advanced"`,  // spread in a tick
    influence_rays:i32 `mirai:"min=0,advanced"`,   // of cover in a tick
    influence_falloff:f32 `mirai:"min=0,max=1"`,   // of an influence, per metre
    influence_blend:f32 `mirai:"min=0,max=1"`,     // of the way to the new value a pass moves a cell
    think_near:f32 `mirai:"min=0,unit=m"`,    // per this from a source, a tick less often an agent decides; 0: none
    think_slowest:f32 `mirai:"min=0,unit=s"`, // between two decisions of an agent at most
}
BEHAVIOR_SETTINGS_DEFAULT :: Behavior_Settings{
    rays=256,queries=4,sight_layers=SIGHT_LAYERS_DEFAULT,
    influence_cell=2,influence_cells=8192,influence_rays=90,influence_falloff=0.15,influence_blend=0.6,
    think_near=80,think_slowest=0.5,
}

// A noise the game makes: whoever hears it within loudness times its hearing,
// or only `listener` wherever it is (a hit, a touch), and notices its team,
// perceives its maker there as of `age` ticks ago. Its team is that of its
// maker's Perceivable; a noise of no team is heard by all.
Noise :: struct {
    position:[3]f32,
    loudness:f32,         // m it carries for a hearing of 1; unused with a listener
    maker:core.Entity,    // whom it reveals; none: only the place
    team:Maybe(Team),     // when its maker is not a Perceivable; none: of no team
    listener:core.Entity, // the only perceiver it reaches; none: those that hear it
    age:u32,              // ticks since the maker was there
}

@(storage,queue)
Noises :: struct {
    using queue:core.Queue(Noise),
}

noise :: proc(noises:^Noises,n:Noise) {core.push(&noises.queue,n)}

Perception_Event_Kind :: enum u8 {Noticed,Forgot}

Perception_Event :: struct {
    kind:Perception_Event_Kind,
    perceiver:core.Entity,
    subject:core.Entity,
    sense:ai.Sense,
    position:[3]f32,
}

@(storage)
Perception_Events :: struct {
    using queue:core.Events(Perception_Event),
}

// Where the turns of sight are.
@(storage)
Perceiving :: struct {
    next:u32,        // the perceiver that looks first in the next tick
    shapes:[2]core.Shape, // the rows of the perceivers and the perceptions when the perceivers last got their Perception
    remembering:u32, // perceivers, on or off, that remember something
}

SIGHT_CELL :: f32(16) // m across a cell of the grid the Perceivables are looked for in
SENSE_SCAN :: f32(0.2) // of the box of the points, from which a query reads them all
SIGHT_KEEP :: f32(1.1) // times its sight and angle within which a perceiver keeps what it saw last

// Sight points, broadcast positions and addressed queues, rebuilt from this tick's inputs.
@(storage,life="world_host",replay_driver)
Sight :: struct {
    using visible:Sense_Index,
    audible:Sense_Index,
    loudest:f32,
    broadcasts:int,
    near:int, // entries of visible near the players: those far from them come after
    first,next:[dynamic]u32, // addressed noises by perceiver row, queue index plus one
}

// Points by entry, in table order. sense_around marks the entries of a query and
// sense_next gives them in that order, so no query sorts and one cut short by the
// rays reads no more than it needs.
@(private)
Sense_Index :: struct {
    grid:spatial.Grid, // an item is its entry
    rows:[]u32,        // ascending
    points:[]mm.Vec3,
    marks:[]u64,       // a bit per entry
    word,words:int,    // of marks, those still to give
    bounds:mm.Aabb,
}

sight_free :: proc(s:^Sight) {
    sense_free(&s.visible)
    sense_free(&s.audible)
    delete(s.first)
    delete(s.next)
    s^={}
}

@(private)
sense_free :: proc(s:^Sense_Index) {
    delete(s.rows,s.grid.allocator)
    delete(s.points,s.grid.allocator)
    delete(s.marks,s.grid.allocator)
    spatial.grid_destroy(&s.grid)
    s^={}
}

@(private)
sense_prepare :: proc(s:^Sense_Index,capacity:int) -> bool {
    if capacity<=len(s.rows) {return true}
    made:Sense_Index
    if !spatial.grid_init(&made.grid,{cell_size=SIGHT_CELL,buckets=capacity*2,item_capacity=capacity}) {
        return false
    }
    errors:[3]mem.Allocator_Error
    made.rows,errors[0]=make([]u32,capacity,made.grid.allocator)
    made.points,errors[1]=make([]mm.Vec3,capacity,made.grid.allocator)
    made.marks,errors[2]=make([]u64,(capacity+63)/64,made.grid.allocator)
    if errors!={} {sense_free(&made);return false}
    sense_free(s)
    s^=made
    return true
}

@(step="fixed",stage="input",server,stale="Character_State Nav_Far World_Transform")
perception_update :: proc(
    perceivers:^core.Table(Perceiver,.Read),perceptions:^core.Table(Perception),perceivables:^core.Table(Perceivable,.Read),
    worlds:^core.Table(core.World_Transform,.Read),settings:core.Ref(Behavior_Settings),turns:^Perceiving,sight:^Sight,
    noises:^Noises,events:^Perception_Events,physics:core.Ref(phys.Physics_State),fars:^core.Table(nav.Nav_Far,.Read),entities:core.Ref(core.Entities),time:core.Time,problems:^core.Problems,
    bodies:Sight_Bodies,
) {
    if core.reshaped(perceivers,&turns.shapes[0]) | core.reshaped(perceptions,&turns.shapes[1]) {
        for row in 0..<core.count(perceivers) {
            e:=core.entity_at(perceivers,row)
            if core.raw_row(core.raw(perceptions),e)<0 && !core.add(perceptions,e,Perception{}) {
                core.report(problems,e,"behavior.memory","No memory for Perception; free memory")
            }
        }
        turns.remembering=0
        for e,row in perceptions.entities {
            observer:=core.raw_row(core.raw(perceivers),e)
            if observer<0 || perceivers.off[observer] {
                core.remove(perceptions,e)
            } else if perceptions.values[row].memory.count>0 {turns.remembering+=1}
        }
    }
    heard:=core.take(&noises.queue)
    if !time.playing || time.dt<=0 {return}
    // With nobody to look at or to hear, and nothing remembered, nobody perceives or forgets.
    if len(perceivers.entities)==0 || len(perceivables.entities)==0 && len(heard)==0 && turns.remembering==0 {return}
    for &n in heard {
        if maker,ok:=sight_row(perceivables,n.maker,far_of(fars,n.maker));ok {n.team=maker.team}
    }
    if len(heard)>0 && !hearing_gather(sight,perceivers,heard,cap(noises.items)) {
        core.report(problems,core.NONE,"behavior.memory","No memory to index noises this tick")
        heard=nil
    }
    count:=core.count(perceivers)
    rays:=sight_rays(settings)
    budgeted:=rays>0
    far_count:=0
    if nav.nav_far_decide(time) && fars!=nil && len(fars.entities)>0 {
        far_count=len(perceivers.entities)-count
    }
    // Sight is private scratch. A place query and influence still see the whole table.
    teams:Teams
    if rays>0 {
        for p in perceivers.values[:count] {teams|=p.notices}
    }
    for row in count..<count+far_count {
        if !perceivers.off[row] && far_of(fars,perceivers.entities[row]) {teams|=perceivers.values[row].notices}
    }
    targets:=len(perceivables.entities) if far_count>0 else core.count(perceivables)
    looking:=teams!=0 && targets>0
    if looking {
        if !sense_prepare(&sight.visible,cap(perceivables.entities)) {
            core.report(problems,core.NONE,"behavior.memory","No memory to look for the %d Perceivables around each perceiver: nobody sees in this tick; free memory",targets)
            looking=false
        } else {
            sight_gather(sight,perceivables,worlds,fars,targets,teams,bodies)
            looking=sight.grid.item_count>0
        }
    }
    if !looking && len(heard)==0 && turns.remembering==0 {return}
    first:=int(turns.next)%max(count,1)
    // Far observers go first, once after movement, without using the local ray budget.
    for k in 0..<far_count+count {
        far:=k<far_count
        turn:=far || rays>0 || !budgeted
        if !turn && len(heard)==0 {break}
        row:=count+k if far else (first+k-far_count)%count
        e:=perceivers.entities[row]
        if far && (perceivers.off[row] || !far_of(fars,e)) {continue}
        p:=perceivers.values[row]
        pose,placed:=core.get(worlds,e)
        if !placed {continue}
        i:=behavior_row(perceptions,e,far)
        mine:^Perception
        if i>=0 {
            if perceptions.off[i] {continue}
            mine=&perceptions.values[i]
        } else if far {
            // A restored far agent can already be due before the first settle.
            if !core.add(perceptions,e,Perception{}) {
                core.report(problems,e,"behavior.memory","No memory for Perception; free memory")
                continue
            }
            mine=core.staged(perceptions,e)
        } else {continue}
        remembered:=mine.memory.count>0
        eye:=pose.position+mm.Vec3{0,sight_height(p.eyes,SIGHT_EYES,bodies,e,pose.scale.y),0}
        view:Sight_View
        if looking && (far || rays>0) && p.notices!=0 {
            view=sight_view(p,eye,mm.quat_forward(pose.rotation))
            entries:=int(sight.grid.item_count)
            if far && entries>ai.PERCEPTION_CAPACITY && sight_full(&mine.memory) {
                // With no replaceable slot, only a known subject can change memory.
                // Refreshes are independent and emit no events.
                sense_start(&sight.visible)
                for o in mine.memory.items {
                    r:=behavior_row(perceivables,core.Entity(o.subject),true)
                    if r<0 {continue}
                    if entry,found:=slice.binary_search(sight.rows[:entries],u32(r));found {sense_mark(&sight.visible,entry)}
                }
            } else {
                from:=0
                if !far {
                    entries=sight.near
                    if mine.next>0 {from,_=slice.binary_search(sight.rows[:entries],mine.next)}
                }
                sense_around(&sight.visible,eye,p.sight*SIGHT_KEEP,from,entries,&view)
            }
        } else {sense_start(&sight.visible)}
        // A blocked ray or a rejected team alone changes nothing in the observer.
        written:=i<0
        next:=mine.next
        if far || rays>0 {
            filter:=sight_filter(p.sight_layers)
            next=0
            fresh:=0
            for entry in sense_next(&sight.visible) {
                target:=sight.rows[entry]
                subject:=perceivables.entities[target]
                if subject==e || !noticed(p,perceivables.values[target].team) {continue}
                point:=sight.points[entry]
                if !sees(&view,&mine.memory,subject,point) {continue}
                if !far && rays<=0 {next=target;break}
                if !far {
                    rays-=1
                    to:=point-eye
                    distance:=linalg.length(to)
                    if distance>1e-4 {
                        if hit,blocked:=phys.raycast(physics,eye,to/distance,distance,e,filter);blocked && hit.entity!=subject {continue}
                    }
                }
                at,_:=core.get(worlds,subject)
                if !written {
                    perception_write(perceptions,e,i)
                    written=true
                }
                change:=ai.memory_perceive(&mine.memory,u64(subject),at.position,.Sight,1,time.tick)
                if change==.New {
                    core.push(&events.queue,Perception_Event{kind=.Noticed,perceiver=e,subject=subject,sense=.Sight,position=at.position})
                }
                // Each subject occurs once. No later one can replace a full memory
                // of fresh sightings. Local observers must still take their ray turns.
                if far && change!=.None {
                    fresh+=1
                    if fresh==ai.PERCEPTION_CAPACITY {break}
                }
            }
            if !far && rays<=0 {
                if next!=0 {turns.next=u32(row)} else if k+1<far_count+count {turns.next=u32((row+1)%count)}
            }
        }
        if !written {
            if next==mine.next && !(remembered && turn) && len(heard)==0 {continue}
            perception_write(perceptions,e,i)
        }
        mine.next=next
        if len(heard)>0 {hear(sight,row,&mine.memory,e,p,pose.position,heard,events,time)}
        if turn {forget(&mine.memory,e,p,events,entities.ptr,time)}
        remembering_count(turns,remembered,mine.memory.count>0)
    }
}

@(private)
sight_full :: proc "contextless" (memory:^ai.Perception_Memory) -> bool {
    if memory.count!=ai.PERCEPTION_CAPACITY {return false}
    for o in memory.items {if o.confidence<1 {return false}}
    return true
}

@(private)
perception_write :: proc(table:^core.Table(Perception),e:core.Entity,row:int) {
    if row<core.count(table) {core.edit_at(table,row)} else {core.raw_touch(core.raw(table),e)}
}

// A component explicitly turned off stays off even during a far step.
@(private)
sight_row :: proc "contextless" (table:^core.Table($T,$A),e:core.Entity,far:bool) -> (T,bool) {
    if i:=behavior_row(table,e,far);i>=0 && !table.off[i] {return table.values[i],true}
    return {},false
}

// The rays of sight of a tick: with none, the perceivers near the players do not look.
@(private)
sight_rays :: #force_inline proc "contextless" (settings:core.Ref(Behavior_Settings)) -> int {
    if settings.ptr==nil {return int(BEHAVIOR_SETTINGS_DEFAULT.rays)}
    return int(settings.ptr.rays)
}

@(private)
sight_filter :: proc "contextless" (layers:phys.Collision_Layers) -> phys.Query_Filter {
    return phys.query_hits(SIGHT_LAYERS_DEFAULT if layers==0 else layers)
}

@(private)
remembering_count :: #force_inline proc "contextless" (turns:^Perceiving,before,after:bool) {
    if after && !before {turns.remembering+=1}
    if before && !after && turns.remembering>0 {turns.remembering-=1}
}

// Only the subjects of a team some observer can see, including those far
// away on a far decision tick. Index the point at its actual sight height.
@(private)
sight_gather :: proc(s:^Sight,perceivables:^core.Table(Perceivable,$A),worlds:^core.Table(core.World_Transform,$B),fars:^core.Table(nav.Nav_Far,$C),rows:int,teams:Teams,bodies:Sight_Bodies) {
    spatial.grid_clear(&s.grid)
    s.bounds,s.near=mm.AABB_EMPTY,0
    for row in 0..<rows {
        subject:=perceivables.values[row]
        if u32(teams)&(1<<u32(subject.team))==0 {continue}
        e:=perceivables.entities[row]
        if row>=core.count(perceivables) && (perceivables.off[row] || !far_of(fars,e)) {continue}
        at,ok:=core.get(worlds,e)
        if !ok {continue}
        point:=at.position+mm.Vec3{0,sight_height(subject.point,SIGHT_TORSO,bodies,e,at.scale.y),0}
        if entry,ok:=spatial.grid_insert(&s.grid,{point,point},u64(row));ok {
            s.rows[entry],s.points[entry]=u32(row),point
            s.bounds=mm.aabb_add_point(s.bounds,point)
            if row<core.count(perceivables) {s.near=int(entry)+1}
        }
    }
}

// Forgets what a query before did not give.
@(private)
sense_start :: proc "contextless" (s:^Sense_Index) {
    for word in s.word..<s.words {s.marks[word]=0}
    s.word,s.words=len(s.marks),0
}

@(private)
sense_mark :: #force_inline proc "contextless" (s:^Sense_Index,entry:int) {
    word:=entry>>6
    s.marks[word]|=1<<uint(entry&63)
    s.word,s.words=min(s.word,word),max(s.words,word+1)
}

// The next entry marked. Table order decides both the turns of the rays and
// what a full memory keeps.
@(private)
sense_next :: #force_inline proc "contextless" (s:^Sense_Index) -> (entry:int,ok:bool) {
    for s.word<s.words {
        if bits:=s.marks[s.word];bits!=0 {
            s.marks[s.word]=bits&(bits-1)
            return s.word<<6+int(intrinsics.count_trailing_zeros(bits)),true
        }
        s.word+=1
    }
    return
}

// Marks the entries from..<limit within reach of eye, more or less, or with a view those it sees at most.
@(private)
sense_around :: proc(s:^Sense_Index,eye:mm.Vec3,reach:f32,from,limit:int,view:^Sight_View=nil) {
    sense_start(s)
    if from>=limit {return}
    // The rounding of the box hides no point at the edge.
    reach:=abs(reach)*(1+2*math.F32_EPSILON)
    // Over much of where the points are, reading all is less than following the lists of the cells.
    box:mm.Aabb
    share:=f32(1)
    for axis in 0..<3 {
        most:=reach+abs(eye[axis])*math.F32_EPSILON
        box.min[axis],box.max[axis]=max(eye[axis]-most,s.bounds.min[axis]),min(eye[axis]+most,s.bounds.max[axis])
        if extent:=s.bounds.max[axis]-s.bounds.min[axis];extent>0 {share*=(box.max[axis]-box.min[axis])/extent}
    }
    if !(share<SENSE_SCAN) {
        if view==nil {
            for i in from..<limit {sense_mark(s,i)}
            return
        }
        for point,i in s.points[from:limit] {
            if sight_view_has(view,.Kept,point) {sense_mark(s,from+i)}
        }
        return
    }
    query:=spatial.grid_query(&s.grid,box)
    for {
        item,_,ok:=spatial.grid_query_next(&query)
        if !ok {break}
        entry:=int(item)
        if entry<from || entry>=limit {continue}
        if view==nil || sight_view_has(view,.Kept,s.points[entry]) {sense_mark(s,entry)}
    }
}

far_of :: proc "contextless" (fars:^core.Table(nav.Nav_Far,$A),e:core.Entity) -> bool {
    return fars!=nil && core.raw_row(core.raw(fars),e)>=0
}

@(private)
noticed :: #force_inline proc "contextless" (p:Perceiver,team:Team) -> bool {return u32(p.notices)&(1<<u32(team))!=0}

// How far and wide a perceiver sees what it did not see last (First), and what it did (Kept).
@(private)
Sight_Hold :: enum u8 {First,Kept}

// The sight of a perceiver from where it stands: its cones, and the square of
// how far it sees all around, below 0 without `aware`.
@(private)
Sight_View :: struct {
    cones:[Sight_Hold]ai.Sight_Cone,
    aware:[Sight_Hold]f32,
}

@(private)
sight_view :: proc "contextless" (p:Perceiver,eye,forward:mm.Vec3) -> (view:Sight_View) {
    for keep,hold in ([Sight_Hold]f32{.First=1,.Kept=SIGHT_KEEP}) {
        view.cones[hold]=ai.sight_cone(eye,forward,p.sight*keep,p.angle*keep)
        aware:=min(p.aware,p.sight*keep)
        view.aware[hold]=aware*aware if p.aware>0 else -1
    }
    return
}

@(private)
sight_view_has :: #force_inline proc "contextless" (view:^Sight_View,hold:Sight_Hold,point:mm.Vec3) -> bool {
    return ai.sight_cone_has(&view.cones[hold],point) || view.aware[hold]>=0 && linalg.length2(point-view.cones[hold].eye)<=view.aware[hold]
}

@(private)
sight_hold :: proc "contextless" (memory:^ai.Perception_Memory,subject:core.Entity) -> Sight_Hold {
    o:=ai.memory_find(memory,u64(subject))
    return .Kept if o!=nil && .Sight in o.senses else .First
}

// Whether a point is in the cone of a perceiver, wider and farther for a
// subject it saw last, or within its `aware` all around.
@(private)
sees :: #force_inline proc "contextless" (view:^Sight_View,memory:^ai.Perception_Memory,subject:core.Entity,point:mm.Vec3) -> bool {
    // Kept covers First: the memory decides only at the edge.
    return sight_view_has(view,.First,point) || sight_view_has(view,.Kept,point) && sight_hold(memory,subject)==.Kept
}

// Why a perceiver sees a subject or not, as its turn decides it.
Sight_Reason :: enum u8 {
    Seen,         // in its cone, and nothing hides it
    Aware,        // outside its cone but within `aware`, and nothing hides it
    Out_Of_Range, // farther than its sight
    Out_Of_Cone,  // within its sight, outside its cone and beyond `aware`
    Team,         // of a team it does not notice
    Blocked,      // a ray from its eyes hits another entity first
    No_Rays,      // Behavior_Settings.rays is 0: a perceiver near the players does not look
    Unseeable,    // not a placed Perceivable, or the perceiver itself
}

// Where a point stands for the sight of a perceiver, before any ray.
@(private)
sight_reach :: proc "contextless" (memory:^ai.Perception_Memory,subject:core.Entity,p:Perceiver,eye,forward,point:mm.Vec3) -> Sight_Reason {
    view,hold:=sight_view(p,eye,forward),sight_hold(memory,subject)
    if ai.sight_cone_has(&view.cones[hold],point) {return .Seen}
    d2:=linalg.length2(point-eye)
    if d2<=view.aware[hold] {return .Aware}
    return .Out_Of_Cone if d2<=view.cones[hold].range2 else .Out_Of_Range
}

Sight_Why :: struct {
    reason:Sight_Reason,
    blocker:core.Entity, // what the ray hit first, when Blocked
    distance:f32,        // m from its eyes to the point of the subject
    angle:f32,           // radians between where it faces and the way to the subject
}

// Why a perceiver sees a subject or not at this tick: what its next turn
// finds, a ray included (none for a far perceiver, as for its turns). On
// request, never from the tick.
sight_why :: proc(perceivers:^core.Table(Perceiver,$A),perceptions:^core.Table(Perception,$B),perceivables:^core.Table(Perceivable,$C),worlds:^core.Table(core.World_Transform,$D),fars:^core.Table(nav.Nav_Far,$E),settings:core.Ref(Behavior_Settings),physics:core.Ref(phys.Physics_State),perceiver,subject:core.Entity,bodies:Sight_Bodies={}) -> (why:Sight_Why) {
    why.reason=.Unseeable
    far:=far_of(fars,perceiver)
    p,is_perceiver:=sight_row(perceivers,perceiver,far)
    pose,placed:=core.get(worlds,perceiver)
    seen,perceivable:=sight_row(perceivables,subject,far && far_of(fars,subject))
    at,there:=core.get(worlds,subject)
    if !is_perceiver || !placed || !perceivable || !there || subject==perceiver {return}
    eye:=pose.position+mm.Vec3{0,sight_height(p.eyes,SIGHT_EYES,bodies,perceiver,pose.scale.y),0}
    forward:=mm.quat_forward(pose.rotation)
    point:=at.position+mm.Vec3{0,sight_height(seen.point,SIGHT_TORSO,bodies,subject,at.scale.y),0}
    to:=point-eye
    why.distance=linalg.length(to)
    if why.distance>1e-4 && linalg.length(forward)>1e-6 {
        why.angle=math.acos(clamp(linalg.dot(to/why.distance,linalg.normalize(forward)),-1,1))
    }
    if !far && sight_rays(settings)<=0 {why.reason=.No_Rays;return}
    if !noticed(p,seen.team) {why.reason=.Team;return}
    memory:ai.Perception_Memory
    if mine,found:=sight_row(perceptions,perceiver,far);found {memory=mine.memory}
    why.reason=sight_reach(&memory,subject,p,eye,forward,point)
    if why.reason!=.Seen && why.reason!=.Aware || far || !(why.distance>1e-4) {return}
    filter:=sight_filter(p.sight_layers)
    if hit,blocked:=phys.raycast(physics,eye,to/why.distance,why.distance,perceiver,filter);blocked && hit.entity!=subject {
        why.reason,why.blocker=.Blocked,hit.entity
    }
    return
}

@(private)
hearing_gather :: proc(
    s:^Sight,perceivers:^core.Table(Perceiver,$A),heard:[]Noise,capacity:int,
) -> bool {
    rows:=len(perceivers.entities)
    if len(s.first)<rows && resize(&s.first,cap(perceivers.entities))!=nil ||
       len(s.next)<len(heard) && resize(&s.next,capacity)!=nil {return false}
    for &head in s.first[:rows] {head=0}
    s.loudest=0
    // Prepend backwards so each listener's chain follows the emission order.
    #reverse for n,i in heard {
        if n.listener==core.NONE {
            if n.loudness>0 {s.loudest=max(s.loudest,n.loudness)}
        } else if row:=core.raw_row(core.raw(perceivers),n.listener);row>=0 {
            s.next[i]=s.first[row]
            s.first[row]=u32(i+1)
        }
    }
    if s.loudest==0 {return true}
    open:=&s.audible
    if !sense_prepare(open,capacity) {return false}
    spatial.grid_clear(&open.grid)
    open.bounds=mm.AABB_EMPTY
    s.broadcasts=0
    for n,i in heard {
        if n.listener!=core.NONE || !(n.loudness>0) {continue}
        point:=mm.Vec3(n.position)
        open.rows[s.broadcasts],open.points[s.broadcasts]=u32(i),point
        s.broadcasts+=1
        spatial.grid_insert(&open.grid,{point,point},u64(i))
        open.bounds=mm.aabb_add_point(open.bounds,point)
    }
    return true
}

// Merge the two ordered streams before touching memory. The first observations
// can fill it, and the order of Noticed events is visible to the game.
@(private)
hear :: proc(s:^Sight,row:int,memory:^ai.Perception_Memory,e:core.Entity,p:Perceiver,
             position:mm.Vec3,heard:[]Noise,events:^Perception_Events,time:core.Time) {
    entry,open:=0,false
    if s.loudest>0 {
        // At extreme coordinates grid padding may exhaust the links: then all are looked at.
        if int(s.audible.grid.item_count)!=s.broadcasts {
            sense_start(&s.audible)
            for i in 0..<s.broadcasts {sense_mark(&s.audible,i)}
        } else {
            sense_around(&s.audible,position,s.loudest*p.hearing,0,s.broadcasts)
        }
        entry,open=sense_next(&s.audible)
    }
    direct:=s.first[row]
    for direct!=0 || open {
        n:Noise
        if direct!=0 && (!open || direct-1<s.audible.rows[entry]) {
            n=heard[direct-1]
            direct=s.next[direct-1]
        } else {
            n=heard[s.audible.rows[entry]]
            entry,open=sense_next(&s.audible)
            if linalg.length(mm.Vec3(n.position)-position)>n.loudness*p.hearing {continue}
        }
        if team,sided:=n.team.?;sided && !noticed(p,team) {continue}
        if ai.memory_perceive(memory,u64(n.maker),n.position,.Hearing,0.75,time.tick-min(u64(n.age),time.tick))==.New {
            core.push(&events.queue,Perception_Event{kind=.Noticed,perceiver=e,subject=n.maker,sense=.Hearing,position=n.position})
        }
    }
}

// Forgets at once what was destroyed (its handle names nothing), and the
// rest `forget` seconds after it was last perceived.
@(private)
forget :: proc(memory:^ai.Perception_Memory,e:core.Entity,p:Perceiver,events:^Perception_Events,entities:^core.Entities,time:core.Time) {
    gone:[ai.PERCEPTION_CAPACITY]u64
    dead:=0
    for o in memory.items[:clamp(memory.count,0,ai.PERCEPTION_CAPACITY)] {
        if o.subject!=0 && !core.alive(entities,core.Entity(o.subject)) {gone[dead]=o.subject;dead+=1}
    }
    for subject in gone[:dead] {
        ai.memory_remove(memory,subject)
        core.push(&events.queue,Perception_Event{kind=.Forgot,perceiver=e,subject=core.Entity(subject)})
    }
    forgotten:=ai.memory_forget(memory,time.tick,time.dt,p.forget,gone[:])
    for subject in gone[:min(forgotten,len(gone))] {
        core.push(&events.queue,Perception_Event{kind=.Forgot,perceiver=e,subject=core.Entity(subject)})
    }
}
