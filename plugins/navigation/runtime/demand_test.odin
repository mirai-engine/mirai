package navigation

import "core:testing"
import "mirai:core"
import volume "mirai:engine/volume"
import "mirai:std/ai"
import "mirai:std/base"
import locomotion "plugins:locomotion/runtime"
import phys "plugins:physics/runtime"

// An entity with a box over the floor, for what marks a place with its Volume.
@(private="file")
demand_place :: proc(f:^Nav_Test,half:f32) -> core.Entity {
    e:=core.create(&f.entities)
    core.add(&f.transforms,e,core.Transform{{0,0,0},1,{1,1,1}})
    core.add(&f.volumes,e,volume.box({half,4,half}))
    return e
}

// A character navigation moves, with none of Walk, Fly and Swim yet.
@(private="file")
demand_character :: proc(f:^Nav_Test) -> core.Entity {
    e:=core.create(&f.entities)
    core.add(&f.transforms,e,core.Transform{{0,0,0},1,{1,1,1}})
    core.add(&f.colliders,e,phys.collider_character(0.25,0.8))
    core.add(&f.characters,e,phys.character_default())
    core.add(&f.moves,e,phys.Character_Move{})
    core.add(&f.bodies,e,core.Motion{})
    core.add(&f.agents,e,NAV_AGENT_DEFAULT)
    return e
}

@(private="file")
demand_built :: proc(f:^Nav_Test) -> (surface:int) {
    for &tile in f.nav.classes[0].mesh.tiles {if tile.used {surface+=1}}
    return
}

@(private="file")
demand_waits :: proc(f:^Nav_Test,class:int) -> (waiting:int) {
    it:=base.hash_map_iterator(&f.nav.classes[class].marks)
    for _,mark in base.hash_map_iterate(&it) {if mark.dirty && !mark.unloaded || mark.building {waiting+=1}}
    return
}

@(private="file")
Demand_Asker :: enum {
    None,Walker,Walker_Off,Character,Flier,Flier_Walker,Swimmer,Bounds,Area,Link,Obstacle,Source,Bake,Want,Rebuild,Tool,
}

