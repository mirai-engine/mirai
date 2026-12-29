package ui

import "core:slice"
import "core:testing"
import "mirai:std/serial"
import "mirai:std/base"

@(test)
audit_reports_visible_content_in_the_completed_layout :: proc(t:^testing.T) {
    ctx:Context
    if !testing.expect(t,context_init(&ctx,TEST_SMALL)) {return}
    defer context_destroy(&ctx)
    Case :: struct {
        code:string,
        width,height:f32,
        overlay:u8,
        stack,pulled,clip,dim,duplicate,warning,texture,layered:bool,
    }
    for c in ([]Case{
        {width=80,height=32},
        {width=80,height=32,stack=true},
        {width=80,height=32,stack=true,layered=true},
        {code="overlap",width=80,height=32,pulled=true},
        {width=80,height=32,pulled=true,layered=true},
        {code="clipped",width=220,height=32,clip=true},
        {code="parent_overflow",width=220,height=32},
        {code="viewport_overflow",width=420,height=32},
        {code="zero_size",height=32},
        {code="zero_size",width=80},
        {code="low_contrast",width=80,height=32,dim=true,warning=true},
        {width=80,height=32,dim=true,texture=true},
        {code="low_contrast",width=80,height=32,overlay=128,warning=true},
        {code="low_contrast",width=80,height=32,overlay=192,warning=true},
        {width=80,height=32,overlay=255},
        {code="duplicate_text",width=80,height=32,duplicate=true,warning=true},
    }) {
        tree:Widget_Tree
        if !testing.expect(t,tree_init(&tree)) {return}
        defer tree_destroy(&tree)
        surface,_:=tree_style(&tree,{fill={20,20,20,255}})
        light,_:=tree_style(&tree,{text={size=14,color={255,255,255,255}}})
        dark,_:=tree_style(&tree,{text={size=14,color={40,40,40,255}}})
        root:=tree_node(&tree,-1,{kind=.Box,style=surface,clip=c.clip,
            layout={width=fixed(200),height=fixed(90),direction=.Stack if c.stack else .Column,gap=-20 if c.pulled else 0}})
        if c.texture {tree.image_count=1;tree.nodes[root].image=1}
        tree_node(&tree,root,{kind=.Button,text="Start",style=light,layout={width=fixed(80),height=fixed(32)}})
        label:=dark if c.dim else light
        if c.overlay!=0 {
            ink:=WHITE if c.overlay==128 else Color{96,96,96,255}
            label,_=tree_style(&tree,{fill={255,255,255,c.overlay},text={size=14,color=ink}})
        }
        tree_node(&tree,root,{kind=.Button if c.overlay!=0 else .Text,
            text="Start" if c.duplicate else "Next",style=label,
            layout={width=fixed(c.width),height=fixed(c.height),z_order=1 if c.layered else 0}})
        tree_node(&tree,root,{kind=.Image,flags={.Collapsed}})
        inst:Tree_Instance
        if !testing.expect(t,tree_instance_init(&inst,&tree,nil)) {return}
        defer tree_instance_destroy(&inst)
        frames,ok:=audit_sweep(&ctx,&tree,&inst,{{400,300}},{"panel","play","label"})
        if !testing.expect(t,ok && len(frames)==1) {return}
        f:=frames[0]
        if !testing.expectf(t,f.checked==3 && len(f.issues)==(0 if c.code=="" else 1),"%v: %v",c,f) {continue}
        if c.code!="" {
            problem:=f.issues[0]
            testing.expectf(t,problem.code==c.code && problem.warning==c.warning &&
                problem.node=="label" && problem.row==2,"%v: %v",c,problem)
        }
    }
}

