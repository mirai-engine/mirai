package ui

import "core:fmt"
import "core:math"
import "core:testing"

@(private="file")
test_graph :: proc(nodes:[]Graph_Node,edges:[]Graph_Edge) -> Graph {
    for &node in nodes {node.size={80,24}}
    return {nodes=nodes,edges=edges}
}

@(private="file")
overlaps :: proc(a,b:Graph_Node) -> bool {
    d:=a.goal-b.goal
    return abs(d.x)<(a.size.x+b.size.x)*0.5 && abs(d.y)<(a.size.y+b.size.y)*0.5
}

@(private="file")
no_two_overlap :: proc(t:^testing.T,g:^Graph,loc:=#caller_location) -> bool {
    for a,i in g.nodes {
        for b,j in g.nodes[i+1:] {
            if !testing.expectf(t,!overlaps(a,b),"nodes %d and %d overlap at %v and %v",i,i+1+j,a.goal,b.goal,loc=loc) {return false}
        }
    }
    return true
}

@(test)
a_chain_goes_left_to_right_in_columns_or_down_in_rows :: proc(t:^testing.T) {
    for vertical in ([2]bool{false,true}) {
        nodes:[3]Graph_Node
        edges:=[]Graph_Edge{{from=0,to=1},{from=1,to=2}}
        g:=test_graph(nodes[:],edges)
        graph_arrange_layers(&g,vertical)
        for node,i in nodes {testing.expectf(t,node.layer==i32(i),"node %d in layer %d",i,node.layer)}
        axis:=1 if vertical else 0
        testing.expect(t,nodes[0].goal[axis]<nodes[1].goal[axis] && nodes[1].goal[axis]<nodes[2].goal[axis])
        // One node a layer: all on one line across.
        testing.expect(t,nodes[0].goal[1-axis]==nodes[1].goal[1-axis] && nodes[1].goal[1-axis]==nodes[2].goal[1-axis])
        testing.expect(t,!edges[0].back && !edges[1].back)
    }
}

@(test)
a_cycle_is_laid_out_with_one_edge_going_back :: proc(t:^testing.T) {
    nodes:[3]Graph_Node
    edges:=[]Graph_Edge{{from=0,to=1},{from=1,to=2},{from=2,to=0}}
    g:=test_graph(nodes[:],edges)
    graph_arrange_layers(&g,false)
    back:=0
    for e in edges {if e.back {back+=1}}
    testing.expect_value(t,back,1)
    testing.expect(t,edges[2].back)
    no_two_overlap(t,&g)
}

@(test)
a_focus_has_what_uses_it_before_it_and_what_it_uses_after_it :: proc(t:^testing.T) {
    // 0 and 1 use the focus 2, which uses 3 and 4; 5 uses 3 and is reached by neither way from 2.
    nodes:[6]Graph_Node
    edges:=[]Graph_Edge{{from=0,to=2},{from=1,to=2},{from=2,to=3},{from=2,to=4},{from=5,to=3}}
    g:=test_graph(nodes[:],edges)
    graph_arrange_layers(&g,false,focus=3)
    f:=nodes[2].goal
    testing.expect(t,f.y==0,"the focus is in the middle across")
    testing.expect(t,nodes[0].goal.x<f.x && nodes[1].goal.x<f.x)
    testing.expect(t,nodes[3].goal.x>f.x && nodes[4].goal.x>f.x)
    testing.expect(t,nodes[5].goal.x<nodes[3].goal.x,"a node beside the ways out of the focus goes before what it uses")
    no_two_overlap(t,&g)
}

@(test)
the_order_of_a_layer_uncrosses_its_edges :: proc(t:^testing.T) {
    // As they come, 0-3 and 1-2 cross; so do 0-5, 1-4 and 2-3 below.
    nodes:[6]Graph_Node
    edges:=[]Graph_Edge{{from=0,to=3},{from=1,to=2},{from=0,to=5},{from=1,to=4}}
    g:=test_graph(nodes[:],edges)
    graph_arrange_layers(&g,false)
    layer:=[6]int{}
    order:=[6]f32{}
    for node,i in nodes {layer[i],order[i]=int(node.layer),f32(node.order)}
    pairs:=[][2]int{{0,3},{1,2},{0,5},{1,4}}
    testing.expect_value(t,graph_crossings(pairs,layer[:],order[:]),0)
    no_two_overlap(t,&g)
}

