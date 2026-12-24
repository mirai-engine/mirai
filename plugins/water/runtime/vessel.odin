package water

import "core:math"
import "core:math/linalg"
import "core:mem"
import "mirai:core"
import render "mirai:engine/render"
import "mirai:host"
import "mirai:std/base"
import geom "mirai:std/geom"
import mm "mirai:std/math"
import phys "plugins:physics/runtime"

// The liquid in a vessel (phys.Fluid_Vessel) and the vessel itself, drawn by their own step, apart from the
// water's bodies of the frame: a vessel has no medium of the fog and no caustics, so the eight waters the frame
// draws stay for the seas, the lakes and the rivers.
//
// The liquid is a closed solid of revolution, the inside of the vessel's profile from its floor up to the
// level the physics found for its volume, drawn with the glass of its look as the solid of a box is: what is
// behind it bends and takes its colour through the depth of liquid the view crosses, with no program of the
// water's surface (its small waves are of open water). A melt is the opaque
// metal of its look. Its wall lies VESSEL_INSET inside the vessel's, so the two glasses never share a surface.
// In clear glass the liquid's surface curves at the wall in its meniscus (vessel_meniscus): a ring of its own,
// finer than the rings of the surface, as de Gennes, Brochard-Wyart and Quere 2004 (Capillarity and Wetting
// Phenomena, sec. 2.3.2, "Shape of a Meniscus Facing a Vertical Plate") shape it against a plane wall.
//
// A Vessel_Glass on the entity draws the vessel: a shell of its material and thickness around the inside,
// from under the floor to the rim. Each solid is made again only when its profile, its level or its thickness
// changes. A liquid that moves (phys.Fluid_Motion Mechanical, Shallow or Vof) is drawn through a deformable copy
// of its solid, which the stage water_vessel_slosh writes in each frame its wave or its sheet changed: the first
// mode, or the heights of the sheet (which a volume of fluid writes from its columns); once it settles, the solid
// again. Clear glass is derived once per thickness (VESSEL_GLASSES).

@(private) VESSEL_SEGMENTS :: 48       // around a ring of a solid
@(private) VESSEL_INSET :: f32(0.0005) // m the liquid's wall lies inside the vessel's
@(private) VESSEL_IOR :: f32(1.5)      // of the clear glass of a Vessel_Glass without a material: soda-lime
@(private) VESSEL_SURFACE_RINGS :: 8   // of the free surface, for the wave of its sloshing to bend it
@(private) MENISCUS_RINGS :: 6         // of its meniscus, each half as high over the still level as the next out
@(private) VESSEL_SLOSH_STILL :: f32(1e-5) // m: a wave under it at the wall draws the solid as it was made
@(private) VESSEL_SLOSHING :: 32       // liquids a frame writes the copies of

@(component,description="Draws the walls of the Fluid_Vessel of this entity: a shell of its material, thickness thick, around the inside of its profile, from under its floor to its rim. Without a material, clear glass.")
Vessel_Glass :: struct {
    material:base.Asset_Id `mirai:"kind=.mat"`, // zero: clear glass of index 1.5
    thickness:f32 `mirai:"min=0,unit=m"`,
}

VESSEL_GLASS_DEFAULT :: Vessel_Glass{thickness=0.004}

@(private)
Vessel_Solid :: struct {
    entity:core.Entity,
    liquid,glass:base.Asset_Id, // meshes
    liquid_key,glass_key:u64,
    look:u32,  // row of the liquid's material, 0 until derived
    seen:u64,
    // The copy of the liquid that sloshes: of its mesh as the renderer has it, the wave it was written with and the
    // vertex buffer it was written in.
    pose:render.Pose_Handle,
    source:render.Mesh_Handle,
    wave:u64, // the key of the wave or the sheet it was written with
    made:u64,
}

// The surface of the sheet of shallow water of a vessel less its still level, cell by cell (phys.fluid_shallow).
@(private)
Slosh_Sheet :: [phys.SHALLOW_CELLS*phys.SHALLOW_CELLS]f32

// What the stage water_vessel_slosh writes a copy with (water_vessel_slosh.comp.slang Slosh_Params).
@(private)
Gpu_Slosh :: struct {
    rest,written,count:u32,
    points:u32,                          // of the profile
    wave:[2]f32,                         // m at the wall toward +x and +z
    radius:f32,                          // m of the free surface
    level:f32,                           // m of the still surface over the floor
    inset:f32,                           // m the liquid's wall lies inside the vessel's
    half:f32,                            // m from the axis to an edge of the grid of the sheet
    cells:u32,                           // across the grid of the sheet; 0: the two modes
    box:f32,                             // m half the depth along z of a box; 0 a solid of revolution
    wave2:[2]f32,                        // m at the wall of the second mode
    _:[2]f32,
    profile:[phys.VESSEL_POINTS][2]f32,  // radius and height over the floor
}
#assert(size_of(Gpu_Slosh)==192)

