package vfx

import "core:math/linalg"
import "core:mem"
import "core:slice"
import "mirai:core"
import erender "mirai:engine/render"
import volume "mirai:engine/volume"
import mm "mirai:std/math"

// The particles of the world fall and blow as the bodies and the foliage do:
// each one, on the GPU, with the gravity and the wind of where it is, from
// the same volumes (volume.Gravity, volume.Wind) combined as engine/volume
// combines them, and active Fluid volumes/planes (via core.World_Queries) so
// declarative Particle_Medium (.Air/.Fluid) culls particles at the water
// surface without manual game-side emitter toggling. The particles of an
// effect view are of no place: they fall with GRAVITY.

GRAVITY_VOLUMES :: 8 // the most a particle combines; past it the lowest priorities are left out
FLUID_VOLUMES :: 8   // active fluid planes/boxes and dry boxes uploaded to GPU

// particles.slang Particle_Gravity: every Gravity of the world in the order they apply.
Gpu_Gravity :: struct {
    count:[4]u32,
    volumes:[GRAVITY_VOLUMES]volume.Gpu_Volume,
    pulls:[GRAVITY_VOLUMES][4]f32,   // Down: xyz its acceleration, m/s2; Center: xyz its center
    centers:[GRAVITY_VOLUMES][4]f32, // x 1 toward a center; y its acceleration, m/s2; z its surface, m (0: as strong at any distance)
    outlines:volume.Gpu_Outlines,
}

// particles.slang Particle_Fluids: active Fluid volumes/planes and dry boxes
// in ascending priority order (last matching volume wins).
Gpu_Fluids :: struct {
    count:[4]u32,
    volumes:[FLUID_VOLUMES]volume.Gpu_Volume,
    flags:[FLUID_VOLUMES][4]u32, // x: 0 = fluid (wet), 1 = dry box (air)
    outlines:volume.Gpu_Outlines,
}

// particles.slang: what pool_prepare puts in the rows of the frame for the
// particles of the world, relative to the origin of the frame.
Gpu_Fields :: struct {
    fallback:[4]f32, // xyz the gravity where no Gravity rules
    gravity:Gpu_Gravity,
    wind:volume.Gpu_Wind,
    fluid:Gpu_Fluids,
}
#assert(offset_of(Gpu_Fields,wind)==16+16+GRAVITY_VOLUMES*(80+32)+size_of(volume.Gpu_Outlines))
#assert(offset_of(Gpu_Fields,fluid)==offset_of(Gpu_Fields,wind)+size_of(volume.Gpu_Wind))
#assert(size_of(Gpu_Fields)==offset_of(Gpu_Fields,fluid)+16+FLUID_VOLUMES*(80+16)+size_of(volume.Gpu_Outlines))

@(private="file")
fluid_volume_size :: proc "contextless" (v:volume.Volume,at:mm.Transform) -> f32 {
    switch v.shape {
    case .Unbounded,.Plane: return max(f32)
    case .Box,.Outline:
        s:=v.extents*linalg.abs(at.scale)*2
        return s.x*s.y*s.z
    case .Sphere,.Capsule,.Cylinder,.Cone:
        return volume.size(v,at)
    }
    return max(f32)
}

