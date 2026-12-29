package ui

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

@(test)
what_a_style_extends_is_its_own_until_it_sets_it_itself :: proc(t:^testing.T) {
    styles:=[]Node_Style{{},{fill={1,2,3,255},radius={4,4,4,4}},{fill={9,9,9,255},stroke={7,7,7,255}}}
    infos:=make([]Tree_Style_Info,3,context.temp_allocator)
    tree_text_set(infos[1].name[:],"base")
    infos[1].layout.width,infos[1].layout.gap=GROW,6
    infos[1].sets={.Width,.Gap}
    tree_text_set(infos[2].name[:],"button")
    tree_text_set(infos[2].extends[:],"base")
    infos[2].layout.height=fixed(40)
    infos[2].sets={.Fill,.Stroke,.Height}
    variants:=make([dynamic]Tree_Style_Variant,context.temp_allocator)
    append(&variants,Tree_Style_Variant{style=1,states={.Hovered},own={.Fill,.Move_Y},patch={fields={.Fill,.Move},values={fill={200,0,0,255},move={0,-3}}}})
    append(&variants,Tree_Style_Variant{style=2,states={.Focused},extends={.Hovered},own={.Stroke},patch={fields={.Stroke},values={stroke={0,255,0,255}}}})
    append(&variants,Tree_Style_Variant{style=2,states={.Hovered},own={.Mark},patch={fields={.Mark},values={mark={1,1,1,255}}}})
    tree_settle(styles,infos,&variants,nil,nil)
    // What it extends reaches it where it does not say otherwise; what it sets stays.
    testing.expect_value(t,styles[2].radius,[4]f32{4,4,4,4})
    testing.expect_value(t,styles[2].fill,Color{9,9,9,255})
    testing.expect_value(t,infos[2].layout.width,GROW)
    testing.expect_value(t,infos[2].layout.gap,f32(6))
    testing.expect_value(t,infos[2].layout.height,fixed(40))
    testing.expect(t,.Width in infos[2].layout_keys && .Height in infos[2].layout_keys && .Gap in infos[2].layout_keys)
    rule :: proc(list:[dynamic]Tree_Style_Variant,style:u16,states:Style_States) -> ^Tree_Style_Variant {
        for &v in list {if v.style==style && v.states==states {return &v}}
        return nil
    }
    hover:=rule(variants,2,{.Hovered})
    testing.expect(t,hover!=nil && hover.patch.values.fill==Color{200,0,0,255} && hover.patch.values.mark==Color{1,1,1,255},"a rule of a style that extends takes what its parent's rule of that state sets, and what it sets stays")
    testing.expect_value(t,hover.patch.fields,Style_Fields{.Fill,.Mark,.Move})
    focus:=rule(variants,2,{.Focused})
    testing.expect(t,focus.patch.values.fill==Color{200,0,0,255} && focus.patch.values.stroke==Color{0,255,0,255} && focus.patch.values.move.y==-3,"a state that extends a state starts from it")
    // A change of the parent reaches what the child does not set, the next time it settles.
    styles[1].radius={9,9,9,9}
    tree_settle(styles,infos,&variants,nil,nil)
    testing.expect_value(t,styles[2].radius,[4]f32{9,9,9,9})
}

