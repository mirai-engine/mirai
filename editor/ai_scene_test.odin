package editor

import "core:mem"
import "core:testing"
import "mirai:core"
import "mirai:editor/history"
import "mirai:host"
import "mirai:std/base"

@(test)
ai_scene_outlines_follow_pending_authors_and_keep_selection_without_steady_allocations :: proc(t:^testing.T) {
    world:Pick_Test_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    ref:=test_world_ref(&world)
    owner,derived,other,selected:=core.create(&world.entities),core.create(&world.entities),core.create(&world.entities),core.create(&world.entities)
    core.add(&world.ids,owner,{value=1});core.add(&world.ids,other,{value=2});core.add(&world.ids,selected,{value=3})
    core.add(&world.parents,derived,{entity=owner})
    for e in ([4]core.Entity{owner,derived,other,selected}) {core.add(&world.meshes,e,{shape=.Cube});core.add(&world.transforms,e,core.TRANSFORM_IDENTITY)}
    test_world_settle(&world)
    m:=new(Ai);defer free(m)
    m.task_count=2
    m.tasks[0].world,m.tasks[1].world=&world,&world
    m.tasks[0].state,m.tasks[1].state=.Running,.Done
    m.tasks[0].color_index,m.tasks[1].color_index=4,5
    m.tasks[0].context_ids[0],m.tasks[0].context_count=3,1
    m.tasks[0].review.pending,m.tasks[1].review.pending=true,true
    m.tasks[0].review.changed_ids=make([dynamic]base.Entity_Id)
    m.tasks[1].review.changed_ids=make([dynamic]base.Entity_Id)
    append(&m.tasks[0].review.changed_ids,1);append(&m.tasks[1].review.changed_ids,2)
    defer delete(m.tasks[0].review.changed_ids);defer delete(m.tasks[1].review.changed_ids)
    v:Viewport;defer viewport_free(&v)
    selection:history.Selection;defer delete(selection.entities)
    history.selection_set(&selection,{selected})
    app:host.App
    g:Editor_Ui
    session:=Session{ai=m,app=&app,viewport=&v,selection=&selection,gui=&g,edit_world=&world}
    highlight_sync(&session,ref);core.table_settle(&world.highlights,&world.entities)
    testing.expect_value(t,entity_level(&v,owner),u8(9))
    testing.expect_value(t,entity_level(&v,derived),u8(9))
    testing.expect_value(t,entity_level(&v,other),u8(10))
    testing.expect(t,entity_level(&v,selected)==u8(9),"what a working turn was given takes its color over the selection")
    history.selection_clear(&selection)
    highlight_sync(&session,ref)
    testing.expect(t,entity_level(&v,selected)==u8(9),"and keeps it after deselection")
    history.selection_set(&selection,{selected})
    highlight_sync(&session,ref)
    version:=world.highlights.version
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator);defer mem.tracking_allocator_destroy(&tracker)
    {
        context.allocator=mem.tracking_allocator(&tracker)
        for _ in 0..<64 {highlight_sync(&session,ref)}
    }
    testing.expect_value(t,tracker.total_allocation_count,i64(0))
    testing.expect_value(t,world.highlights.version,version)
    m.tasks[0].review.pending=false;m.scene_serial+=1
    highlight_sync(&session,ref)
    testing.expect_value(t,entity_level(&v,owner),u8(0))
    testing.expect_value(t,entity_level(&v,derived),u8(0))
    testing.expect_value(t,entity_level(&v,other),u8(10))
    m.tasks[1].review_finished=true;m.scene_serial+=1
    highlight_sync(&session,ref)
    testing.expect_value(t,entity_level(&v,other),u8(0))
    testing.expect_value(t,entity_level(&v,selected),u8(9))
    // Once the turn ended, what it was given is soft, under the selection.
    m.tasks[0].state=.Done;m.scene_serial+=1
    highlight_sync(&session,ref)
    testing.expect_value(t,entity_level(&v,selected),HIGHLIGHT_SELECTED)
    history.selection_clear(&selection)
    highlight_sync(&session,ref)
    testing.expect(t,entity_level(&v,selected)==AI_CONTEXT_LEVEL,"sent context keeps a soft outline of its own after deselection")
    m.show_agents_in_scene=true
    g.layout.library_tab=.Content
    testing.expect(t,ai_scene_task_visible(&session,ref,&m.tasks[0]),"scene figures remain visible on the Content tab")
    g.layout.left_open=false
    testing.expect(t,ai_scene_task_visible(&session,ref,&m.tasks[0]),"closing the browser does not hide scene figures")
    testing.expect(t,!ai_scene_task_visible(&session,ref,&m.tasks[1]),"Finish removes a scene figure")
    other_world:Pick_Test_World
    testing.expect(t,!ai_scene_task_visible(&session,core.world_ref(&other_world,test_world_info(&world)),&m.tasks[0]),"a task never appears on another document")
    m.task_count=3
    m.tasks[2].world,m.tasks[2].state=&world,.Running
    testing.expect(t,!ai_scene_task_visible(&session,ref,&m.tasks[2]),"a turn without context that changed nothing is not in the scene")
    m.tasks[2].context_ids[0],m.tasks[2].context_count=3,1
    testing.expect(t,ai_scene_task_visible(&session,ref,&m.tasks[2]),"the context the user selected puts a turn in the scene")
    // A game is seen alone: no figure, glyph or name while it plays, paused or stepped.
    modes:=[?]struct{mode:Mode,stepped,shown:bool}{
        {.Edit,false,true},{.Simulate,false,true},{.Simulation_Paused,false,true},
        {.Play,false,false},{.Paused,false,false},{.Paused,true,false},{.Watch,false,false},
    }
    m.scene_serial+=1
    for c in modes {
        session.mode,session.play_stepped=c.mode,c.stepped
        testing.expectf(t,ai_scene_figure_shown(&session,ref,&m.tasks[2])==c.shown,"figure shown in %v (stepped %v): %v",c.mode,c.stepped,c.shown)
        if c.mode==.Watch {continue}
        highlight_sync(&session,ref)
        testing.expectf(t,(entity_level(&v,selected)!=0)==c.shown,"outline of an agent in %v (stepped %v): %v",c.mode,c.stepped,c.shown)
    }
    session.mode,session.play_stepped=.Edit,false
    m.task_count=2
    m.tasks[0].state=.Done
    testing.expect(t,ai_task_finish(&session,m,&m.tasks[0]))
    history.selection_clear(&selection)
    highlight_sync(&session,ref)
    testing.expect(t,entity_level(&v,selected)==0,"Finish removes sent context outlines")
}

@(test)
ai_sent_context_is_not_evicted_before_its_review_is_finished :: proc(t:^testing.T) {
    m:=new(Ai);defer free(m)
    m.task_count=AI_TASK_CAPACITY
    for &task,index in m.tasks[:m.task_count] {
        task.id=index+1;task.state=.Done
        task.context_count=1;task.context_ids[0]=base.Entity_Id(index+1)
    }
    testing.expect(t,ai_task_slot(m)==nil,"sent context stays outlined until its review is resolved")
    m.tasks[AI_TASK_CAPACITY-1].review_finished=true
    testing.expect(t,ai_task_slot(m)!=nil,"a confirmed conversation can free a cache slot")
    testing.expect(t,m.tasks[0].id==1 && m.tasks[0].context_count==1,"unconfirmed context remains in the cache")
}