@(private)
Slosh_Job :: struct {
    pose:render.Pose_Handle,
    params:Gpu_Slosh,
    sheet:Slosh_Sheet, // read only with params.cells
    view:render.Buffer_Desc, // the sheet of a Gpu_View volume of fluid on the GPU (vof.odin), in place of sheet; no name: sheet
}

// A row of clear glass of a thickness (row 0: not derived).
@(private) Vessel_Clear :: struct {thickness:f32,row:u32}
@(private) VESSEL_GLASSES :: 8 // thicknesses of clear glass with a row of their own; past them, the closest

@(storage,life="host")
Vessel_Gpu :: struct {
    solids:[dynamic]Vessel_Solid,
    fluids:[dynamic]phys.Fluid_Info,
    frame:u64,
    clears:[VESSEL_GLASSES]Vessel_Clear, // the rows of clear glass derived, by thickness
    looks_seen:u64,
    waters_seen,properties_seen:core.Seen,
    slosh_pipeline:render.Pipeline, // 0 until a liquid sloshes
    slosh_jobs:[VESSEL_SLOSHING]Slosh_Job, // of this frame
    slosh_count:int,
}

vessel_gpu_free :: proc(state:^Vessel_Gpu) {
    delete(state.solids)
    delete(state.fluids)
    state.solids,state.fluids=nil,nil
}

// A ring of a solid of revolution: its radius and height, and the way its surface faces there in the plane
// of the axis (outward and up).
@(private)
Lathe_Ring :: struct {radius,height:f32,normal:[2]f32}

// The rings of a profile of (radius, height) points, each facing the mean of the ways of the segments that
// meet at it: a smooth wall.
@(private)
lathe_rings :: proc(points:[][2]f32,out:[]Lathe_Ring) -> int {
    count:=min(len(points),len(out))
    side :: proc(a,b:[2]f32) -> [2]f32 {return linalg.normalize0([2]f32{b.y-a.y,a.x-b.x})}
    for p,i in points[:count] {
        n:[2]f32
        if i>0 {n+=side(points[i-1],p)}
        if i<count-1 {n+=side(p,points[i+1])}
        out[i]={p.x,p.y,linalg.normalize0(n)}
    }
    return count
}

@(private)
lathe_vertex :: proc(out:^geom.Mesh_Buffer,tangents:^[dynamic][4]f32,radius,height:f32,normal:[2]f32,k:int,flat:bool,up:f32=1,box:f32=0) {
    // The seam closes on the very points it opened at.
    s,c:=math.sincos(2*math.PI*f32(k%VESSEL_SEGMENTS)/VESSEL_SEGMENTS)
    at:=[3]f32{radius*c,height,radius*s}
    // A box's ring: the circle's way pushed out to the rectangle of half sides radius and box (its corners at the
    // eighths of a turn, where a vertex takes the side along x), each side facing straight out.
    if box>0 {
        side:=max(abs(c),abs(s))
        at={radius*c/side,height,box*s/side}
        if abs(c)>=abs(s) {c,s=math.sign(c),0} else {c,s=0,math.sign(s)}
    }
    append(&out.positions,at)
    append(&out.normals,flat?[3]f32{0,up,0}:[3]f32{normal.x*c,normal.y,normal.x*s})
    append(&out.uvs,[2]f32{at.x,at.z})
    append(tangents,flat?[4]f32{1,0,0,-1}:[4]f32{-s,0,c,-1})
}

// The band of surface through rings, bottom up, counter-clockwise seen from the side its normals face;
// inward, it faces the axis (the inside of a glass).
@(private)
lathe_band :: proc(out:^geom.Mesh_Buffer,tangents:^[dynamic][4]f32,rings:[]Lathe_Ring,inward:bool,box:f32=0) {
    first:=u32(len(out.positions))
    for ring in rings {
        n:=inward?-ring.normal:ring.normal
        for k in 0..=VESSEL_SEGMENTS {lathe_vertex(out,tangents,ring.radius,ring.height,n,k,false,1,box)}
    }
    row:=u32(VESSEL_SEGMENTS+1)
    for j in 0..<u32(len(rings)-1) {
        for k in 0..<u32(VESSEL_SEGMENTS) {
            a,b:=first+j*row+k,first+(j+1)*row+k
            if inward {append(&out.indices,a,a+1,b,a+1,b+1,b)} else {append(&out.indices,a,b,a+1,a+1,b,b+1)}
        }
    }
}

