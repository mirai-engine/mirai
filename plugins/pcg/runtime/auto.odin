package pcg

import "core:math"
import "core:math/linalg"
import "mirai:asset"
import "mirai:core"
import render "mirai:engine/render"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"

// What a layer leaves to Pcg_Layer_Params.auto, and a source to
// Pcg_Info.cell_auto, is chosen from the size of what it places and how dense
// it is when its .pcg is edited (source_resolve), and kept in the file beside
// the values given by hand: every machine reads the same ones, and placing a
// cell never waits for a mesh. A value given by hand takes its member out.

// Metres of impostor distance a metre of the diagonal of what a layer places,
// at its widest scale: where the largest frames of an impostor
// (plugins/foliage IMPOSTOR_FOCAL over IMPOSTOR_FRAME_MAX) are as sharp as the mesh.
IMPOSTOR_DIAGONALS :: f32(19.53125)
CULL_DIAGONALS_FAR :: f32(80)   // as many of cull distance, for what an impostor shows past it
CULL_DIAGONALS_MESH :: f32(50)  // and for what its mesh shows until it is gone
CULL_AUTO_MIN :: f32(20)        // m
CULL_AUTO_MAX :: f32(1024)      // m: past it a layer says its own, or 0
CULL_UNMEASURED :: f32(200)     // m, while a layer places nothing that can be measured
IMPOSTOR_SIZE_MIN :: f32(2)     // m of diagonal: what is smaller is gone before an atlas of its own pays
DECORATION_SIZE_MAX :: f32(1.5) // m of diagonal: groundcover nobody uses one by one
MICRO_DENSITY_MIN :: f32(1)     // points per m2 from which decoration is scattered on the GPU
CELL_POINTS :: f32(100)         // placed on the CPU a chosen cell size aims at
CELL_POINTS_MICRO :: f32(16384) // and scattered on the GPU
CELL_AUTO_MIN :: f32(16)        // m
CELL_AUTO_MAX :: f32(64)

// What a layer places, at scale 1.
Measure :: struct {
    known:bool,
    mesh:bool,      // a .mesh, not a prefab, which can hold something to use
    opaque:bool,    // every material it shows is drawn whole or cut out, as an impostor is
    low,high:[3]f32,
}

measure_diagonal :: proc "contextless" (m:Measure) -> f32 {return linalg.length(m.high-m.low) if m.known else 0}

// The size of a mesh or of the visible meshes of a prefab, from their files.
asset_measure :: proc(a:^host.Assets,id:base.Asset_Id) -> (m:Measure) {
    if a==nil || id=={} {return}
    record,found:=asset.registry_find(&a.registry,id)
    if !found {return}
    file:asset.Asset
    switch record.kind {
    case asset.KIND_MESH:
        if host.assets_file(a,id,asset.KIND_MESH,&file)!=.None {return}
        defer asset.asset_close(&file)
        info,error:=asset.asset_row(&file,&a.types,"mesh",asset.Mesh_Info)
        if error!=.None || info==nil {return}
        m={known=true,mesh=true,opaque=true,low=info.bounds_min,high=info.bounds_max}
        slots:=asset.asset_rows(&file,&a.types,"slots","",asset.Material_Slot) or_else nil
        for slot in slots {m.opaque&&=material_opaque(a,slot.material)}
    case asset.KIND_PREFAB:
        if host.assets_file(a,id,asset.KIND_PREFAB,&file)!=.None {return}
        defer asset.asset_close(&file)
        m=prefab_measure(a,&file)
    }
    for v in m.low+m.high {if !finite(v) {return {}}}
    return
}

@(private)
material_opaque :: proc(a:^host.Assets,id:base.Asset_Id) -> bool {
    if id=={} {return true}
    file:asset.Asset
    if host.assets_file(a,id,asset.KIND_MATERIAL,&file)!=.None {return false}
    defer asset.asset_close(&file)
    view,error:=asset.material_view(&file,&a.types)
    return error==.None && (view.info.alpha_mode==.Opaque || view.info.alpha_mode==.Mask) && view.info.transmission<=0
}