@(test)
tokens_give_their_values_to_styles_and_rules_that_name_them :: proc(t:^testing.T) {
    styles:=[]Node_Style{{},{fill={1,1,1,255},radius={0,0,0,0}}}
    infos:=make([]Tree_Style_Info,2,context.temp_allocator)
    tree_text_set(infos[1].name[:],"card")
    infos[1].sets={.Gap}
    variants:=make([dynamic]Tree_Style_Variant,context.temp_allocator)
    append(&variants,Tree_Style_Variant{style=1,states={.Hovered},own={.Fill},patch={fields={.Fill}}})
    tokens:=[]Tree_Token{{color={10,20,30,255}},{numeric=true,number=8}}
    tree_text_set(tokens[0].name[:],"ink")
    tree_text_set(tokens[1].name[:],"round")
    uses:=[]Tree_Token_Use{{style=1,key=.Fill},{style=1,key=.Radius},{style=1,key=.Gap},{style=1,states={.Hovered},key=.Fill}}
    for &use,i in uses {
        name:="ink" if use.key==.Fill else "round"
        tree_text_set(use.token[:],name)
        _=i
    }
    tree_settle(styles,infos,&variants,tokens,uses)
    testing.expect_value(t,styles[1].fill,Color{10,20,30,255})
    testing.expect_value(t,styles[1].radius,[4]f32{8,8,8,8})
    testing.expect_value(t,infos[1].layout.gap,f32(8))
    testing.expect_value(t,variants[0].patch.values.fill,Color{10,20,30,255})
    tokens[0].color={40,50,60,255}
    tree_settle(styles,infos,&variants,tokens,uses)
    testing.expect_value(t,styles[1].fill,Color{40,50,60,255})
}

@(test)
a_node_takes_what_its_style_gives_now_of_its_layout_but_what_it_has_as_its_own :: proc(t:^testing.T) {
    infos:=make([]Tree_Style_Info,2,context.temp_allocator)
    infos[1].layout={width=GROW,height=fixed(60),gap=10}
    infos[1].layout_keys={.Width,.Height,.Gap}
    infos[1].blur=4
    // Its padding is what an older version of its style gave: the style gives none now.
    node:=Tree_Node{kind=.Box,style=1,layout={width=fixed(200),padding={1,2,3,4},direction=.Column},layout_own={.Width,.Direction}}
    nodes:=[]Tree_Node{node}
    tree_nodes_take_styles(nodes,infos)
    testing.expect_value(t,nodes[0].layout.width,fixed(200))
    testing.expect_value(t,nodes[0].layout.direction,Direction.Column)
    testing.expect_value(t,nodes[0].layout.height,fixed(60))
    testing.expect_value(t,nodes[0].layout.padding,[4]f32{})
    testing.expect_value(t,nodes[0].layout.gap,f32(10))
    testing.expect(t,nodes[0].layer.enabled && nodes[0].layer.backdrop_blur==4,"a style with a blur gives its node the layer that draws it")
}

@(test)
the_first_control_of_each_page_takes_the_focus_unless_a_node_of_it_asks :: proc(t:^testing.T) {
    node :: proc(kind:Node_Kind,parent:i32,flags:Node_Flags={}) -> Node {return {kind=kind,parent=parent,flags=flags}}
    nodes:=[]Node{
        node(.Box,-1),                      // 0
        node(.Button,0),                    // 1: first of the tree
        node(.Switcher,0),                  // 2
        node(.Box,2),                       // 3: a page
        node(.Text,3),                      // 4
        node(.Selector,3),                  // 5: first of the page
        node(.Button,3),                    // 6
        node(.Box,2),                       // 7: a page that asks
        node(.Button,7),                    // 8
        node(.Button,7,{.Focus_First}),     // 9
        node(.Box,2),                       // 10: only something passed over
        node(.Button,10,{.Skip}),           // 11
    }
    tree_pages_focus(nodes)
    testing.expect(t,.Focus_First in nodes[1].flags,"the tree's own first control")
    testing.expect(t,.Focus_First in nodes[5].flags,"the first control of a page, past what is not one")
    testing.expect(t,.Focus_First not_in nodes[6].flags && .Focus_First not_in nodes[8].flags,"only one takes it, and not where a node asks")
    testing.expect(t,.Focus_First in nodes[9].flags,"the node that asks keeps it")
    testing.expect(t,.Focus_First not_in nodes[11].flags,"nothing passed over takes it")
}

