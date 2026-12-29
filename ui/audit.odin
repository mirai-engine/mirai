package ui

import "core:fmt"
import "core:strings"

// Layout units in the surface of the last completed frame. Results borrow
// names and temporary storage. Warnings are heuristics, errors are geometry.
Audit_Issue :: struct {
    code,node,reason:string,
    row:int,
    rect:Rect,
    warning:bool,
}
Audit_Frame :: struct {
    surface:Rect,
    pages:[]string,
    checked:int,
    issues:[]Audit_Issue,
}

@(private)
Audit_Row :: struct {
    widget:Widget_Inspection,
    background:[4]f32, // premultiplied sRGB
    text:string,
    scroll,shown:bool,
    previous:int, // previous overlap candidate plus one
}

@(private)
audit_label :: proc(names:[]string,row:int) -> string {
    return names[row] if row<len(names) && names[row]!="" else fmt.tprintf("row %d",row)
}

@(private)
audit_over :: proc(fg:Color,bg:[4]f32) -> [4]f32 {
    c:=shape_color(fg)
    c.rgb*=c.a
    return c+bg*(1-c.a)
}

@(private)
audit_contrast :: proc(fg:Color,bg:[4]f32) -> f32 {
    luminance :: proc(c:[3]f32) -> f32 {
        v:=linear_color(c)
        return 0.2126*v.r+0.7152*v.g+0.0722*v.b
    }
    text:=audit_over(fg,bg)
    a,b:=luminance(text.rgb/text.a),luminance(bg.rgb/bg.a)
    return (max(a,b)+0.05)/(min(a,b)+0.05)
}

@(private)
audit_excess :: proc(r,b:Rect) -> f32 {
    return max(b.x-r.x,b.y-r.y,r.x+r.w-b.x-b.w,r.y+r.h-b.y-b.h)
}

// Disregard snapping at a shared edge and small incidental intersections.
audit_overlap :: proc "contextless" (a,b:Rect) -> (hit:Rect,overlaps:bool) {
    hit=rect_intersect(a,b)
    return hit,hit.w>=2 && hit.h>=2 && hit.w*hit.h>=0.1*min(a.w*a.h,b.w*b.h)
}