@(test)
a_node_sits_in_the_middle_of_the_nodes_it_joins :: proc(t:^testing.T) {
    // 0, 1 and 2 call 3: 3 goes across where 1 is, in the middle.
    nodes:[4]Graph_Node
    edges:=[]Graph_Edge{{from=0,to=3},{from=1,to=3},{from=2,to=3}}
    g:=test_graph(nodes[:],edges)
    graph_arrange_layers(&g,true)
    testing.expect(t,abs(nodes[3].goal.x-nodes[1].goal.x)<0.5,"under the middle caller")
    testing.expect(t,nodes[3].layer==1 && nodes[0].layer==0)
}

@(test)
a_node_that_only_points_sits_right_before_what_it_points_at :: proc(t:^testing.T) {
    // 0 -> 1 -> 2 -> 3, and 4 -> 3: 4 goes in the layer of 2, not in the first.
    nodes:[5]Graph_Node
    edges:=[]Graph_Edge{{from=0,to=1},{from=1,to=2},{from=2,to=3},{from=4,to=3}}
    g:=test_graph(nodes[:],edges)
    graph_arrange_layers(&g,false)
    testing.expect_value(t,nodes[4].layer,nodes[2].layer)
}

@(test)
free_settles_with_joined_nodes_near_and_no_boxes_over_each_other :: proc(t:^testing.T) {
    // Two triangles joined by one edge.
    nodes:[6]Graph_Node
    edges:=[]Graph_Edge{{from=0,to=1},{from=1,to=2},{from=2,to=0},{from=3,to=4},{from=4,to=5},{from=5,to=3},{from=2,to=3}}
    g:=test_graph(nodes[:],edges)
    graph_arrange_layers(&g,false)
    for &node in nodes {node.at=node.goal}
    heat:=f32(1)
    steps:=0
    for graph_step_free(&g,&heat) {
        steps+=1
        if steps>2000 {break}
    }
    testing.expectf(t,steps<2000,"it cools down: %d steps",steps)
    no_two_overlap(t,&g)
    distance :: proc(a,b:Graph_Node) -> f32 {d:=a.at-b.at;return math.sqrt(d.x*d.x+d.y*d.y)}
    testing.expect(t,distance(nodes[0],nodes[1])<distance(nodes[0],nodes[4]),"a node is nearer its own triangle than the other")
    // Cold, a step moves nothing.
    before:=nodes
    testing.expect(t,!graph_step_free(&g,&heat))
    testing.expect(t,before==nodes)
}

@(test)
a_pinned_node_and_a_held_one_stay_where_they_are :: proc(t:^testing.T) {
    nodes:[3]Graph_Node
    edges:=[]Graph_Edge{{from=0,to=1},{from=1,to=2}}
    g:=test_graph(nodes[:],edges)
    nodes[0].at,nodes[0].pinned={500,500},true
    nodes[1].at={10,0}
    nodes[2].at={20,0}
    heat:=f32(1)
    for _ in 0..<50 {graph_step_free(&g,&heat,held=3)}
    testing.expect(t,nodes[0].at==[2]f32{500,500} && nodes[2].at==[2]f32{20,0})
    testing.expect(t,nodes[1].at!=[2]f32{10,0})
}

@(private="file")
Test_Graph_Ui :: struct {
    nodes:[3]Graph_Node,
    edges:[2]Graph_Edge,
    graph:Graph,
    view:Graph_View,
    event:Graph_Event,
}

@(private="file")
test_graph_build :: proc(ctx:^Context,user:rawptr) {
    s:=(^Test_Graph_Ui)(user)
    s.event=graph(ctx,id(ctx,"graph"),fixed(600),fixed(400),&s.graph,&s.view)
}

@(private="file")
test_graph_ui :: proc(s:^Test_Graph_Ui,layout:Graph_Layout) {
    s.nodes={{label="first"},{label="second",detail="2 calls"},{label="third"}}
    s.edges={{from=0,to=1},{from=1,to=2}}
    s.graph={nodes=s.nodes[:],edges=s.edges[:]}
    s.view={layout=layout}
}

@(private="file")
node_point :: proc(ctx:^Context,s:^Test_Graph_Ui,i:int) -> [2]f32 {
    rect,_:=widget_rect(ctx,id(ctx,"graph"))
    return graph_to_screen(&s.view,rect,s.nodes[i].at)
}

