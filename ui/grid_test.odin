package ui

import "core:fmt"
import "core:math"
import "core:mem"
import "core:testing"
import "mirai:std/serial"

@(test)
grid_children_take_the_cells_they_say_and_the_others_flow_around_them :: proc(t:^testing.T) {
    ctx:Context
    testing.expect(t,test_context_init(&ctx,TEST_SMALL))
    defer context_destroy(&ctx)
    Item :: struct {col,row:int,col_span,row_span:u8} // negative: flows
    Cell :: struct {col,row,col_span,row_span:int}    // what it takes, in a grid of 6 columns
    Case :: struct {name:string,items:[]Item,want:[]Cell}
    FLOW :: Item{-1,-1,1,1}
    for c in ([]Case{
        {"spans flow",{{-1,-1,2,3},{-1,-1,2,2},FLOW,FLOW,{-1,-1,3,1}},
            {{0,0,2,3},{2,0,2,2},{4,0,1,1},{5,0,1,1},{2,2,3,1}}},
        {"both given, in any order",{{4,3,2,3},{0,0,2,2},{2,1,1,1}},
            {{4,3,2,3},{0,0,2,2},{2,1,1,1}}},
        {"the flow goes around what is placed",{{1,0,2,2},FLOW,FLOW,FLOW,FLOW,FLOW},
            {{1,0,2,2},{0,0,1,1},{3,0,1,1},{4,0,1,1},{5,0,1,1},{0,1,1,1}}},
        {"the rows of a span count, not only its first",{{0,1,6,1},{-1,-1,2,2},FLOW},
            {{0,1,6,1},{0,2,2,2},{2,2,1,1}}},
        {"a column alone goes down it",{{2,-1,1,1},{2,-1,1,1},{0,-1,1,1}},
            {{2,0,1,1},{2,1,1,1},{0,2,1,1}}},
        {"a row alone starts at the first column",{{-1,2,2,1}},{{0,2,2,1}}},
        {"placed ones may share cells",{{1,1,2,2},{2,2,2,2}},{{1,1,2,2},{2,2,2,2}}},
        {"too wide and too far",{{5,0,3,1},{900,1,1,1},{-1,-1,255,1},{0,3,0,0}},
            {{3,0,3,1},{5,1,1,1},{0,2,6,1},{0,3,1,1}}},
    }) {
        Run :: struct {items:[]Item}
        run:=Run{c.items}
        input:=test_input()
        test_frame(&ctx,&input,proc(ctx:^Context,user:rawptr) {
            rows:=grid_tracks_add(ctx,[]Size{fixed(10),fixed(10),fixed(10),fixed(10),fixed(10),fixed(10)})
            if box(ctx,{id=id(ctx,"grid"),width=fixed(130),height=fixed(200),direction=.Grid,columns=6,gap=2,row_tracks=rows}) {
                for item,i in (^Run)(user).items {
                    test_leaf(ctx,"item",i,{width=GROW,height=GROW,col=grid_at(item.col),row=grid_at(item.row),col_span=item.col_span,row_span=item.row_span})
                }
            }
        },&run)
        for w,i in c.want {
            got:=test_rect(t,&ctx,id(&ctx,"item",i))
            want:=Rect{f32(w.col)*22,f32(w.row)*12,f32(w.col_span)*22-2,f32(w.row_span)*12-2}
            testing.expectf(t,test_rect_near(got,want),"%s, item %d: %v, not %v",c.name,i,got,want)
        }
    }
    testing.expect_value(t,ctx.stats.layout_errors,u32(0))
}