@(test)
every_key_of_a_style_reaches_a_value_of_its_own :: proc(t:^testing.T) {
    keys:=STYLE_KEYS
    for key in Style_Key {
        k:=keys[key]
        testing.expectf(t,k.name!="" && k.size>0,"%v has a name and a size",key)
        testing.expectf(t,(k.place==.Layout)==(key in LAYOUT_KEYS),"%v is of a layout when LAYOUT_KEYS has it",key)
        testing.expectf(t,(k.kind==.Enum)==(k.type!=nil) && (k.kind!=.Enum || k.size==1),"%v names its enum, of one byte",key)
        limit:=size_of(Node_Style)
        switch k.place {
        case .Style:
        case .Layout: limit=size_of(Layout)
        case .Info:   limit=size_of(Tree_Style_Info)
        }
        testing.expectf(t,int(k.offset)+int(k.size)<=limit,"%v is inside its struct",key)
        for other in Style_Key {
            o:=keys[other]
            if other==key {continue}
            testing.expectf(t,o.group!=k.group || o.name!=k.name,"%v and %v go by one name",key,other)
            if o.place==k.place {testing.expectf(t,k.offset+k.size<=o.offset || o.offset+o.size<=k.offset,"%v and %v share bytes",key,other)}
        }
        if k.place!=.Style {
            testing.expectf(t,!k.rule && style_key_value(&Node_Style{},key)==nil,"%v is not of the look of a style",key)
            continue
        }
        // A value set by its key alone is what differs, and what a copy takes.
        a,b:Node_Style
        for &byte in style_key_value(&a,key) {byte=1}
        for other in Style_Key {testing.expectf(t,style_key_differs(&a,&b,other)==(other==key),"%v set: %v",key,other)}
        style_key_copy(&b,&a,key)
        testing.expectf(t,a==b,"%v copies",key)
        if k.rule {testing.expectf(t,key in style_fields_keys(style_keys_fields({key})),"%v goes in the patch of a rule and comes back",key)}
    }
    l,d:Layout
    for key in LAYOUT_KEYS {
        for &byte in layout_key_value(&l,key) {byte=1}
        layout_key_copy(&d,&l,key)
    }
    testing.expect(t,l.width==d.width && l.padding==d.padding && l.aspect==d.aspect && l.self_y==d.self_y && l.tracks==0,"the keys of a layout copy theirs and nothing else")
}

@(test)
a_failed_ui_source_read_returns_a_reason_and_no_partial_tables :: proc(t:^testing.T) {
    start :: `{"version":1,"id":"00000000000000010000000000000001",`
    cases:=[?]struct{raw,want:string}{
        {"\xff","UTF-8"},
        {start+`"nodes":[],"nodes":[]}`,"duplicate key 'nodes'"},
        {start+`"nodes":[{"kind":"Progress","segments":256}]}`,"segments"},
        {start+`"nodes":[{"kind":"Box","segments":3}]}`,"segments"},
        {start+`"styles":{"bar":{"segments":1.5}}}`,"segments"},
        {start+`"styles":{"card":{"chamfer":[1,2,-3,4]}}}`,"chamfer"},
        {start+`"styles":{"a":{"program_values":[1,2,3,4,5]}}}`,"program_values"},
        {start+`"styles":{"a":{"program_values":[1,2,3,1e99]}}}`,"program_values"},
        {start+`"styles":{"a":{"program_values":["bad"]}}}`,"program_values"},
        {start+`"styles":{"a":{"program":"Ui_Hologram\u0000extra"}}}`,"program"},
        {start+`"styles":{"a":{"program":"0123456789012345678901234567890123456789012345678901234567890123"}}}`,"program"},
        {start+`"nodes":[{"kind":"Box","children":[{"kind":"Missing"}]}]}`,"nodes[0].children[0]"},
        {start+`"nodes":[{"kind":"Box","name":"n"},{"kind":"Text","name":"n"}]}`,"nodes[1].name"},
        {start+`"use":["library.ui"]}`,"use[0]"},
        {start+`"nodes":[]}`,READING_MEMORY},
    }
    for c in cases {
        reading:=Reading{raw=c.raw}
        if c.want==READING_MEMORY {reading.allocator=mem_nil_allocator()}
        data,imports,ok:=tree_source_read(&reading)
        testing.expect(t,!ok && reading.failed && len(data.styles)==0 && len(data.nodes)==0 && imports==nil)
        testing.expect_value(t,reading.internal,c.want==READING_MEMORY)
        testing.expectf(t,strings.contains(reading.problem,c.want),"%s: %s",c.want,reading.problem)
    }
}