@(test)
the_pointer_selects_a_node_drags_the_view_and_zooms_around_itself :: proc(t:^testing.T) {
    ctx:Context
    if !testing.expect(t,test_context_init(&ctx,TEST_FONT)) {return}
    defer context_destroy(&ctx)
    s:Test_Graph_Ui
    test_graph_ui(&s,.Horizontal)
    input:=test_input()
    test_frame(&ctx,&input,test_graph_build,&s)
    test_frame(&ctx,&input,test_graph_build,&s)
    testing.expect(t,s.view.arranged && s.view.scale>0)
    testing.expect(t,s.nodes[1].size.y>s.nodes[0].size.y,"a detail is a second line")
    // A click on the second node selects it.
    input.pointer=node_point(&ctx,&s,1)
    test_frame(&ctx,&input,test_graph_build,&s)
    test_press(&input)
    test_frame(&ctx,&input,test_graph_build,&s)
    test_release(&input)
    test_frame(&ctx,&input,test_graph_build,&s)
    testing.expect_value(t,s.event.clicked,2)
    testing.expect_value(t,s.view.selected,2)
    testing.expect(t,s.nodes[0].lit && s.nodes[1].lit && s.nodes[2].lit)
    // A drag in a layered layout moves the view, not the node.
    at:=s.nodes[1].at
    pan:=s.view.pan
    test_press(&input)
    test_frame(&ctx,&input,test_graph_build,&s)
    input.pointer+={40,10}
    test_frame(&ctx,&input,test_graph_build,&s)
    test_release(&input)
    test_frame(&ctx,&input,test_graph_build,&s)
    testing.expect(t,s.event.clicked==0,"a drag is not a click")
    testing.expect(t,s.nodes[1].at==at)
    testing.expect(t,test_near(s.view.pan.x-pan.x,40) && test_near(s.view.pan.y-pan.y,10))
    // The wheel zooms and keeps the point under the pointer.
    rect,_:=widget_rect(&ctx,id(&ctx,"graph"))
    under:=graph_from_screen(&s.view,rect,input.pointer)
    scale:=s.view.scale
    input.wheel={0,2}
    test_frame(&ctx,&input,test_graph_build,&s)
    testing.expect(t,s.view.scale>scale)
    after:=graph_from_screen(&s.view,rect,input.pointer)
    testing.expect(t,test_near(after.x,under.x,0.01) && test_near(after.y,under.y,0.01))
}

@(test)
in_free_a_drag_moves_the_node_and_switching_layouts_moves_the_nodes_there :: proc(t:^testing.T) {
    ctx:Context
    if !testing.expect(t,test_context_init(&ctx,TEST_FONT)) {return}
    defer context_destroy(&ctx)
    s:Test_Graph_Ui
    test_graph_ui(&s,.Free)
    input:=test_input()
    test_frame(&ctx,&input,test_graph_build,&s)
    test_frame(&ctx,&input,test_graph_build,&s)
    s.view.heat=0 // still, so the press finds the node where the pointer went
    input.pointer=node_point(&ctx,&s,0)
    test_frame(&ctx,&input,test_graph_build,&s)
    test_press(&input)
    test_frame(&ctx,&input,test_graph_build,&s)
    input.pointer+={-60,30}
    test_frame(&ctx,&input,test_graph_build,&s)
    rect,_:=widget_rect(&ctx,id(&ctx,"graph"))
    held:=graph_from_screen(&s.view,rect,input.pointer)-s.view.grab
    testing.expect(t,s.view.held==1 && s.nodes[0].at==held,"the node is under the pointer")
    test_release(&input)
    test_frame(&ctx,&input,test_graph_build,&s)
    testing.expect(t,s.view.held==0 && s.event.clicked==0)
    // To Vertical: the nodes go down in rows, a frame at a time.
    s.view.layout=.Vertical
    test_frame(&ctx,&input,test_graph_build,&s)
    testing.expect(t,s.nodes[0].goal.y<s.nodes[1].goal.y && s.nodes[1].goal.y<s.nodes[2].goal.y)
    testing.expect(t,s.nodes[0].at!=s.nodes[0].goal,"it moves there over some frames")
    for _ in 0..<120 {test_frame(&ctx,&input,test_graph_build,&s)}
    testing.expect(t,!s.view.easing && s.nodes[0].at==s.nodes[0].goal)
}

