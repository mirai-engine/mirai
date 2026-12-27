package pcg_terrain

import "mirai:core"
import volume "mirai:engine/volume"
import "mirai:std/base"
import mm "mirai:std/math"
import pcg "plugins:pcg/runtime"
import terrain "plugins:terrain/runtime"

// What joins procedural placement and terrain, so that neither knows the
// other. A Pcg_Terrain_Stamp on a Pcg_Zone or a Pcg_Graph asks the terrain
// under it for one brush: once at its entity, or in dabs along the Spline of
// its entity, each time its values, its place or its shape change, and never
// again for the same ones (the hash of what it asked is saved with it, so
// opening the scene again or playing does not stamp twice). Each dab is a
// terrain.dig, which the terrain applies as any other edit: the bridge never
// writes a terrain. The bed of a road or a river is a terrain.Terrain_Conform
// on the entity of the Spline.

DABS_MAX :: 128             // of one stamp along a spline; a longer spline takes them farther apart
DAB_SPACING :: f32(0.5)     // of the radius, between the dabs along a spline
SIZE_MAX :: terrain.HEIGHT_LIMIT

Pcg_Terrain_Brush :: enum u8 {Flatten,Smooth,Raise,Lower,Noise,Paint,Carve}

@(component,description="Asks the terrain under this Pcg_Zone or Pcg_Graph for a brush, once at its entity or along its Spline, each time these values, its place or its shape change. For the bed of a road or a river, put a Terrain_Conform beside the Spline instead.")
Pcg_Terrain_Stamp :: struct {
    brush:Pcg_Terrain_Brush,
    strength:f32,                       // Raise, Lower and Noise: metres; Flatten, Smooth, Paint and Carve: a part from 0 to 1 (Carve at most 1)
    radius:f32 `mirai:"min=0,unit=m"`, // of each dab; 0: half the width of the Spline where it is widest, RADIUS_ALONE without one
    layer:i32 `mirai:"min=-1"`,         // Paint: the layer of the terrain it paints; -1: that of the material of the Spline
    applied:u64 `mirai:"readonly,hidden"`, // the hash of what it last asked the terrain for
}

PCG_TERRAIN_STAMP_DEFAULT :: Pcg_Terrain_Stamp{brush=.Flatten,strength=0.5,layer=LAYER_AUTO}
RADIUS_ALONE :: f32(4) // m
LAYER_AUTO :: i32(-1)

// What the bridge looked at last; a world copied or rolled back takes it with its tables.
@(storage)
Pcg_Terrain_Seen :: struct {
    seen:[5]core.Seen `mirai:"transient,hidden"`, // the tables of stamps, World_Transform, Spline, Volume and Pcg_Zone
    passes:u64 `mirai:"transient,hidden"`,        // the ticks it compared on
    asked:u64 `mirai:"transient,hidden"`,         // dabs it asked the terrain for
    waits:bool `mirai:"transient,hidden"`,        // a stamp waits for a terrain with the material of its Spline
}

// Why a stamp asks nothing.
Stamp_Error :: enum u8 {None,Brush,Layer,Spline}

// The brush of a dab of a stamp at a point of the world, and what is wrong with it.
pcg_terrain_brush :: proc "contextless" (s:Pcg_Terrain_Stamp,center:[3]f32,seed:u32) -> (b:terrain.Brush,error:terrain.Edit_Error) {
    b={center=center,radius=s.radius,amount=s.strength,rotation=1,hardness=0.5,falloff=.Smooth}
    switch s.brush {
    case .Flatten: b.kind,b.target=.Flatten,center.y
    case .Smooth:  b.kind=.Smooth
    case .Raise:   b.kind=.Raise
    case .Lower:   b.kind=.Lower
    case .Noise:   b.kind,b.scale,b.seed=.Noise,s.radius*0.5,seed
    case .Paint:   b.kind,b.layer=.Paint,u32(max(s.layer,0))
    case .Carve:   b.kind,b.shape=.Carve,.Sphere
    case:          return b,.Kind
    }
    if s.brush==.Paint && (s.layer<0 || s.layer>=terrain.LAYERS_MAX) {return b,.Layer}
    return b,terrain.brush_check(b)
}

// A stamp with the values it leaves to its Spline: the radius that reaches its
// edges, and for a Paint the layer that shows its material. That layer stays
// LAYER_AUTO when no terrain has it, or two have it at different places.
stamp_resolve :: proc "contextless" (s:Pcg_Terrain_Stamp,place:mm.Transform,spline:^volume.Spline,data:^terrain.Terrain_Data) -> Pcg_Terrain_Stamp {
    s:=s
    if s.radius==0 {
        if spline!=nil {
            for p in spline.points[:clamp(int(spline.count),0,volume.SPLINE_POINTS)] {s.radius=max(s.radius,p.width*0.5)}
            s.radius*=max(abs(place.scale.x),abs(place.scale.z))
        }
        if !(s.radius>0) {s.radius=RADIUS_ALONE}
    }
    if s.brush!=.Paint || s.layer!=LAYER_AUTO || spline==nil || spline.material=={} || data==nil {return s}
    for &entry in data.entries {
        for layer,i in entry.source.layers[:min(int(entry.source.layer_count),len(entry.source.layers))] {
            if layer.material!=spline.material || s.layer==i32(i) {continue}
            if s.layer!=LAYER_AUTO {
                s.layer=LAYER_AUTO
                return s
            }
            s.layer=i32(i)
        }
    }
    return s
}