@(test)
responsive_styles_and_nodes_apply_per_surface_and_container :: proc(t:^testing.T) {
    reading:=Reading{raw=`{"version":1,"id":"00000000000000010000000000000001",
        "styles":{"base":{"width":300,"height":100,"justify":"space_between","z_order":-3,
          "responsive":[{"max_width":900,"direction":"column","gap":8,"padding":12,"fill":"#ff0000"},
                        {"min_aspect":2,"gap":20,"justify":"center","fill":"#0000ff"}]},
          "derived":{"extends":"base"}},
        "nodes":[{"kind":"Box","name":"panel","style":"derived","responsive":[
            {"min_height":600,"max_height":900,"max_aspect":1.4,"gap":10,"z_order":5}],
          "children":[{"kind":"Box","name":"child","height":10,"width":20,"responsive":[
            {"scope":"container","min_width":300,"max_width":300,"min_height":100,
             "max_height":100,"min_aspect":3,"max_aspect":3,"width":60,"fill":"#00ff00"}]}]}]}`}
    data,_,ok:=tree_source_read(&reading)
    if !testing.expectf(t,ok,"%s",reading.problem) {return}
    tree:Widget_Tree
    if !testing.expect(t,tree_load(&tree,data,{})) {return}
    defer tree_destroy(&tree)
    instance:Tree_Instance
    if !testing.expect(t,tree_instance_init(&instance,&tree,nil)) {return}
    defer tree_instance_destroy(&instance)
    ctx:Context
    testing.expect(t,test_context_init(&ctx,TEST_SMALL))
    defer context_destroy(&ctx)
    input:=test_input()
    for c in ([?]struct{size:[2]f32,direction:Direction,justify:Justify,gap,pad:f32,z:i16,color:Color}{
        {{1920,1080},.Row,.Space_Between,0,0,-3,{}},
        {{2520,1080},.Row,.Center,20,0,-3,{0,0,255,255}},
        {{800,600},.Column,.Space_Between,10,12,5,{255,0,0,255}},
        {{900,540},.Column,.Space_Between,8,12,-3,{255,0,0,255}},
        {{480,1080},.Column,.Space_Between,8,12,-3,{255,0,0,255}},
        {{1920,1080},.Row,.Space_Between,0,0,-3,{}},
    }) {
        frame_begin(&ctx,input)
        tree_build(&ctx,&tree,&instance,{area=id(&ctx,"player"),area_rect={0,0,c.size.x,c.size.y}})
        frame_end(&ctx)
        panel:=&ctx.layout.nodes[layout_index(&ctx.layout,tree_element_id(&ctx,"panel"))]
        testing.expect_value(t,panel.layout.direction,c.direction)
        testing.expect_value(t,panel.layout.justify,c.justify)
        testing.expect_value(t,panel.layout.gap,c.gap)
        testing.expect_value(t,panel.layout.padding,padding_all(c.pad))
        testing.expect_value(t,panel.layout.z_order,c.z)
        fill:=cast(^Paint)panel.custom
        testing.expect_value(t,fill.fill if fill!=nil else Color{},c.color)
        child:=&ctx.layout.nodes[layout_index(&ctx.layout,tree_element_id(&ctx,"child"))]
        testing.expect_value(t,child.box.w,f32(60))
        testing.expect(t,child.custom!=nil && (^Paint)(child.custom).fill==Color{0,255,0,255})
    }
}