@(private="file")
Test_Graph_Look :: struct {
    nodes:[12]Graph_Node,
    edges:[14]Graph_Edge,
    bends:[32][2]f32,
    graph:Graph,
    view:Graph_View,
}

@(private="file")
test_graph_look_build :: proc(ctx:^Context,user:rawptr) {
    s:=(^Test_Graph_Look)(user)
    graph(ctx,id(ctx,"graph"),fixed(880),fixed(580),&s.graph,&s.view)
}

// A call graph as the profiler has one, drawn in each layout: what it looks
// like is written with -define:UI_DUMP_DIR=<dir> as graph-<layout>.png.
@(test)
a_call_graph_draws_its_nodes_and_edges_in_every_layout :: proc(t:^testing.T) {
    names:=[12]string{"frame","update","render","physics","animation","scripts","collide","solve",
        "skin","cull","draw","present"}
    calls:=[14][2]int{{0,1},{0,2},{1,3},{1,4},{1,5},{3,6},{3,7},{4,8},{2,9},{2,10},{2,11},{5,3},{10,8},{6,7}}
    hot:=Color{214,96,72,255}
    cool:=Color{104,170,128,255}
    for layout in Graph_Layout {
        for focused in ([2]bool{false,true}) {
            if focused && layout==.Free {continue}
            ctx:Context
            if !testing.expect(t,test_context_init(&ctx,TEST_FONT)) {return}
            defer context_destroy(&ctx)
            s:Test_Graph_Look
            for name,i in names {
                s.nodes[i]={label=name,detail="2.41 ms" if i<4 else "0.30 ms",color=hot if i<4 else cool}
            }
            for c,i in calls {s.edges[i]={from=c[0],to=c[1],label="1 call",dotted=i>=12}}
            s.graph={s.nodes[:],s.edges[:],s.bends[:]}
            s.view={layout=layout,focus=2 if focused else 0}
            input:=test_input(900,600)
            frames:=300 if layout==.Free else 2
            frame:Frame
            for _ in 0..<frames {frame=test_frame(&ctx,&input,test_graph_look_build,&s)}
            if layout==.Free {testing.expectf(t,s.view.heat==0,"Free cools down in %d frames",frames)}
            image:=test_raster(&ctx,frame,900,600,1,{0,0,0,255})
            defer test_image_destroy(&image)
            rect,_:=widget_rect(&ctx,id(&ctx,"graph"))
            testing.expectf(t,test_count_color(&image,rect,hot,8)>4*8,"%v: the bands of the hot nodes show",layout)
            testing.expectf(t,test_count_color(&image,rect,cool,8)>8*8,"%v: the bands of the cool nodes show",layout)
            name:=[Graph_Layout]string{.Horizontal="horizontal",.Vertical="vertical",.Free="free"}
            test_image_dump(&image,fmt.tprintf("graph-%s%s",name[layout],"-focus" if focused else ""))
        }
    }
}

@(test)
an_edge_across_layers_bends_through_each_layer_beside_what_is_there :: proc(t:^testing.T) {
    // 0 -> 1 -> 2 and 0 -> 2: the long edge passes layer 1 beside node 1.
    nodes:[3]Graph_Node
    edges:=[]Graph_Edge{{from=0,to=1},{from=1,to=2},{from=0,to=2}}
    bends:[4][2]f32
    g:=test_graph(nodes[:],edges)
    g.bends=bends[:]
    graph_arrange_layers(&g,true)
    testing.expect(t,edges[2].bend_count==1 && edges[0].bend_count==0)
    bend:=bends[edges[2].bend_first]
    testing.expect(t,bend.y==nodes[1].goal.y,"in the row of the layer it crosses")
    testing.expect(t,abs(bend.x-nodes[1].goal.x)>=nodes[1].size.x*0.5+GRAPH_NODE_GAP,"beside its node")
    // Without room, the edge has no bends and the rest still lays out.
    g.bends=nil
    graph_arrange_layers(&g,true)
    testing.expect(t,edges[2].bend_count==0)
}

