package ui

import "core:math"

// A graph of boxes joined by arrows that the pointer moves and zooms: a call
// graph, the uses of a symbol, linked notes. graph_layout.odin says where the
// nodes go: in layers left to right (Horizontal) or top to bottom (Vertical),
// or Free, moving like the graph view of Obsidian.
//
// The caller keeps the Graph (its nodes and edges, with strings that live
// until the frame ends) and its Graph_View between frames. Once the nodes or
// the edges change, graph_changed lays them out again. A node's place moves to
// its new one in a few frames, so switching layouts animates.
//
// The pointer: a drag on the empty graph moves the view, and so does one on a
// node of a layered layout; in Free a drag moves the node, and the rest follow
// it. The wheel zooms around the pointer, also inside a scroll area, which
// it leaves still. A click selects a node and reports it, and a double
// click reports it too. Hovering a node lights it, its edges and its
// neighbors, and dims the rest.

Graph_Layout :: enum u8 {Horizontal,Vertical,Free}

Graph_Node :: struct {
    label:string,    // its first line
    detail:string,   // a second, muted line; "" for none
    color:Color,     // a band on its leading side; {}: none
    fill:Color,      // {}: the field tone
    muted:bool,      // its label in the muted tone: something outside what is shown, say
    pinned:bool,     // Free moves it only when it is dragged
    // Kept by the graph between frames.
    size:[2]f32,     // measured from its text
    at:[2]f32,       // its center, in graph units, as drawn
    goal:[2]f32,     // where the layout puts it; at moves there
    velocity,force:[2]f32,
    layer,order:i32, // of a layered layout: its layer, and its place in it in halves around the middle
    lit:bool,        // the hovered node or a neighbor of it
}

Graph_Edge :: struct {
    from,to:int,     // nodes
    label:string,    // at its middle, when the zoom lets it be read
    color:Color,     // {}: the muted text tone
    width:f32,       // 0: 1.4
    dotted:bool,
    // Set by the layout.
    back:bool,       // it goes against the layers, closing a cycle
    bend_first,bend_count:i32, // its points in Graph.bends, one in each layer it crosses
}

Graph :: struct {
    nodes:[]Graph_Node,
    edges:[]Graph_Edge,
    // Room for where the edges of a layered layout cross the layers between their
    // ends, which steers them around the nodes there; an edge it has no room for
    // goes straight across them.
    bends:[][2]f32,
}

Graph_View :: struct {
    layout:Graph_Layout,
    focus:int,       // node+1 a layered layout counts its layers from and centers; 0: none
    selected:int,    // node+1 marked as chosen; a click sets it
    text_size:f32,   // 0: the font_small metric, or 12
    // Kept by the graph between frames.
    scale:f32,       // graph units to layout units; 0: it fits the graph when it draws next
    pan:[2]f32,      // where the origin of the graph is, from the middle of the area
    hover:int,       // node+1 under the pointer
    easing:bool,     // nodes still moving to their layer positions
    arranged:bool,   // the nodes are where layout puts them
    arranged_as:Graph_Layout,
    arranged_focus:int,
    heat:f32,        // of Free: how much it still moves
    held:int,        // node+1 being dragged
    grab:[2]f32,     // from the center of the held node to the pointer, in graph units
    press,last:[2]f32,
    dragging:bool,
    moved:bool,      // the pointer panned or zoomed it since it was laid out: Free no longer fits it
    whole:bool,      // the next fit shows all of it, however small: graph_fit asked
}

Graph_Event :: struct {
    clicked:int,     // node+1 clicked: pressed and released without a drag
    double:int,      // node+1 double clicked
    right:int,       // node+1 the right button went down on
}

GRAPH_DRAG :: f32(4)       // a press that moves farther is a drag, not a click
GRAPH_ZOOM_MIN :: f32(0.05)
GRAPH_ZOOM_MAX :: f32(4)
GRAPH_READABLE :: f32(0.8) // the first view of a big graph zooms out no further
GRAPH_PAD :: f32(8)        // inside a node, around its text
GRAPH_BAND :: f32(4)
GRAPH_NODE_WIDE :: f32(300) // a longer label ends in an ellipsis
GRAPH_LABELS_ALL :: 24     // edges past which only those of the hovered node say their label
GRAPH_EASE :: f32(14)      // of the move of a node to its place, per second

// Once the nodes or the edges change: they are measured and laid out again.
graph_changed :: proc(v:^Graph_View) {v.arranged=false;v.hover=0;v.held=0}

