package asset

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "mirai:std/geom"
import mm "mirai:std/math"

// The constructor of the geometry of a mesh: importers and the meshes made at
// run time go through it, on any thread. It makes the chains of a Mesh_Source
// (mesh.odin), each level the one before with vertices contracted onto others,
// and encodes them.
//
// A body goes by collapses of edges (geom.simplify) that weigh its normals and
// uvs (MESH_SIMPLIFY_WEIGHTS) and place the vertices that stay where they cost
// least, each level to CHAIN_SHARE of the triangles of the one before, until
// they cannot go on; then it contracts to its middle and is gone, at the error
// of CHAIN_VANISH_RADII of its radius: what is gone shows more than what is
// misshapen. The seams of uvs, colors and materials keep their outline while
// that leaves room to simplify, and are crossed when it does not. Its small
// islands (leaves, blades) are a chain of their own, which prunes them
// (mesh_islands.odin): a collapse would drop them whole. A mesh of a few
// triangles that are islands (a clump of grass) reduces by them alone.
// The error of a level is the sum of those of the steps before it.

CHAIN_STEP :: f32(1.15)       // of the error of a level, the least of the next: the way a copy has to move from one to the other
CHAIN_VANISH_STEP :: f32(1.5) // the same, of the last level before the one without triangles
CHAIN_VANISH_RADII :: f32(3)
CHAIN_SHARE :: 0.5            // of the triangles of a level, what the next one aims at
CHAIN_STUCK :: f32(0.85)      // past this share a simplification is stuck
CHAIN_CLUMP_TRIANGLES :: 128  // a mesh of no more is a clump when it is islands
CHAIN_WIDE_UVS :: f32(8)      // times a texture repeats over a chain past which its uvs take 32 bits

// What the simplifier weighs of the attributes of a vertex against its place,
// which it scales to an extent of 1: the normal (x, y, z), then the uv.
MESH_SIMPLIFY_WEIGHTS :: [5]f32{0.5,0.5,0.5,1,1}

// A mesh as importers and generators give it: full vertices and what goes
// with each of them.
Mesh_Source :: struct {
    vertices:[]Vertex,     // material: the row of slots
    skin:[]Skin_Vertex,    // empty, or one per vertex
    surfaces:[]Surface_Vertex, // empty, or one per vertex: a far mesh (Has_Surface)
    morphs:[]Morph_Target, // their deltas name vertices
    morph_deltas:[]Morph_Delta,
    flags:Mesh_Flags,      // Has_Colors and Has_Uv1: the streams kept
    locked:[]bool,         // empty, or one per vertex: the levels keep it where it is, as on a border another mesh shares
}

// Where a vertex of a level is in the next level of its chain.
Chain_Target :: struct {position,normal:[3]f32,uv,uv1:[2]f32}

chain_target_of :: proc "contextless" (v:Vertex) -> Chain_Target {return {v.position,mm.normal_unpack(v.normal),v.uv,v.uv1}}

// A level of a chain before it is encoded. origins: of each vertex, the one
// of the source it is; next: the vertex of the level it goes onto, NEXT_NONE
// where that is none of them.
Chain_Level :: struct {
    vertices:[dynamic]Vertex,
    origins:[dynamic]u32,
    targets:[dynamic]Chain_Target,
    next:[dynamic]u16,
    indices:[dynamic]u32,
    error:f32,
}

@(private)
Chain :: struct {
    kind:Mesh_Chain_Kind,
    levels:[dynamic]Chain_Level,
}

