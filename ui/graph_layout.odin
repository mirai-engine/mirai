package ui

import "core:math"
import "core:slice"

// Where the nodes of a graph go (graph.odin draws them). Two ways:
//
// - In layers (Horizontal, Vertical), as Graphviz dot and Sourcetrail lay out
//   a graph: each node in a layer one past the nodes that point at it, the
//   layers side by side (Horizontal: columns from left to right) or one under
//   the other (Vertical: rows from top to bottom), the nodes of a layer in the
//   order that crosses the fewest edges, each as close as it fits to the
//   middle of its neighbors. With a focus, the layers count from it: what it
//   points at after it, what points at it before it, as Sourcetrail shows
//   what uses a symbol on its left and what it uses on its right. Edges that
//   close a cycle are drawn going back.
// - Free, as the graph view of Obsidian: the nodes push each other away, the
//   edges pull them together like springs and a weak pull keeps them around
//   the middle. It moves a step each frame and cools down until it stands
//   still; dragging a node warms it up again.
//
// Arranging allocates in context.temp_allocator, and only when the graph or
// the layout change; a step of Free allocates nothing.

GRAPH_LAYER_GAP :: f32(72)  // between two columns (Horizontal) or two rows (Vertical)
GRAPH_NODE_GAP :: f32(14)   // between two nodes of a layer
GRAPH_SWEEPS :: 12          // passes over the layers that reorder them
GRAPH_CROSSINGS_MAX :: 4096 // edges past which the order is kept without counting crossings
// Free: the length an edge pulls to, and how strong each force is.
GRAPH_SPRING :: f32(100)
GRAPH_SPRING_PULL :: f32(0.06)
GRAPH_PUSH :: f32(120000)
GRAPH_GRAVITY :: f32(0.012)
GRAPH_DAMPING :: f32(0.6)    // of the speed, each step
GRAPH_SPEED_MAX :: f32(60)   // units a step
GRAPH_COOLING :: f32(0.97)   // of the heat, each step: still in about three seconds
GRAPH_COLD :: f32(0.004)     // a heat under it stops the steps

