package shapes

import "core:math"
import "core:math/linalg"
import "mirai:core"
import render "mirai:engine/render"
import volume "mirai:engine/volume"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"
import physics "plugins:physics/runtime"

// A mesh along the curve of a Spline: as many copies of it as fit the length
// of the curve, each stretched to the same share of it. Each copy is a derived
// child with the mesh and a Bend (bend.odin), which the GPU bends and which
// collides when the entity has a Collider of kind External.

@(component,description="Draws the mesh of this entity along the curve of its Spline in place of where it is, repeated as often as fits and bent to follow it: a rail, a fence, a pipe, a chain. The roll of each point of the Spline turns it around the curve. A Collider of kind External makes it collide.")
Spline_Mesh :: struct {
    scale:f32 `mirai:"min=0"`, // of the mesh
    forward:Bend_Axis,         // of the mesh: what runs along the curve
    mesh_up:Bend_Axis,         // of the mesh: what goes up; across forward
}

SPLINE_MESH_DEFAULT :: Spline_Mesh{scale=1,forward=.Negative_Z,mesh_up=.Y}
SPLINE_MESH_PIECES :: 128 // of one entity
@(private) SPLINE_MESH_STEPS :: 16 // of each span of the curve, to measure it

@(component,life="runtime",description="One copy of the mesh of a Spline_Mesh, its parent: made again from it, never saved.")
Spline_Mesh_Piece :: struct {
    index,count:u32 `mirai:"readonly"`,
    curve,look:u64 `mirai:"readonly"`, // of what it was bent and drawn from
}

@(storage)
Spline_Meshes :: struct {
    seen:[7]core.Seen,
    revision:u64 `mirai:"transient"`, // of the assets
    waiting:bool `mirai:"transient"`, // for a mesh that is still loading
}

// The pieces of a mesh length long, scaled, along the curve of a spline: 0 for one that has no curve.
spline_mesh_bends :: proc(lay:Spline_Mesh,spline:^volume.Spline,length:f32,out:^[SPLINE_MESH_PIECES]Bend) -> int {
    points:=volume.spline_points(spline)
    if len(points)==0 || !(length*lay.scale>0) {return 0}
    reached:[volume.SPLINE_POINTS*SPLINE_MESH_STEPS]f32 // m of curve up to each step
    steps:=(len(points)-1)*SPLINE_MESH_STEPS
    previous:=points[0].position
    for i in 1..=steps {
        p,_:=mm.path_at(points,(i-1)/SPLINE_MESH_STEPS,f32((i-1)%SPLINE_MESH_STEPS+1)/SPLINE_MESH_STEPS)
        reached[i]=reached[i-1]+linalg.length(p.position-previous)
        previous=p.position
    }
    if !(reached[steps]>0) {return 0}
    count:=int(clamp(math.round(reached[steps]/(length*lay.scale)),1,SPLINE_MESH_PIECES))
    share:=reached[steps]/f32(count)
    at:=0
    for i in 0..=count {
        here:=min(share*f32(i),reached[steps])
        for at<steps-1 && reached[at+1]<here {at+=1}
        between:=(here-reached[at])/max(reached[at+1]-reached[at],1e-9)
        segment,t:=at/SPLINE_MESH_STEPS,(f32(at%SPLINE_MESH_STEPS)+between)/SPLINE_MESH_STEPS
        p,_:=mm.path_at(points,segment,t)
        tangent:=mm.path_direction(points,segment,t)*share
        if i<count {out[i]={start=p.position,start_tangent=tangent,start_roll=p.roll,scale=lay.scale,forward=lay.forward,mesh_up=lay.mesh_up}}
        if i>0 {out[i-1].end,out[i-1].end_tangent,out[i-1].end_roll=p.position,tangent,p.roll}
    }
    return count
}

