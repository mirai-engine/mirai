package ui

import "core:fmt"
import "core:mem"
import "core:testing"
import "mirai:std/serial"

@(private="file")
backdrops :: proc(frame:Frame) -> (count:int,last:Draw_Command) {
    for command in frame.commands {if command.kind==.Backdrop {count+=1;last=command}}
    return
}

@(test)
a_backdrop_is_drawn_under_its_box_and_only_where_there_is_something_behind :: proc(t:^testing.T) {
    Case :: struct {name:string,box:Box,count:int,blur,opacity:f32}
    glass:=Box{width=fixed(100),height=fixed(50),radius=8,fill={20,40,80,90}}
    with :: proc(b:Box,blur:f32,layer:Layer_Style={}) -> Box {
        b:=b
        b.backdrop_blur,b.layer=blur,layer
        return b
    }
    nan:=transmute(f32)u32(0x7fc00000)
    for c in ([]Case{
        {"none",with(glass,0),0,0,0},{"negative",with(glass,-4),0,0,0},{"no number",with(glass,nan),0,0,0},
        {"glass",with(glass,12),1,24,1},{"too much",with(glass,1e9),1,BACKDROP_BLUR_MAX*2,1},
        {"nothing over it",with({width=fixed(100),height=fixed(50)},12),1,24,1},
        // Its own layer starts empty: the backdrop is under it, as opaque as it is.
        {"fading",with(glass,12,{enabled=true,opacity=0.5}),1,24,0.5},{"gone",with(glass,12,{enabled=true}),0,0,0},
    }) {
        ctx:Context
        testing.expect(t,test_context_init(&ctx,TEST_SMALL))
        defer context_destroy(&ctx)
        input:=test_input()
        input.scale=2
        frame_begin(&ctx,input)
        b:=c.box
        b.id=id(&ctx,"glass")
        if box(&ctx,b) {}
        frame:=frame_end(&ctx)
        count,command:=backdrops(frame)
        testing.expectf(t,count==c.count && !frame.overflow,"%s: %d backdrops",c.name,count)
        if count==0 {continue}
        testing.expect_value(t,frame.commands[0].kind,Command_Kind.Backdrop)
        testing.expectf(t,test_near(command.blur,c.blur) && command.count==6,"%s: %v",c.name,command)
        shape:=frame.shapes[quad_data(frame.vertices[command.first].quad)]
        testing.expect(t,shape.params.y==SHAPE_BACKDROP && shape.radii==[4]f32{c.box.radius,c.box.radius,c.box.radius,c.box.radius})
        testing.expect_value(t,shape.fill.a,c.opacity)
        for later in frame.commands[1:] {testing.expect(t,later.kind!=.Backdrop)}
    }
    // Neither what is hidden nor a panel of the scene reads what is behind; a panel in a texture does.
    for offscreen in ([]bool{true,false}) {
        ctx:Context
        testing.expect(t,test_context_init(&ctx,TEST_SMALL))
        defer context_destroy(&ctx)
        input:=test_input(400,400)
        input.view={position={0,2,5},fov_y=1.5,viewport_height=400}
        frame_begin(&ctx,input)
        if world_panel(&ctx,id(&ctx,"panel"),{position={0,2,0},size={200,100},unit=0.01,pivot=.Center,offscreen=offscreen}) {
            if box(&ctx,with(glass,12)) {}
        }
        count,_:=backdrops(frame_end(&ctx))
        testing.expect_value(t,count,1 if offscreen else 0)
    }
}