@(test)
audit_selects_nested_bound_pages_at_each_size :: proc(t:^testing.T) {
    ctx:Context
    if !testing.expect(t,context_init(&ctx,TEST_SMALL)) {return}
    defer context_destroy(&ctx)
    s:Test_Kinds
    serial.schema_init(&s.schema)
    defer serial.schema_destroy(&s.schema)
    s.type,_=serial.schema_add(&s.schema,Test_Bag)
    if !testing.expect(t,tree_init(&s.tree)) {return}
    defer tree_destroy(&s.tree)
    pages:=tree_node(&s.tree,-1,{kind=.Switcher,flags={.Collapsed},bind_value="Test.screen_name"})
    tree_node(&s.tree,pages,{kind=.Image,name="Pilot",layout={width=fixed(40),height=fixed(20)}})
    nested:=tree_node(&s.tree,pages,{kind=.Switcher,name="Crew",bind_value="Test.page"})
    tree_node(&s.tree,nested,{kind=.Image,name="Dive",layout={width=fixed(60),height=fixed(40)}})
    tree_node(&s.tree,nested,{kind=.Image,name="Pause",layout={width=fixed(600),height=fixed(40)}})
    tree_node(&s.tree,pages,{kind=.Image,name="GameOver",layout={width=fixed(80),height=fixed(40)}})
    if !testing.expect(t,tree_instance_init(&s.instance,&s.tree,test_host(&s.host,&s.schema,s.type,&s.values))) {return}
    defer tree_instance_destroy(&s.instance)
    sizes:=[][2]int{{480,360},{1280,720}}
    frames,ok:=audit_sweep(&ctx,&s.tree,&s.instance,sizes)
    if !testing.expectf(t,ok && len(frames)==8,"%v",frames) {return}
    for pages,i in ([][]string{{"Pilot"},{"Crew","Dive"},{"Crew","Pause"},{"GameOver"}}) {
        for size,j in sizes {
            frame:=frames[i*len(sizes)+j]
            testing.expectf(t,slice.equal(frame.pages,pages) && frame.checked==1 &&
                frame.surface.w==f32(size.x) && frame.surface.h==f32(size.y),"%v",frame)
            if i==2 && j==0 {
                testing.expect(t,len(frame.issues)==1 && frame.issues[0].code=="viewport_overflow")
            } else {testing.expectf(t,len(frame.issues)==0,"%v",frame)}
        }
    }
    _,invalid:=audit_sweep(&ctx,&s.tree,&s.instance,{{0,720}})
    testing.expect(t,!invalid)
}

// The sweep opens roots whatever their bind_visible says: two it opened may never show together. With
// the values of a Play, those that do are compared.
@(test)
audit_compares_the_roots_it_opened_only_as_their_values_show_them :: proc(t:^testing.T) {
    ctx:Context
    if !testing.expect(t,context_init(&ctx,TEST_SMALL)) {return}
    defer context_destroy(&ctx)
    for c in ([]struct {visible:[2]string,swept,live:int}{
        {{"Test.page == 0","Test.page == 1"},0,0},
        {{"Test.page == 0","Test.used == 0"},0,1},
        {{"Test.page == 0",""},1,1},
        {{"",""},1,1},
    }) {
        s:Test_Kinds
        serial.schema_init(&s.schema)
        defer serial.schema_destroy(&s.schema)
        s.type,_=serial.schema_add(&s.schema,Test_Bag)
        if !testing.expect(t,tree_init(&s.tree)) {return}
        defer tree_destroy(&s.tree)
        fill,_:=tree_style(&s.tree,{fill={20,20,20,255}})
        for visible in c.visible {
            tree_node(&s.tree,-1,{kind=.Box,style=fill,bind_visible=visible,
                layout={width=fixed(100),height=fixed(48)},float={to=.Surface}})
        }
        host:=test_host(&s.host,&s.schema,s.type,&s.values)
        for live in ([2]bool{true,false}) {
            if !testing.expect(t,tree_instance_init(&s.instance,&s.tree,host)) {return}
            defer tree_instance_destroy(&s.instance)
            issues:[]Audit_Issue
            ok:bool
            if live {
                tree_values_refresh(&s.instance,host,0)
                frame_begin(&ctx,{size={400,300},pointer_absent=true,dt=1})
                tree_build(&ctx,&s.tree,&s.instance,{track=true,passive=true,changed=true})
                frame_end(&ctx)
                frame:Audit_Frame
                frame,ok=audit_frame(&ctx,&s.tree,&s.instance,{0,0,400,300})
                issues=frame.issues
            } else {
                frames:[]Audit_Frame
                if frames,ok=audit_sweep(&ctx,&s.tree,&s.instance,{{400,300}});ok {issues=frames[0].issues}
            }
            testing.expectf(t,ok && len(issues)==(c.live if live else c.swept),"%v, live %v: %v",c.visible,live,issues)
        }
    }
}