// The free surface at a height, facing up: rings out to its radius, VESSEL_SURFACE_RINGS of them, for the wave of
// its sloshing to bend (water_vessel_slosh), and with a meniscus MENISCUS_RINGS more out to the wall, the last at
// its height over the level; nothing without a radius.
@(private)
lathe_surface :: proc(out:^geom.Mesh_Buffer,tangents:^[dynamic][4]f32,radius,height:f32,meniscus:Meniscus={},box:f32=0) {
    if !(radius>0) {return}
    middle:=u32(len(out.positions))
    lathe_vertex(out,tangents,0,height,{},0,true)
    curved:=meniscus.height!=0 && box==0 // a box's meniscus is left out (declared)
    flat:=radius
    if curved {flat=radius-meniscus_distance(meniscus,meniscus.height*math.pow(0.5,f32(MENISCUS_RINGS-1)))}
    for ring in 1..=VESSEL_SURFACE_RINGS {
        share:=f32(ring)/VESSEL_SURFACE_RINGS
        for k in 0..=VESSEL_SEGMENTS {lathe_vertex(out,tangents,flat*share,height,{},k,true,1,box*share)}
    }
    rings:=VESSEL_SURFACE_RINGS
    if curved {
        for i:=MENISCUS_RINGS-1;i>=0;i-=1 {
            z:=meniscus.height*math.pow(0.5,f32(i))
            n:=meniscus_normal(meniscus,z)
            for k in 0..=VESSEL_SEGMENTS {lathe_vertex(out,tangents,radius-meniscus_distance(meniscus,z),height+z,n,k,false)}
        }
        rings+=MENISCUS_RINGS
    }
    row:=u32(VESSEL_SEGMENTS+1)
    for k in 0..<u32(VESSEL_SEGMENTS) {append(&out.indices,middle,middle+2+k,middle+1+k)}
    for j in 0..<u32(rings-1) {
        for k in 0..<u32(VESSEL_SEGMENTS) {
            inner:=middle+1+j*row+k
            outer:=inner+row
            append(&out.indices,inner,outer+1,outer,inner,inner+1,outer+1)
        }
    }
}

// The meniscus of a liquid at the wall of a vessel (de Gennes, Brochard-Wyart & Quere 2004, sec. 2.3.2): its
// capillary length kappa^-1 = sqrt(sigma / (rho g)) (eq. 2.1, p. 33) and the height it rises to at the wall over the
// still level (eq. 2.20), h = sqrt(2) kappa^-1 sqrt(1 - sin theta), down where theta passes 90 degrees. Its
// contact angle on clean glass by Zisman's rule (p. 21): a liquid of a tension under the critical one of clean
// glass, about 150 mN/m, spreads on it (theta 0: water, wine, glycerol); one over it does not, and the one
// measured is mercury's, 128 to 148 degrees (Adamson & Gast 1997, Physical Chemistry of Surfaces, table X-2,
// p. 365, an advancing angle), taken at 138 for every such liquid. Zisman's rule is stated for non-polar liquids:
// for water (Adamson: "small" on glass) and the metals it is an extension, declared. g is standard gravity, not the
// world's. Zero: no meniscus.
Meniscus :: struct {length,height:f32}

GLASS_CRITICAL_TENSION :: f32(0.150)   // N/m, of clean glass
MERCURY_GLASS_ANGLE :: f32(138)        // degrees
CAPILLARY_GRAVITY :: f32(9.80665)      // m/s2, as the capillary lengths are given

vessel_meniscus :: proc "contextless" (surface_tension,density:f32) -> Meniscus {
    if !(surface_tension>0) || !(density>0) {return {}}
    length:=math.sqrt(surface_tension/(density*CAPILLARY_GRAVITY))
    theta:=f32(0) if surface_tension<GLASS_CRITICAL_TENSION else MERCURY_GLASS_ANGLE*math.PI/180
    height:=math.SQRT_TWO*length*math.sqrt(max(1-math.sin(theta),0))
    if math.cos(theta)<0 {height=-height}
    return {length,height}
}

// How far from the wall a meniscus stands at height z over the still level (between 0 and its height): its profile,
// the book's eq. 2.21 (p. 46), x(z) = kappa^-1 (acosh(2 kappa^-1 / |z|) - sqrt(4 - z^2 kappa^2)), the integral of
// eq. 2.18, 1/2 rho g z^2 = sigma (1 - cos phi), phi its slope, from where it meets the wall.
meniscus_distance :: proc "contextless" (m:Meniscus,z:f32) -> f32 {
    x :: proc "contextless" (l,z:f32) -> f32 {
        a:=abs(z)/l
        return l*(math.acosh(2/a)-math.sqrt(max(4-a*a,0)))
    }
    if m.height==0 || !(abs(z)>0) {return 0}
    return max(x(m.length,z)-x(m.length,m.height),0)
}