// The layer and the place in its layer of every node, and where it goes:
// node.goal. vertical lays the layers in rows; focus+1 is the node the layers
// count from (0: from the nodes nothing points at). An edge that crosses
// layers goes through a point in each layer between its ends, which the order
// and the places of those layers make room for, as dot does; those points go
// to Graph.bends while it has room for them.
graph_arrange_layers :: proc(g:^Graph,vertical:bool,focus:int=0) {
    n:=len(g.nodes)
    if n==0 {return}
    allocator:=context.temp_allocator
    real:=make([][2]int,len(g.edges),allocator)
    m:=0
    for e in g.edges {
        if graph_edge_valid(g,e) && e.from!=e.to {real[m]={e.from,e.to};m+=1}
    }
    out_start,outs,in_start,ins:=graph_adjacency(n,real[:m])
    layer:=make([]int,n,allocator)
    if focus>0 && focus<=n {
        graph_layers_from(layer,focus-1,out_start,outs,in_start,ins)
    } else {
        graph_layers_longest(layer,out_start,outs,in_start,ins)
    }
    low:=slice.min(layer)
    layers:=0
    for &l in layer {l-=low;layers=max(layers,l+1)}
    // The nodes in the layers a long edge crosses, after the real ones.
    passing:=0
    for e in g.edges {
        if graph_edge_valid(g,e) && layer[e.to]-layer[e.from]>1 {passing+=layer[e.to]-layer[e.from]-1}
    }
    total:=n+passing
    vlayer:=make([]int,total,allocator)
    copy(vlayer,layer)
    size:=make([][2]f32,total,allocator)
    for node,i in g.nodes {size[i]=node.size}
    for i in n..<total {size[i]={GRAPH_PASSING,GRAPH_PASSING}}
    first_passing:=make([]int,len(g.edges),allocator)
    edges:=make([][2]int,m+passing,allocator)
    {
        next,k:=n,0
        for e,i in g.edges {
            first_passing[i]=-1
            if !graph_edge_valid(g,e) || e.from==e.to {continue}
            span:=layer[e.to]-layer[e.from]
            from:=e.from
            if span>1 {
                first_passing[i]=next
                for step in 1..<span {
                    vlayer[next]=layer[e.from]+step
                    edges[k]={from,next};k+=1
                    from=next;next+=1
                }
            }
            edges[k]={from,e.to};k+=1
        }
    }
    out_start,outs,in_start,ins=graph_adjacency(total,edges)
    // The order inside each layer: as the nodes come, then by the middle of
    // their neighbors, sweeping down and up the layers.
    count:=make([]int,layers,allocator)
    for l in vlayer {count[l]+=1}
    starts:=make([]int,layers+1,allocator)
    for l in 0..<layers {starts[l+1]=starts[l]+count[l]}
    members:=make([]int,total,allocator) // the nodes of layer l are members[starts[l]:starts[l+1]], in order
    {
        fill:=slice.clone(starts[:layers],allocator)
        for i in 0..<total {members[fill[vlayer[i]]]=i;fill[vlayer[i]]+=1}
    }
    order:=make([]f32,total,allocator) // its place, centered on its layer: -(count-1)/2 to (count-1)/2
    place :: proc(order:[]f32,members:[]int) {
        for node,k in members {order[node]=f32(k)-f32(len(members)-1)*0.5}
    }
    for l in 0..<layers {place(order,members[starts[l]:starts[l+1]])}
    counting:=len(edges)<=GRAPH_CROSSINGS_MAX
    best:=slice.clone(members,allocator)
    best_crossings:=graph_crossings(edges,vlayer,order) if counting else 0
    key:=make([]f32,total,allocator)
    for sweep in 0..<GRAPH_SWEEPS {
        down:=sweep%2==0
        for step in 1..<layers {
            l:=step if down else layers-1-step
            row:=members[starts[l]:starts[l+1]]
            for node in row {
                // The middle of its neighbors in the layers already swept.
                sum,weight:f32
                for k in out_start[node]..<out_start[node+1] {
                    other:=outs[k]
                    if down && vlayer[other]<l || !down && vlayer[other]>l {sum+=order[other];weight+=1}
                }
                for k in in_start[node]..<in_start[node+1] {
                    other:=ins[k]
                    if down && vlayer[other]<l || !down && vlayer[other]>l {sum+=order[other];weight+=1}
                }
                key[node]=sum/weight if weight>0 else order[node]
            }
            Keyed :: struct {key:[]f32,order:[]f32}
            context.user_ptr=&Keyed{key,order}
            slice.stable_sort_by(row,proc(a,b:int) -> bool {
                k:=(^Keyed)(context.user_ptr)
                if k.key[a]!=k.key[b] {return k.key[a]<k.key[b]}
                return k.order[a]<k.order[b]
            })
            place(order,row)
        }
        if counting {
            if c:=graph_crossings(edges,vlayer,order);c<best_crossings {
                best_crossings=c
                copy(best,members)
            }
        }
    }
    if counting {
        copy(members,best)
        for l in 0..<layers {place(order,members[starts[l]:starts[l+1]])}
    }
    // The middle of each layer along: its thickest node and a gap apart.
    along:=make([]f32,layers,allocator)
    {
        at:f32
        for l in 0..<layers {
            thick:f32
            for node in members[starts[l]:starts[l+1]] {thick=max(thick,size[node].y if vertical else size[node].x)}
            along[l]=at+thick*0.5
            at+=thick+GRAPH_LAYER_GAP
        }
    }
    // Across the layers: packed in order, then each pulled to the middle of its
    // neighbors as far as its layer lets it.
    across:=make([]f32,total,allocator)
    wanted:=make([]f32,total,allocator)
    for l in 0..<layers {
        row:=members[starts[l]:starts[l+1]]
        at:f32
        for node,k in row {
            if k>0 {at+=graph_gap(size,row[k-1],node,vertical)}
            across[node]=at
        }
        for node in row {across[node]-=at*0.5}
    }
    pinned:=focus-1 if focus>0 && focus<=n else -1
    for round in 0..<8 {
        down:=round%2==0
        for step in 0..<layers {
            l:=step if down else layers-1-step
            row:=members[starts[l]:starts[l+1]]
            for node in row {
                sum,weight:f32
                for k in out_start[node]..<out_start[node+1] {sum+=across[outs[k]];weight+=1}
                for k in in_start[node]..<in_start[node+1] {sum+=across[ins[k]];weight+=1}
                wanted[node]=sum/weight if weight>0 else across[node]
                if node==pinned {wanted[node]=0}
            }
            graph_pack(size,row,wanted,across,vertical)
        }
    }
    shift:=across[pinned] if pinned>=0 else 0
    at :: proc(along,across:f32,vertical:bool) -> [2]f32 {return {across,along} if vertical else {along,across}}
    for i in 0..<n {
        node:=&g.nodes[i]
        node.layer=i32(layer[i])
        node.order=i32(order[i]*2) // halves, as the order is centered
        node.goal=at(along[layer[i]],across[i]-shift,vertical)
    }
    used:=0
    for &e,i in g.edges {
        e.back=graph_edge_valid(g,e) && layer[e.to]<=layer[e.from] && e.from!=e.to
        e.bend_first,e.bend_count=0,0
        if first_passing[i]<0 {continue}
        bends:=layer[e.to]-layer[e.from]-1
        if used+bends>len(g.bends) {continue}
        for k in 0..<bends {
            node:=first_passing[i]+k
            g.bends[used+k]=at(along[vlayer[node]],across[node]-shift,vertical)
        }
        e.bend_first,e.bend_count=i32(used),i32(bends)
        used+=bends
    }
}