// Keeps the pieces of every Spline_Mesh: those there bend again when the
// curve changes, and are made again when what they show or collide with does.
@(step="fixed",loops="game editor",stage="simulate",before="shapes_update")
spline_meshes_update :: proc(
    state:^Spline_Meshes,assets:^host.Assets,commands:core.Commands,lays:^core.Table(Spline_Mesh,.Read),splines:^core.Table(volume.Spline,.Read),
    pieces:^core.Table(Spline_Mesh_Piece),bends:^core.Table(Bend),meshes:^core.Table(render.Mesh_Renderer,.Read),slots:^core.Table(render.Material_Slots,.Read),
    tints:^core.Table(render.Material_Values,.Read),colliders:^core.Table(physics.Collider,.Read),parents:^core.Table(core.Parent,.Read),
    elsewhere:^core.Table(render.Drawn_Elsewhere,.Read),problems:^core.Problems,
) {
    if state==nil || assets==nil {return}
    s:=&state.seen
    changed:=core.touched(lays,&s[0]) | core.touched(splines,&s[1]) | core.touched(pieces,&s[2]) |
             core.touched(meshes,&s[3]) | core.touched(slots,&s[4]) | core.touched(tints,&s[5]) |
             core.touched(colliders,&s[6])
    if !changed && !state.waiting && state.revision==assets.revision {return}
    state.revision=assets.revision
    waiting:=false
    defer state.waiting=waiting
    for row in 0..<core.count(pieces) {
        child:=core.entity_at(pieces,row)
        if parent,has:=core.get(parents,child);!has || !core.has(lays,parent.entity) {
            core.commands_destroy(commands,child)
            if has && core.has(elsewhere,parent.entity) {core.commands_remove(commands,parent.entity,render.Drawn_Elsewhere)}
        }
    }
    for row in 0..<core.count(lays) {
        e,lay:=core.entity_at(lays,row),core.at(lays,row)
        spline,_:=core.get(splines,e)
        shown,has_mesh:=core.get(meshes,e)
        low,high:=[3]f32{-0.5,-0.5,-0.5},[3]f32{0.5,0.5,0.5}
        if shown.mesh!={} {
            mesh:=host.assets_mesh_shown(assets,shown.mesh)
            if mesh==nil {waiting=true;continue}
            low,high=mesh.bounds_min,mesh.bounds_max
        }
        slot,has_slot:=core.get(slots,e)
        tint,has_tint:=core.get(tints,e)
        collider,collides:=core.get(colliders,e)
        if collides && (collider.kind==.Hull || collider.kind==.Mesh || collider.kind==.Heightfield || collider.kind==.Auto) {
            core.report(problems,e,"shapes.bend_collider","the entity has a Spline_Mesh and a Collider of kind %v, which collides with the mesh unbent: make it External so the bent mesh collides",collider.kind)
        }
        collides&&=collider.kind==.External
        Curve :: struct #packed {lay:Spline_Mesh,spline:volume.Spline,low,high:[3]f32}
        Look :: struct #packed {shown:render.Mesh_Renderer,slot:render.Material_Slots,tint:render.Material_Values,collider:physics.Collider,has_slot,has_tint,collides:bool}
        curve_of,look_of:=Curve{lay,spline,low,high},Look{shown,slot,tint,collider,has_slot,has_tint,collides}
        curve,look:=base.hash64(([^]byte)(&curve_of)[:size_of(Curve)]),base.hash64(([^]byte)(&look_of)[:size_of(Look)])
        have:[SPLINE_MESH_PIECES]core.Entity
        kept,count:=0,-1
        for i in 0..<core.count(pieces) {
            piece,child:=core.at(pieces,i),core.entity_at(pieces,i)
            if parent,_:=core.get(parents,child);parent.entity!=e {continue}
            if piece.look!=look || have[piece.index]!=core.NONE {core.commands_destroy(commands,child);continue}
            have[piece.index]=child
            if piece.curve==curve {kept,count=kept+1,int(piece.count)}
        }
        if kept==count {continue}
        laid:[SPLINE_MESH_PIECES]Bend
        axis:=int(lay.forward)%3
        count=has_mesh && bend_valid({scale=lay.scale,forward=lay.forward,mesh_up=lay.mesh_up})?spline_mesh_bends(lay,&spline,high[axis]-low[axis],&laid):0
        if count==0 {
            core.report(problems,e,"shapes.spline_mesh","this Spline_Mesh draws nothing: it needs a Mesh_Renderer whose mesh has length along forward, a Spline of at least 2 points with width, a scale above 0, and forward and mesh_up across each other")
            if core.has(elsewhere,e) {core.commands_remove(commands,e,render.Drawn_Elsewhere)}
        } else if !core.has(elsewhere,e) {core.commands_add(commands,e,render.Drawn_Elsewhere{})}
        for child,i in have {
            piece:=Spline_Mesh_Piece{u32(i),u32(count),curve,look}
            if i>=count {
                if child!=core.NONE {core.commands_destroy(commands,child)}
            } else if child!=core.NONE {
                core.edit(pieces,child)^=piece
                if held,_:=core.get(bends,child);held!=laid[i] {core.edit(bends,child)^=laid[i]}
            } else {
                made:=core.commands_create(commands)
                core.commands_add(commands,made,core.Parent{entity=e})
                core.commands_add(commands,made,core.TRANSFORM_IDENTITY)
                core.commands_add(commands,made,piece)
                core.commands_add(commands,made,laid[i])
                core.commands_add(commands,made,shown)
                if has_slot {core.commands_add(commands,made,slot)}
                if has_tint {core.commands_add(commands,made,tint)}
                if collides {core.commands_add(commands,made,collider)}
            }
        }
    }
}