@(test)
grid_cells_out_of_reach_stay_in_the_columns_and_end :: proc(t:^testing.T) {
    ctx:Context
    testing.expect(t,test_context_init(&ctx,TEST_SMALL))
    defer context_destroy(&ctx)
    input:=test_input()
    test_frame(&ctx,&input,proc(ctx:^Context,user:rawptr) {
        // Every row the flow could use is blocked down to the last one a cell can name.
        for columns in ([]u16{0,1,7,max(u16)}) {
            if box(ctx,{width=fixed(100),height=fixed(100),direction=.Grid,columns=columns,gap=1}) {
                for i in 0..<100 {
                    l:=Layout{width=GROW,height=GROW,col_span=max(u8),row_span=max(u8)}
                    if i%3!=0 {l.row=Grid_At(i*600+1)}
                    if i%5==0 {l.col=max(Grid_At)}
                    if i==1 {l.row=max(Grid_At)}
                    test_leaf(ctx,"far",int(columns)*100+i,l)
                }
            }
        }
    })
    for i in 0..<100 {
        r:=test_rect(t,&ctx,id(&ctx,"far",7*100+i)) // of the third grid, 200 units across
        testing.expectf(t,r.x>=200 && r.x+r.w<=301 && tree_finite(r.y,r.h),"%d: %v",i,r)
    }
    testing.expect_value(t,grid_at(-5),Grid_At(0))
    testing.expect_value(t,grid_at(max(int)),max(Grid_At))
}

Test_Pack_Item :: struct {key,col,row:i32,size:[2]f32}
Test_Pack :: struct {items:[4]Test_Pack_Item,count:i32}
Test_Pack_Run :: struct {tree:Widget_Tree,instance:Tree_Instance,host:Test_Host,pack:Test_Pack,events:[8]Tree_Event,count:int}