@(test)
grid_source_sizes_both_axes_and_rejects_conflicting_or_invalid_input :: proc(t:^testing.T) {
    start :: `{"version":1,"id":"00000000000000010000000000000001","nodes":[{"kind":"Box",`
    for body in ([?]string{`"z_order":-32769`,`"z_order":32768`,`"tracks":[]`,`"auto_fit_min":0`,
        `"tracks":[10],"auto_fit_min":12`,`"tracks":[{"minmax":[100,50]}]`,`"justify":"around"`,
        `"responsive":[{"scope":"bad","max_width":1,"gap":1}]`,`"responsive":[{"min_width":3,"max_width":2,"gap":1}]`,
        `"responsive":[{"max_width":1}]`,`"responsive":[{"max_height":-1,"gap":0}]`}) {
        reading:=Reading{raw=fmt.tprintf("%s%s}]}",start,body)}
        _,_,ok:=tree_source_read(&reading)
        testing.expectf(t,!ok && reading.failed,"%s",body)
    }
    reading:=Reading{raw=start+`"name":"grid","width":400,"gap":4,
        "tracks":[20,{"minmax":[50,100]},"grow",10,10,10,10,10,10,10,10,10,10],
        "row_tracks":[20,40],"children":[
        {"kind":"Box","name":"label","width":"grow","height":"grow","row_span":2},
        {"kind":"Box","name":"cell","width":"grow","height":"grow"},
        {"kind":"Box","name":"wide","width":"grow","height":"grow","col_span":11},
        {"kind":"Box","name":"next","width":"grow","height":"grow"}]}]}`}
    data,_,ok:=tree_source_read(&reading)
    if !testing.expectf(t,ok,"%s",reading.problem) {return}
    tree:Widget_Tree
    if !testing.expect(t,tree_load(&tree,data,{})) {return}
    defer tree_destroy(&tree)
    instance:Tree_Instance
    if !testing.expect(t,tree_instance_init(&instance,&tree,nil)) {return}
    defer tree_instance_destroy(&instance)
    ctx:Context
    testing.expect(t,test_context_init(&ctx,TEST_SMALL))
    defer context_destroy(&ctx)
    frame_begin(&ctx,test_input())
    tree_build(&ctx,&tree,&instance,{track=true})
    frame_end(&ctx)
    for c in ([?]struct{name:string,rect:Rect}{
        {"label",{0,0,20,64}},{"cell",{24,0,100,20}},{"wide",{128,0,272,20}},{"next",{24,24,100,40}},
    }) {testing.expect_value(t,test_rect(t,&ctx,tree_element_id(&ctx,c.name)),c.rect)}
}