// The gravity, wind and fluid volumes of the world, from its fields.
fields_of :: proc(gravities:^core.Table(volume.Gravity,$A),winds:^core.Table(volume.Wind,.Read),zones:volume.Where,fluids:[]core.World_Fluid_Region=nil,problems:^core.Problems=nil) -> (f:Gpu_Fields) {
    f.fallback.xyz=volume.GRAVITY_WORLD
    if winds!=nil {f.wind=volume.gpu_wind(winds,zones,problems)}
    if gravities!=nil {
        rows:[GRAVITY_VOLUMES]i32
        n:=volume.ordered(zones,gravities,rows[:])
        g:=&f.gravity
        for i in 0..<n {
            e:=core.entity_at(gravities,int(rows[i]))
            v,at,outline,_:=volume.placed(zones,e)
            world,_:=core.get(zones.worlds,e)
            field:=core.at(gravities,int(rows[i]))
            g.volumes[i]=volume.gpu_volume(v,at,field.zone,outline,&g.outlines)
            switch field.pull {
            case .Down:
                g.pulls[i].xyz=volume.gravity_of(field,world.transform,{})
            case .Center:
                scale:=linalg.abs(world.scale)
                g.pulls[i].xyz=world.position
                g.centers[i]={1,field.acceleration,field.radius*max(scale.x,scale.y,scale.z),0}
            }
        }
        g.count.x=u32(n)
    }
    if len(fluids)>0 {
        Entry :: struct {
            region:core.World_Fluid_Region,
            v:volume.Volume,
            at:mm.Transform,
            outline:[]mm.Path_Point,
            size:f32,
        }
        entries:[FLUID_VOLUMES*2]Entry
        count:=0
        for region in fluids {
            if count>=len(entries) {break}
            v:volume.Volume
            at:mm.Transform
            outline:[]mm.Path_Point
            if region.entity!=core.NONE && zones.volumes!=nil && zones.worlds!=nil && core.has(zones.volumes,region.entity) {
                ok:bool
                v,at,outline,ok=volume.placed(zones,region.entity)
                if !ok {continue}
            } else {
                v=volume.plane() if region.plane else volume.box(region.extents)
                at={position=region.position,rotation=region.rotation==0?1:region.rotation,scale={1,1,1}}
            }
            entries[count]={region=region,v=v,at=at,outline=outline,size=fluid_volume_size(v,at)}
            count+=1
        }
        // Ascending priority; ties put larger volumes first so smaller nested volumes win.
        slice.sort_by(entries[:count],proc(a,b:Entry) -> bool {
            if a.region.priority!=b.region.priority {return a.region.priority<b.region.priority}
            return a.size>b.size
        })
        // Keep the highest-priority FLUID_VOLUMES entries.
        start:=max(count-FLUID_VOLUMES,0)
        fl:=&f.fluid
        n:=0
        for &entry in entries[start:count] {
            fl.volumes[n]=volume.gpu_volume(entry.v,entry.at,{},entry.outline,&fl.outlines)
            fl.flags[n]={1 if entry.region.dry else 0,0,0,0}
            n+=1
        }
        fl.count.x=u32(n)
    }
    return
}

// The fields of fields_of for the particles of a frame whose places are relative to origin.
fields_relative :: proc "contextless" (f:Gpu_Fields,origin:[3]f32) -> Gpu_Fields {
    f:=f
    g:=&f.gravity
    for i in 0..<min(g.count.x,GRAVITY_VOLUMES) {
        g.volumes[i]=volume.gpu_volume_relative(g.volumes[i],origin)
        if g.centers[i].x!=0 {g.pulls[i].xyz=erender.origin_point(g.pulls[i].xyz,origin)}
    }
    f.wind=volume.gpu_wind_relative(f.wind,origin)
    fl:=&f.fluid
    for i in 0..<min(fl.count.x,FLUID_VOLUMES) {
        fl.volumes[i]=volume.gpu_volume_relative(fl.volumes[i],origin)
    }
    return f
}

