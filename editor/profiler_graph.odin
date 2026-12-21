package editor

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:slice"
import "mirai:editor/kit"
import "mirai:platform"
import "mirai:std/base"
import "mirai:ui"

// The Call graph of the CPU tab of a capture: the call graph its DOT export
// writes (profile_zone_graph, profile_function_graph) drawn in the panel with
// ui.graph, so that reading it needs no Graphviz. Of its zones, or of the
// functions of its samples around the function open in Functions (or the one
// most on top), which the layers count from: its callers before it, what it
// calls after it. Its nodes and edges take a hue from green to red by their
// heat, as the DOT does; a double click on a zone narrows Functions to it, on
// a function centers the graph on that one.

PROFILER_GRAPH_NODES :: 64    // the hottest kept; the rest are counted
PROFILER_GRAPH_EDGES :: 192   // the heaviest between the nodes kept
PROFILER_GRAPH_BENDS :: 512   // points where edges cross layers
PROFILER_GRAPH_HEIGHT :: f32(400)
PROFILER_GRAPH_DETAIL :: 48   // bytes of the second line of a node
PROFILER_GRAPH_LABEL :: 32    // of the label of an edge

Profiler_Graph_Source :: enum u8 {Zones,Functions}

Profiler_Graph :: struct {
    owner:runtime.Allocator,
    source:Profiler_Graph_Source,
    function:[PROFILER_FUNCTION_NAME]u8, // Functions: the one the graph is around; empty: the one open, or the first
    function_length:int,
    read_capture:int,  // what nodes were read for; 0: not read
    read_source:Profiler_Graph_Source,
    read_key:u64,
    names:[PROFILER_GRAPH_NODES][PROFILER_FUNCTION_NAME]u8,
    details:[PROFILER_GRAPH_NODES][PROFILER_GRAPH_DETAIL]u8,
    labels:[PROFILER_GRAPH_EDGES][PROFILER_GRAPH_LABEL]u8,
    // Their strings point into names, details and labels, stable until the next cache miss.
    nodes:[PROFILER_GRAPH_NODES]ui.Graph_Node,
    edges:[PROFILER_GRAPH_EDGES]ui.Graph_Edge,
    bends:[PROFILER_GRAPH_BENDS][2]f32,
    node_count,edge_count:int,
    left_nodes:int,    // nodes the graph has past PROFILER_GRAPH_NODES
    note:[96]u8,       // what the title says beside it
    note_length:u8,
    error:[192]u8,     // why there is no graph
    error_length:u8,
    graph:ui.Graph,    // over nodes and edges: what ui.graph reads when the frame is drawn
    view:ui.Graph_View,
    window:bool,
}

// From green (no heat) through amber to red (all of it).
@(private)
profiler_graph_heat :: proc(h:f64) -> ui.Color {
    cool,warm,hot:=[3]f32{104,170,128},[3]f32{226,178,84},[3]f32{214,96,72}
    t:=f32(clamp(h,0,1))
    c:=cool+(warm-cool)*(t*2) if t<0.5 else warm+(hot-warm)*((t-0.5)*2)
    return {u8(c.x),u8(c.y),u8(c.z),255}
}