// The geometry of a mesh: its chains with their levels, or with levels false
// its finest level alone and the one without triangles. indices are the
// triangles; each is of the slot its first vertex names. What it returns is in
// allocator. origins_out gets each vertex's index in source, in level order.
// Scratch from the temporary allocator; false for indices outside
// the vertices, vertices that are not finite or without memory.
mesh_chains_make :: proc(source:Mesh_Source,indices:[]u32,levels:bool,out:^Mesh_Geometry,allocator:=context.allocator,origins_out:^[dynamic]u32=nil) -> bool {
    if len(indices)==0 || len(indices)%3!=0 {return false}
    for index in indices {if int(index)>=len(source.vertices) {return false}}
    for v in source.vertices {if v.material>=MESH_MAX_SLOTS {return false}}
    if len(source.skin)!=0 && len(source.skin)!=len(source.vertices) || len(source.surfaces)!=0 && len(source.surfaces)!=len(source.vertices) || len(source.locked)!=0 && len(source.locked)!=len(source.vertices) {return false}
    if !vertices_finite(source) {return false}
    scratch:=context.temp_allocator
    positions,no_positions:=make([][3]f32,len(source.vertices),scratch)
    remap,no_remap:=make([]u32,len(source.vertices),scratch)
    if no_positions!=nil || no_remap!=nil {return false}
    for &r in remap {r=max(u32)}
    for v,at in source.vertices {positions[at]=v.position}
    middle,radius:=chain_sphere(positions,indices)
    parts:=make([dynamic]Part,scratch)
    if levels && len(source.locked)==0 && len(indices)/3<=CHAIN_CLUMP_TRIANGLES {
        chain:=Chain{kind=.Cards,levels=make([dynamic]Chain_Level,scratch)}
        first:=chain_level_first(source,indices,remap) or_return
        if made,whole:=clump_levels(&chain,first,middle,radius);!whole {return false} else if made {
            chains:=[1]Chain{chain}
            return chains_encode(source,chains[:],out,allocator,origins_out)
        }
    }
    if levels && len(source.locked)==0 {
        body,cards:=cards_split(positions,indices) or_return
        if len(body)>0 {append(&parts,Part{.Body,body})}
        if len(cards)>0 {append(&parts,Part{.Cards,cards})}
    } else {append(&parts,Part{.Body,indices})}
    chains:=make([dynamic]Chain,scratch)
    for part in parts {
        pieces:=part_split(positions,part.indices,levels && part.kind==.Body && len(source.locked)==0) or_return
        for piece in pieces {
            chain:=Chain{kind=part.kind,levels=make([dynamic]Chain_Level,scratch)}
            first:=chain_level_first(source,piece.indices,remap) or_return
            if part.kind==.Cards {
                made:=card_levels(&chain,first,middle,radius) or_return
                // Cards that make no level of their own go as a body.
                if !made {chain.kind=.Body}
            }
            if chain.kind==.Body {body_levels(&chain,source,first,levels,piece.border,middle,radius) or_return}
            if _,e:=append(&chains,chain);e!=nil {return false}
        }
    }
    return chains_encode(source,chains[:],out,allocator,origins_out)
}

// Triangles that reduce together.
@(private="file")
Part :: struct {
    kind:Mesh_Chain_Kind,
    indices:[]u32,
}

// Triangles of a level, and of each vertex of the source whether others than them name its place.
@(private="file")
Piece :: struct {
    indices:[]u32,
    border:[]bool, // nil: none
}

// Whether the places and uvs of the vertices are numbers.
vertices_finite :: proc(source:Mesh_Source) -> bool {
    uv1:=.Has_Uv1 in source.flags
    for v in source.vertices {
        if !finite(v.position.x,v.position.y,v.position.z,v.uv.x,v.uv.y) || uv1 && !finite(v.uv1.x,v.uv1.y) {return false}
    }
    return true
}

@(private="file")
chain_sphere :: proc(positions:[][3]f32,indices:[]u32) -> (middle:[3]f32,radius:f32) {
    low,high:=[3]f32{max(f32),max(f32),max(f32)},[3]f32{min(f32),min(f32),min(f32)}
    for index in indices {low,high=linalg.min(low,positions[index]),linalg.max(high,positions[index])}
    middle=(low+high)*0.5
    for index in indices {radius=max(radius,linalg.length(positions[index]-middle))}
    return
}

// The vertices indices name, in their order, as the finest level of a chain.
@(private="file")
chain_level_first :: proc(source:Mesh_Source,indices,remap:[]u32) -> (level:Chain_Level,ok:bool) {
    scratch:=context.temp_allocator
    level={vertices=make([dynamic]Vertex,scratch),origins=make([dynamic]u32,scratch),targets=make([dynamic]Chain_Target,scratch),next=make([dynamic]u16,scratch),indices=make([dynamic]u32,scratch)}
    for index in indices {
        if remap[index]==max(u32) {
            remap[index]=u32(len(level.vertices))
            _,e1:=append(&level.vertices,source.vertices[index])
            _,e2:=append(&level.origins,index)
            if e1!=nil || e2!=nil {return level,false}
        }
        if _,e:=append(&level.indices,remap[index]);e!=nil {return level,false}
    }
    for index in level.origins {remap[index]=max(u32)}
    return level,true
}

