package inventory

import "core:fmt"
import "core:mem"
import "core:testing"
import "mirai:core"
import "mirai:engine/save"
import "mirai:engine/scene"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/serial"

@(private)
@(test_world)
Inventory_World :: struct {
    using world:Test_World,
    ids:core.Table(core.Id),
    names:core.Table(core.Name),
    parents:core.Table(core.Parent),
    transforms:core.Table(core.Transform),
    hierarchy:core.Hierarchy,
    time:core.Time,
    bags:core.Table(Inventory),
    tags:core.Table(scene.Tags),
    requests:Inventory_Requests,
    results:Inventory_Results,
}

@(private)
records :: proc(table:base.Asset_Id,values:[]$T) -> core.Records(T) {
    set:=new(core.Record_Set,context.temp_allocator)
    set.size,set.values=size_of(T),mem.slice_to_bytes(values)
    set.rows=make([]core.Record_Row,len(values),context.temp_allocator)
    set.index=make([]u32,len(values),context.temp_allocator)
    for &row,i in set.rows {
        row.table,row.row=table,core.Record_Id(i+11)
        set.index[i]=u32(i)
    }
    return {set}
}

@(private) A :: core.Record(Inventory_Item){{1,2},11}
@(private) B :: core.Record(Inventory_Item){{1,2},12}
@(private) TOOL :: core.Record(Inventory_Item){{1,2},13}
@(private) RECIPE :: core.Record(Craft_Recipe){{3,4},11}

@(private)
catalog :: proc(recipes:[]Craft_Recipe=nil) -> Catalog {
    items:=make([]Inventory_Item,3,context.temp_allocator)
    items[0]={width=2,height=1,stack=4,external=true}
    items[1]={width=1,height=1,stack=2}
    items[2]={width=1,height=1,stack=1,tags={2},external=true}
    return {records({1,2},items),records({3,4},recipes)}
}

@(private)
apply :: proc(w:^Inventory_World,data:Catalog,r:Request) -> Error {
    request(&w.requests,r)
    inventory_apply(&w.bags,core.read(&w.tags),data,&w.requests,&w.results,w.time,nil)
    return w.results.items[len(w.results.items)-1].error
}

@(test)
a_failed_transfer_leaves_both_bags_intact :: proc(t:^testing.T) {
    w:Inventory_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    data:=catalog()
    a,b:=core.create(&w.entities),core.create(&w.entities)
    src,dst:=INVENTORY_DEFAULT,Inventory{width=3,height=1}
    src.slots[0],src.slots[2]={A,3},{TOOL,1}
    dst.slots[0],dst.equipment[0]={A,3},{2}
    core.add(&w.bags,a,src)
    core.add(&w.bags,b,dst)
    test_world_settle(&w)
    move:=Request{op=.Move,owner=a,to=b,amount={A,2},at=AUTO}
    // One fits the stack. The remaining single cell cannot hold the second.
    testing.expect_value(t,apply(&w,data,move),Error.Full)
    move.at,move.amount.count=CELLS,1
    testing.expect_value(t,apply(&w,data,move),Error.Wrong_Slot)
    left,_:=core.get(&w.bags,a)
    right,_:=core.get(&w.bags,b)
    testing.expect(t,left==src && right==dst)
    move.from,move.amount=2,{TOOL,1}
    testing.expect_value(t,apply(&w,data,move),Error.None)
    move.owner,move.from,move.at=b,CELLS,2
    testing.expect_value(t,apply(&w,data,move),Error.None)
    right,_=core.get(&w.bags,b)
    testing.expect(t,right.slots[2]==Amount{TOOL,1} && right.slots[CELLS]=={})
    // Atomic swap between explicit slots (and rollback when the displaced item cannot fit).
    right.slots[CELLS]={TOOL,1}
    right.slots[2]={B,1}
    core.edit(&w.bags,b)^=right
    testing.expect_value(t,apply(&w,data,{op=.Move,owner=b,from=2,at=CELLS,amount={B,1}}),Error.Wrong_Slot)
    after,_:=core.get(&w.bags,b)
    testing.expect(t,after==right)
    // Cross-bag swap of distinct items and footprints (1x1 <-> 2x1) between explicit anchors.
    core.edit(&w.bags,a).slots[4]={B,2}
    testing.expect_value(t,apply(&w,data,{op=.Move,owner=a,to=b,from=4,at=0,amount={B,2}}),Error.None)
    left,_=core.get(&w.bags,a)
    right,_=core.get(&w.bags,b)
    testing.expect(t,left.slots[4]==Amount{A,3} && right.slots[0]==Amount{B,2})
    // Same-bag swap between grid and equipment slot.
    core.edit(&w.bags,b).slots[1]={TOOL,1}
    testing.expect_value(t,apply(&w,data,{op=.Move,owner=b,from=1,at=CELLS,amount={TOOL,1}}),Error.None)
    right,_=core.get(&w.bags,b)
    testing.expect(t,right.slots[1]==Amount{TOOL,1} && right.slots[CELLS]==Amount{TOOL,1})
    // No-op self-move does not write; out-of-range source is Invalid; full results still drains requests.
    version:=w.bags.version
    testing.expect_value(t,apply(&w,data,{op=.Move,owner=b,from=1,at=1,amount={TOOL,1}}),Error.None)
    testing.expect_value(t,w.bags.version,version)
    testing.expect_value(t,apply(&w,data,{op=.Move,owner=b,from=CELLS+EQUIPMENT,at=0,amount={TOOL,1}}),Error.Invalid)
    for len(w.results.items)<cap(w.results.items) {core.events_push(&w.results.events,{})}
    request(&w.requests,{op=.Consume,owner=b,from=1,amount={TOOL,1}})
    inventory_apply(&w.bags,core.read(&w.tags),data,&w.requests,&w.results,w.time,nil)
    right,_=core.get(&w.bags,b)
    testing.expect(t,len(w.requests.items)==0 && right.slots[1]==Amount{TOOL,1} && w.results.lost==1)
}