@(private)
prefab_measure :: proc(a:^host.Assets,file:^asset.Asset) -> (m:Measure) {
    view,error:=asset.scene_view(file,&a.types)
    if error!=.None {return}
    count:=len(view.ids)
    locals:=make([]mm.Mat4,count,context.temp_allocator)
    for &l in locals {l=1}
    renderers:[]render.Mesh_Renderer
    rows:[]u32
    for &component in view.components {
        switch component.name {
        case "Transform":
            values:=asset.asset_rows(file,&a.types,component.name,asset.COLUMN_VALUE,core.Transform) or_else nil
            for value,k in values[:min(len(values),len(component.entities))] {
                if row:=int(component.entities[k]);row<count {locals[row]=mm.transform_matrix({position=value.position,rotation=value.rotation,scale=value.scale})}
            }
        case "Mesh_Renderer":
            rows=component.entities
            renderers=asset.asset_rows(file,&a.types,component.name,asset.COLUMN_VALUE,render.Mesh_Renderer) or_else nil
        }
    }
    m={opaque=true,low=max(f32),high=min(f32)}
    for renderer,k in renderers[:min(len(renderers),len(rows))] {
        at:=int(rows[k])
        if at>=count || renderer.mesh=={} {continue}
        // A mesh of a mesh, never of a prefab: this goes one deep.
        record,found:=asset.registry_find(&a.registry,renderer.mesh)
        if !found || record.kind!=asset.KIND_MESH {continue}
        part:=asset_measure(a,renderer.mesh)
        if !part.known {continue}
        // The placement of the root is that of each instance.
        placement:=mm.Mat4(1)
        for steps:=0;at>=0 && view.parents[at]!=0 && steps<=count;steps+=1 {
            placement=locals[at]*placement
            parent:=-1
            for id,row in view.ids {if id==view.parents[at] {parent=row;break}}
            at=parent
        }
        box:=mm.aabb_transform(mm.Aabb{part.low,part.high},placement)
        m.known=true
        m.low,m.high=linalg.min(m.low,box.min),linalg.max(m.high,box.max)
        m.opaque&&=part.opaque if renderer.material=={} else material_opaque(a,renderer.material)
    }
    return m if m.known else {}
}

// The values a layer leaves to auto, by what it places. tallest: the highest
// scale of its authored points, 0 without any. The layers before it already
// have theirs.
layer_derive :: proc "contextless" (s:^Pcg_Source,l:^Pcg_Layer,m:Measure,tallest:f32=0) {
    across:=l.scale[1]
    #partial switch l.kind {
    case .Authored: across=max(tallest,1)
    case .Grammar:  across=1
    }
    tall:=max(l.height[1],1) if l.kind==.Scatter || l.kind==.Cascade else 1
    diagonal:=measure_diagonal(m)
    decoration:=m.known && m.mesh && !l.collides && diagonal*across*tall<=DECORATION_SIZE_MAX && (l.kind==.Scatter || l.kind==.Cascade)
    if .Tier in l.auto {
        l.tier=.Macro
        #partial switch l.kind {
        case .Cascade:
            if parent,_:=source_layer(s,l.parent_layer);parent!=nil {l.tier=parent.tier}
        case .Scatter:
            // What stands apart, shares its points, has children or an impostor is placed on the CPU.
            alone:=l.radius==0 && l.dither_group==0 && (.Impostor in l.auto || l.impostor_distance==0)
            for &other in s.layers {alone&&=other.kind!=.Cascade || other.parent_layer!=l.id}
            if decoration && alone && l.density>=MICRO_DENSITY_MIN {l.tier=.Micro}
        }
    }
    if .Filler in l.auto {l.filler=decoration}
    if .Impostor in l.auto {
        l.impostor_distance=0
        if m.known && m.opaque && l.tier!=.Micro && l.kind!=.Grammar && diagonal*across>=IMPOSTOR_SIZE_MIN {
            l.impostor_distance=math.round(diagonal*across*IMPOSTOR_DIAGONALS)
        }
    }
    if .Cull in l.auto {
        l.cull_distance=CULL_UNMEASURED
        if m.known {
            diagonals:=CULL_DIAGONALS_FAR if l.impostor_distance>0 else CULL_DIAGONALS_MESH
            l.cull_distance=clamp(math.round(diagonal*across*tall*diagonals),CULL_AUTO_MIN,CULL_AUTO_MAX)
            if .Impostor not_in l.auto {l.cull_distance=max(l.cull_distance,2*l.impostor_distance)}
        }
    }
    // Gone before its impostor would show: it has none.
    if .Impostor in l.auto && l.cull_distance>0 && l.impostor_distance>=l.cull_distance {l.impostor_distance=0}
}