// A pack of 6 by 8 cells of 20 units with 2 between them: the cells take
// what is let go over them, and the items over them take the cells they bind.
@(test)
list_items_bind_their_cells_and_are_hit_dragged_and_clipped_over_all_of_them :: proc(t:^testing.T) {
    reading:=Reading{raw=`{"version":1,"id":"00000000000000010000000000000001","nodes":[
        {"kind":"Box","name":"pack","direction":"Stack","width":130,"height":88,"children":[
        {"kind":"List","name":"cells","count":48,"direction":"Grid","columns":6,"gap":2,"width":"grow","children":[
          {"kind":"Box","name":"cell","width":"grow","height":20,"flags":["Drop"]}]},
        {"kind":"List","name":"items","clip":true,"tracks":[20,20,20,20,20,20],"row_tracks":[20,20,20,20,20,20,20,20],"gap":2,
          "width":"grow","height":"grow","bind_items":"Test.items","bind_value":"Test.count","bind_key":"key","children":[
          {"kind":"Box","name":"item","width":"grow","height":"grow","flags":["Draggable"],"tag":"item",
           "bind_col":"col","bind_row":"row","bind_col_span":"size.0","bind_row_span":"size.1 * 1"}]}]}]}`}
    data,_,read:=tree_source_read(&reading)
    if !testing.expect(t,read,reading.problem) {return}
    schema:serial.Schema
    serial.schema_init(&schema)
    defer serial.schema_destroy(&schema)
    type,_:=serial.schema_add(&schema,Test_Pack)
    s:=new(Test_Pack_Run,context.temp_allocator)
    s.pack={count=3,items={0={1,0,0,{2,3}},1={2,4,1,{2,2}},2={3,2,6,{1,1}}}}
    if !testing.expect(t,tree_load(&s.tree,data,{})) {return}
    defer tree_destroy(&s.tree)
    if !testing.expect(t,tree_instance_init(&s.instance,&s.tree,test_host(&s.host,&schema,type,&s.pack))) {return}
    defer tree_instance_destroy(&s.instance)
    ctx:Context
    if !testing.expect(t,test_context_init(&ctx,TEST_SMALL)) {return}
    defer context_destroy(&ctx)
    build :: proc(ctx:^Context,user:rawptr) {
        s:=(^Test_Pack_Run)(user)
        tree_values_refresh(&s.instance,&s.host.host,0)
        s.count=tree_build(ctx,&s.tree,&s.instance,{events=s.events[:]}).count
    }
    rect :: proc(t:^testing.T,ctx:^Context,key:int,name:string) -> Rect {
        id_push(ctx,id(ctx,"item",key))
        defer id_pop(ctx)
        return test_rect(t,ctx,tree_element_id(ctx,name))
    }
    // The keys of the items come from their bytes: what the list hashes.
    key :: proc(s:^Test_Pack_Run,element:int) -> int {
        return int(u32(tree_item_key(&s.instance.items[3],raw_data(s.instance.values),element)))
    }
    cells :: proc(col,row,wide,high:f32) -> Rect {return {col*22,row*22,wide*22-2,high*22-2}}
    input:=test_input()
    for _ in 0..<2 {test_frame(&ctx,&input,build,s)}
    testing.expect_value(t,rect(t,&ctx,key(s,0),"item"),cells(0,0,2,3))
    testing.expect_value(t,rect(t,&ctx,key(s,1),"item"),cells(4,1,2,2))
    // It was built though it is under what the list shows: its rows are known only by building all.
    testing.expect_value(t,rect(t,&ctx,key(s,2),"item"),cells(2,6,1,1))
    // Any cell of an item is the item, and one it does not take is not.
    hot :: proc(ctx:^Context,s:^Test_Pack_Run,element:int) -> bool {
        id_push(ctx,id(ctx,"item",key(s,element)))
        defer id_pop(ctx)
        return ctx.hot==tree_element_id(ctx,"item")
    }
    for c in ([]struct{at:[2]f32,element:int}{{{5,5},0},{{40,62},0},{{95,30},1},{{128,60},1},{{60,10},-1},{{50,140},-1}}) {
        input.pointer=c.at
        for _ in 0..<2 {test_frame(&ctx,&input,build,s)}
        for e in 0..<3 {testing.expectf(t,hot(&ctx,s,e)==(e==c.element),"%v over %d",c.at,e)}
    }
    // Taken by its last cell and let go over a free one, it says both.
    input.pointer={40,62}
    test_frame(&ctx,&input,build,s)
    input.pressed+={.Left};input.down+={.Left}
    test_frame(&ctx,&input,build,s)
    for x in ([]f32{50,60,70}) {input.pointer={x,75};test_frame(&ctx,&input,build,s)}
    input.down-={.Left};input.released+={.Left}
    dropped:=false
    for _ in 0..<2 {
        test_frame(&ctx,&input,build,s)
        for e in s.events[:s.count] {
            if e.kind!=.Dropped {continue}
            dropped=true
            testing.expect(t,e.from_item==0 && e.item==3*6+3,"the element dragged and the cell under the pointer")
        }
    }
    testing.expect(t,dropped)
    input.pointer={-100,-100}
    // The game moves it and it turns: the same item is at its new cells, and nothing allocates.
    tracking:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracking,context.allocator)
    defer mem.tracking_allocator_destroy(&tracking)
    nan:=math.nan_f32()
    for c in ([]struct{col,row:i32,size:[2]f32,want:Rect}{
        {3,1,{3,2},cells(3,1,3,2)},{5,0,{2,2},cells(4,0,2,2)},
        {max(i32),0,{math.INF_F32,1},cells(0,0,6,1)},{0,0,{nan,-3},cells(0,0,1,1)},
        {min(i32),min(i32),{0,0},cells(0,0,1,1)},{-1,2,{1,1},cells(0,2,1,1)},
    }) {
        s.pack.items[0].col,s.pack.items[0].row,s.pack.items[0].size=c.col,c.row,c.size
        {
            context.allocator=mem.tracking_allocator(&tracking)
            context.temp_allocator=context.allocator
            test_frame(&ctx,&input,build,s)
        }
        testing.expectf(t,rect(t,&ctx,key(s,0),"item")==c.want,"%v: %v",c,rect(t,&ctx,key(s,0),"item"))
    }
    testing.expect_value(t,tracking.total_allocation_count,i64(0))
}

