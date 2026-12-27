package navigation

import "core:testing"
import "mirai:asset"
import "mirai:core"
import "mirai:host"
import "mirai:std/base"
import volume "mirai:engine/volume"
import "mirai:std/ai"
import locomotion "plugins:locomotion/runtime"
import phys "plugins:physics/runtime"

@(private="file")
demand_place :: proc(f:^Nav_Test,half:f32) -> core.Entity {
    e:=core.create(&f.entities)
    core.add(&f.transforms,e,core.Transform{{0,0,0},1,{1,1,1}})
    core.add(&f.volumes,e,volume.box({half,4,half}))
    return e
}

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
Demand_Asker :: enum {
    None,Walker,Walker_Off,Character,Flier,Flier_Walker,Swimmer,Bounds,Area,Link,Obstacle,Source,Bake,Want,Rebuild,Tool,
}

// Each space builds only while something asks for its meshes. With nothing asking no mesh is
// made and no tick looks at the world, and whatever asks has them from the tick that sees it.
@(test)
the_meshes_of_a_space_build_only_for_who_asks_for_them :: proc(t:^testing.T) {
    Case :: struct {
        asker:Demand_Asker,
        demand:[Nav_Space]Nav_Demands,
        build:bool,
    }
    cases:=[]Case{
        {.None,{},true},
        {.Walker,#partial [Nav_Space]Nav_Demands{.Surface={.Agents}},true},
        {.Walker_Off,#partial [Nav_Space]Nav_Demands{.Surface={.Agents}},false},
        {.Character,#partial [Nav_Space]Nav_Demands{.Surface={.Agents}},false},
        {.Flier,#partial [Nav_Space]Nav_Demands{.Air={.Agents}},true},
        {.Flier_Walker,#partial [Nav_Space]Nav_Demands{.Surface={.Agents},.Air={.Agents}},false},
        {.Swimmer,#partial [Nav_Space]Nav_Demands{.Water={.Agents}},false},
        {.Bounds,#partial [Nav_Space]Nav_Demands{.Surface={.Authored},.Air={.Authored},.Water={.Authored}},true},
        {.Area,#partial [Nav_Space]Nav_Demands{.Surface={.Authored},.Air={.Authored},.Water={.Authored}},false},
        {.Link,#partial [Nav_Space]Nav_Demands{.Surface={.Authored},.Air={.Authored},.Water={.Authored}},false},
        {.Obstacle,#partial [Nav_Space]Nav_Demands{.Surface={.Authored},.Air={.Authored},.Water={.Authored}},false},
        {.Source,#partial [Nav_Space]Nav_Demands{.Surface={.Sources},.Air={.Sources},.Water={.Sources}},false},
        {.Bake,#partial [Nav_Space]Nav_Demands{.Surface={.Bakes},.Air={.Bakes},.Water={.Bakes}},false},
        {.Want,#partial [Nav_Space]Nav_Demands{.Surface={.Asked},.Air={.Asked},.Water={.Asked}},true},
        {.Rebuild,#partial [Nav_Space]Nav_Demands{.Surface={.Asked},.Air={.Asked},.Water={.Asked}},false},
        {.Tool,#partial [Nav_Space]Nav_Demands{.Surface={.Tools},.Air={.Tools},.Water={.Tools}},true},
    }
    for c in cases {
        f:=nav_fixture(t)
        f.unasked=true
        nav_test_box(f,{0,-0.5,0},{10,0.5,10})
        nav_test_step(f,4)
        testing.expectf(t,demand_built(f)==0 && f.nav.stats.built==0,"%v: built with nothing asking",c.asker)
        testing.expectf(t,!f.nav.ready && f.nav.count==0 && f.builds.looked==0 && len(f.builds.builds)==0,"%v: looked at the world with nothing asking",c.asker)
        assets:host.Assets
        defer {if f.app.assets!=nil {host.assets_destroy(&assets)}}
        switch c.asker {
        case .None:
        case .Walker: bodyless_walker(f,{0,0,0})
        case .Walker_Off:
            e:=bodyless_walker(f,{0,0,0})
            nav_test_settle(f)
            core.disable(&f.agents,e)
        case .Character: demand_character(f)
        case .Flier: core.add(&f.flights,demand_character(f),locomotion.FLY_DEFAULT)
        case .Flier_Walker:
            e:=demand_character(f)
            core.add(&f.flights,e,locomotion.FLY_DEFAULT)
            core.add(&f.walks,e,locomotion.WALK_DEFAULT)
        case .Swimmer: core.add(&f.swims,demand_character(f),locomotion.SWIM_DEFAULT)
        case .Bounds: core.add(&f.bounds,demand_place(f,10),Nav_Bounds{})
        case .Area: core.add(&f.areas,demand_place(f,1),NAV_AREA_DEFAULT)
        case .Link: core.add(&f.links,demand_place(f,1),NAV_LINK_DEFAULT)
        case .Obstacle: core.add(&f.obstacles,demand_place(f,1),Nav_Obstacle{})
        case .Source: core.add(&f.nav_sources,core.create(&f.entities),Nav_Source{})
        case .Bake:
            if !testing.expect(t,host.assets_init(&assets,{root=base.test_folder(t,"nav-demand"),capacity=8})) {return}
            f.root.scene={3,4}
            settings:=f.nav_settings
            testing.expect(t,navigation_configure(&f.nav,&settings,&f.state.collision,&f.problems))
            bytes,err:=bake_bytes(&f.nav,navmesh_id(f.root.scene),&assets.types,allocator=context.temp_allocator)
            testing.expect(t,err==.None)
            testing.expect(t,asset.registry_memory_set(&assets.registry,"root.navmesh",bytes)==.None)
            navigation_free(&f.nav)
            f.app.assets=&assets
        case .Want: nav_want(&f.build_requests)
        case .Rebuild: nav_rebuild(&f.build_requests,{{-1,-1,-1},{1,1,1}})
        case .Tool: builds_want(&f.builds)
        }
        nav_test_step(f,200 if c.build else 4)
        testing.expectf(t,f.builds.demand==c.demand,"%v: demand %v, expected %v",c.asker,f.builds.demand,c.demand)
        testing.expectf(t,f.nav.ready==(c.asker!=.None),"%v: made %v",c.asker,f.nav.ready)
        if c.build && f.nav.ready {
            surface:=demand_built(f)
            waiting:=f.nav.classes[0].pending-f.nav.classes[0].loading
            testing.expectf(t,(surface>0)==(c.demand[.Surface]!={}),"%v: %d surface tiles",c.asker,surface)
            testing.expectf(t,(waiting==0)==(c.demand[.Surface]!={}),"%v: %d tiles wait",c.asker,waiting)
        }
    }
}

@(private="file")
demand_ground :: proc(f:^Nav_Test,at:[3]f32) -> bool {
    filter:=filter_make(&f.nav_settings,{},{})
    _,_,ok:=ai.nav_find_nearest(&f.nav.classes[0].mesh,at,{0.05,1,0.05},&filter)
    return ok
}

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

// Late agents walk the latest collision, and reload re-asks automatically. While nothing asks no tick
// looks at what changes; once something does every tile is looked at and those that changed build.
@(test)
agents_that_appear_late_walk_the_collision_as_it_is_and_only_what_changed_builds_again :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    f.unasked=true
    nav_test_box(f,{0,-0.5,0},{12,0.5,6})
    for _ in 0..<10 {agents_test_step(f)}
    testing.expect(t,!f.nav.ready && f.builds.looked==0)
    nav_test_box(f,{0,1,-1},{0.5,1,5})
    for _ in 0..<10 {agents_test_step(f)}
    testing.expect(t,f.nav.stats.built==0 && f.builds.demand=={})

    first:=bodyless_walker(f,{-8,0,0})
    nav_test_settle(f)
    waited,arrived:=demand_walk(f,first,{8,0,0})
    testing.expectf(t,arrived && waited>0,"waited %d ticks, arrived %v",waited,arrived)
    testing.expect(t,!demand_ground(f,{0.5,0,-1}) && demand_ground(f,{0.5,0,5}))
    testing.expect_value(t,f.builds.demand[.Surface],Nav_Demands{.Agents})
    testing.expect_value(t,f.builds.demand[.Air],Nav_Demands{})
    whole:=f.nav.stats.built
    testing.expect(t,whole>0)

    core.destroy(&f.entities,first)
    for _ in 0..<4 {agents_test_step(f)}
    testing.expect_value(t,f.builds.demand[.Surface],Nav_Demands{})
    looked:=f.builds.looked
    nav_test_box(f,{0,1,5.25},{0.5,1,0.75})
    for _ in 0..<20 {agents_test_step(f)}
    testing.expect(t,f.nav.stats.built==whole && demand_ground(f,{0.5,0,5}) && f.nav.behind && f.builds.looked==looked)

    second:=bodyless_walker(f,{-8,0,0})
    nav_test_settle(f)
    _,arrived=demand_walk(f,second,{8,0,0},60*5)
    testing.expect(t,!arrived && !demand_ground(f,{0.5,0,5}))
    again:=f.nav.stats.built-whole
    testing.expectf(t,again>0 && again<whole,"%d tiles built again of %d",again,whole)

    // Reload drops meshes and paths; the surviving agent asks again.
    core.remove(&f.paths,second)
    nav_test_settle(f)
    navigation_free(&f.nav)
    navigation_builds_free(&f.builds)
    f.builds={}
    navigation_agents_free(&f.run)
    f.run={}
    core.edit(&f.transforms,second).position={-8,0,0}
    _,arrived=demand_walk(f,second,{-2,0,4})
    testing.expect(t,arrived && f.builds.demand[.Surface]=={.Agents})
}

// Game and tool requests lapse after NAV_WANT_TICKS, resume incrementally on
// re-request, and do not leak into a fresh scene opened on the same builds storage.
@(test)
what_the_game_and_the_tools_ask_for_lapses_and_comes_back :: proc(t:^testing.T) {
    for tool in ([]bool{false,true}) {
        f:=nav_fixture(t)
        f.unasked=true
        nav_test_box(f,{0,-0.5,0},{10,0.5,10})
        ask :: proc(f:^Nav_Test,tool:bool) {
            if tool {builds_want(&f.builds)} else {nav_want(&f.build_requests)}
        }
        ask(f,tool)
        nav_test_step(f,NAV_WANT_TICKS/2)
        whole:=f.nav.stats.built
        testing.expectf(t,whole>0 && f.nav.classes[0].pending-f.nav.classes[0].loading==0,"tool %v: %d built",tool,whole)
        nav_test_box(f,{4,1,4},{0.5,1,0.5})
        nav_test_step(f,NAV_WANT_TICKS/4)
        changed:=f.nav.stats.built
        testing.expectf(t,changed>whole && !demand_ground(f,{4,0,4}),"tool %v: change rebuilt",tool)
        nav_test_step(f,NAV_WANT_TICKS+8)
        testing.expect_value(t,f.builds.demand,[Nav_Space]Nav_Demands{})
        nav_test_box(f,{-4,1,-4},{0.5,1,0.5})
        nav_test_step(f,20)
        testing.expect(t,f.nav.stats.built==changed && demand_ground(f,{-4,0,-4}))
        ask(f,tool)
        nav_test_step(f,60)
        testing.expect(t,!demand_ground(f,{-4,0,-4}))
        again:=f.nav.stats.built-changed
        testing.expectf(t,again>0 && again<whole,"tool %v: %d rebuilt of %d",tool,again,whole)

        // Opening a fresh scene on the same Navigation_Builds must clear transient demand.
        navigation_free(&f.nav)
        f.nav={}
        nav_test_step(f,4)
        testing.expect_value(t,f.builds.demand,[Nav_Space]Nav_Demands{})
        testing.expect_value(t,f.nav.stats.built,0)
    }
}