// A view that shows the whole graph the next time it is drawn.
graph_fit :: proc(v:^Graph_View) {v.scale,v.moved,v.whole=0,false,true}

// The graph in an area: lays it out when it changed, runs a step of Free,
// answers the pointer and adds what draws it. g and v are read when the frame
// is drawn: they live until then.
graph :: proc(ctx:^Context,id:Id,width,height:Size,g:^Graph,v:^Graph_View) -> (event:Graph_Event) {
    // .Scroll with no content: the wheel over it is its own, not that of an area around it.
    it:=interact(ctx,id,{.Scroll})
    rect,found:=widget_rect(ctx,id)
    if !v.arranged || v.arranged_as!=v.layout || v.arranged_focus!=v.focus {graph_arrange(ctx,g,v)}
    if found {
        graph_animate(g,v,ctx.input.dt)
        event=graph_input(ctx,id,g,v,rect,it)
    }
    if v.easing || v.layout==.Free && v.heat>0 {redraw_at(ctx,ctx.time)}
    element_leaf(ctx,{id=id,layout={width=width,height=height},custom=paint_add(ctx,{kind=.Graph,graph={g,v}})})
    return
}

// Measures the nodes and puts them where the layout of v says. A layout met
// for the first time starts in place; after it each node moves from where it
// was. Free starts from where the nodes are, or from the Horizontal layers.
graph_arrange :: proc(ctx:^Context,g:^Graph,v:^Graph_View) {
    first:=true
    for node in g.nodes {if node.at!={} || node.size!={} {first=false;break}}
    size:=graph_text_size(ctx,v)
    for &node in g.nodes {
        if v.hover==0 {node.lit=false}
        w:=max(text_width(&ctx.font,node.label,size),text_width(&ctx.font,node.detail,size))
        lines:=f32(2 if node.detail!="" else 1)
        node.size={min(w,GRAPH_NODE_WIDE)+2*GRAPH_PAD+(GRAPH_BAND if node.color[3]>0 else 0),lines*size*1.35+2*GRAPH_PAD-2}
    }
    switch v.layout {
    case .Horizontal,.Vertical:
        graph_arrange_layers(g,v.layout==.Vertical,v.focus)
    case .Free:
        if first {graph_arrange_layers(g,false,v.focus)}
        for &node in g.nodes {
            if !first {node.goal=node.at}
            node.velocity={}
        }
        v.heat=1
    }
    v.easing=!first && v.layout!=.Free
    if first {for &node in g.nodes {node.at=node.goal}}
    if first || !v.arranged {v.scale=0}
    v.arranged,v.arranged_as,v.arranged_focus,v.moved=true,v.layout,v.focus,false
}

@(private)
graph_text_size :: proc "contextless" (ctx:^Context,v:^Graph_View) -> f32 {
    if v.text_size>0 {return v.text_size}
    if s:=metric(ctx,"font_small");s>0 {return s}
    return 12
}

// The nodes a frame closer to their places, or a step of Free.
@(private)
graph_animate :: proc(g:^Graph,v:^Graph_View,dt:f32) {
    if v.layout==.Free {
        graph_step_free(g,&v.heat,v.held)
        return
    }
    if !v.easing {return}
    v.easing=false
    k:=min(GRAPH_EASE*max(dt,0),1)
    for &node in g.nodes {
        d:=node.goal-node.at
        if abs(d.x)+abs(d.y)<0.05 {node.at=node.goal} else {node.at+=d*k;v.easing=true}
    }
}

// From graph units to the layout and back, about the middle of rect.
graph_to_screen :: proc "contextless" (v:^Graph_View,rect:Rect,p:[2]f32) -> [2]f32 {return rect_center(rect)+v.pan+p*v.scale}
graph_from_screen :: proc "contextless" (v:^Graph_View,rect:Rect,p:[2]f32) -> [2]f32 {return (p-rect_center(rect)-v.pan)/v.scale}