@(test)
linked_grid_queries_its_measured_container_after_each_resize_without_allocating :: proc(t:^testing.T) {
    reading:=Reading{raw=`{"version":1,"id":"00000000000000010000000000000001",
        "styles":{"grid":{"auto_fit_min":80},"item":{"width":20,"height":10,
          "responsive":[{"scope":"container","max_width":400,"width":60}]}},
        "nodes":[{"kind":"Box","style":"grid","width":"50%","height":100,"tracks":[100,"grow"],
          "children":[{"kind":"Box","name":"item","style":"item",
            "responsive":[{"scope":"container","min_width":450,"height":30}]},
            {"kind":"Box","name":"other","width":"grow","height":10,"z_order":-5}]}]}`}
    widget,_,ok:=tree_source_read(&reading)
    if !testing.expect(t,ok,reading.problem) {return}
    names:=make([dynamic]u8,context.temp_allocator)
    component:=tree_component_record("grid",0,0)
    component.widget={1,1}
    node:=tree_node_record(&names,-1,{kind=.Component,name="panel",component=1})
    linked,valid:=tree_link({text=names[:],nodes=[]Tree_Node{node},components=[]Tree_Component{component},
        grid_sizes=[]Size{fixed(5)},grid_tracks=[]Grid_Tracks{{0,1}},
        responsive=[]Responsive_Rule{{keys={.Gap},high={800,600,2}}}},[]Tree_Data{widget})
    if !testing.expect(t,valid) {return}
    tree:Widget_Tree
    if !testing.expect(t,tree_load(&tree,linked,{})) {return}
    defer tree_destroy(&tree)
    instance:Tree_Instance
    if !testing.expect(t,tree_instance_init(&instance,&tree,nil)) {return}
    defer tree_instance_destroy(&instance)
    ctx:Context
    if !testing.expect(t,test_context_init(&ctx,TEST_SMALL)) {return}
    defer context_destroy(&ctx)
    for c in ([?]struct{width,w,h:f32}{{800,60,10},{1000,20,30},{600,60,10}}) {
        for pass in 0..<2 {
            frame_begin(&ctx,test_input(c.width,600))
            grid_tracks_add(&ctx,[]Size{fixed(7)})
            tree_build(&ctx,&tree,&instance,{})
            frame_end(&ctx)
            testing.expect_value(t,frame_idle(&ctx,0),pass==1)
        }
        item,_:=layout_find(&ctx.layout,tree_element_id(&ctx,"panel/item"))
        other,_:=layout_find(&ctx.layout,tree_element_id(&ctx,"panel/other"))
        testing.expect_value(t,item,Rect{0,0,c.w,c.h})
        testing.expect_value(t,other,Rect{100,0,c.width/2-100,10})
    }
    input:=test_input(600,600)
    tracking:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracking,context.allocator)
    defer mem.tracking_allocator_destroy(&tracking)
    {
        context.allocator=mem.tracking_allocator(&tracking)
        context.temp_allocator=context.allocator
        for _ in 0..<32 {
            frame_begin(&ctx,input)
            tree_build(&ctx,&tree,&instance,{})
            frame_end(&ctx)
        }
    }
    testing.expect_value(t,tracking.total_allocation_count,i64(0))
}

@(test)
source_styles_resolve_builtin_fonts_and_segment_overrides :: proc(t:^testing.T) {
    reading:=Reading{raw=`{"version":1,"id":"00000000000000010000000000000001",
        "tokens":{"cut":3},"styles":{"meter":{"segments":8,"chamfer":"cut","fill":"#ffffff"}},
        "nodes":[{"kind":"Text","look":{"font":"regular"}},
                 {"kind":"Text","look":{"font":"medium"}},
                 {"kind":"Text","look":{"font":"semibold"}},
                 {"kind":"Text","look":{"font":"mono"}},
                 {"kind":"Progress","style":"meter"},
                 {"kind":"Progress","style":"meter","segments":4},
                 {"kind":"Progress","style":"meter","segments":0}]}`}
    data,_,ok:=tree_source_read(&reading)
    if !testing.expectf(t,ok,"%s",reading.problem) {return}
    testing.expect_value(t,len(data.fonts),0)
    for font,i in ([4]u8{FONT_REGULAR,FONT_MEDIUM,FONT_SEMIBOLD,FONT_MONO}) {
        testing.expect_value(t,data.styles[data.nodes[i].style].text.font,font)
    }
    tree:Widget_Tree
    if !testing.expect(t,tree_load(&tree,data,{})) {return}
    defer tree_destroy(&tree)
    instance:Tree_Instance
    if !testing.expect(t,tree_instance_init(&instance,&tree,nil)) {return}
    defer tree_instance_destroy(&instance)
    ctx:Context
    if !testing.expect(t,test_context_init(&ctx,TEST_SMALL)) {return}
    defer context_destroy(&ctx)
    frame_begin(&ctx,test_input())
    tree_build(&ctx,&tree,&instance,{})
    frame_end(&ctx)
    expected:=[3]u8{8,4,1}
    bars:=0
    for &paint in ctx.paints[:ctx.paint_count] {
        if paint.kind!=.Progress {continue}
        testing.expect(t,bars<len(expected) && paint.segments==expected[bars])
        testing.expect_value(t,paint.corners,[4]f32{-3,-3,-3,-3})
        bars+=1
    }
    testing.expect_value(t,bars,len(expected))
}