// The way the meniscus faces at height z, in the plane of the axis (outward and up): its slope phi from the
// level has cos phi = 1 - z^2 / (2 kappa^-2); a rising one faces in toward the axis, a sunken one out.
meniscus_normal :: proc "contextless" (m:Meniscus,z:f32) -> [2]f32 {
    if m.length==0 {return {0,1}}
    c:=clamp(1-z*z/(2*m.length*m.length),-1,1)
    s:=math.sqrt(max(1-c*c,0))
    return {-s if z>0 else s,c}
}

// A flat disc at a height, facing up or down; nothing without a radius.
@(private)
lathe_disc :: proc(out:^geom.Mesh_Buffer,tangents:^[dynamic][4]f32,radius,height:f32,up:bool,box:f32=0) {
    if !(radius>0) {return}
    middle:=u32(len(out.positions))
    y:=f32(up?1:-1)
    lathe_vertex(out,tangents,0,height,{},0,true,y)
    for k in 0..=VESSEL_SEGMENTS {lathe_vertex(out,tangents,radius,height,{},k,true,y,box)}
    for k in 0..<u32(VESSEL_SEGMENTS) {
        a:=middle+1+k
        if up {append(&out.indices,middle,a+1,a)} else {append(&out.indices,middle,a,a+1)}
    }
}

// The radius of the inside of a profile (x the radius, y the height) at a height over its floor.
@(private)
profile_radius :: proc(points:[]mm.Path_Point,height:f32) -> f32 {
    y:=height+points[0].position.y
    for i in 0..<len(points)-1 {
        a,b:=points[i].position,points[i+1].position
        if y>b.y && i<len(points)-2 {continue}
        return max(a.x+(b.x-a.x)/(b.y-a.y)*(y-a.y),0)
    }
    return points[0].position.x
}

// The solid of the liquid of a vessel, its floor at the origin: a ring at each point of the profile under the
// level and one at the level, inset by `inset`, their sides joined, the free surface on top and the floor under
// them. With a meniscus the wall goes on to where it meets it, its height over the level, as long as the vessel
// is wider than twice its reach, holds it under its rim and over its floor.
@(private)
vessel_build :: proc(points:[]mm.Path_Point,level:f32,out:^geom.Mesh_Buffer,tangents:^[dynamic][4]f32,inset:f32=0,meniscus:Meniscus={},box:f32=0) -> bool {
    if len(points)<2 || !(level>0) {return false}
    floor:=points[0].position.y
    meniscus:=meniscus
    if meniscus.height!=0 {
        reach:=meniscus_distance(meniscus,meniscus.height*math.pow(0.5,f32(MENISCUS_RINGS-1)))
        top:=level+meniscus.height
        if !(profile_radius(points,level)-inset>2*reach) || !(top>0) || top>points[len(points)-1].position.y-floor {meniscus={}}
    }
    contact:=level+meniscus.height
    profile:[phys.FLUID_PATH_POINTS+1][2]f32
    count:=0
    for p in points {
        if p.position.y-floor>=contact {break}
        profile[count]={max(p.position.x-inset,0),p.position.y-floor}
        count+=1
    }
    profile[count]={max(profile_radius(points,contact)-inset,0),contact}
    count+=1
    rings:[phys.FLUID_PATH_POINTS+1]Lathe_Ring
    n:=lathe_rings(profile[:count],rings[:])
    inner:=box>0?max(box-inset,0):0 // a box's sides along z stand upright, inset as the others
    if box>0 {meniscus={}}
    lathe_band(out,tangents,rings[:n],false,inner)
    lathe_surface(out,tangents,rings[n-1].radius,level,meniscus,inner)
    lathe_disc(out,tangents,rings[0].radius,0,false,inner)
    return true
}