// The scale and pan that show the whole graph in rect. readable keeps the
// scale at GRAPH_READABLE or more, and then shows the focus, or else where a
// layered graph starts (the root of its first layer, at the top or the left
// edge), or the middle of a free one.
graph_view_fit :: proc(g:^Graph,v:^Graph_View,rect:Rect,readable:bool) {
    bounds,ok:=graph_bounds(g,true)
    if !ok {v.scale,v.pan=1,{};return}
    fit:=min((rect.w-24)/max(bounds.w,1),(rect.h-24)/max(bounds.h,1),1)
    v.scale=clamp(fit,GRAPH_ZOOM_MIN,GRAPH_ZOOM_MAX)
    middle:=rect_center(bounds)
    if readable && fit<GRAPH_READABLE {
        v.scale=GRAPH_READABLE
        half:=[2]f32{rect.w,rect.h}*0.5/v.scale-12
        switch {
        case v.focus>0 && v.focus<=len(g.nodes):
            middle=g.nodes[v.focus-1].goal
        case v.layout!=.Free:
            // Across, the node of the first layer with the most edges out: the
            // root of a call graph; along, the start of that layer at the edge.
            axis:=1 if v.layout==.Vertical else 0
            root,most:=-1,-1
            for node,i in g.nodes {
                if node.layer!=0 {continue}
                out:=0
                for e in g.edges {if e.from==i && e.to!=i {out+=1}}
                if out>most {root,most=i,out}
            }
            if root>=0 {middle[1-axis]=g.nodes[root].goal[1-axis]}
            if axis==1 {middle.y=bounds.y+min(half.y,bounds.h*0.5)} else {middle.x=bounds.x+min(half.x,bounds.w*0.5)}
        }
    }
    v.pan=-middle*v.scale
}

// The node under p, in layout units: node+1, or 0. The last drawn is on top.
graph_hit :: proc(g:^Graph,v:^Graph_View,rect:Rect,p:[2]f32) -> int {
    if !rect_contains(rect,p) || v.scale<=0 {return 0}
    at:=graph_from_screen(v,rect,p)
    for i:=len(g.nodes)-1;i>=0;i-=1 {
        node:=g.nodes[i]
        d:=at-node.at
        if abs(d.x)<=node.size.x*0.5 && abs(d.y)<=node.size.y*0.5 {return i+1}
    }
    return 0
}

@(private)
graph_input :: proc(ctx:^Context,id:Id,g:^Graph,v:^Graph_View,rect:Rect,it:Interaction) -> (event:Graph_Event) {
    if v.scale<=0 {
        graph_view_fit(g,v,rect,v.layout!=.Free && !v.whole)
        v.whole=false
    }
    // While Free spreads out the first time, the view follows to show all of it.
    if v.layout==.Free && v.heat>0 && !v.moved {graph_view_fit(g,v,rect,false)}
    at:=ctx.pointer
    under:=graph_hit(g,v,rect,at) if it.hot || it.active else 0
    if it.pressed {
        v.press,v.last,v.dragging=at,at,false
        v.held=0
        if v.layout==.Free && under>0 {
            v.held=under
            v.grab=graph_from_screen(v,rect,at)-g.nodes[under-1].at
        }
        if it.double && under>0 {event.double=under}
    }
    if it.active {
        if !v.dragging && math.sqrt((at.x-v.press.x)*(at.x-v.press.x)+(at.y-v.press.y)*(at.y-v.press.y))>GRAPH_DRAG {v.dragging=true}
        if v.dragging {
            if v.held>0 {
                node:=&g.nodes[v.held-1]
                node.at=graph_from_screen(v,rect,at)-v.grab
                node.goal=node.at
                v.heat=max(v.heat,0.3)
            } else {
                v.pan+=at-v.last
                v.moved=true
            }
        }
        v.last=at
    }
    if it.released {
        if !v.dragging {
            v.selected=under
            event.clicked=under
        }
        v.dragging,v.held=false,0
    }
    if it.right {event.right=under}
    if ctx.wheel_target==id && ctx.input.wheel.y!=0 {
        // The point under the pointer stays under it.
        before:=graph_from_screen(v,rect,at)
        v.scale=clamp(v.scale*math.pow(f32(1.15),ctx.input.wheel.y),GRAPH_ZOOM_MIN,GRAPH_ZOOM_MAX)
        v.pan+=at-graph_to_screen(v,rect,before)
        v.moved=true
    }
    hover:=under if !v.dragging || v.held>0 else v.hover
    if hover==v.hover {return}
    v.hover=hover
    // What the hovered node lights: itself and its neighbors.
    for &node,i in g.nodes {node.lit=v.hover==i+1}
    if v.hover>0 {
        for e in g.edges {
            if !graph_edge_valid(g,e) {continue}
            if e.from==v.hover-1 {g.nodes[e.to].lit=true}
            if e.to==v.hover-1 {g.nodes[e.from].lit=true}
        }
    }
    return
}

// ---------------------------------------------------------------- drawing