// Reads the graph of what is chosen into s.profiles.graph: once, until the capture, the
// source, the function or what is ignored change.
@(private)
profiler_graph_read :: proc(s:^Session,c:^Profile_Capture) {
    p:=s.profiler
    pg:=s.profiles.graph
    if !c.sampled && pg.source==.Functions {
        pg.source,pg.function_length=.Zones,0
    }
    function:=string(pg.function[:pg.function_length])
    if pg.source==.Functions && function=="" {
        // The function open in Functions, else the one the most samples are on top of.
        if p.function_open>0 && p.function_open<=p.function_count {
            row:=&p.functions[p.function_open-1]
            if !row.cut {function=string(row.name[:row.length])}
        } else if p.function_count>0 && !p.functions[0].cut {
            function=string(p.functions[0].name[:p.functions[0].length])
        }
    }
    key:=s.profiles.ignored_revision
    if pg.source==.Functions {
        key=base.hash64(transmute([]u8)function,u64(profile_code_reloaded(s,c)))
    }
    if pg.read_capture==c.id && pg.read_source==pg.source && pg.read_key==key {return}
    pg.read_capture,pg.read_source,pg.read_key=c.id,pg.source,key
    pg.node_count,pg.edge_count,pg.left_nodes,pg.error_length,pg.note_length=0,0,0,0,0
    pg.graph={}
    pg.view.selected=0
    ui.graph_changed(&pg.view)
    g:Profile_Graph
    switch pg.source {
    case .Zones:
        ignored:[PROFILE_IGNORED]string
        for i in 0..<s.profiles.ignored_count {
            ignored[i]=string(s.profiles.ignored[i][:s.profiles.ignored_length[i]])
        }
        g=profile_zone_graph(c,ignored[:s.profiles.ignored_count])
        pg.view.focus=0
    case .Functions:
        error:string
        switch {
        case profile_code_reloaded(s,c): error="The code was reloaded after this capture began: capture again to name its functions"
        case function=="": error="No function to center the graph on: open one in Functions"
        case:
            symbols:platform.Sampler_Symbols
            context.user_ptr=profile_symbols_open(&symbols)
            g,error=profile_function_graph(c,function,profile_symbolize)
            platform.sampler_symbols_close(&symbols)
            context.user_ptr=nil
        }
        if error!="" {
            pg.error_length=u8(copy(pg.error[:],error))
            return
        }
    }
    // The hottest nodes, and the heaviest edges between them.
    order:=make([]int,len(g.nodes),context.temp_allocator)
    for i in 0..<len(order) {order[i]=i}
    context.user_ptr=&g
    slice.stable_sort_by(order,proc(a,b:int) -> bool {
        g:=(^Profile_Graph)(context.user_ptr)
        return g.nodes[a].heat>g.nodes[b].heat
    })
    if pg.source==.Functions {
        // The function the graph is around stays, however cold.
        if at,found:=slice.linear_search(order,g.function);found && at>=PROFILER_GRAPH_NODES {order[0],order[at]=order[at],order[0]}
    }
    kept:=make([]int,len(g.nodes),context.temp_allocator) // node+1 in the panel; 0: left out
    for node,k in order {
        if k>=PROFILER_GRAPH_NODES {pg.left_nodes+=1;continue}
        kept[node]=k+1
        n:=g.nodes[node]
        length:=copy(pg.names[k][:],n.name)
        detail:string
        if pg.source==.Zones {
            detail=fmt.bprintf(pg.details[k][:],"%s%.3f ms, self %.3f","workers · " if n.worker else "",n.ms,n.self_ms)
        } else {
            detail=fmt.bprintf(pg.details[k][:],"%d stacks, %d on top",n.stacks,n.top)
        }
        pg.nodes[k]={label=string(pg.names[k][:length]),detail=detail,
            color=profiler_graph_heat(n.heat),muted=n.worker}
    }
    pg.node_count=min(len(g.nodes),PROFILER_GRAPH_NODES)
    if pg.source==.Functions {pg.view.focus=kept[g.function]}
    edges:=make([]int,len(g.edges),context.temp_allocator)
    for i in 0..<len(edges) {edges[i]=i}
    slice.stable_sort_by(edges,proc(a,b:int) -> bool {
        g:=(^Profile_Graph)(context.user_ptr)
        return g.edges[a].heat>g.edges[b].heat
    })
    context.user_ptr=nil
    for index in edges {
        e:=g.edges[index]
        if pg.edge_count==PROFILER_GRAPH_EDGES {break}
        if kept[e.from]==0 || kept[e.to]==0 {continue}
        k:=pg.edge_count
        label:string
        if pg.source==.Zones {
            label=fmt.bprintf(pg.labels[k][:],"%.2f calls, %.3f ms",e.calls,e.ms)
        } else {
            label=fmt.bprintf(pg.labels[k][:],"%d",e.stacks)
        }
        pg.edges[k]={from=kept[e.from]-1,to=kept[e.to]-1,label=label,
            color=ui.color_alpha(profiler_graph_heat(e.heat),210),
            width=f32(1+2*e.heat),dotted=e.heat<PROFILE_DOT_FAINT}
        pg.edge_count+=1
    }
    note:string
    switch pg.source {
    case .Zones: note=fmt.tprintf("%d zones, %.2f ms a frame",len(g.nodes),g.frame_ms)
    case .Functions: note=fmt.tprintf("%d stacks with %s",g.holding,function)
    }
    if pg.left_nodes>0 {note=fmt.tprintf("%s, the %d hottest",note,PROFILER_GRAPH_NODES)}
    pg.note_length=u8(copy(pg.note[:],note))
    pg.graph={nodes=pg.nodes[:pg.node_count],edges=pg.edges[:pg.edge_count],bends=pg.bends[:]}
}