// Call in the same id scope as tree_build. As in tree_inspect, inspect
// the first item of a repeated template. Do not depend on hit testing.
audit_frame :: proc(ctx:^Context,tree:^Widget_Tree,inst:^Tree_Instance,surface:Rect,
                    names:[]string=nil) -> (result:Audit_Frame,ok:bool) {
    if ctx==nil || ctx.in_frame || tree==nil || inst==nil || !(surface.w>0 && surface.h>0) ||
       tree.node_count<0 || tree.node_count>len(tree.nodes) || inst.build_number==0 {return}
    rows,err:=make([]Audit_Row,tree.node_count,context.temp_allocator)
    if err!=nil {return}
    issues:=make([dynamic]Audit_Issue,context.temp_allocator)
    pages:=make([dynamic]string,context.temp_allocator)
    result.surface=surface
    if ctx.drops!={} {
        if _,e:=append(&issues,Audit_Issue{code="layout_incomplete",row=-1,
            reason=fmt.tprintf("frame dropped %v",ctx.drops)});e!=nil {return}
    }
    last:=0
    for &r,i in rows {
        node:=&tree.nodes[i]
        parent:=int(node.parent)
        if parent>=i {return}
        if parent>=0 {
            p:=&rows[parent]
            if !p.shown {continue}
            owner:=&tree.nodes[parent]
            r.scroll=p.scroll || owner.kind==.Scroll || owner.kind==.List && owner.clip
            r.background=p.background
        }
        state,valid:=tree_node_state(tree,inst,i)
        if !valid {return}
        if !state.shown {continue}
        r.shown=true
        if parent>=0 && tree.nodes[parent].kind==.Switcher {
            name:=names[i] if i<len(names) else page_name(tree,i32(i+1))
            if name=="" {name=audit_label(names,i)}
            if _,e:=append(&pages,name);e!=nil {return}
        }
        look:=inspect_node(tree,inst,i,{surface.w,surface.h},"","",true)
        if look.fill.a!=0 {r.background=audit_over(look.fill,r.background)}
        // An image or program can use the fill as a tint, with unknown final pixels.
        if node.image!=0 || inst.bounds[i].image.bound || tree_program(tree,node.style)!=0 ||
           int(node.style)<tree.style_count && tree.styles[node.style].fill2.a!=0 {r.background={}}
        r.widget=widget_inspect(ctx,tree_node_element(ctx,tree,inst,i),surface,false)
        w:=&r.widget
        if !w.laid || w.opacity<=0 {continue}
        text:=node.kind==.Text || node.kind==.Rich_Text
        if text && state.text=="" {continue}
        target:=text || node.kind in TREE_FOCUSABLE ||
                 node.kind in Node_Kinds{.Color_Picker,.Prompt,.WorldMarker} ||
                 node.kind==.Box && look.fill.a!=0 && w.area.w>0 && w.area.h>0 ||
                 .Draggable in node.flags || .Drop in node.flags
        if !target && (node.kind not_in Node_Kinds{.Image,.Progress,.View,.Particles,.Draw,.Custom}) {continue}
        result.checked+=1
        box:=w.rect
        issue:=Audit_Issue{row=i,node=audit_label(names,i),rect=box}
        if box.w<=0 || box.h<=0 {
            issue.code,issue.reason="zero_size","visible content has no area"
        } else if !r.scroll {
            if by:=audit_excess(box,surface);by>0.5 {
                issue.code,issue.reason="viewport_overflow",fmt.tprintf("extends %.1f units outside the viewport",by)
            } else if by:=audit_excess(box,w.clip);by>0.5 {
                issue.code,issue.reason="clipped",fmt.tprintf("cut by an ancestor clip by %.1f units",by)
            } else if parent>=0 && node.kind!=.WorldMarker && node.float.to==.None && rows[parent].widget.laid {
                if by:=audit_excess(box,rows[parent].widget.rect);by>0.5 {
                    issue.code="parent_overflow"
                    issue.reason=fmt.tprintf("extends %.1f units outside %s",by,audit_label(names,parent))
                }
            }
        }
        if issue.code=="" && w.overflow {
            issue.code,issue.reason="text_overflow","text exceeds available width or lines"
        }
        if issue.code!="" {if _,e:=append(&issues,issue);e!=nil {return}}
        if !target || w.area.w<=0 || w.area.h<=0 {continue}
        if text || node.kind==.Button {r.text=strings.trim_space(state.text)}
        if r.text!="" && r.background.a>=192.0/255 && look.color.a!=0 {
            ratio:=audit_contrast(look.color,r.background)
            limit:=f32(3) if look.font_size>=24 else f32(4.5)
            if ratio<limit {
                issue.code,issue.warning="low_contrast",true
                issue.reason=fmt.tprintf("contrast %.2f:1 against fill, aim for %.1f:1",ratio,limit)
                if _,e:=append(&issues,issue);e!=nil {return}
            }
        }
        r.previous,last=last,i+1
        overlap,duplicate:=false,false
        for j:=r.previous-1;j>=0;j=rows[j].previous-1 {
            peer:=&rows[j]
            other:=&tree.nodes[j]
            if j+int(other.subtree)>=i || peer.widget.layer!=w.layer ||
               !audit_same_plane(tree,inst,j,i) {continue}
            if hit,intersects:=audit_overlap(w.area,peer.widget.area);!overlap && intersects {
                // Two narrow decorative strokes can cross without obscuring a panel.
                if node.kind==.Box && other.kind==.Box && hit.w<=2 && hit.h<=2 {continue}
                overlap=true
                issue.code,issue.warning="overlap",false
                issue.reason=fmt.tprintf("overlaps %s by %.1fx%.1f",audit_label(names,j),hit.w,hit.h)
                if _,e:=append(&issues,issue);e!=nil {return}
            }
            if other.parent==node.parent && !duplicate && r.text!="" && peer.text==r.text && !inst.templates[i].template && !inst.templates[j].template {
                duplicate=true
                issue.code,issue.warning="duplicate_text",true
                issue.reason=fmt.tprintf("repeats the text of %s",audit_label(names,j))
                if _,e:=append(&issues,issue);e!=nil {return}
            }
            if overlap && duplicate {break}
        }
    }
    result.pages,result.issues=pages[:],issues[:]
    return result,true
}