// The triangles of a part in pieces of at most MESH_LEVEL_VERTICES vertices,
// those that lie together.
@(private="file")
part_split :: proc(positions:[][3]f32,indices:[]u32,local:bool) -> (pieces:[dynamic]Piece,ok:bool) {
    scratch:=context.temp_allocator
    pieces=make([dynamic]Piece,scratch)
    seen,no_seen:=make([]u32,len(positions),scratch)
    if no_seen!=nil {return pieces,false}
    stamp:=u32(0)
    vertices_of :: proc(seen:[]u32,stamp:u32,indices:[]u32) -> (count:int) {
        for index in indices {if seen[index]!=stamp {seen[index]=stamp;count+=1}}
        return
    }
    stack:=make([dynamic][]u32,scratch)
    if local {
        batches:=body_groups(positions,indices) or_return
        for batch in batches {if _,e:=append(&pieces,Piece{indices=batch});e!=nil {return pieces,false}}
    } else {append(&stack,indices)}
    for len(stack)>0 {
        own:=pop(&stack)
        stamp+=1
        if len(own)<=3 || vertices_of(seen,stamp,own)<=MESH_LEVEL_VERTICES {
            append(&pieces,Piece{indices=own})
            continue
        }
        low,high:=[3]f32{max(f32),max(f32),max(f32)},[3]f32{min(f32),min(f32),min(f32)}
        for index in own {low,high=linalg.min(low,positions[index]),linalg.max(high,positions[index])}
        size:=high-low
        axis:=0 if size.x>=size.y && size.x>=size.z else 1 if size.y>=size.z else 2
        Keyed :: struct {at:f32,triangle:u32}
        keyed,no_keyed:=make([]Keyed,len(own)/3,scratch)
        halves,no_halves:=make([]u32,len(own),scratch)
        if no_keyed!=nil || no_halves!=nil {return pieces,false}
        for &k,t in keyed {k={positions[own[3*t]][axis]+positions[own[3*t+1]][axis]+positions[own[3*t+2]][axis],u32(t)}}
        slice.sort_by(keyed,proc(a,b:Keyed) -> bool {return a.at<b.at || a.at==b.at && a.triangle<b.triangle})
        for k,t in keyed {copy(halves[3*t:],own[3*k.triangle:][:3])}
        cut:=len(keyed)/2*3
        append(&stack,halves[cut:],halves[:cut])
    }
    if len(pieces)==1 {return pieces,true}
    // The places more than one piece names are borders.
    place_piece:=make(map[[3]f32]i32,scratch)
    for piece,p in pieces {
        for index in piece.indices {
            at:=positions[index]
            if first,known:=place_piece[at];!known {place_piece[at]=i32(p)} else if first!=i32(p) {place_piece[at]=-1}
        }
    }
    border,no_border:=make([]bool,len(positions),scratch)
    if no_border!=nil {return pieces,false}
    for piece in pieces {for index in piece.indices {border[index]=place_piece[positions[index]]==-1}}
    for &piece in pieces {piece.border=border}
    return pieces,true
}

// What the simplifier takes of vertices: their positions, their attributes
// (MESH_SIMPLIFY_WEIGHTS) and Protect where Permissive must keep a seam: where
// vertices at one place differ in anything but the normal (uv, uv1, color,
// material or the sign of the tangent).
@(private="file")
simplify_inputs :: proc(vertices:[]Vertex) -> (positions:[][3]f32,attributes:[]f32,protect:[]geom.Simplify_Vertex,ok:bool) {
    WEIGHTS :: len(MESH_SIMPLIFY_WEIGHTS)
    scratch:=context.temp_allocator
    e1,e2,e3,e4:mem.Allocator_Error
    welds:[]u32
    positions,e1=make([][3]f32,len(vertices),scratch)
    attributes,e2=make([]f32,len(vertices)*WEIGHTS,scratch)
    welds,e3=make([]u32,len(vertices),scratch)
    protect,e4=make([]geom.Simplify_Vertex,len(vertices),scratch)
    if e1!=nil || e2!=nil || e3!=nil || e4!=nil {return}
    for vertex,at in vertices {
        positions[at]=vertex.position
        normal:=mm.normal_unpack(vertex.normal)
        copy(attributes[at*WEIGHTS:],[]f32{normal.x,normal.y,normal.z,vertex.uv.x,vertex.uv.y})
    }
    geom.positions_weld(positions,0,welds)
    for first,at in welds {
        a,b:=vertices[at],vertices[first]
        if a.uv!=b.uv || a.uv1!=b.uv1 || a.color!=b.color || a.material!=b.material || (a.tangent~b.tangent)&(1<<30)!=0 {
            protect[at]+={.Protect}
            protect[first]+={.Protect}
        }
        if a.material!=b.material {protect[first]+={.Lock}}
    }
    // Every wedge on a material boundary stays put even when UV seams relax.
    for first,at in welds {
        if .Lock in protect[first] {protect[at]+={.Lock}}
    }
    return positions,attributes,protect,true
}