@(private)
graph_tone :: proc "contextless" (ctx:^Context,name:string,fallback:Color) -> Color {
    if c:=tone(ctx,name);c[3]>0 {return c}
    return fallback
}

// Draws the graph in r: called by paint_draw.
@(private)
graph_draw :: proc(ctx:^Context,r:Rect,g:^Graph,v:^Graph_View) {
    if g==nil || v==nil {return}
    if v.scale<=0 {graph_view_fit(g,v,r,v.layout!=.Free && !v.whole)}
    field:=graph_tone(ctx,"field",{38,40,46,255})
    draw_rounded(ctx,r,4,color_alpha(field,140))
    clip_push(ctx,r)
    defer clip_pop(ctx)
    size:=graph_text_size(ctx,v)
    readable:=size*v.scale>=5
    muted:=graph_tone(ctx,"text_muted",{150,154,164,255})
    lighting:=v.hover>0
    // Edges under the nodes.
    for e in g.edges {
        if !graph_edge_valid(g,e) {continue}
        lit:=lighting && (e.from==v.hover-1 || e.to==v.hover-1)
        color:=e.color if e.color[3]>0 else color_alpha(muted,200)
        if lighting && !lit {color=color_alpha(color,u8(f32(color[3])*0.3))}
        width:=(e.width if e.width>0 else 1.4)*max(v.scale,0.5)*(1.6 if lit else 1)
        // Labels of every edge while they are few, else of those of the hovered node.
        labeled:=readable && (lit || !lighting && len(g.edges)<=GRAPH_LABELS_ALL)
        graph_edge_draw(ctx,g,v,r,e,width,color,labeled,size)
    }
    for &node,i in g.nodes {
        graph_node_draw(ctx,v,r,&node,i,size,readable,lighting)
    }
}

// Where an edge leaves its node and enters the other, and the two points that
// bend it: level out of the side that faces the next layer, around the side
// for an edge going back or inside a layer, straight in Free.
@(private)
graph_edge_curve :: proc(g:^Graph,v:^Graph_View,e:Graph_Edge) -> (a,c1,c2,b:[2]f32) {
    from,to:=g.nodes[e.from],g.nodes[e.to]
    hf,ht:=from.size*0.5,to.size*0.5
    switch v.layout {
    case .Free:
        a,b=graph_box_exit(from.at,hf,to.at),graph_box_exit(to.at,ht,from.at)
        return
    case .Horizontal:
        if !e.back {
            a,b={from.at.x+hf.x,from.at.y},{to.at.x-ht.x,to.at.y}
            dx:=max((b.x-a.x)*0.5,24)
            return a,{a.x+dx,a.y},{b.x-dx,b.y},b
        }
        if from.layer==to.layer {
            // Inside a layer: out of the right side and into it, around the right.
            a,b={from.at.x+hf.x,from.at.y},{to.at.x+ht.x,to.at.y}
            out:=24+abs(b.y-a.y)*0.2
            return a,{max(a.x,b.x)+out,a.y},{max(a.x,b.x)+out,b.y},b
        }
        // Back to an earlier layer: out of the bottom and into it, around under.
        a,b={from.at.x,from.at.y+hf.y},{to.at.x,to.at.y+ht.y}
        drop:=40+abs(b.x-a.x)*0.15
        return a,{a.x,max(a.y,b.y)+drop},{b.x,max(a.y,b.y)+drop},b
    case .Vertical:
        if !e.back {
            a,b={from.at.x,from.at.y+hf.y},{to.at.x,to.at.y-ht.y}
            dy:=max((b.y-a.y)*0.5,20)
            return a,{a.x,a.y+dy},{b.x,b.y-dy},b
        }
        if from.layer==to.layer {
            a,b={from.at.x,from.at.y+hf.y},{to.at.x,to.at.y+ht.y}
            drop:=20+abs(b.x-a.x)*0.2
            return a,{a.x,max(a.y,b.y)+drop},{b.x,max(a.y,b.y)+drop},b
        }
        a,b={from.at.x+hf.x,from.at.y},{to.at.x+ht.x,to.at.y}
        out:=40+abs(b.y-a.y)*0.15
        return a,{max(a.x,b.x)+out,a.y},{max(a.x,b.x)+out,b.y},b
    }
    return
}

// Where the line from the middle of a box to toward leaves the box.
@(private)
graph_box_exit :: proc "contextless" (center,half,toward:[2]f32) -> [2]f32 {
    d:=toward-center
    if d=={} {return center}
    t:=min(half.x/abs(d.x) if d.x!=0 else max(f32),half.y/abs(d.y) if d.y!=0 else max(f32))
    return center+d*min(t,1)
}