@(test)
a_backdrop_keeps_its_place_in_the_order_and_in_a_subtree_drawn_again :: proc(t:^testing.T) {
    ctx:Context
    testing.expect(t,test_context_init(&ctx,TEST_SMALL))
    defer context_destroy(&ctx)
    build :: proc(ctx:^Context,user:rawptr) {
        built:=(^int)(user)
        if box(ctx,{width=fixed(100),height=fixed(100),fill={200,0,0,255}}) {}
        if retained(ctx,id(ctx,"menu"),1) {
            built^+=1
            if box(ctx,{id=id(ctx,"menu"),width=fixed(80),height=fixed(80),float={to=.Surface},backdrop_blur=6,fill={0,0,90,90}}) {}
        }
    }
    built:=0
    input:=test_input()
    input.pointer_absent=true
    for _ in 0..<3 {
        frame:=test_frame(&ctx,&input,build,&built)
        kinds:=[]Command_Kind{.Triangles,.Backdrop,.Triangles}
        if !testing.expect_value(t,len(frame.commands),len(kinds)) {return}
        for kind,i in kinds {testing.expect_value(t,frame.commands[i].kind,kind)}
        testing.expect_value(t,frame.commands[1].blur,f32(6))
        testing.expect_value(t,frame.shapes[quad_data(frame.vertices[frame.commands[1].first].quad)].params.y,f32(SHAPE_BACKDROP))
    }
    testing.expect_value(t,built,1)
}

// The style gives it, a state and a bound variant change it, and a transition carries it.
@(test)
a_document_gives_a_backdrop_blur_by_style_state_and_bound_variant_without_allocating :: proc(t:^testing.T) {
    for value in ([]string{"-1",`"soft"`,"true"}) {
        reading:=Reading{raw=fmt.tprintf(`{{"version":1,"id":"00000000000000010000000000000001","styles":{{"glass":{{"backdrop_blur":%s}}}}}}`,value)}
        _,_,ok:=tree_source_read(&reading)
        testing.expectf(t,!ok,"%s is no blur",value)
    }
    reading:=Reading{raw=`{"version":1,"id":"00000000000000010000000000000001",
        "tokens":{"soft":8},
        "styles":{"glass":{"fill":"#10204060","radius":10,"backdrop_blur":"soft","transition":0.2,
          "variants":{"deep":{"backdrop_blur":24},"off":{"backdrop_blur":0}}},
          "sheet":{"extends":"glass","border":1}},
        "nodes":[{"kind":"Box","name":"pda","style":"sheet","width":100,"height":80,"bind_variant":"Test.mood"}]}`}
    data,_,read:=tree_source_read(&reading)
    if !testing.expect(t,read,reading.problem) {return}
    s:Test_Game
    serial.schema_init(&s.schema)
    defer test_game_destroy(&s)
    s.type,_=serial.schema_add(&s.schema,Test_Player)
    if !testing.expect(t,tree_load(&s.tree,data,{})) {return}
    testing.expect(t,!s.tree.nodes[0].layer.enabled,"it needs no layer of its own")
    if !testing.expect(t,test_game_instance(&s)) {return}
    ctx:Context
    test_game_context(t,&ctx,&s)
    defer context_destroy(&ctx)
    input:=test_input()
    count,command:=backdrops(test_frame(&ctx,&input,test_game_build,&s))
    testing.expect(t,count==1 && test_near(command.blur,8))
    tracking:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracking,context.allocator)
    defer mem.tracking_allocator_destroy(&tracking)
    copy(s.values.mood[:],"deep")
    {
        context.allocator=mem.tracking_allocator(&tracking)
        context.temp_allocator=context.allocator
        previous:=f32(8)
        for _ in 0..<20 {
            count,command=backdrops(test_frame(&ctx,&input,test_game_build,&s))
            testing.expectf(t,count==1 && command.blur>=previous && command.blur<=24,"%v after %v",command.blur,previous)
            previous=command.blur
        }
    }
    testing.expect_value(t,tracking.total_allocation_count,i64(0))
    testing.expect_value(t,command.blur,f32(24))
    s.values.mood={}
    copy(s.values.mood[:],"off")
    for _ in 0..<20 {count,_=backdrops(test_frame(&ctx,&input,test_game_build,&s))}
    testing.expect_value(t,count,0)
}
