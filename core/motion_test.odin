package core

import "core:testing"

// What hangs from an entity shown behind is as far behind as its nearest ancestor with a target.
@(test)
the_tick_shown_of_a_part_is_that_of_what_it_hangs_from :: proc(t:^testing.T) {
    w:Hierarchy_Fixture
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    targets:Table(Pose_Target)
    table_init(&targets,"Pose_Target")
    defer table_destroy(&targets)
    root,rig,sound,held,other:=create(&w.entities),create(&w.entities),create(&w.entities),create(&w.entities),create(&w.entities)
    add(&w.parents,rig,Parent{entity=root})
    add(&w.parents,sound,Parent{entity=rig})
    add(&w.parents,held,Parent{entity=rig})
    test_world_settle(&w)
    time:=Time{tick=100}
    shown :: proc(w:^Hierarchy_Fixture,targets:^Table(Pose_Target),e:Entity,time:Time) -> u64 {
        return tick_shown(read(targets),read(&w.parents),e,time)
    }
    testing.expect_value(t,shown(&w,&targets,sound,time),u64(100))
    testing.expect(t,table_append(&targets,root,Pose_Target{behind=12}))
    testing.expect(t,table_append(&targets,held,Pose_Target{}))
    for c in ([]struct{e:Entity,tick:u64}{{root,88},{rig,88},{sound,88},{held,100},{other,100}}) {
        testing.expect_value(t,shown(&w,&targets,c.e,time),c.tick)
    }
    testing.expect_value(t,shown(&w,&targets,sound,{tick=5}),u64(0))
}