@(private)
profiler_graph_rows :: proc(s:^Session,c:^Profile_Capture) {
    ctx:=s.gui.ctx
    small:=ui.metric(ctx,"font_small")
    pg:=s.profiles.graph
    if pg==nil {
        owner:=s.app.counter.inner
        if owner.procedure==nil {owner=context.allocator}
        data,err:=new(Profiler_Graph,owner)
        if err!=nil {
            ui.label(ctx,"Out of memory for the call graph",small,ui.tone(ctx,"text_faint"))
            return
        }
        data.owner,data.view.layout=owner,.Vertical
        s.profiles.graph,pg=data,data
    }
    profiler_graph_read(s,c)
    kit.section(ctx,"Call graph",string(pg.note[:pg.note_length]))
    profiler_graph_bar(s,c,false)
    if pg.window {
        // Its window shows it: one place at a time, with one view.
        ui.label(ctx,"Shown in its window",small,ui.tone(ctx,"text_faint"))
        return
    }
    profiler_graph_body(s,c,ui.fixed(PROFILER_GRAPH_HEIGHT))
}

// What to draw and how, and the button that opens the graph in its window or
// closes that: in the panel on two rows, in the window on one with its title.
@(private)
profiler_graph_bar :: proc(s:^Session,c:^Profile_Capture,window:bool) {
    pg:=s.profiles.graph
    ctx:=s.gui.ctx
    small:=ui.metric(ctx,"font_small")
    sources :: proc(ctx:^ui.Context,pg:^Profiler_Graph,c:^Profile_Capture,small:f32) {
        names:=[Profiler_Graph_Source]string{.Zones="Zones",.Functions="Functions"}
        for label,source in names {
            tip:="The zones, a box each, and what holds what" if source==.Zones else "The functions of the stacks with one, around it"
            if ui.button(ctx,ui.id(ctx,"profiler_graph_source",int(source)),{label=label,active=pg.source==source,variant="toggle",size=small,disabled=source==.Functions && !c.sampled,tip=tip}).clicked {
                pg.source,pg.function_length=source,0
            }
        }
    }
    layouts :: proc(ctx:^ui.Context,pg:^Profiler_Graph,small:f32) {
        names:=[ui.Graph_Layout]string{.Horizontal="Horizontal",.Vertical="Vertical",.Free="Free"}
        for label,layout in names {
            if ui.button(ctx,ui.id(ctx,"profiler_graph_layout",int(layout)),{label=label,active=pg.view.layout==layout,variant="toggle",size=small}).clicked {pg.view.layout=layout}
        }
        if ui.button(ctx,ui.id(ctx,"profiler_graph_fit"),{label="Fit",icon=.Focus,size=small,tip="Show the whole graph"}).clicked {ui.graph_fit(&pg.view)}
    }
    if window {
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(26),gap=4,align_y=.Center}) {
            ui.label(ctx,"Call graph",ui.metric(ctx,"font"),ui.tone(ctx,"text"),font=ui.FONT_SEMIBOLD)
            ui.label(ctx,string(pg.note[:pg.note_length]),small,ui.tone(ctx,"text_muted"),0,fade=true)
            ui.spacer(ctx)
            sources(ctx,pg,c,small)
            ui.spacer(ctx,12)
            layouts(ctx,pg,small)
            if ui.button(ctx,ui.id(ctx,"profiler_graph_close"),{icon=.Cross,width=26,height=26,tip="Back into the panel (Escape)"}).clicked {pg.window=false}
        }
        return
    }
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(24),gap=4,align_y=.Center}) {
        sources(ctx,pg,c,small)
        ui.spacer(ctx)
        if ui.button(ctx,ui.id(ctx,"profiler_graph_open"),{label="Expand",size=small,tip="Open the graph in its own window, over the editor"}).clicked {pg.window=true}
    }
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(24),gap=4,align_y=.Center}) {layouts(ctx,pg,small)}
}