// The levels of a body from its finest one. border: of each vertex of the
// source, whether it stays where it is; nil: none.
@(private="file")
body_levels :: proc(chain:^Chain,source:Mesh_Source,first:Chain_Level,levels:bool,border:[]bool,middle:[3]f32,radius:f32) -> bool {
    WEIGHTS :: len(MESH_SIMPLIFY_WEIGHTS)
    scratch:=context.temp_allocator
    weights:=MESH_SIMPLIFY_WEIGHTS
    level:=first
    // Vertices keep the places skins and morph targets are bound at.
    places:=len(source.skin)==0 && len(source.morphs)==0
    for {
        stuck:=!levels || len(chain.levels)+2>=MESH_MAX_LEVELS || len(level.indices)<6
        result:geom.Simplify_Result
        moved:[]Vertex
        collapsed,simplified:[]u32
        if !stuck {
            positions,attributes,protect:=simplify_inputs(level.vertices[:]) or_return
            locks,e0:=make([]geom.Simplify_Vertex,len(level.vertices),scratch)
            moved_positions,e1:=make([][3]f32,len(level.vertices),scratch)
            moved_attributes,e2:=make([]f32,len(attributes),scratch)
            e3,e4:mem.Allocator_Error
            collapsed,e3=make([]u32,len(level.vertices),scratch)
            simplified,e4=make([]u32,len(level.indices),scratch)
            if e0!=nil || e1!=nil || e2!=nil || e3!=nil || e4!=nil {return false}
            if len(source.locked)>0 || border!=nil {
                for origin,i in level.origins {
                    if len(source.locked)>0 && source.locked[origin] || border!=nil && border[origin] {locks[i]={.Lock}}
                }
            }
            support_lock(positions,locks)
            for &l,i in locks {if .Lock in protect[i] {l+={.Lock}}}
            // Further while the level is too near the one before it: the two are one.
            for goal:=int(f64(len(level.indices)/3)*CHAIN_SHARE)*3;;goal=goal/6*3 {
                ladder:=[3]geom.Simplify_Options{{.Error_Absolute},{.Error_Absolute,.Permissive},{.Error_Absolute,.Permissive,.Error_Clamped}}
                stuck=true
                for options,rung in ladder {
                    if rung==1 {
                        for &l,i in locks {l+=protect[i]}
                    } else if rung==2 {
                        for &l in locks {l-={.Protect}}
                    }
                    failed:geom.Simplify_Error
                    result,failed=geom.simplify(simplified,level.indices[:],positions,goal,max(f32),options,attributes,weights[:],locks,
                        out_positions=moved_positions if places else nil,out_attributes=moved_attributes if places else nil,collapsed=collapsed)
                    if failed==.Out_Of_Memory {return false}
                    stuck=failed!=.None || f32(result.index_count)>f32(len(level.indices))*CHAIN_STUCK
                    if !stuck {break}
                }
                if stuck || goal<6 || result.index_count==0 || level.error+result.position_error>=level.error*CHAIN_STEP {break}
            }
            stuck||=result.index_count==0
            if !stuck {
                e5:mem.Allocator_Error
                moved,e5=make([]Vertex,len(level.vertices),scratch)
                if e5!=nil {return false}
                for v,i in level.vertices {
                    moved[i]=v
                    if !places {continue}
                    at:=moved_attributes[i*WEIGHTS:][:WEIGHTS]
                    moved[i].position=moved_positions[i]
                    if moved_positions[i]==positions[i] {continue}
                    n:=[3]f32{at[0],at[1],at[2]}
                    if linalg.length(n)>1e-6 {moved[i].normal=mm.normal_pack(linalg.normalize(n))}
                    moved[i].uv={at[3],at[4]}
                }
            }
        }
        if resize(&level.targets,len(level.vertices))!=nil || resize(&level.next,len(level.vertices))!=nil {return false}
        for v,i in level.vertices {
            level.next[i]=NEXT_NONE
            if stuck {
                level.targets[i]=chain_target_of(v)
                level.targets[i].position=middle
            } else {
                level.targets[i]=chain_target_of(moved[collapsed[i]])
                if !places {level.next[i]=u16(collapsed[i])}
            }
        }
        if _,e:=append(&chain.levels,level);e!=nil {return false}
        if stuck {break}
        following:=Chain_Level{
            vertices=make([dynamic]Vertex,scratch),origins=make([dynamic]u32,scratch),targets=make([dynamic]Chain_Target,scratch),next=make([dynamic]u16,scratch),indices=make([dynamic]u32,scratch),
            error=max(level.error+result.position_error,level.error*CHAIN_STEP,radius*1e-6),
        }
        remap,no_remap:=make([]u32,len(level.vertices),scratch)
        if no_remap!=nil {return false}
        for &r in remap {r=max(u32)}
        for index in simplified[:result.index_count] {
            if remap[index]==max(u32) {
                following.error=max(following.error,linalg.length(moved[index].position-middle)-radius)
                remap[index]=u32(len(following.vertices))
                _,e1:=append(&following.vertices,moved[index])
                _,e2:=append(&following.origins,level.origins[index])
                if e1!=nil || e2!=nil {return false}
            }
            if _,e:=append(&following.indices,remap[index]);e!=nil {return false}
        }
        level=following
    }
    return chain_vanish(chain,radius)
}