@(private)
stamp_hash :: proc(s:Pcg_Terrain_Stamp,place:mm.Transform,spline:^volume.Spline,shape:volume.Volume) -> u64 {
    s:=s
    s.applied=0
    h:=base.hash64(([^]byte)(&s)[:size_of(s)])
    place:=place
    h=base.hash64(([^]byte)(&place)[:size_of(place)],h)
    shape:=shape
    h=base.hash64(([^]byte)(&shape)[:size_of(shape)],h)
    if spline!=nil {
        count:=min(int(spline.count),volume.SPLINE_POINTS)
        h=base.hash64(([^]byte)(&spline.count)[:size_of(spline.count)],h)
        h=base.hash64(([^]byte)(&spline.points[0])[:count*size_of(mm.Path_Point)],h)
    }
    return h
}

// Asks the terrain for what each stamp whose values, place or shape changed
// says: only on a tick when one of those tables changed.
@(step="fixed",loops="game editor",stage="intent",server,stale="Terrain_Data")
pcg_terrain_stamp :: proc(
    state:^Pcg_Terrain_Seen,stamps:^core.Table(Pcg_Terrain_Stamp),
    zones:^core.Table(pcg.Pcg_Zone,.Read),graphs:^core.Table(pcg.Pcg_Graph,.Read),
    worlds:^core.Table(core.World_Transform,.Read),splines:^core.Table(volume.Spline,.Read),volumes:^core.Table(volume.Volume,.Read),
    data:core.Ref(terrain.Terrain_Data),requests:^terrain.Terrain_Requests,problems:^core.Problems,
) {
    if !(core.touched(stamps,&state.seen[0]) | core.touched(worlds,&state.seen[1]) | core.touched(splines,&state.seen[2]) | core.touched(volumes,&state.seen[3]) | core.touched(zones,&state.seen[4])) && !state.waits {return}
    state.passes+=1
    state.waits=false
    dabs:[DABS_MAX]mm.Path_Point
    for row in 0..<core.count(stamps) {
        e:=core.entity_at(stamps,row)
        s:=core.at(stamps,row)
        if !core.has(zones,e) && !core.has(graphs,e) {
            core.report(problems,e,"pcg_terrain.owner","this Pcg_Terrain_Stamp asks the terrain for nothing: its entity has neither a Pcg_Zone nor a Pcg_Graph; give it one, or take the stamp away")
            continue
        }
        world,placed:=core.get(worlds,e)
        if !placed {continue}
        spline_row:=core.row_of(splines,e)
        spline:^volume.Spline=spline_row>=0?&splines.values[spline_row]:nil
        shape,_:=core.get(volumes,e)
        s=stamp_resolve(s,world.transform,spline,data.ptr)
        if s.brush==.Paint && s.layer==LAYER_AUTO {
            // A terrain that is not read yet, or gains the layer, answers later.
            if spline!=nil && spline.material!={} {
                state.waits=true
                if data.ptr==nil || len(data.entries)==0 {continue}
            }
            core.report(problems,e,"pcg_terrain.layer","this Pcg_Terrain_Stamp paints nothing: it leaves its layer to the material of its Spline, which is not that of one layer of a loaded terrain; give the Spline the material of a layer, or the stamp a layer")
            continue
        }
        h:=stamp_hash(s,world.transform,spline,shape)
        if h==s.applied {continue}
        core.edit(stamps,e).applied=h
        // The dabs: along the spline, or at the entity.
        points:=dabs[:1]
        points[0].position=world.transform.position
        if spline!=nil {
            piece:=max(s.radius*DAB_SPACING,0.25)
            n:=volume.spline_sample(spline,piece if piece<=SIZE_MAX else SIZE_MAX,dabs[:])
            if n==0 {
                core.report(problems,e,"pcg_terrain.spline","the Spline of this Pcg_Terrain_Stamp has fewer than 2 points, or one that is not a number: give it a path")
                continue
            }
            points=dabs[:n]
            for &p in points {p.position=mm.transform_point(world.transform,p.position)}
        }
        seed:=u32(base.hash_u64(h))
        for p in points {
            b,error:=pcg_terrain_brush(s,p.position,seed)
            if error==.None {error=terrain.dig(requests,b)}
            if error!=.None {
                core.report(problems,e,"pcg_terrain.brush","this Pcg_Terrain_Stamp asks the terrain for nothing: %s",terrain.edit_error_fix(error,b.kind))
                break
            }
            state.asked+=1
        }
    }
}