@(private)
fields_sync :: proc(sync:^Particle_Sync,gravities:^core.Table(volume.Gravity,.Read),
    winds:^core.Table(volume.Wind,.Read),zones:volume.Where,
    world:core.World_Read={},queries:core.Ref(core.World_Queries)={},problems:^core.Problems=nil,
) {
    touched :: proc(table:^core.Table($T,$A),seen:^core.Seen) -> bool {
        return table!=nil && core.touched(table,seen)
    }
    seen:=&sync.fields_seen
    changed:=touched(gravities,&seen[0]) | touched(winds,&seen[1]) |
        touched(zones.volumes,&seen[2]) | touched(zones.worlds,&seen[3]) |
        touched(zones.parents,&seen[4]) | touched(zones.sections,&seen[5]) |
        touched(zones.splines,&seen[6])
    regions:[FLUID_VOLUMES*2]core.World_Fluid_Region
    fluid_count:=0
    fluid_stamp:=u64(0)
    if q:=core.world_query_read(world,queries);q.fluids!=nil {
        total:int
        total,fluid_stamp=q.fluids(q.user,regions[:])
        fluid_count=min(total,len(regions))
    }
    if fluid_stamp!=sync.fields_fluid_stamp {
        sync.fields_fluid_stamp=fluid_stamp
        changed=true
    }
    if !changed && sync.fields_ready {return}
    fields:=fields_of(gravities,winds,zones,regions[:fluid_count],problems)
    if fields.gravity!=sync.fields.gravity || fields.wind!=sync.fields.wind {
        for e in sync.shown.entities {append(&sync.again,e)}
    }
    if !sync.fields_ready || mem.compare(mem.ptr_to_bytes(&fields),mem.ptr_to_bytes(&sync.fields))!=0 {
        sync.fields=fields
        sync.fields_ready=true
        sync.fields_dirty=true
    }
}

// Test the candidate analytical trajectory before applying any regional forces.
// A box around an outline is conservative, including for a tilted volume.
@(private)
fields_affect :: proc(f:^Gpu_Fields,d:^Emitter_Desc) -> bool {
    if f==nil {return false}
    gravity:=d.info.gravity!=0 && f.gravity.count.x>0
    wind:=d.info.drag!=0 && f.wind.count.x>0
    if !gravity && !wind {return false}
    center:=[3]f32{d.transform[0,3],d.transform[1,3],d.transform[2,3]}
    radius:=emitter_reach(&d.info,transform_stretch(d.transform),d.mesh_extent,linalg.length(GRAVITY),0,0)
    meets :: proc(volumes:[]volume.Gpu_Volume,center:[3]f32,radius:f32) -> bool {
        for &v in volumes {
            if v.kind.x>=volume.VOLUME_NONE {continue}
            local:[3]f32
            for row,i in v.to_local {local[i]=linalg.dot(row.xyz,center)+row.w}
            switch volume.Volume_Shape(v.kind.x) {
            case .Unbounded: return true
            case .Cone: // the shaders have none (volume.gpu_volume)
            case .Box,.Outline,.Capsule,.Cylinder:
                // Of a round one, its box.
                gap:=linalg.max(linalg.abs(local)-v.shape.xyz,[3]f32{})
                if linalg.dot(gap,gap)<=radius*radius {return true}
            case .Sphere: if linalg.length(local)<=radius+v.shape.x {return true}
            case .Plane:  if local.y<=radius {return true}
            }
        }
        return false
    }
    return gravity && meets(f.gravity.volumes[:min(f.gravity.count.x,GRAVITY_VOLUMES)],center,radius) ||
        wind && meets(f.wind.volumes[:min(f.wind.count.x,volume.WIND_VOLUMES)],center,radius)
}

// The strongest gravity (m/s2) and wind (m/s) anywhere in the fields: how far
// they can take a particle (emitter_bounds).
fields_reach :: proc "contextless" (f:^Gpu_Fields) -> (gravity,wind:f32) {
    gravity=linalg.length(f.fallback.xyz)
    g:=&f.gravity
    for i in 0..<min(g.count.x,GRAVITY_VOLUMES) {
        pull:=abs(g.centers[i].y) if g.centers[i].x!=0 else linalg.length(g.pulls[i].xyz)
        gravity=max(gravity,pull)
    }
    for i in 0..<min(f.wind.count.x,volume.WIND_VOLUMES) {
        wind=max(wind,linalg.length(f.wind.values[i].xyz))
    }
    return
}
