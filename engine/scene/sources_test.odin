package scene

import "core:testing"
import "mirai:core"
import input "mirai:engine/input"
import mm "mirai:std/math"

@(private)
@(test_world)
Sources_World :: struct {
    using world:Test_World,
    seats:core.Table(input.Seat),
    marks:core.Table(Streaming_Source),
    worlds:core.Table(core.World_Transform),
    motions:core.Table(core.Motion),
}

// More sources than fit is a problem; a source that moves less than
// SOURCE_MOVE moves nothing that streams, and one that moves more does.
@(test)
sources_that_do_not_fit_are_a_problem_and_only_a_move_is_looked_at_again :: proc(t:^testing.T) {
    w:Sources_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    problems:=new(core.Problems);defer free(problems)
    first:core.Entity
    for i in 0..<SOURCES_MAX+6 {
        e:=core.create(&w.entities)
        if i==0 {first=e}
        core.add(&w.marks,e,Streaming_Source{})
        core.add(&w.worlds,e,core.World_Transform{transform={position={f32(i),0,0},rotation=1,scale=1}})
    }
    test_world_settle(&w)
    sources:Streaming_Sources
    run :: proc(sources:^Streaming_Sources,seats:^core.Table(input.Seat),marks:^core.Table(Streaming_Source),worlds:^core.Table(core.World_Transform),motions:^core.Table(core.Motion),problems:^core.Problems) {
        scene_sources(sources,{},{},{},core.read(seats),core.read(marks),core.read(worlds),core.read(motions),problems)
    }
    run(&sources,&w.seats,&w.marks,&w.worlds,&w.motions,problems)
    testing.expect_value(t,sources.count,SOURCES_MAX)
    testing.expect(t,core.problem_find(problems,core.NONE,"scene.sources")!=nil,"the sources past SOURCES_MAX are a problem")
    revision:=sources.revision
    core.edit(&w.worlds,first).position.x+=SOURCE_MOVE/2
    run(&sources,&w.seats,&w.marks,&w.worlds,&w.motions,problems)
    testing.expect_value(t,sources.revision,revision)
    core.edit(&w.worlds,first).position.x+=SOURCE_MOVE
    run(&sources,&w.seats,&w.marks,&w.worlds,&w.motions,problems)
    testing.expect_value(t,sources.revision,revision+1)
}

// What comes within RESIDENT_ADMIT times the reach of a source is resident,
// stays until every source is RESIDENT_KEEP times its reach away, and past a budget only the
// nearest stay. A placed box sees the sources in its frame, scale and all.
@(test)
a_box_is_resident_near_a_source_and_goes_only_well_past_its_reach :: proc(t:^testing.T) {
    sources:Streaming_Sources
    sources.items[0]={position={30,0,0},ahead={30,0,0}}
    sources.items[1]={position={0,0,500},ahead={0,0,500},distance=1000}
    sources.count=1
    placed:=mm.transform_matrix({position={10,0,0},rotation=1,scale={2,2,2}})
    near:=sources_near(&sources,placed,10)
    // A box of 1 m around the origin of its frame: 2 m across in the world, from 8 to 12 along x.
    at:=box_near(&near,{-1,-1,-1},{1,1,1})
    testing.expect(t,abs(at-1.8)<1e-4,"18 m away, with a reach of 10 m")
    testing.expect(t,!resident(at,false) && !resident(at,true))
    testing.expect(t,resident(1.2,false) && !resident(1.4,false),"what comes near its reach is resident before it is within")
    testing.expect(t,resident(1.4,true) && !resident(1.6,true),"what was resident stays a while past where it came")
    sources.count=2
    near=sources_near(&sources,placed,10)
    testing.expect(t,box_near(&near,{-1,-1,-1},{1,1,1})<1,"a source with a distance of its own reaches as far as it says")
    order:=[]Resident_Order{{3,0},{1,1},{2,2}}
    past:=residents_past(order,2)
    testing.expect(t,len(past)==1 && past[0].index==0,"the farthest goes")
}

// What a source walks toward is resident RESIDENT_ADMIT-1 reaches before it
// comes within reach, also when its motion is not known (a body without a
// Motion, a view that jumped): what takes RESIDENT_LEAD seconds to build is
// built before the source reaches it at up to (RESIDENT_ADMIT-1)*reach/LEAD
// metres a second, 18 m/s for a reach of 30 m.
@(test)
a_walking_source_finds_what_is_within_reach_already_built :: proc(t:^testing.T) {
    REACH :: f32(30)
    CELL :: f32(8)
    DT :: f32(1)/60
    LEAD :: f32(0.5) // s from becoming resident to built
    CELLS :: 24      // a side of the grid of cells around the walk
    Walk :: struct {speed:f32,seconds:f32}
    for walk in ([]Walk{{1.5,8},{6,4},{12,3},{18,2}}) {
        admitted:[CELLS*CELLS]f32 // s since it became resident; -1: it is not
        for &a in admitted {a=-1}
        sources:Streaming_Sources
        sources.count=1
        late:=0
        for frame in 0..<int((1+walk.seconds)/DT) {
            // A second at rest, which builds what is near, then the walk along x.
            x:=-60+max(f32(frame)*DT-1,0)*walk.speed
            sources.items[0]={position={x,0,0},ahead={x,0,0}}
            near:=sources_near(&sources,1,REACH)
            for &a,i in admitted {
                low:=[3]f32{f32(i%CELLS-CELLS/2)*CELL,-100,f32(i/CELLS-CELLS/2)*CELL}
                high:=low+{CELL,200,CELL}
                n:=box_near(&near,low,high)
                if !resident(n,a>=0) {a=-1;continue}
                a=a<0?0:a+DT
                if f32(frame)*DT>=1 && n<=1 && a<LEAD {late+=1}
            }
        }
        testing.expectf(t,late==0,"at %v m/s, %d times a cell within reach was not built yet",walk.speed,late)
    }
}