// The shell of a vessel around the inside of its profile, its floor at the origin: the inside facing the axis,
// its floor facing up, a rim, the outside `thickness` farther out and its foot `thickness` under the floor.
@(private)
vessel_shell_build :: proc(points:[]mm.Path_Point,thickness:f32,out:^geom.Mesh_Buffer,tangents:^[dynamic][4]f32,box:f32=0) -> bool {
    if len(points)<2 || !(thickness>0) {return false}
    floor:=points[0].position.y
    inside,outside:[phys.FLUID_PATH_POINTS+1][2]f32
    count:=len(points)
    outside[0]={points[0].position.x+thickness,-thickness}
    for p,i in points {
        inside[i]={p.position.x,p.position.y-floor}
        outside[i+1]={p.position.x+thickness,p.position.y-floor}
    }
    rings:[phys.FLUID_PATH_POINTS+1]Lathe_Ring
    n:=lathe_rings(inside[:count],rings[:])
    outer:=box>0?box+thickness:0
    lathe_band(out,tangents,rings[:n],true,box)
    lathe_disc(out,tangents,inside[0].x,0,true,box)
    top:=inside[count-1]
    // The rim: a flat ring from the inside out, facing up (a band through two rings at one height faces up
    // when it turns inward). Of a box, its depth along z grows with it.
    lathe_band(out,tangents,{{top.x,top.y,{0,-1}},{top.x+thickness,top.y,{0,-1}}},true,box)
    n=lathe_rings(outside[:count+1],rings[:])
    lathe_band(out,tangents,rings[:n],false,outer)
    lathe_disc(out,tangents,outside[0].x,-thickness,false,outer)
    return true
}

@(private)
Solid_Build :: proc(data:rawptr,out:^geom.Mesh_Buffer,tangents:^[dynamic][4]f32) -> bool

// A mesh of a solid, made again when its key changes.
@(private)
solid_mesh :: proc(assets:^host.Assets,mesh:^base.Asset_Id,key:^u64,want:u64,label:string,build:Solid_Build,data:rawptr) {
    if mesh^!={} && key^==want {return}
    buffer:geom.Mesh_Buffer
    geom.mesh_buffer_init(&buffer,context.temp_allocator)
    tangents:=make([dynamic][4]f32,context.temp_allocator)
    id:base.Asset_Id
    if build(data,&buffer,&tangents) {
        id,_=host.assets_mesh_generate(assets,geom.mesh_buffer_view(&buffer),options={no_lods=true,tangents=tangents[:],label=label})
    }
    if mesh^!={} {host.assets_mesh_release(assets,mesh^)}
    mesh^,key^=id,want
}

@(private)
solid_add :: proc(app:^host.App,mesh:base.Asset_Id,floor:[3]f32,material:u32,entity:core.Entity,owner:string,pose:render.Pose_Handle=0,tilt:f32=0) {
    if mesh=={} || material==0 {return}
    // A box rolled by tilt about z (phys.Fluid_Desc.tilt), about its floor.
    instance,usable:=render.mesh_instance(app.assets,{mesh=mesh},mm.transform_matrix(mm.Transform{floor,mm.quat_axis_angle({0,0,1},tilt),1}))
    if !usable {return}
    instance.pose=pose
    instance.material=render.Material_Handle(material)
    instance.object_id,instance.copy_owner=u64(entity),base.name_hash(owner)
    render.instance_add(&app.extras,instance)
}

// The material of a liquid in a vessel: a still solid of glass that absorbs and scatters as its look says,
// without the program of the water's surface, whose small waves and flow are of open water; a melt, the
// opaque metal of its look.
@(private)
vessel_liquid_material :: proc(assets:^host.Assets,look:Water,optics:Surface_Optics) -> (row:u32,ok:bool) {
    if look.material!={} {return host.assets_material_row(assets,look.material),true}
    if optics.melt {return default_material(assets,look,"",optics=optics)}
    desc:=host.assets_material_values(assets,0)
    desc.roughness,desc.transmission,desc.ior,desc.thickness=0.01,1,optics.ior,1
    desc.attenuation_color,desc.attenuation_distance,desc.scatter_color=look.attenuation_color,look.attenuation_distance,look.scatter_color
    return host.assets_material_derive(assets,desc)
}

@(private)
Vessel_Made :: struct {points:[phys.FLUID_PATH_POINTS]mm.Path_Point,count:int,level,thickness,box,tilt:f32,meniscus:Meniscus}