GRAPH_PASSING :: f32(10) // the room an edge takes where it crosses a layer

// The edges of each node both ways, as ranges of one list.
@(private)
graph_adjacency :: proc(n:int,edges:[][2]int) -> (out_start,outs,in_start,ins:[]int) {
    allocator:=context.temp_allocator
    out_start=make([]int,n+1,allocator)
    in_start=make([]int,n+1,allocator)
    for e in edges {out_start[e[0]+1]+=1;in_start[e[1]+1]+=1}
    for i in 0..<n {out_start[i+1]+=out_start[i];in_start[i+1]+=in_start[i]}
    outs=make([]int,out_start[n],allocator)
    ins=make([]int,in_start[n],allocator)
    fill_out:=slice.clone(out_start[:n],allocator)
    fill_in:=slice.clone(in_start[:n],allocator)
    for e in edges {
        outs[fill_out[e[0]]]=e[1];fill_out[e[0]]+=1
        ins[fill_in[e[1]]]=e[0];fill_in[e[1]]+=1
    }
    return
}

@(private)
graph_gap :: proc(size:[][2]f32,a,b:int,vertical:bool) -> f32 {
    return ((size[a].x+size[b].x) if vertical else (size[a].y+size[b].y))*0.5+GRAPH_NODE_GAP
}

@(private)
graph_edge_valid :: proc "contextless" (g:^Graph,e:Graph_Edge) -> bool {
    return e.from>=0 && e.to>=0 && e.from<len(g.nodes) && e.to<len(g.nodes)
}