// The view goes where it went since the frame before, SOURCE_PREFETCH
// seconds ahead; a view that jumped (cut) goes nowhere.
@(test)
the_view_streams_ahead_of_where_it_moves_unless_it_jumped :: proc(t:^testing.T) {
    w:Sources_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    problems:=new(core.Problems);defer free(problems)
    sources:Streaming_Sources
    run :: proc(sources:^Streaming_Sources,view:core.View,dt:f32,seats:^core.Table(input.Seat),marks:^core.Table(Streaming_Source),worlds:^core.Table(core.World_Transform),motions:^core.Table(core.Motion),problems:^core.Problems) {
        scene_sources(sources,view,{dt=dt},{},core.read(seats),core.read(marks),core.read(worlds),core.read(motions),problems)
    }
    view:=core.View{position={0,0,0},size={640,480}}
    run(&sources,view,0.1,&w.seats,&w.marks,&w.worlds,&w.motions,problems)
    testing.expect(t,sources.count==1 && sources.items[0].ahead==sources.items[0].position,"a view seen once has not moved")
    view.position={1,0,0}
    run(&sources,view,0.1,&w.seats,&w.marks,&w.worlds,&w.motions,problems)
    testing.expectf(t,abs(sources.items[0].ahead.x-(1+10*SOURCE_PREFETCH))<1e-4,"at 10 m/s it streams ahead: %v",sources.items[0].ahead)
    view.position,view.cut={500,0,0},true
    run(&sources,view,0.1,&w.seats,&w.marks,&w.worlds,&w.motions,problems)
    testing.expect(t,sources.items[0].ahead==sources.items[0].position,"a jump is not a motion")
}

// The simulation reads the bodies the seats drive and the marks of the tick,
// never the view: two views of the same world, at any frame rate, give the
// same simulation sources, while the residency loads around each view. The
// distance to them is that past what each keeps around it.
@(test)
the_simulation_sources_do_not_depend_on_the_view :: proc(t:^testing.T) {
    w:Sources_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    problems:=new(core.Problems);defer free(problems)
    body,mark,seat:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    core.add(&w.worlds,body,core.World_Transform{transform={position={10,0,0},rotation=1,scale=1}})
    core.add(&w.worlds,mark,core.World_Transform{transform={position={0,0,100},rotation=1,scale=1}})
    core.add(&w.marks,mark,Streaming_Source{distance=20})
    core.add(&w.seats,seat,input.Seat{body=body})
    test_world_settle(&w)
    ticks:[2][3]Simulation_Sources
    for view_at,i in ([2][3]f32{{0,0,0},{500,0,-300}}) {
        streaming:Streaming_Sources
        for &tick,n in ticks[i] {
            core.edit(&w.worlds,body).position.x=10+f32(n)
            test_world_settle(&w)
            scene_sources(&streaming,{position=view_at,size={640,480}},{dt=f32(i+1)/60},{},core.read(&w.seats),core.read(&w.marks),core.read(&w.worlds),core.read(&w.motions),problems)
            scene_simulation_sources(&tick,core.read(&w.seats),core.read(&w.marks),core.read(&w.worlds),core.read(&w.motions),problems)
        }
        testing.expectf(t,streaming.count==3 && streaming.items[0].position==view_at,"the residency loads around the view: %v",streaming.items[:streaming.count])
    }
    testing.expect(t,ticks[0]==ticks[1],"two views decide the same, tick by tick")
    last:=&ticks[0][2]
    testing.expect(t,last.count==2 && last.items[0].position=={12,0,0} && last.items[1].distance==20)
    nan:=f32(0h7FC00000)
    Distance :: struct {low,high:[3]f32,m:f32}
    for c in ([]Distance{{{12,0,4},{12,0,4},4},{{0,0,150},{0,0,150},30},{{0,0,110},{0,0,110},0},{{14,0,-3},{20,0,3},2},{{nan,0,0},{nan,0,0},max(f32)}}) {
        d:=sources_distance(last,c.low,c.high)
        testing.expectf(t,c.m==max(f32) && d>max(f32) || abs(d-c.m)<1e-4,"%v: %v m",c,d)
    }
    empty:Simulation_Sources
    testing.expect(t,sources_distance(&empty,{1e6,0,0},{1e6,0,0})==0 && sources_distance(nil,{},{})==0,"without sources all is near")
    testing.expect_value(t,problems.count,0)
}