// Each vessel of the world: the solid of its liquid with its look (none for a gas, which shows only through
// what it carries), and its glass.
@(step="render",loops="game editor",before="render_sync")
vessels_render :: proc(
    state:^Vessel_Gpu,waters:^core.Table(Water,.Read),properties:^core.Table(phys.Fluid_Properties,.Read),glasses:^core.Table(Vessel_Glass,.Read),
    physics:core.Ref(phys.Physics_State),app:^host.App,vofs:^Vof_Gpu,
) {
    state.frame+=1
    state.slosh_count=0
    defer {
        // The solids of vessels no frame drew go.
        #reverse for &s,i in state.solids {
            if s.seen==state.frame {continue}
            if s.pose!=0 {render.pose_remove(app.renderer,s.pose)}
            if app.assets!=nil {
                if s.liquid!={} {host.assets_mesh_release(app.assets,s.liquid)}
                if s.glass!={} {host.assets_mesh_release(app.assets,s.glass)}
            }
            unordered_remove(&state.solids,i)
        }
        if state.slosh_count>0 {render.frame_node(app.renderer,{stage=.Geometry,name="vessel slosh",record=slosh_record,user=state})}
    }
    if app.renderer==nil || app.assets==nil {return}
    far:=f32(1e30)
    everywhere:=mm.Aabb{{-far,-far,-far},{far,far,far}}
    total:=phys.fluids_in(physics,everywhere,state.fluids[:])
    if total>len(state.fluids) && resize(&state.fluids,total)==nil {total=phys.fluids_in(physics,everywhere,state.fluids[:])}
    total=min(total,len(state.fluids))
    // A derived row lasts while the rounds of the assets keep it: a new round, or a new look, asks again.
    if seen:=app.assets.revision+app.assets.appearance;core.touched(waters,&state.waters_seen) | core.touched(properties,&state.properties_seen) | (seen!=state.looks_seen) {
        state.looks_seen,state.clears=seen,{}
        for &s in state.solids {s.look=0}
    }
    for info in state.fluids[:total] {
        if info.desc.shape!=.Vessel {continue}
        at:=-1
        for s,i in state.solids {if s.entity==info.entity {at=i;break}}
        if at<0 {
            if _,err:=append(&state.solids,Vessel_Solid{entity=info.entity});err!=nil {continue}
            at=len(state.solids)-1
        }
        s:=&state.solids[at]
        s.seen=state.frame
        made:Vessel_Made
        made.count=phys.fluid_path(physics,info.fluid,&made.points)
        floor:=info.desc.position
        made.level=info.top-floor.y
        // A box: its half depth along z, and its roll about z, which turns its solids about their floor.
        made.box,made.tilt=info.desc.box,info.desc.tilt
        points_key:=base.hash64(mem.slice_to_bytes(made.points[:made.count]))~base.hash64(mem.ptr_to_bytes(&made.box))
        look,optics,gas:=substance_look(waters,properties,info.entity)
        glass,has_glass:=core.get(glasses,info.entity)
        // A meniscus where it is seen: in clear glass, of a liquid that is not a melt.
        if has_glass && glass.material=={} && glass.thickness>0 {
            if p,known:=core.get(properties,info.entity);known && .Melt not_in p.flags && .Gas not_in p.flags {made.meniscus=vessel_meniscus(p.surface_tension,p.density)}
        }
        if !gas {
            liquid_key:=base.hash64(mem.ptr_to_bytes(&made.level),points_key)~base.hash64(mem.ptr_to_bytes(&made.meniscus))
            solid_mesh(app.assets,&s.liquid,&s.liquid_key,liquid_key,"vessel liquid",proc(data:rawptr,out:^geom.Mesh_Buffer,tangents:^[dynamic][4]f32) -> bool {
                m:=(^Vessel_Made)(data)
                return vessel_build(m.points[:m.count],m.level,out,tangents,VESSEL_INSET,m.meniscus,m.box)
            },&made)
            if s.look==0 {s.look,_=vessel_liquid_material(app.assets,look,optics)}
            solid_add(app,s.liquid,floor,s.look,info.entity,"water",slosh_place(state,app,s,info,&made,physics,vofs),made.tilt)
        }
        if !has_glass || !(glass.thickness>0) {continue}
        made.thickness=glass.thickness
        solid_mesh(app.assets,&s.glass,&s.glass_key,base.hash64(mem.ptr_to_bytes(&made.thickness),points_key),"vessel glass",proc(data:rawptr,out:^geom.Mesh_Buffer,tangents:^[dynamic][4]f32) -> bool {
            m:=(^Vessel_Made)(data)
            return vessel_shell_build(m.points[:m.count],m.thickness,out,tangents,m.box)
        },&made)
        row:u32
        if glass.material!={} {
            row=host.assets_material_row(app.assets,glass.material)
        } else {
            // The row of its thickness, derived once; with every row taken, the one of the closest thickness.
            at,closest:=-1,-1
            for c,i in state.clears {
                if c.row!=0 && c.thickness==glass.thickness {at=i;break}
                if c.row==0 && at<0 {at=i}
                if c.row!=0 && (closest<0 || abs(c.thickness-glass.thickness)<abs(state.clears[closest].thickness-glass.thickness)) {closest=i}
            }
            if at>=0 && state.clears[at].row==0 {
                clear:=host.assets_material_values(app.assets,0)
                clear.roughness,clear.transmission,clear.ior,clear.thickness=0.01,1,VESSEL_IOR,glass.thickness
                state.clears[at].row,_=host.assets_material_derive(app.assets,clear)
                state.clears[at].thickness=glass.thickness
            }
            if at<0 {at=closest}
            if at>=0 {row=state.clears[at].row}
        }
        solid_add(app,s.glass,floor,row,info.entity,"vessel glass")
    }
}