// The graph and what a double click on it does, height tall.
@(private)
profiler_graph_body :: proc(s:^Session,c:^Profile_Capture,height:ui.Size) {
    p:=s.profiler
    pg:=s.profiles.graph
    ctx:=s.gui.ctx
    small:=ui.metric(ctx,"font_small")
    if pg.error_length>0 {
        ui.label(ctx,string(pg.error[:pg.error_length]),small,ui.tone(ctx,"text_faint"),0)
        return
    }
    if pg.node_count==0 {
        ui.label(ctx,"No zone in this capture",small,ui.tone(ctx,"text_faint"))
        return
    }
    event:=ui.graph(ctx,ui.id(ctx,"profiler_graph"),ui.GROW,height,&pg.graph,&pg.view)
    if event.double>0 {
        name:=pg.graph.nodes[event.double-1].label
        switch pg.source {
        case .Zones:
            // Functions, inside the zone: as the menu of a zone does.
            if c.sampled && !pg.nodes[event.double-1].muted {p.functions_zone_length=copy(p.functions_zone[:],name)}
        case .Functions:
            pg.function_length=copy(pg.function[:],name)
        }
    }
    hint:="Drag to move and use the wheel to zoom"
    if pg.source==.Functions {
        hint="Drag to move, scroll to zoom or double-click a function to center it"
    } else if c.sampled {
        hint="Drag to move, scroll to zoom or double-click a main thread zone to see its functions"
    }
    ui.label(ctx,hint,small,ui.tone(ctx,"text_faint"),0)
}

// The graph in its own window over the editor, most of it, while the panel
// shows where it went: a graph of tens of zones needs more room than a panel.
@(step="ui",after="editor_panels")
profiler_graph_window :: proc(s:^Session,p:^Live_Profiler) {
    g:=s.gui
    pg:=s.profiles.graph
    if !g.begun || pg==nil || !pg.window {return}
    c:=profile_find(s,p.capture) if p.capture>0 else nil
    if c==nil || playing(s) {
        pg.window=false
        return
    }
    ctx:=g.ctx
    if ui.escape(ctx) {
        pg.window=false
        return
    }
    profiler_graph_read(s,c)
    id:=ui.id(ctx,"profiler_graph_window")
    width:=math.floor(clamp(ctx.size.x*0.86,640,2400))
    height:=math.floor(clamp(ctx.size.y*0.84,420,1600))
    if ui.panel(ctx,id,{width=ui.fixed(width),height=ui.fixed(height),direction=.Column,padding={12,12,12,12},gap=8,anchor=.Center,pivot=.Center}) {
        ui.id_push(ctx,id)
        defer ui.id_pop(ctx)
        profiler_graph_bar(s,c,true)
        profiler_graph_body(s,c,ui.GROW)
    }
}