// The layers by the longest path: what nothing points at in layer 0, each
// other node one past the farthest node that points at it, the edges that
// close a cycle turned around first. A node that only points is then moved
// down to the layer right before the nearest one it points at.
@(private)
graph_layers_longest :: proc(layer,out_start,outs,in_start,ins:[]int) {
    n:=len(layer)
    allocator:=context.temp_allocator
    // A depth-first walk marks the edges that go back to a node on the path.
    state:=make([]u8,n,allocator) // 0 not seen, 1 on the path, 2 done
    back:=make([]bool,len(outs),allocator)
    // Each node goes on the path once: n frames hold it.
    Frame :: struct {node,next:int}
    stack:=make([]Frame,n,allocator)
    walk :: proc(root:int,state:[]u8,back:[]bool,stack:[]Frame,out_start,outs:[]int) {
        if state[root]!=0 {return}
        state[root]=1
        stack[0]={root,out_start[root]}
        depth:=1
        for depth>0 {
            top:=&stack[depth-1]
            if top.next==out_start[top.node+1] {
                state[top.node]=2
                depth-=1
                continue
            }
            k:=top.next
            top.next+=1
            switch state[outs[k]] {
            case 1: back[k]=true
            case 0:
                state[outs[k]]=1
                stack[depth]={outs[k],out_start[outs[k]]}
                depth+=1
            }
        }
    }
    for i in 0..<n {if in_start[i+1]==in_start[i] {walk(i,state,back,stack,out_start,outs)}}
    for i in 0..<n {walk(i,state,back,stack,out_start,outs)}
    // Kahn over the edges that go forward.
    pending:=make([]int,n,allocator)
    for i in 0..<n {
        for k in out_start[i]..<out_start[i+1] {if !back[k] {pending[outs[k]]+=1}}
    }
    // Each node joins the queue once.
    queue:=make([]int,n,allocator)
    tail:=0
    for i in 0..<n {if pending[i]==0 {queue[tail]=i;tail+=1}}
    for head:=0;head<tail;head+=1 {
        node:=queue[head]
        for k in out_start[node]..<out_start[node+1] {
            if back[k] {continue}
            to:=outs[k]
            layer[to]=max(layer[to],layer[node]+1)
            pending[to]-=1
            if pending[to]==0 {queue[tail]=to;tail+=1}
        }
    }
    for i in 0..<n {
        if in_start[i+1]!=in_start[i] || out_start[i+1]==out_start[i] {continue}
        nearest:=max(int)
        for k in out_start[i]..<out_start[i+1] {if !back[k] {nearest=min(nearest,layer[outs[k]])}}
        if nearest!=max(int) {layer[i]=max(layer[i],nearest-1)}
    }
}

// The layers counted from focus: a node it reaches k edges away in layer k,
// one that reaches it k edges away in layer -k, the rest next to a neighbor
// already placed.
@(private)
graph_layers_from :: proc(layer:[]int,focus:int,out_start,outs,in_start,ins:[]int) {
    n:=len(layer)
    allocator:=context.temp_allocator
    placed:=make([]bool,n,allocator)
    queue:=make([]int,n,allocator) // each node joins it once a direction
    placed[focus]=true
    for direction in ([2]int{1,-1}) {
        start,list:=out_start,outs
        if direction<0 {start,list=in_start,ins}
        queue[0]=focus
        tail:=1
        for head:=0;head<tail;head+=1 {
            node:=queue[head]
            for k in start[node]..<start[node+1] {
                other:=list[k]
                if placed[other] {continue}
                placed[other]=true
                layer[other]=layer[node]+direction
                queue[tail]=other
                tail+=1
            }
        }
    }
    // Nodes neither reaches: by a placed neighbor, until none is left.
    for changed:=true;changed; {
        changed=false
        for i in 0..<n {
            if placed[i] {continue}
            for k in in_start[i]..<in_start[i+1] {
                if placed[ins[k]] {layer[i]=layer[ins[k]]+1;placed[i]=true;changed=true;break}
            }
            if placed[i] {continue}
            for k in out_start[i]..<out_start[i+1] {
                if placed[outs[k]] {layer[i]=layer[outs[k]]-1;placed[i]=true;changed=true;break}
            }
        }
    }
    top:=slice.max(layer)
    for i in 0..<n {if !placed[i] {layer[i]=top+1}}
}

// How many pairs of edges between neighboring layers cross.
@(private)
graph_crossings :: proc(edges:[][2]int,layer:[]int,order:[]f32) -> (crossings:int) {
    for a,i in edges {
        if abs(layer[a[0]]-layer[a[1]])!=1 {continue}
        // Both as going down, from the lower layer.
        a0,a1:=a[0],a[1]
        if layer[a0]>layer[a1] {a0,a1=a1,a0}
        for b in edges[i+1:] {
            b0,b1:=b[0],b[1]
            if layer[b0]>layer[b1] {b0,b1=b1,b0}
            if layer[b0]!=layer[a0] || layer[b1]!=layer[a1] || a0==b0 || a1==b1 {continue}
            if (order[a0]-order[b0])*(order[a1]-order[b1])<0 {crossings+=1}
        }
    }
    return
}