// The copy of the liquid of a vessel to draw: written when its wave or its sheet changed or the vertex buffer was
// made again; 0 while it holds still (the solid as it was made), and the copy goes once it settles or its solid
// is made again.
@(private)
slosh_place :: proc(state:^Vessel_Gpu,app:^host.App,s:^Vessel_Solid,info:phys.Fluid_Info,made:^Vessel_Made,physics:core.Ref(phys.Physics_State),vofs:^Vof_Gpu=nil) -> render.Pose_Handle {
    // The wave at the wall, or the sheet: how far it raises the surface at most, and its key. The sheet of a
    // Gpu_View volume of fluid is on the GPU, new in each frame, and may reach the rim.
    sheet:Slosh_Sheet
    half,shallow:=phys.fluid_shallow(physics,info.fluid,&sheet)
    reach:=linalg.length(info.slosh)+linalg.length(info.slosh2)
    key:u64
    view,view_half,viewed:=vof_view_sheet(vofs,info.fluid)
    if viewed {
        half,shallow=view_half,true
        reach=max(made.points[max(made.count-1,0)].position.y-made.points[0].position.y,VESSEL_SLOSH_STILL*2)
        key=state.frame
    } else if shallow {
        reach=0
        for v in sheet {reach=max(reach,abs(v))}
        key=base.hash64(mem.slice_to_bytes(sheet[:]))
    } else {
        waves:=[2][2]f32{info.slosh,info.slosh2}
        key=base.hash64(mem.ptr_to_bytes(&waves))
    }
    sloshing:=reach>VESSEL_SLOSH_STILL && (shallow || info.slosh_radius>0)
    source,known:=render.mesh_handle(app.assets,{mesh=s.liquid})
    if s.pose!=0 && (!sloshing || !known || s.source!=source) {
        render.pose_remove(app.renderer,s.pose)
        s.pose,s.source=0,0
    }
    // A mesh whose geometry still goes to the GPU has no vertices to copy yet.
    if !sloshing || !known || render.mesh_uploading(app.renderer,source) {return 0}
    if state.slosh_pipeline==0 {state.slosh_pipeline=render.stage_pipeline(app.renderer,{stage=.Geometry,shader="water_vessel_slosh",name="vessel slosh"})}
    if state.slosh_pipeline==0 {return 0}
    fresh:=s.pose==0
    if fresh {
        pose,created:=render.deformable_create(app.renderer,source)
        if !created {return 0}
        // Never written: no key of an earlier copy may stand for it.
        s.pose,s.source,s.wave,s.made=pose,source,0,max(u64)
    }
    vertices:=render.vertices_made(app.renderer)
    if !fresh && key==s.wave && vertices==s.made {return s.pose}
    // Not written in this frame: as it was last written, unless it never was or the vertex buffer was made again.
    held:=fresh || vertices!=s.made?render.Pose_Handle(0):s.pose
    if state.slosh_count>=len(state.slosh_jobs) {return held}
    rest_min,rest_max,bounded:=render.mesh_bounds(app.renderer,source)
    // The wave raises and lowers the surface by up to its height, and slides it out along a wall that widens.
    if !bounded || !render.deformable_update(app.renderer,s.pose,rest_min-2*reach,rest_max+2*reach) {return held}
    params:=Gpu_Slosh{wave=info.slosh,wave2=info.slosh2,radius=info.slosh_radius,level=made.level,inset=VESSEL_INSET,box=made.box}
    if shallow {params.half,params.cells=half,phys.SHALLOW_CELLS}
    floor:=made.points[0].position.y
    for p in made.points[:min(made.count,phys.VESSEL_POINTS)] {
        params.profile[params.points]={p.position.x,p.position.y-floor}
        params.points+=1
    }
    job:=&state.slosh_jobs[state.slosh_count]
    job.pose,job.params,job.view=s.pose,params,view
    if shallow && !viewed {job.sheet=sheet}
    state.slosh_count+=1
    s.wave,s.made=key,vertices
    return s.pose
}