// The points of an edge on the screen: a curve through its bends, each piece
// level with the layers, or one curve while its nodes still move.
@(private)
graph_edge_points :: proc(g:^Graph,v:^Graph_View,r:Rect,e:Graph_Edge,points:^[GRAPH_EDGE_POINTS][2]f32) -> int {
    a,c1,c2,b:=graph_edge_curve(g,v,e)
    if v.layout==.Free {
        // A straight edge needs only its ends and the midpoint for its label.
        points[0],points[2]=graph_to_screen(v,r,a),graph_to_screen(v,r,b)
        points[1]=(points[0]+points[2])*0.5
        return 3
    }
    from,to:=g.nodes[e.from],g.nodes[e.to]
    first,bends:=int(e.bend_first),int(e.bend_count)
    if e.back || from.at!=from.goal || to.at!=to.goal ||
       first<0 || bends<0 || first+bends>len(g.bends) {bends=0}
    if bends==0 {
        graph_bezier(points[:],graph_to_screen(v,r,a),graph_to_screen(v,r,c1),graph_to_screen(v,r,c2),graph_to_screen(v,r,b))
        return len(points)
    }
    // Through a, each bend and b, a piece between each two.
    pieces:=bends+1
    each:=len(points)/pieces
    if each<3 {
        // Join bends directly when curves would crowd the arrow out of the buffer.
        n:=min(bends,len(points)-2)
        points[0]=graph_to_screen(v,r,a)
        for i in 0..<n {
            points[i+1]=graph_to_screen(v,r,g.bends[first+i*(bends-1)/(n-1)])
        }
        points[n+1]=graph_to_screen(v,r,b)
        return n+2
    }
    count:=0
    previous:=a
    for k in 0..=bends {
        next:=b if k==bends else g.bends[first+k]
        d:=(next-previous)*0.5
        p1,p2:=previous+{d.x,0},next-{d.x,0}
        if v.layout==.Vertical {p1,p2=previous+{0,d.y},next-{0,d.y}}
        graph_bezier(points[count:count+each],graph_to_screen(v,r,previous),graph_to_screen(v,r,p1),graph_to_screen(v,r,p2),graph_to_screen(v,r,next))
        count+=each
        previous=next
    }
    return count
}

GRAPH_EDGE_POINTS :: 96

// A line through points in dashes on long, then gaps off long.
@(private)
graph_dashes :: proc(ctx:^Context,points:[][2]f32,on,off,width:f32,color:Color) {
    phase:f32 // how far into the current dash and gap
    for i in 1..<len(points) {
        a,b:=points[i-1],points[i]
        d:=b-a
        length:=math.sqrt(d.x*d.x+d.y*d.y)
        if length<=0 {continue}
        done:f32
        for done<length {
            step:=min(length-done,(on-phase) if phase<on else (on+off-phase))
            if phase<on {draw_line(ctx,a+d*(done/length),a+d*((done+step)/length),width,color)}
            done+=step
            phase+=step
            if phase>=on+off {phase=0}
        }
    }
}

@(private)
graph_bezier :: proc "contextless" (out:[][2]f32,a,c1,c2,b:[2]f32) {
    for i in 0..<len(out) {
        t:=f32(i)/f32(len(out)-1)
        u:=1-t
        out[i]=u*u*u*a+3*u*u*t*c1+3*u*t*t*c2+t*t*t*b
    }
}