// The level without triangles that ends a chain.
@(private)
chain_vanish :: proc(chain:^Chain,radius:f32) -> bool {
    error:=chain.levels[len(chain.levels)-1].error
    _,e:=append(&chain.levels,Chain_Level{error=max(CHAIN_VANISH_RADII*radius,error*CHAIN_VANISH_STEP,1e-6)})
    return e==nil
}

// Encodes the chains of a source.
@(private="file")
chains_encode :: proc(source:Mesh_Source,chains:[]Chain,out:^Mesh_Geometry,allocator:mem.Allocator,origins_out:^[dynamic]u32) -> bool {
    scratch:=context.temp_allocator
    out^={flags=source.flags-{.Has_Surface,.Closed,.Wide_Uvs}}
    if len(source.surfaces)>0 {out.flags+={.Has_Surface,.Has_Colors}}
    made:=false
    defer if !made {mesh_geometry_delete(out,allocator)}
    // The boxes, the grid, and how many of each.
    Box :: struct {low,high:[3]f32,uv_low,uv_high,uv1_low,uv1_high:[2]f32}
    boxes,no_boxes:=make([]Box,len(chains),scratch)
    if no_boxes!=nil {return false}
    out.bounds_min,out.bounds_max=[3]f32{max(f32),max(f32),max(f32)},[3]f32{min(f32),min(f32),min(f32)}
    extent,reach:f32
    level_count:=0
    for chain,c in chains {
        b:=Box{max(f32),min(f32),max(f32),min(f32),max(f32),min(f32)}
        for level,k in chain.levels {
            level_count+=1
            for v,i in level.vertices {
                t:=level.targets[i]
                b.low,b.high=linalg.min(b.low,linalg.min(v.position,t.position)),linalg.max(b.high,linalg.max(v.position,t.position))
                b.uv_low,b.uv_high=linalg.min(b.uv_low,linalg.min(v.uv,t.uv)),linalg.max(b.uv_high,linalg.max(v.uv,t.uv))
                b.uv1_low,b.uv1_high=linalg.min(b.uv1_low,linalg.min(v.uv1,t.uv1)),linalg.max(b.uv1_high,linalg.max(v.uv1,t.uv1))
            }
            out.vertex_count+=u32(len(level.vertices))
            out.index_count+=u32(len(level.indices))
            if k==0 {out.triangle_count+=u32(len(level.indices)/3)}
        }
        boxes[c]=b
        // Every level and where it goes: what culls the mesh by its box culls none of them.
        out.bounds_min,out.bounds_max=linalg.min(out.bounds_min,b.low),linalg.max(out.bounds_max,b.high)
        for axis in 0..<3 {
            extent=max(extent,b.high[axis]-b.low[axis])
            reach=max(reach,abs(b.low[axis]),abs(b.high[axis]))
        }
        if max(b.uv_high.x-b.uv_low.x,b.uv_high.y-b.uv_low.y)>CHAIN_WIDE_UVS {out.flags+={.Wide_Uvs}}
        if .Has_Uv1 in out.flags && max(b.uv1_high.x-b.uv1_low.x,b.uv1_high.y-b.uv1_low.y)>CHAIN_WIDE_UVS {out.flags+={.Wide_Uvs}}
    }
    // The finest power of two whose MESH_GRID steps cover the widest chain, coarse enough that reach takes fewer than 2^29 of them.
    need:=max(f64(extent)/f64(MESH_GRID-2),f64(reach)/f64(1<<29),1e-12)
    step:=f32(math.ldexp(f64(1),int(math.ceil(math.log2(need)))))
    out.position_step=step
    middle:=(out.bounds_min+out.bounds_max)*0.5
    if level_count>2*len(chains) {
        if valid:=chain_transitions(chains,step,middle) or_return;!valid {
            out.flags+={.Exact_Places}
            if _,ok:=chain_transitions(chains,0,middle);!ok {return false}
            level_count,out.vertex_count,out.index_count=0,0,0
            for chain in chains {
                level_count+=len(chain.levels)
                for l in chain.levels {
                    out.vertex_count+=u32(len(l.vertices))
                    out.index_count+=u32(len(l.indices))
                }
            }
        }
    }
    e1,e2,e3:mem.Allocator_Error
    out.chains,e1=make([]Mesh_Chain,len(chains),allocator)
    out.levels,e2=make([]Mesh_Level,level_count,allocator)
    runs,no_runs:=make([dynamic]Mesh_Run,allocator)
    blocks,no_blocks:=make([dynamic]u8,allocator)
    if e1!=nil || e2!=nil || no_runs!=nil || no_blocks!=nil {return false}
    defer {out.runs,out.level_data=runs[:],blocks[:]}
    origins:[]u32
    origins,e3=make([]u32,out.vertex_count,scratch)
    skinned:=len(source.skin)>0
    if skinned {
        out.skin,e1=make([]Skin_Vertex,out.vertex_count,allocator)
        out.next,e2=make([]u16,out.vertex_count,allocator)
    }
    if e1!=nil || e2!=nil || e3!=nil {return false}
    // The numbers of the vertices: those of the finest levels first.
    numbers,no_numbers:=make([]u32,level_count,scratch)
    if no_numbers!=nil {return false}
    number:=u32(0)
    for finest in 0..<2 {
        at:=0
        for chain in chains {
            for level,k in chain.levels {
                if (k==0)==(finest==0) {
                    numbers[at]=number
                    number+=u32(len(level.vertices))
                }
                at+=1
            }
        }
    }
    at:=0
    for chain,c in chains {
        b:=boxes[c]
        out.chains[c]={kind=chain.kind,bounds_min=b.low,bounds_max=b.high,uv_min=b.uv_low,uv_size=b.uv_high-b.uv_low,uv1_min=b.uv1_low,uv1_size=b.uv1_high-b.uv1_low,first_level=u32(at),level_count=u32(len(chain.levels))}
        for axis in 0..<3 {out.chains[c].corner[axis]=i32(math.floor(f64(b.low[axis])/f64(step)))}
        for &level in chain.levels {
            l:=&out.levels[at]
            l^={error=level.error,first_vertex=numbers[at],vertex_count=u32(len(level.vertices)),index_count=u32(len(level.indices)),first_run=u32(len(runs))}
            at+=1
            if len(level.vertices)==0 {continue}
            if len(level.vertices)>MESH_LEVEL_VERTICES {return false}
            layout:=mesh_level_layout(out.flags,l.vertex_count,l.index_count)
            first:=len(blocks)
            if first+layout.size>int(max(u32)) || resize(&blocks,first+layout.size)!=nil {return false}
            l.data_offset,l.data_bytes,l.block_bytes=u32(first),u32(layout.size),u32(layout.size)
            block:=blocks[first:][:layout.size]
            level_encode(out^,out.chains[c],level,source,layout,block)
            if !level_indices_encode(level,chain.kind,mem.slice_data_cast([]u16,block[layout.indices:]),&runs) {return false}
            l.run_count=u32(len(runs))-l.first_run
            for origin,i in level.origins {
                origins[int(l.first_vertex)+i]=origin
                if skinned {out.skin[int(l.first_vertex)+i],out.next[int(l.first_vertex)+i]=source.skin[origin],level.next[i]}
            }
        }
    }
    if !morphs_follow(out,source,origins,allocator) {return false}
    if closed,known:=chains_closed(chains,step);known && closed {out.flags+={.Closed}}
    if origins_out!=nil {
        if _,e:=append(origins_out,..origins);e!=nil {return false}
    }
    made=true
    return true
}