// The cell size for how dense the layers of a source are together: the power
// of two nearest to CELL_POINTS a cell, and at least what their radii ask.
cell_size_derive :: proc "contextless" (s:^Pcg_Source) -> f32 {
    placed,scattered,reach:=f32(0),f32(0),f32(0)
    for &l in s.layers {
        reach=max(reach,l.radius*l.scale[1])
        #partial switch l.kind {
        case .Scatter: if l.tier==.Micro {scattered=max(scattered,l.density)} else {placed+=l.density}
        case .Cascade: if parent,_:=source_layer(s,l.parent_layer);parent!=nil {placed+=parent.density*l.density}
        }
    }
    if !(placed>0 || scattered>0) {placed=PCG_LAYER_DEFAULT.density}
    fit :: proc "contextless" (points,density,most:f32) -> f32 {
        if !(density>0) {return most}
        return clamp(math.pow(2,math.round(math.log2(math.sqrt(points/density)))),CELL_AUTO_MIN,most)
    }
    size:=min(fit(CELL_POINTS,placed,CELL_AUTO_MAX),fit(CELL_POINTS_MICRO,scattered,CELL_SIZE_DEFAULT if scattered>0 else CELL_AUTO_MAX))
    for size<CELL_SIZE_MAX && reach>size/4 {size*=2}
    return size
}

// Gives a source the values it leaves to be chosen, and the symbols of its
// grammars the length and the size of the mesh they place. The cell size is
// chosen until a layer places an asset or a cell is painted: past it the ids
// of the points name its cells. The source is compiled again by source_compile.
source_resolve :: proc(s:^Pcg_Source,a:^host.Assets) {
    placing:=false
    for &l in s.layers {
        placing||=l.asset!={}
        m:Measure
        if l.kind==.Grammar {
            // The largest of its modules; each symbol takes its own size.
            for &def in l.grammar_symbols {
                placing||=def.asset!={}
                part:=asset_measure(a,def.asset if def.asset!={} else l.asset)
                if !part.known {continue}
                size:=part.high-part.low
                def.size=size.xy
                if def.unit_size==0 {def.unit_size=size.z}
                if measure_diagonal(part)>measure_diagonal(m) {m=part}
            }
        } else if l.auto!={} {m=asset_measure(a,l.asset)}
        if l.auto=={} {continue}
        tallest:=f32(0)
        if l.kind==.Authored {
            for &cell in s.cells {for p in cell.points {if p.layer==l.id {tallest=max(tallest,p.scale.x,p.scale.y,p.scale.z)}}}
        }
        layer_derive(s,&l,m,tallest)
    }
    if s.info.cell_auto {
        if len(s.cells)==0 {s.info.cell_size=cell_size_derive(s)}
        s.info.cell_auto=len(s.cells)==0 && !placing
    }
    source_compiled_free(s)
}