// The classes of a space build only while something asks for its meshes: an agent that moves
// in it, on or off, what a scene is authored with for agents to come, a Nav_Source, a
// Navigation_Bake, the game or a tool. With nothing asking, their tiles stay marked and none
// is built.
@(test)
the_meshes_of_a_space_build_only_for_who_asks_for_them :: proc(t:^testing.T) {
    Case :: struct {
        asker:Demand_Asker,
        demand:[Nav_Space]Nav_Demands,
    }
    cases:=[]Case{
        {.None,{}},
        {.Walker,#partial [Nav_Space]Nav_Demands{.Surface={.Agents}}},
        {.Walker_Off,#partial [Nav_Space]Nav_Demands{.Surface={.Agents}}},
        {.Character,#partial [Nav_Space]Nav_Demands{.Surface={.Agents}}},
        {.Flier,#partial [Nav_Space]Nav_Demands{.Air={.Agents}}},
        {.Flier_Walker,#partial [Nav_Space]Nav_Demands{.Surface={.Agents},.Air={.Agents}}},
        {.Swimmer,#partial [Nav_Space]Nav_Demands{.Water={.Agents}}},
        {.Bounds,#partial [Nav_Space]Nav_Demands{.Surface={.Authored},.Air={.Authored},.Water={.Authored}}},
        {.Area,#partial [Nav_Space]Nav_Demands{.Surface={.Authored},.Air={.Authored},.Water={.Authored}}},
        {.Link,#partial [Nav_Space]Nav_Demands{.Surface={.Authored},.Air={.Authored},.Water={.Authored}}},
        {.Obstacle,#partial [Nav_Space]Nav_Demands{.Surface={.Authored},.Air={.Authored},.Water={.Authored}}},
        {.Source,#partial [Nav_Space]Nav_Demands{.Surface={.Sources},.Air={.Sources},.Water={.Sources}}},
        {.Bake,#partial [Nav_Space]Nav_Demands{.Surface={.Bakes},.Air={.Bakes},.Water={.Bakes}}},
        {.Want,#partial [Nav_Space]Nav_Demands{.Surface={.Asked},.Air={.Asked},.Water={.Asked}}},
        {.Rebuild,#partial [Nav_Space]Nav_Demands{.Surface={.Asked},.Air={.Asked},.Water={.Asked}}},
        {.Tool,#partial [Nav_Space]Nav_Demands{.Surface={.Tools},.Air={.Tools},.Water={.Tools}}},
    }
    for c in cases {
        f:Nav_Test
        if !nav_test_init(t,&f) {return}
        defer nav_test_destroy(&f)
        f.unasked=true
        nav_test_box(&f,{0,-0.5,0},{10,0.5,10})
        // The world is seen and marked before anything asks.
        nav_test_step(&f,4)
        surface:=demand_built(&f)
        testing.expectf(t,surface==0 && f.nav.stats.built==0,"%v: %d tiles built with nothing asking",c.asker,surface)
        testing.expectf(t,demand_waits(&f,0)>0,"%v: no marks wait",c.asker)
        switch c.asker {
        case .None:
        case .Walker: bodyless_walker(&f,{0,0,0})
        case .Walker_Off:
            e:=bodyless_walker(&f,{0,0,0})
            nav_test_settle(&f)
            core.disable(&f.agents,e)
        case .Character: demand_character(&f)
        case .Flier: core.add(&f.flights,demand_character(&f),locomotion.FLY_DEFAULT)
        case .Flier_Walker:
            e:=demand_character(&f)
            core.add(&f.flights,e,locomotion.FLY_DEFAULT)
            core.add(&f.walks,e,locomotion.WALK_DEFAULT)
        case .Swimmer: core.add(&f.swims,demand_character(&f),locomotion.SWIM_DEFAULT)
        case .Bounds: core.add(&f.bounds,demand_place(&f,10),Nav_Bounds{})
        case .Area: core.add(&f.areas,demand_place(&f,1),NAV_AREA_DEFAULT)
        case .Link: core.add(&f.links,demand_place(&f,1),NAV_LINK_DEFAULT)
        case .Obstacle: core.add(&f.obstacles,demand_place(&f,1),Nav_Obstacle{})
        case .Source: core.add(&f.nav_sources,core.create(&f.entities),Nav_Source{})
        case .Bake: core.add(&f.bakes,core.create(&f.entities),Navigation_Bake{})
        case .Want: nav_want(&f.build_requests)
        case .Rebuild: nav_rebuild(&f.build_requests,{{-1,-1,-1},{1,1,1}})
        case .Tool: builds_want(&f.builds)
        }
        nav_test_step(&f,200)
        testing.expectf(t,f.builds.demand==c.demand,"%v: demand %v, expected %v",c.asker,f.builds.demand,c.demand)
        surface=demand_built(&f)
        testing.expectf(t,(surface>0)==(c.demand[.Surface]!={}),"%v: %d tiles of the surface",c.asker,surface)
        testing.expectf(t,(demand_waits(&f,0)==0)==(c.demand[.Surface]!={}),"%v: %d tiles wait",c.asker,demand_waits(&f,0))
    }
}

// Whether the mesh of the surface has ground at a point: beside a wall it has none, as wide as
// the agent.
@(private="file")
demand_ground :: proc(f:^Nav_Test,at:[3]f32) -> bool {
    filter:=filter_make(&f.nav_settings,{},{})
    _,_,ok:=ai.nav_find_nearest(&f.nav.classes[0].mesh,at,{0.05,1,0.05},&filter)
    return ok
}

// Walks an agent to a point; false when it does not get there.
@(private="file")
demand_walk :: proc(f:^Nav_Test,e:core.Entity,to:[3]f32,ticks:=60*30) -> (waited:int,arrived:bool) {
    nav_move_to(&f.nav_requests,e,to)
    for tick in 0..<ticks {
        agents_test_step(f)
        p,_:=core.get(&f.paths,e)
        if p.state==.Waiting {waited=tick+1}
        if p.state==.Arrived {return waited,true}
        if p.state==.Failed {return}
    }
    return
}

// A world no agent stands in builds nothing, and loses no change: the first agent to appear,
// late, finds its way over the collision as it is by then. When the last one goes the meshes
// built stay, what changes meanwhile waits marked, and the next to come has only that built
// again. After a load, which keeps no mesh, the agents there ask for them again.
@(test)
agents_that_appear_late_walk_the_collision_as_it_is_and_only_what_changed_builds_again :: proc(t:^testing.T) {
    f:Nav_Test
    if !nav_test_init(t,&f) {return}
    defer nav_test_destroy(&f)
    f.unasked=true
    nav_test_box(&f,{0,-0.5,0},{12,0.5,6})
    for _ in 0..<30 {agents_test_step(&f)}
    testing.expect_value(t,f.nav.stats.built,0)
    testing.expect(t,f.nav.ready)
    // A wall across the floor with a gap at one end, placed while nothing asks.
    nav_test_box(&f,{0,1,-1},{0.5,1,5})
    for _ in 0..<30 {agents_test_step(&f)}
    testing.expect_value(t,f.nav.stats.built,0)
    testing.expect_value(t,f.builds.demand,[Nav_Space]Nav_Demands{})

    first:=bodyless_walker(&f,{-8,0,0})
    nav_test_settle(&f)
    waited,arrived:=demand_walk(&f,first,{8,0,0})
    testing.expectf(t,arrived && waited>0,"the first agent waited %d ticks, arrived %v",waited,arrived)
    testing.expect(t,!demand_ground(&f,{0.5,0,-1}) && demand_ground(&f,{0.5,0,5}))
    testing.expect_value(t,f.builds.demand[.Surface],Nav_Demands{.Agents})
    testing.expect_value(t,f.builds.demand[.Air],Nav_Demands{})
    whole:=f.nav.stats.built
    testing.expect(t,whole>0)

    // The last agent goes, and the gap is closed while nothing asks.
    core.destroy(&f.entities,first)
    for _ in 0..<10 {agents_test_step(&f)}
    testing.expect_value(t,f.builds.demand[.Surface],Nav_Demands{})
    nav_test_box(&f,{0,1,5.25},{0.5,1,0.75})
    for _ in 0..<60 {agents_test_step(&f)}
    testing.expect_value(t,f.nav.stats.built,whole)
    testing.expect(t,demand_ground(&f,{0.5,0,5}))
    testing.expect(t,demand_waits(&f,0)>0)

    second:=bodyless_walker(&f,{-8,0,0})
    nav_test_settle(&f)
    _,arrived=demand_walk(&f,second,{8,0,0},60*5)
    testing.expect(t,!arrived)
    testing.expect(t,!demand_ground(&f,{0.5,0,5}))
    again:=f.nav.stats.built-whole
    testing.expectf(t,again>0 && again<whole,"%d tiles built again of %d",again,whole)

    // A load keeps no mesh nor path: the agent in the world asks for them again.
    core.remove(&f.paths,second)
    nav_test_settle(&f)
    navigation_free(&f.nav)
    builds_free(&f.builds)
    f.builds={}
    agents_free(&f.run)
    f.run={}
    core.edit(&f.transforms,second).position={-8,0,0}
    _,arrived=demand_walk(&f,second,{-2,0,4})
    testing.expect(t,arrived)
    testing.expect_value(t,f.builds.demand[.Surface],Nav_Demands{.Agents})
}

// What the game or a tool asks lasts NAV_WANT_TICKS past its last request and past the last
// build: then the meshes built stay, a change waits marked, and asking again builds it.
@(test)
what_the_game_and_the_tools_ask_for_lapses_and_comes_back :: proc(t:^testing.T) {
    for tool in ([]bool{false,true}) {
        f:Nav_Test
        if !nav_test_init(t,&f) {return}
        defer nav_test_destroy(&f)
        f.unasked=true
        nav_test_box(&f,{0,-0.5,0},{10,0.5,10})
        ask :: proc(f:^Nav_Test,tool:bool) {
            if tool {builds_want(&f.builds)} else {nav_want(&f.build_requests)}
        }
        ask(&f,tool)
        nav_test_step(&f,NAV_WANT_TICKS/2)
        whole:=f.nav.stats.built
        testing.expectf(t,whole>0 && demand_waits(&f,0)==0,"tool %v: %d built, %d wait",tool,whole,demand_waits(&f,0))
        // Still asked for: a change builds.
        nav_test_box(&f,{4,1,4},{0.5,1,0.5})
        nav_test_step(&f,NAV_WANT_TICKS/4)
        changed:=f.nav.stats.built
        testing.expectf(t,changed>whole && !demand_ground(&f,{4,0,4}),"tool %v: %d built after the change",tool,changed-whole)
        nav_test_step(&f,NAV_WANT_TICKS+8)
        testing.expect_value(t,f.builds.demand,[Nav_Space]Nav_Demands{})
        nav_test_box(&f,{-4,1,-4},{0.5,1,0.5})
        nav_test_step(&f,60)
        testing.expect_value(t,f.nav.stats.built,changed)
        testing.expect(t,demand_ground(&f,{-4,0,-4}))
        ask(&f,tool)
        nav_test_step(&f,60)
        testing.expect(t,!demand_ground(&f,{-4,0,-4}))
        again:=f.nav.stats.built-changed
        testing.expectf(t,again>0 && again<whole,"tool %v: %d tiles built again of %d",tool,again,whole)
    }
}