@(private="file")
level_encode :: proc(g:Mesh_Geometry,chain:Mesh_Chain,level:Chain_Level,source:Mesh_Source,layout:Mesh_Level_Layout,block:[]u8) {
    place :: proc "contextless" (p:[3]f32,corner:[3]i32,step:f32) -> (q:[3]u16) {
        for axis in 0..<3 {q[axis]=u16(clamp(math.round(f64(p[axis])/f64(step))-f64(corner[axis]),0,MESH_GRID))}
        return
    }
    uv16 :: proc "contextless" (uv,low,size:[2]f32) -> (q:[2]u16) {
        for axis in 0..<2 {q[axis]=u16(clamp((uv[axis]-low[axis])/size[axis]*65535+0.5,0,65535)) if size[axis]>0 else 0}
        return
    }
    places:=mem.slice_data_cast([]Vertex_Place,block[:layout.attributes])
    colors:=mem.slice_data_cast([]u32,block[layout.colors:layout.surfaces])
    surfaces:=mem.slice_data_cast([]Surface_Vertex,block[layout.surfaces:layout.indices])
    wide:=.Wide_Uvs in g.flags
    for v,i in level.vertices {
        t:=level.targets[i]
        if .Exact_Places in g.flags {
            mem.slice_data_cast([][2][3]f32,block[:layout.attributes])[i]={v.position,t.position}
        } else {
            places[i]={place(v.position,chain.corner,g.position_step),place(t.position,chain.corner,g.position_step)}
        }
        next:=mm.octahedral_encode(linalg.normalize0(t.normal) if linalg.length(t.normal)>1e-6 else mm.normal_unpack(v.normal))
        snorm8 :: proc "contextless" (x:f32) -> u32 {return u32(u8(i8(math.round(clamp(x,-1,1)*127))))}
        tangent,sign:=mm.tangent_unpack(v.tangent)
        next_tangent:=snorm8(next.x)|snorm8(next.y)<<8|u32(mm.tangent_angle_pack(v.normal,tangent,sign))<<16
        if wide {
            mem.slice_data_cast([]Vertex_Attributes_Wide,block[layout.attributes:layout.uv1s])[i]={v.normal,next_tangent,v.uv,t.uv}
            if .Has_Uv1 in g.flags {mem.slice_data_cast([]Vertex_Uv1_Wide,block[layout.uv1s:layout.colors])[i]={v.uv1,t.uv1}}
        } else {
            mem.slice_data_cast([]Vertex_Attributes,block[layout.attributes:layout.uv1s])[i]={v.normal,next_tangent,uv16(v.uv,chain.uv_min,chain.uv_size),uv16(t.uv,chain.uv_min,chain.uv_size)}
            if .Has_Uv1 in g.flags {mem.slice_data_cast([]Vertex_Uv1,block[layout.uv1s:layout.colors])[i]={uv16(v.uv1,chain.uv1_min,chain.uv1_size),uv16(t.uv1,chain.uv1_min,chain.uv1_size)}}
        }
        if len(colors)>0 {colors[i]=v.color}
        if len(surfaces)>0 {surfaces[i]=source.surfaces[level.origins[i]]}
    }
}