@(test)
dependencies_need_a_source_even_through_tools_and_cycles :: proc(t:^testing.T) {
    rows:=[2]Craft_Recipe{
        {ingredients={0={B,1}},output={B,1}},
        {ingredients={0={A,1}},output={B,1}},
    }
    data:=catalog(rows[:])
    testing.expect_value(t,validate(data).error,Dependency_Error.None)
    rows[1].tools[0]=B
    testing.expect_value(t,validate(data).error,Dependency_Error.Cycle)
    rows[0].output,rows[1].output={A,1},{A,1}
    testing.expect_value(t,validate(data).error,Dependency_Error.No_Source)
}

@(test)
a_saved_craft_can_cancel_or_finish_once_after_reload :: proc(t:^testing.T) {
    info,ok:=test_info(t,Inventory_World)
    if !ok {return}
    defer test_info_destroy(&info)
    app:=host.App{info=&info,allocator=context.allocator}
    defer delete(app.worlds)
    w:=cast(^Inventory_World)host.app_world_create(&app)
    if !testing.expect(t,w!=nil) {return}
    defer host.app_world_free(&app,w)
    ref:=host.app_world_ref(&app,w)
    state:=save.Save_State{folder=base.test_folder(t,"inventory"),resolved=true}
    data:=catalog({{ingredients={0={A,2}},tools={0=TOOL},station={4},output={B,2},seconds=1}})
    actor,station:=core.create(&w.entities),core.create(&w.entities)
    core.add(&w.ids,actor,core.Id{7})
    core.add(&w.ids,station,core.Id{9})
    core.add(&w.tags,station,scene.Tags{4})
    bag:=Inventory{width=4,height=1}
    bag.slots[0],bag.slots[2]={A,3},{TOOL,1}
    core.add(&w.bags,actor,bag)
    core.world_settle(ref)
    w.time={tick=10,dt=0.25}
    start:=Request{op=.Start,owner=actor,recipe=RECIPE,station=station}
    testing.expect_value(t,apply(w,data,start),Error.None)
    w.time.tick=12
    core.world_settle(ref)
    if !testing.expect_value(t,save.write(ref,&app,&state,"mid"),save.Error.None) {return}
    testing.expect_value(t,apply(w,data,{owner=actor,op=.Cancel}),Error.None)
    cancelled,_:=core.get(&w.bags,actor)
    testing.expect(t,cancelled==bag)
    testing.expect(t,core.world_clear(&info,w) && core.count(&w.bags)==0)
    if !testing.expect_value(t,save.read(ref,&app,&state,"mid"),save.Error.None) {return}
    actor,station=core.entity_of(&w.entities,7),core.entity_of(&w.entities,9)
    loaded,found:=core.get(&w.bags,actor)
    testing.expect(t,found && loaded.slots==bag.slots && w.time.tick==12)
    testing.expect(t,loaded.job==Craft_Job{RECIPE,station,14} && station!=core.NONE)
    finish:=Request{owner=actor,op=.Finish}
    testing.expect_value(t,apply(w,data,finish),Error.Early)
    w.time.tick=14
    core.edit(&w.tags,station).bits=0
    testing.expect_value(t,apply(w,data,finish),Error.Station)
    core.edit(&w.tags,station).bits=4
    testing.expect_value(t,apply(w,data,{op=.Consume,owner=actor,from=2,amount={TOOL,1}}),Error.None)
    testing.expect_value(t,apply(w,data,finish),Error.Tool)
    testing.expect_value(t,apply(w,data,{op=.Produce,owner=actor,at=2,amount={TOOL,1}}),Error.None)
    testing.expect_value(t,apply(w,data,finish),Error.None)
    testing.expect_value(t,apply(w,data,finish),Error.No_Job)
    bag.slots[0],bag.slots[3]={A,1},{B,2}
    finished,_:=core.get(&w.bags,actor)
    testing.expect(t,finished==bag)
    path:=fmt.tprintf("%s/mid%s",state.folder,save.EXTENSION)
    bytes,err:=serial.file_read(path,context.temp_allocator)
    if !testing.expect(t,err==.None) {return}
    testing.expect_value(t,serial.file_write_atomic(path,bytes[:len(bytes)/2]),serial.File_Error.None)
    testing.expect_value(t,save.read(ref,&app,&state,"mid"),save.Error.Corrupt)
    intact,alive:=core.get(&w.bags,actor)
    testing.expect(t,alive && intact==finished && w.time.tick==14)
}