@(test)
an_edge_reaches_its_target_even_when_the_bends_exhaust_the_point_buffer :: proc(t:^testing.T) {
    r:=Rect{0,0,800,600}
    nodes:=[2]Graph_Node{{size={80,24}},{size={80,24},at={0,6000},goal={0,6000}}}
    bends:[128][2]f32
    for &bend,i in bends {bend={40,f32(i+1)*40}}
    g:=Graph{nodes=nodes[:],bends=bends[:]}
    points:[GRAPH_EDGE_POINTS][2]f32
    v:=Graph_View{layout=.Vertical,scale=1}
    for n in ([5]i32{0,31,32,62,128}) {
        e:=Graph_Edge{from=0,to=1,bend_count=n}
        count:=graph_edge_points(&g,&v,r,e,&points)
        testing.expect_value(t,points[count-1],graph_to_screen(&v,r,{0,5988}))
    }
    v.layout=.Free
    count:=graph_edge_points(&g,&v,r,{from=0,to=1},&points)
    testing.expect_value(t,count,3)
    testing.expect_value(t,points[1],graph_to_screen(&v,r,{0,3000}))
}

@(private="file")
Test_Graph_Scroll :: struct {
    using graph_ui:Test_Graph_Ui,
    offset:[2]f32,
}

@(private="file")
test_graph_scroll_build :: proc(ctx:^Context,user:rawptr) {
    s:=(^Test_Graph_Scroll)(user)
    // In a panel, which takes the pointer: the wheel goes to what is under it.
    if panel(ctx,id(ctx,"panel"),{width=fixed(420),height=FIT,offset={0,0}}) {
        if scroll_area(ctx,id(ctx,"area"),&s.offset,{width=fixed(420),height=fixed(300)}) {
            s.event=graph(ctx,id(ctx,"graph"),fixed(400),fixed(200),&s.graph,&s.view)
            for _ in 0..<30 {label(ctx,"A row under the graph")}
        }
    }
}

@(test)
the_wheel_over_a_graph_in_a_scroll_area_zooms_it_and_leaves_the_area_still :: proc(t:^testing.T) {
    ctx:Context
    if !testing.expect(t,test_context_init(&ctx,TEST_FONT)) {return}
    defer context_destroy(&ctx)
    s:Test_Graph_Scroll
    test_graph_ui(&s.graph_ui,.Horizontal)
    input:=test_input()
    test_frame(&ctx,&input,test_graph_scroll_build,&s)
    test_frame(&ctx,&input,test_graph_scroll_build,&s)
    rect:=test_rect(t,&ctx,id(&ctx,"graph"))
    input.pointer=rect_center(rect)
    test_frame(&ctx,&input,test_graph_scroll_build,&s)
    scale:=s.view.scale
    input.wheel={0,-2}
    test_frame(&ctx,&input,test_graph_scroll_build,&s)
    testing.expect(t,s.view.scale<scale,"the graph zooms out")
    testing.expect(t,s.offset=={},"the area stays")
    // Below the graph the wheel scrolls the area.
    input.pointer={rect.x+10,rect.y+rect.h+40}
    test_frame(&ctx,&input,test_graph_scroll_build,&s)
    scale=s.view.scale
    input.wheel={0,-2}
    test_frame(&ctx,&input,test_graph_scroll_build,&s)
    test_frame(&ctx,&input,test_graph_scroll_build,&s)
    testing.expectf(t,s.offset.y!=0,"the area scrolls: %v",s.offset)
    testing.expect(t,s.view.scale==scale)
}

@(test)
a_graph_too_big_to_read_whole_first_shows_where_its_layers_start :: proc(t:^testing.T) {
    // One node calling forty, and ten more nodes alone: the forty cannot be read whole,
    // and the root, not the middle of the first layer, shows.
    for layout in ([2]Graph_Layout{.Vertical,.Horizontal}) {
        nodes:[51]Graph_Node
        edges:[40]Graph_Edge
        for i in 0..<40 {edges[i]={from=0,to=i+1}}
        g:=test_graph(nodes[:],edges[:])
        graph_arrange_layers(&g,layout==.Vertical)
        v:=Graph_View{layout=layout}
        rect:=Rect{0,0,600,400}
        graph_view_fit(&g,&v,rect,true)
        testing.expect_value(t,v.scale,GRAPH_READABLE)
        root:=graph_to_screen(&v,rect,nodes[0].goal)
        testing.expectf(t,rect_contains(rect,root),"%v: the node the layers start at shows, at %v",layout,root)
        // All of it, and the layer after it, along: the graph is short that way.
        first:=graph_to_screen(&v,rect,nodes[0].goal-nodes[0].size*0.5)
        next:=graph_to_screen(&v,rect,nodes[20].goal+nodes[20].size*0.5)
        testing.expect(t,rect_contains(rect,first) && (next.y<=400 if layout==.Vertical else next.x<=600))
        // Fit shows all of it.
        graph_view_fit(&g,&v,rect,false)
        testing.expect(t,v.scale<GRAPH_READABLE)
    }
}