// The fields of the elements of a list that nothing binds are not copied: the cells are still
// those of each element, whatever is between the fields that say them.
@(test)
the_cells_of_a_list_skip_the_fields_nothing_binds :: proc(t:^testing.T) {
    Slot :: struct {key:i32,skipped:[6]i32,col:i32,after_col:[2]i32,row:i32,after_row:[4]i32,wide:i32,after_wide:[2]i32,high:i32}
    Slots :: struct {items:[2]Slot,count:i32}
    Run :: struct {tree:Widget_Tree,instance:Tree_Instance,host:Test_Host,slots:Slots}
    reading:=Reading{raw=`{"version":1,"id":"00000000000000010000000000000001","nodes":[
        {"kind":"List","name":"items","tracks":[20,20,20,20,20,20],"row_tracks":[20,20,20,20,20,20,20,20],"gap":2,
          "width":130,"height":174,"bind_items":"Test.items","bind_value":"Test.count","bind_key":"key","children":[
          {"kind":"Box","name":"item","width":"grow","height":"grow","flags":["Draggable"],
           "bind_col":"col","bind_row":"row","bind_col_span":"wide","bind_row_span":"high"}]}]}`}
    data,_,read:=tree_source_read(&reading)
    if !testing.expect(t,read,reading.problem) {return}
    schema:serial.Schema
    serial.schema_init(&schema)
    defer serial.schema_destroy(&schema)
    type,_:=serial.schema_add(&schema,Slots)
    s:=new(Run,context.temp_allocator)
    s.slots.count=2
    for &item,i in s.slots.items {
        item={key=i32(i)+1,skipped=5,col=i32(i)*2+1,after_col=5,row=i32(i)+2,after_row=5,wide=i32(i)+2,after_wide=5,high=4-i32(i)}
    }
    if !testing.expect(t,tree_load(&s.tree,data,{})) {return}
    defer tree_destroy(&s.tree)
    if !testing.expect(t,tree_instance_init(&s.instance,&s.tree,test_host(&s.host,&schema,type,&s.slots))) {return}
    defer tree_instance_destroy(&s.instance)
    ctx:Context
    if !testing.expect(t,test_context_init(&ctx,TEST_SMALL)) {return}
    defer context_destroy(&ctx)
    input:=test_input()
    for _ in 0..<2 {
        test_frame(&ctx,&input,proc(ctx:^Context,user:rawptr) {
            s:=(^Run)(user)
            tree_values_refresh(&s.instance,&s.host.host,0)
            tree_build(ctx,&s.tree,&s.instance,{})
        },s)
    }
    for item,i in s.slots.items {
        key:=int(u32(tree_item_key(&s.instance.items[0],raw_data(s.instance.values),i)))
        id_push(&ctx,id(&ctx,"item",key))
        got:=test_rect(t,&ctx,tree_element_id(&ctx,"item"))
        id_pop(&ctx)
        want:=Rect{f32(item.col)*22,f32(item.row)*22,f32(item.wide)*22-2,f32(item.high)*22-2}
        testing.expectf(t,got==want,"item %d: %v, not %v",i,got,want)
    }
}

@(test)
grid_cells_read_from_a_document_and_reject_what_is_no_cell :: proc(t:^testing.T) {
    for c in ([]struct{keys:string,valid:bool}{
        {`"col":0,"row":7,"col_span":2,"row_span":3`,true},{`"col":65533`,true},{`"col":65535`,false},
        {`"col":-1`,false},{`"row":1.5`,false},{`"row":"grow"`,false},{`"col_span":256`,false},{`"span":2`,false},
    }) {
        reading:=Reading{raw=fmt.tprintf(`{{"version":1,"id":"00000000000000010000000000000001","nodes":[{{"kind":"Box",%s}}]}}`,c.keys)}
        data,_,ok:=tree_source_read(&reading)
        testing.expectf(t,ok==c.valid,"%s: %s",c.keys,reading.problem)
        if ok && data.nodes[0].layout.row!=0 {
            l:=data.nodes[0].layout
            testing.expect(t,l.col==grid_at(0) && l.row==grid_at(7) && l.col_span==2 && l.row_span==3)
        }
    }
}