@(private)
graph_edge_draw :: proc(ctx:^Context,g:^Graph,v:^Graph_View,r:Rect,e:Graph_Edge,width:f32,color:Color,labeled:bool,size:f32) {
    if e.from==e.to {
        // To itself: a loop over its top right corner.
        node:=g.nodes[e.from]
        corner:=graph_to_screen(v,r,node.at+{node.size.x*0.5-6,-node.size.y*0.5})
        draw_ring(ctx,corner,7*v.scale,width,color)
        return
    }
    buffer:[GRAPH_EDGE_POINTS][2]f32
    points:=buffer[:graph_edge_points(g,v,r,e,&buffer)]
    if len(points)<2 {return}
    if e.dotted {
        graph_dashes(ctx,points,max(5*v.scale,2),max(4*v.scale,2),width,color)
    } else {
        draw_polyline(ctx,points,width,color)
    }
    // The arrow, along the end of the curve.
    tip:=points[len(points)-1]
    d:=tip-points[max(len(points)-3,0)]
    length:=math.sqrt(d.x*d.x+d.y*d.y)
    if length>0.001 {
        d/=length
        n:=[2]f32{-d.y,d.x}
        arrow:=7*max(v.scale,0.5)
        draw_triangle(ctx,tip,tip-d*arrow+n*arrow*0.55,tip-d*arrow-n*arrow*0.55,color)
    }
    if labeled && e.label!="" {
        s:=size*0.9*min(v.scale,1.4)
        if s<6 {return}
        middle:=points[len(points)/2]
        w:=text_width(&ctx.font,e.label,s)
        back:=graph_tone(ctx,"panel",{28,30,34,255})
        draw_rounded(ctx,{middle.x-w*0.5-3,middle.y-s*0.7,w+6,s*1.4},3,color_alpha(back,210))
        draw_text(ctx,e.label,middle.x-w*0.5,middle.y-s*0.6,s,graph_tone(ctx,"text_muted",{150,154,164,255}))
    }
}

@(private)
graph_node_draw :: proc(ctx:^Context,v:^Graph_View,r:Rect,node:^Graph_Node,i:int,size:f32,readable,lighting:bool) {
    sc:=v.scale
    half:=node.size*0.5
    top:=graph_to_screen(v,r,node.at-half)
    box:=Rect{top.x,top.y,node.size.x*sc,node.size.y*sc}
    if box.x>r.x+r.w || box.y>r.y+r.h || box.x+box.w<r.x || box.y+box.h<r.y {return}
    hovered,selected:=v.hover==i+1,v.selected==i+1
    dim:=lighting && !node.lit
    fill:=node.fill if node.fill[3]>0 else graph_tone(ctx,"field",{38,40,46,255})
    if hovered {fill=graph_tone(ctx,"field_hover",{52,55,62,255})}
    border:=graph_tone(ctx,"border",{70,74,84,255})
    accent:=graph_tone(ctx,"accent",{120,110,240,255})
    radius:=5*sc
    if selected || v.focus==i+1 {draw_shadow(ctx,box,radius,color_alpha({0,0,0,255},90))}
    draw_rounded(ctx,box,radius,color_alpha(fill,120) if dim else fill)
    band:f32
    if node.color[3]>0 {
        band=GRAPH_BAND*sc
        draw_rounded_corners(ctx,{box.x,box.y,band,box.h},{radius,0,0,radius},color_alpha(node.color,90) if dim else node.color)
    }
    stroke:=accent if hovered || selected else (node.color if v.focus==i+1 && node.color[3]>0 else border)
    draw_rounded_stroke(ctx,box,radius,1.5 if selected || v.focus==i+1 else 1,stroke)
    if !readable {return}
    s:=size*sc
    text_color:=graph_tone(ctx,"text_muted",{150,154,164,255}) if node.muted else graph_tone(ctx,"text",{226,228,234,255})
    detail_color:=graph_tone(ctx,"text_muted",{150,154,164,255})
    if dim {text_color,detail_color=color_alpha(text_color,110),color_alpha(detail_color,90)}
    x:=box.x+band+GRAPH_PAD*sc
    room:=box.x+box.w-GRAPH_PAD*sc-x
    y:=box.y+GRAPH_PAD*sc-sc
    graph_text_fit(ctx,node.label,x,y,s,room,text_color)
    if node.detail!="" {graph_text_fit(ctx,node.detail,x,y+s*1.35,s,room,detail_color)}
}

// Text in a width: cut with an ellipsis when it is wider, never inside a character.
@(private)
graph_text_fit :: proc(ctx:^Context,text:string,x,y,size,width:f32,color:Color) {
    if text_width(&ctx.font,text,size)<=width+0.5 {
        draw_text(ctx,text,x,y,size,color)
        return
    }
    ellipsis:="…"
    room:=width-text_width(&ctx.font,ellipsis,size)
    end:=len(text)
    for end>0 {
        end-=1
        for end>0 && text[end]&0xC0==0x80 {end-=1}
        if text_width(&ctx.font,text[:end],size)<=room {break}
    }
    draw_text(ctx,text[:end],x,y,size,color)
    draw_text(ctx,ellipsis,x+text_width(&ctx.font,text[:end],size),y,size,color)
}

// What a Graph paint draws: the caller's graph and view, read when the frame is drawn.
Graph_Paint :: struct {graph:^Graph,view:^Graph_View}