@(test)
a_graph_too_long_to_read_whole_starts_at_its_first_layer :: proc(t:^testing.T) {
    // A chain of thirty: down a column of 400 its start shows at the top.
    nodes:[30]Graph_Node
    edges:[29]Graph_Edge
    for i in 0..<29 {edges[i]={from=i,to=i+1}}
    g:=test_graph(nodes[:],edges[:])
    graph_arrange_layers(&g,true)
    v:=Graph_View{layout=.Vertical}
    rect:=Rect{0,0,600,400}
    graph_view_fit(&g,&v,rect,true)
    top:=graph_to_screen(&v,rect,nodes[0].goal-nodes[0].size*0.5)
    testing.expectf(t,top.y>=0 && top.y<=24,"the first node at the top: %v",top)
}

@(test)
fit_shows_the_whole_graph_however_small :: proc(t:^testing.T) {
    ctx:Context
    if !testing.expect(t,test_context_init(&ctx,TEST_FONT)) {return}
    defer context_destroy(&ctx)
    Wide :: struct {nodes:[41]Graph_Node,edges:[40]Graph_Edge,graph:Graph,view:Graph_View}
    s:Wide
    for i in 0..<40 {s.edges[i]={from=0,to=i+1}}
    for &node in s.nodes {node.label="a zone"}
    s.graph={nodes=s.nodes[:],edges=s.edges[:]}
    s.view={layout=.Vertical}
    build :: proc(ctx:^Context,user:rawptr) {
        s:=(^Wide)(user)
        graph(ctx,id(ctx,"graph"),fixed(400),fixed(300),&s.graph,&s.view)
    }
    input:=test_input()
    test_frame(&ctx,&input,build,&s)
    test_frame(&ctx,&input,build,&s)
    testing.expect_value(t,s.view.scale,GRAPH_READABLE)
    graph_fit(&s.view)
    test_frame(&ctx,&input,build,&s)
    rect:=test_rect(t,&ctx,id(&ctx,"graph"))
    bounds,_:=graph_bounds(&s.graph,true)
    low:=graph_to_screen(&s.view,rect,{bounds.x,bounds.y})
    high:=graph_to_screen(&s.view,rect,{bounds.x+bounds.w,bounds.y+bounds.h})
    testing.expectf(t,rect_contains(rect,low) && rect_contains(rect,high),"all of it in %v: %v to %v",rect,low,high)
}

@(test)
a_retained_graph_redraws_until_free_cools_then_replays_its_vertices :: proc(t:^testing.T) {
    ctx:Context
    testing.expect(t,test_context_init(&ctx,TEST_FONT))
    defer context_destroy(&ctx)
    nodes:=[2]Graph_Node{{label="one"},{label="two"}}
    edges:=[1]Graph_Edge{{from=0,to=1}}
    g:=Graph{nodes=nodes[:],edges=edges[:]}
    v:=Graph_View{layout=.Free}
    input:=test_input()
    input.pointer_absent=true
    builds:=0
    count:=0
    for i in 0..<250 {
        frame_begin(&ctx,input)
        if retained(&ctx,id(&ctx,"cache"),1) {
            builds+=1
            if box(&ctx,{width=fixed(400),height=fixed(300),float={to=.Surface,layer=3}}) {
                graph(&ctx,id(&ctx,"graph"),GROW,GROW,&g,&v)
            }
        }
        frame:=frame_end(&ctx)
        if builds<=i {
            testing.expect(t,v.heat==0 && builds>2 && count>0 && len(frame.vertices)==count)
            return
        }
        count=len(frame.vertices)
    }
    testing.expect(t,false,"the stationary graph should replay")
}