// The places across a layer nearest to wanted that keep its order and its
// gaps: the mean of packing them from the first and from the last, both of
// which keep them.
@(private)
graph_pack :: proc(size:[][2]f32,row:[]int,wanted,across:[]f32,vertical:bool) {
    if len(row)==0 {return}
    forward:=make([]f32,len(row),context.temp_allocator)
    backward:=make([]f32,len(row),context.temp_allocator)
    for node,k in row {
        forward[k]=wanted[node]
        if k>0 {forward[k]=max(forward[k],forward[k-1]+graph_gap(size,row[k-1],node,vertical))}
    }
    for k:=len(row)-1;k>=0;k-=1 {
        backward[k]=wanted[row[k]]
        if k<len(row)-1 {backward[k]=min(backward[k],backward[k+1]-graph_gap(size,row[k],row[k+1],vertical))}
    }
    for node,k in row {across[node]=(forward[k]+backward[k])*0.5}
}

// One step of the free layout: the nodes push each other, the edges pull, a
// weak pull keeps them around the middle, scaled by how warm it still is.
// held+1 is a node the pointer holds, which stays where it is put, as do
// pinned ones. Returns whether it still moves.
graph_step_free :: proc(g:^Graph,heat:^f32,held:int=0) -> (moving:bool) {
    if heat^<GRAPH_COLD {heat^=0;return false}
    n:=len(g.nodes)
    for &node in g.nodes {node.force={}}
    for i in 0..<n {
        a:=&g.nodes[i]
        for j in i+1..<n {
            b:=&g.nodes[j]
            d:=a.at-b.at
            if d=={} {d={f32(i-j)*0.37+0.1,f32(i+j)*0.13+0.1}} // two on one point part deterministically
            // Apart by their boxes: the distance between their edges counts.
            reach:=(a.size+b.size)*0.5+GRAPH_NODE_GAP
            overlap:=reach-[2]f32{abs(d.x),abs(d.y)}
            length:=math.sqrt(d.x*d.x+d.y*d.y)
            push:=d/length*GRAPH_PUSH/max(length*length,100)
            if overlap.x>0 && overlap.y>0 {
                // Boxes over each other part along the shorter way out.
                if overlap.x<overlap.y {push.x+=math.sign(d.x)*overlap.x*0.5} else {push.y+=math.sign(d.y)*overlap.y*0.5}
            }
            a.force+=push
            b.force-=push
        }
    }
    for e in g.edges {
        if !graph_edge_valid(g,e) || e.from==e.to {continue}
        a,b:=&g.nodes[e.from],&g.nodes[e.to]
        d:=b.at-a.at
        length:=max(math.sqrt(d.x*d.x+d.y*d.y),0.01)
        rest:=GRAPH_SPRING+(max(a.size.x,a.size.y)+max(b.size.x,b.size.y))*0.25
        pull:=d/length*(length-rest)*GRAPH_SPRING_PULL
        a.force+=pull
        b.force-=pull
    }
    energy:f32
    for &node,i in g.nodes {
        node.force-=node.at*GRAPH_GRAVITY
        if node.pinned || i==held-1 {node.velocity={};continue}
        node.velocity=(node.velocity+node.force*heat^)*GRAPH_DAMPING
        speed:=math.sqrt(node.velocity.x*node.velocity.x+node.velocity.y*node.velocity.y)
        if speed>GRAPH_SPEED_MAX {node.velocity*=GRAPH_SPEED_MAX/speed}
        node.at+=node.velocity
        node.goal=node.at
        energy+=speed
    }
    heat^*=GRAPH_COOLING
    return true
}

// The box around every node, in graph units.
graph_bounds :: proc(g:^Graph,goals:=false) -> (bounds:Rect,ok:bool) {
    if len(g.nodes)==0 {return}
    low:=[2]f32{max(f32),max(f32)}
    high:=-low
    for node in g.nodes {
        c:=node.goal if goals else node.at
        low=linear_min(low,c-node.size*0.5)
        high=linear_max(high,c+node.size*0.5)
    }
    return {low.x,low.y,high.x-low.x,high.y-low.y},true
}

@(private)
linear_min :: proc "contextless" (a,b:[2]f32) -> [2]f32 {return {min(a.x,b.x),min(a.y,b.y)}}
@(private)
linear_max :: proc "contextless" (a,b:[2]f32) -> [2]f32 {return {max(a.x,b.x),max(a.y,b.y)}}