// The triangles of a level by slot: those of a body in the order of the
// Morton code of their middles on one step every way, so those that lie
// together are together and a run of them spans as much every way; of
// cards, those of each, which follow one another, a card after another by a
// step of the golden ratio of them, so the first of them are spread over all.
@(private="file")
level_indices_encode :: proc(level:Chain_Level,kind:Mesh_Chain_Kind,out:[]u16,runs:^[dynamic]Mesh_Run) -> bool {
    Keyed :: struct {code,triangle:u32}
    scratch:=context.temp_allocator
    vertices,indices:=level.vertices[:],level.indices[:]
    low,high:=[3]f32{max(f32),max(f32),max(f32)},[3]f32{min(f32),min(f32),min(f32)}
    for v in vertices {low,high=linalg.min(low,v.position),linalg.max(high,v.position)}
    size:=high-low
    scale:=1023/max(size.x,size.y,size.z,1e-12)
    spread :: proc "contextless" (x:u32) -> u32 {
        x:=x&1023
        x=(x|x<<16)&0x030000ff
        x=(x|x<<8)&0x0300f00f
        x=(x|x<<4)&0x030c30c3
        x=(x|x<<2)&0x09249249
        return x
    }
    keyed:=make([dynamic]Keyed,scratch)
    written:=0
    for slot in u32(0)..<MESH_MAX_SLOTS {
        clear(&keyed)
        for t:=0;t+2<len(indices);t+=3 {
            if vertices[indices[t]].material!=slot {continue}
            q:=((vertices[indices[t]].position+vertices[indices[t+1]].position+vertices[indices[t+2]].position)/3-low)*scale
            code:=spread(u32(max(q.x,0)))|spread(u32(max(q.y,0)))<<1|spread(u32(max(q.z,0)))<<2
            if _,e:=append(&keyed,Keyed{code,u32(t)});e!=nil {return false}
        }
        if len(keyed)==0 {continue}
        if kind==.Cards {
            Run :: struct {first,count:int}
            cards:=make([dynamic]Run,scratch)
            for k,i in keyed {
                joined:=false
                if len(cards)>0 {
                    run:=cards[len(cards)-1]
                    for before in keyed[run.first:][:run.count] do for a in 0..<u32(3) do for b in 0..<u32(3) {joined||=indices[k.triangle+a]==indices[before.triangle+b]}
                }
                if joined {cards[len(cards)-1].count+=1} else if _,e:=append(&cards,Run{i,1});e!=nil {return false}
            }
            stride:=max(int(f32(len(cards))*0.618),1)
            for math.gcd(stride,max(len(cards),1))!=1 {stride+=1}
            spread_out:=make([dynamic]Keyed,0,len(keyed),scratch)
            for i in 0..<len(cards) {
                run:=cards[i*stride%len(cards)]
                if _,e:=append(&spread_out,..keyed[run.first:][:run.count]);e!=nil {return false}
            }
            copy(keyed[:],spread_out[:])
        } else {slice.sort_by(keyed[:],proc(a,b:Keyed) -> bool {return a.code<b.code || a.code==b.code && a.triangle<b.triangle})}
        if _,e:=append(runs,Mesh_Run{slot,u32(written),u32(len(keyed)*3)});e!=nil {return false}
        for k in keyed {
            for corner in 0..<u32(3) {
                out[written]=u16(indices[k.triangle+corner])
                written+=1
            }
        }
    }
    return written==len(indices)
}