@(test)
audit_checks_other_branches_but_never_the_containing_panel :: proc(t:^testing.T) {
    ctx:Context
    if !testing.expect(t,context_init(&ctx,TEST_SMALL)) {return}
    defer context_destroy(&ctx)
    for c in ([]struct{label,layered,ancestor_z:bool}{{},{true,false,false},{false,true,false},{false,false,true}}) {
        tree:Widget_Tree
        if !testing.expect(t,tree_init(&tree)) {return}
        defer tree_destroy(&tree)
        _,_=tree_style(&tree,{text={size=14,color={255,255,255,255}}})
        fill,_:=tree_style(&tree,{fill={20,20,20,255}})
        panel:=Node_Desc{kind=.Box,style=fill,layout={width=fixed(100),height=fixed(48)},
                         float={to=.Surface}}
        first:=tree_node(&tree,-1,{kind=.Box,layout={width=fixed(120),height=fixed(64)}})
        if c.label {
            tree_node(&tree,first,{kind=.Text,text="Label",layout=panel.layout})
        } else {
            tree_node(&tree,first,panel)
        }
        second:=tree_node(&tree,-1,{kind=.Box,layout={width=fixed(120),height=fixed(64),
            z_order=1 if c.ancestor_z else 0}})
        if c.layered {second_layer:=Node_Desc{kind=.Box,layout={width=fixed(120),height=fixed(64)},float={layer=1}}
            tree.nodes[second].float.layer=second_layer.float.layer
        }
        cover:=tree_node(&tree,second,panel)
        tree_node(&tree,cover,{kind=.Text,text="Inside",layout={width=fixed(70),height=fixed(24),
            z_order=1}})
        inst:Tree_Instance
        if !testing.expect(t,tree_instance_init(&inst,&tree,nil)) {return}
        defer tree_instance_destroy(&inst)
        frames,ok:=audit_sweep(&ctx,&tree,&inst,{{400,300}})
        if !testing.expect(t,ok && len(frames)==1) {return}
        issues:=frames[0].issues
        if c.layered || c.ancestor_z {testing.expectf(t,len(issues)==0,"%v: %v",c,issues);continue}
        // Both cover and Inside (despite Inside's local z_order=1) share the same diverging-ancestor plane.
        testing.expectf(t,len(issues)==2 && issues[0].code=="overlap" && issues[1].code=="overlap",
            "%v: %v",c,issues)
    }
}

@(test)
audit_includes_enum_prompts_and_projected_markers :: proc(t:^testing.T) {
    ctx:Context
    if !testing.expect(t,context_init(&ctx,TEST_SMALL)) {return}
    defer context_destroy(&ctx)
    ctx.game.prompts=proc(user:rawptr,action:u64,family:Prompt_Family,out:[]Prompt) -> int {
        if action!=base.name_hash("dash_left") {return 0}
        out[0]={input=.South,family=family}
        return 1
    }
    ctx.game.marker=proc(user:rawptr,target:base.Entity,point:[3]f32,m:Marker) -> (Marker_Point,bool) {
        return {viewport={0,0,400,300},opacity=1},true
    }
    State :: struct {action:enum u8 {Dash_Left},point:[3]f32}
    values:State
    schema:serial.Schema
    serial.schema_init(&schema)
    defer serial.schema_destroy(&schema)
    index,_:=serial.schema_add(&schema,State)
    h:Test_Host
    host:=test_host(&h,&schema,index,&values)
    tree:Widget_Tree
    if !testing.expect(t,tree_init(&tree)) {return}
    defer tree_destroy(&tree)
    layout:=Layout{width=fixed(60),height=fixed(28)}
    tree_node(&tree,-1,{kind=.Prompt,bind_action="Test.action",layout=layout,
        float={to=.Root,anchor=.Center,pivot=.Center}})
    tree_node(&tree,-1,{kind=.WorldMarker,bind_position="Test.point",layout=layout})
    inst:Tree_Instance
    if !testing.expect(t,tree_instance_init(&inst,&tree,host)) {return}
    defer tree_instance_destroy(&inst)
    tree_values_refresh(&inst,host,0)
    frames,ok:=audit_sweep(&ctx,&tree,&inst,{{400,300}})
    if !testing.expect(t,ok && len(frames)==1) {return}
    f:=frames[0]
    testing.expectf(t,f.checked==2 && len(f.issues)==1 && f.issues[0].code=="overlap","%v",f)
}