// The radius of the inside of the profile of a copy at a height over its floor (water_vessel_slosh.comp.slang
// profile_radius).
@(private)
slosh_profile_radius :: proc(params:Gpu_Slosh,height:f32) -> f32 {
    for i in 0..<int(params.points)-1 {
        a,b:=params.profile[i],params.profile[i+1]
        if height>b.y && i+2<int(params.points) {continue}
        return max(a.x+(b.x-a.x)/(b.y-a.y)*(height-a.y),0)
    }
    return params.profile[0].x
}

// Where the stage water_vessel_slosh puts a vertex of the liquid at rest, p with its normal n, and the normal it
// gives it: its twin. A vertex rises by the wave over it (past the free surface, at the rim along the same way)
// as much as it is high in the liquid, one on the wall slides along it by as much as the wall widens, and the
// free surface faces the wave.
@(private)
slosh_vertex :: proc(params:Gpu_Slosh,sheet:^Slosh_Sheet,p,n:[3]f32) -> (at,normal:[3]f32) {
    boxed:=params.box>0
    away:=boxed?abs(p.x):linalg.length(p.xz)
    under:=p.xz
    if away>params.radius && away>0 {under=p.xz*(params.radius/away)}
    if boxed {under={clamp(p.x,-params.radius,params.radius),clamp(p.z,-params.box,params.box)}}
    height:f32
    slope:[2]f32
    if params.cells>0 {
        height,slope=slosh_sheet_surface(params,sheet,p.xz)
    } else if boxed {
        height,slope=phys.slosh_surface_box(params.wave,params.wave2,params.radius,params.box,under.x,under.y)
    } else {
        height,slope=phys.slosh_surface(params.wave,params.wave2,params.radius,under.x,under.y)
    }
    share:=params.level>0?clamp(p.y/params.level,0,1):0
    at=p
    at.y+=share*height
    if wall:=max(slosh_profile_radius(params,p.y)-params.inset,0);at.y!=p.y && away>0 && away>=wall-1e-4 {
        moved:=max(away+slosh_profile_radius(params,at.y)-slosh_profile_radius(params,p.y),0)
        if boxed {at.x=p.x*(moved/away)} else {at.xz=p.xz*(moved/away)}
    }
    normal=n
    // The free surface faces up exactly; a meniscus ring, tilted even a little, keeps its own normal.
    if n.y>0.99999 {normal=linalg.normalize([3]f32{-slope.x,1,-slope.y})}
    return
}

// The height of a sheet over p from the axis, bilinear between the middles of its cells, and its slope
// (water_vessel_slosh.comp.slang sheet_surface).
@(private)
slosh_sheet_surface :: proc(params:Gpu_Slosh,sheet:^Slosh_Sheet,p:[2]f32) -> (height:f32,slope:[2]f32) {
    n:=int(params.cells)
    dx:=2*params.half/f32(n)
    f:=(p+params.half)/dx-0.5
    i0:=[2]int{clamp(int(math.floor(f.x)),0,n-2),clamp(int(math.floor(f.y)),0,n-2)}
    t:=[2]f32{clamp(f.x-f32(i0.x),0,1),clamp(f.y-f32(i0.y),0,1)}
    s00,s10:=sheet[i0.y*n+i0.x],sheet[i0.y*n+i0.x+1]
    s01,s11:=sheet[(i0.y+1)*n+i0.x],sheet[(i0.y+1)*n+i0.x+1]
    low,high:=s00+(s10-s00)*t.x,s01+(s11-s01)*t.x
    slope={((s10-s00)+((s11-s01)-(s10-s00))*t.y)/dx,(high-low)/dx}
    return low+(high-low)*t.y,slope
}

@(private)
slosh_record :: proc(pass:^render.Pass,user:rawptr) {
    state:=cast(^Vessel_Gpu)user
    if state.slosh_pipeline==0 || !render.pass_vertices_begin(pass,"vessel slosh") {return}
    render.pass_pipeline(pass,state.slosh_pipeline)
    for &job in state.slosh_jobs[:state.slosh_count] {
        written,rest,count,_,known:=render.pass_deformable(pass,job.pose)
        if !known {continue}
        job.params.rest,job.params.written,job.params.count=rest,written,count
        // The sheet, or one value the first mode never reads.
        uploaded:=job.params.cells>0?render.pass_upload(pass,4,&job.sheet,size_of(Slosh_Sheet)):render.pass_upload(pass,4,&job.sheet,size_of(f32))
        if job.view.name!="" {uploaded,_=render.pass_buffer(pass,4,job.view)}
        if uploaded && render.pass_params(pass,&job.params,size_of(Gpu_Slosh)) {render.pass_dispatch(pass,(count+63)/64)}
    }
}