// The deltas of each target follow the vertices of the levels: a vertex of
// several moves in each of them, quantized on the step of the largest. False
// for ranges out of the deltas, a vertex out of the source or an amount that
// is not finite.
@(private="file")
morphs_follow :: proc(g:^Mesh_Geometry,source:Mesh_Source,origins:[]u32,allocator:mem.Allocator) -> bool {
    if len(source.morphs)==0 {return true}
    for target in source.morphs {
        if u64(target.first)+u64(target.count)>u64(len(source.morph_deltas)) {return false}
    }
    largest:f32
    for d in source.morph_deltas {
        if !finite(d.position.x,d.position.y,d.position.z,d.normal.x,d.normal.y,d.normal.z,d.tangent.x,d.tangent.y,d.tangent.z) {return false}
        largest=max(largest,abs(d.position.x),abs(d.position.y),abs(d.position.z))
    }
    g.morph_step=morph_step(largest)
    error:mem.Allocator_Error
    g.morphs,error=make([]Morph_Target,len(source.morphs),allocator);if error!=nil {return false}
    deltas,no_deltas:=make([dynamic]Morph_Cluster_Delta,0,len(source.morph_deltas),allocator)
    if no_deltas!=nil {return false}
    followed:=false
    defer if !followed {delete(deltas)}
    lookup,no_lookup:=make([]i32,len(source.vertices),context.temp_allocator)
    if no_lookup!=nil {return false}
    for &at in lookup {at=-1}
    for target,t in source.morphs {
        given:=source.morph_deltas[target.first:][:target.count]
        for delta,i in given {
            if int(delta.vertex)>=len(lookup) {return false}
            lookup[delta.vertex]=i32(i)
        }
        g.morphs[t]=target
        g.morphs[t].first=u32(len(deltas))
        for origin,v in origins {
            if at:=lookup[origin];at>=0 {
                moved:=morph_quantize(given[at],g.morph_step)
                moved.vertex=u32(v)
                if _,failed:=append(&deltas,moved);failed!=nil {return false}
            }
        }
        g.morphs[t].count=u32(len(deltas))-g.morphs[t].first
        for delta in given {lookup[delta.vertex]=-1}
    }
    g.morph_deltas=deltas[:]
    followed=true
    return true
}

// Whether the finest levels are closed: welded by their places on the grid,
// every edge of a triangle is the edge of one other, which runs it the other
// way. known false without memory.
@(private="file")
chains_closed :: proc(chains:[]Chain,step:f32) -> (closed,known:bool) {
    Edge :: [2]u32
    ids:=make(map[[3]i32]u32,context.temp_allocator)
    edges:=make(map[Edge]i32,context.temp_allocator)
    for chain in chains {
        level:=chain.levels[0]
        for t:=0;t+2<len(level.indices);t+=3 {
            welded:[3]u32
            for k in 0..<3 {
                p:=level.vertices[level.indices[t+k]].position
                place:[3]i32
                for axis in 0..<3 {place[axis]=i32(math.round(f64(p[axis])/f64(step)))}
                id,seen:=ids[place]
                if !seen {id=u32(len(ids));ids[place]=id}
                welded[k]=id
            }
            if welded[0]==welded[1] || welded[1]==welded[2] || welded[0]==welded[2] {continue}
            for k in 0..<3 {edges[{welded[k],welded[(k+1)%3]}]+=1}
        }
    }
    if len(edges)==0 {return false,true}
    for edge,uses in edges {
        if uses!=1 || edges[{edge[1],edge[0]}]!=1 {return false,true}
    }
    return true,true
}

// Frees the geometry mesh_chains_make made, with the allocator it was given.
mesh_geometry_delete :: proc(g:^Mesh_Geometry,allocator:=context.allocator) {
    delete(g.chains,allocator);delete(g.levels,allocator);delete(g.runs,allocator);delete(g.level_data,allocator)
    delete(g.skin,allocator);delete(g.next,allocator);delete(g.morphs,allocator);delete(g.morph_deltas,allocator)
    g^={}
}