// Whether two non-ancestor/descendant nodes share the same stacking plane at their
// diverging sibling ancestors (z_order is sibling-relative). A Stack layers its children on
// purpose. Siblings whose bind_visible audit_sweep took to open them may never show together:
// only their values, in ui.audit, say so.
@(private)
audit_same_plane :: proc(tree:^Widget_Tree,inst:^Tree_Instance,a,b:int) -> bool {
    opened :: proc(tree:^Widget_Tree,inst:^Tree_Instance,i:int) -> bool {
        return tree.nodes[i].binds[.Visible].length>0 && !inst.bounds[i].visible.bound
    }
    ca,cb:=a,b
    for ca>=0 && cb>=0 {
        pa,pb:=int(tree.nodes[ca].parent),int(tree.nodes[cb].parent)
        if pa==pb {
            na,nb:=&tree.nodes[ca],&tree.nodes[cb]
            if pa>=0 && tree.nodes[pa].layout.direction==.Stack ||
               opened(tree,inst,ca) && opened(tree,inst,cb) {return false}
            return na.float.layer==nb.float.layer && na.layout.z_order==nb.layout.z_order
        }
        if pa>pb {ca=pa} else {cb=pb}
    }
    return true
}

// Offline only. Consumes a disposable instance and tree, never the one in
// Play. The first build visits every first page it can reach. Each additional
// child selects its own chain of ancestors, leaving independent switches at 0.
audit_sweep :: proc(ctx:^Context,tree:^Widget_Tree,inst:^Tree_Instance,sizes:[][2]int,
                    names:[]string=nil) -> (frames:[]Audit_Frame,ok:bool) {
    if ctx==nil || ctx.in_frame || tree==nil || inst==nil || len(sizes)==0 ||
       tree.node_count<0 || tree.node_count>len(tree.nodes) || len(inst.bounds)!=tree.node_count {return}
    for size in sizes {if size.x<=0 || size.y<=0 {return}}
    nodes:=tree.nodes[:tree.node_count]
    positions,e:=make([]u16,len(nodes),context.temp_allocator)
    if e!=nil {return}
    count:=1
    show :: proc(node:^Node,bound:^Node_Bound) {
        bound.visible={}
        node.flags-={.Collapsed,.Invisible}
    }
    for &node,i in nodes {
        if node.parent<0 {show(&node,&inst.bounds[i])}
        if node.kind!=.Switcher {continue}
        inst.bounds[i].value={}
        for at:=i;at>=0;at=int(nodes[at].parent) {show(&nodes[at],&inst.bounds[at])}
        for child,index:=i+1,0;child<=i+int(node.subtree);index+=1 {
            positions[child]=u16(index)
            show(&nodes[child],&inst.bounds[child])
            if index>0 {count+=1}
            child+=1+int(nodes[child].subtree)
        }
    }
    if count>max(int)/len(sizes) {return}
    frames,e=make([]Audit_Frame,count*len(sizes),context.temp_allocator)
    if e!=nil {return}
    cursor:=0
    for target:=-1;target<len(nodes);target+=1 {
        if target>=0 && positions[target]==0 {continue}
        for &node in nodes {if node.kind==.Switcher {node.index=0}}
        for at:=target;at>=0;at=int(nodes[at].parent) {
            if positions[at]!=0 {nodes[nodes[at].parent].index=positions[at]}
        }
        for size in sizes {
            extent:=[2]f32{f32(size.x),f32(size.y)}
            // Resolve container queries and action bars against a prior layout.
            for _ in 0..<2 {
                frame_begin(ctx,{size=extent,pointer_absent=true,dt=1})
                tree_build(ctx,tree,inst,{track=true,passive=true,changed=true})
                frame_end(ctx)
            }
            valid:bool
            frames[cursor],valid=audit_frame(ctx,tree,inst,{0,0,extent.x,extent.y},names)
            if !valid {return nil,false}
            cursor+=1
        }
    }
    return frames,true
}
