package previews_editor

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:strings"
import "mirai:asset"
import "mirai:core"
import "mirai:editor"
import "mirai:editor/api"
import erender "mirai:engine/render"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/geom"
import mm "mirai:std/math"

Model_Inspect_Params :: struct {
    asset:string `mirai:"label=Path or id of a .mesh or .prefab"`,
    views:[]string `mirai:"optional,label=Up to 16 columns. Default front three_quarter side back. Also left right top head (upper third)"`,
    channel:string `mirai:"optional,label=lit (default) wire uv bounds or weights:bone_name"`,
    turntable:int `mirai:"optional,min=0,max=16,label=Evenly spaced angles from front in place of views"`,
    size:[2]int `mirai:"optional,label=Cell width and height in pixels (64 to 1024 each)"`,
    path:string `mirai:"optional,label=PNG destination under .mirai/captures by default"`,
}

Model_Inspect_Result :: struct {
    vertex_count:int `mirai:"label=Level zero cluster vertices across visible instances"`,
    triangle_count:int,
    slot_count:int,
    slots:[]string,
    bone_count:int `mirai:"label=Skin palette entries across instances"`,
    morph_count:int,
    morph_names:[]string,
    bounds_min,bounds_max,dimensions_m:mm.Vec3,
    has_uvs:bool `mirai:"label=At least one nonzero primary UV coordinate"`,
    has_skin:bool,
    max_influences:int,
    out_path:string `mirai:"label=PNG path when a renderer is available"`,
}

@(private)
model_inspect_register :: proc(s:^editor.Session) {
    defaults:=Model_Inspect_Params{size={512,512}}
    editor.api_method_register(s,{
        name="model.inspect",flags={.Read_Only,.Draws},run=model_inspect,
        summary="Measures a mesh or prefab at rest and draws a strip of studio views when a renderer is available.",
        params=type_info_of(Model_Inspect_Params),defaults=&defaults,result=type_info_of(Model_Inspect_Result),
    })
}

Model_Pose :: struct {orbit,pan:[2]f32,zoom:f32}

camera_pose_for_view :: proc(name:string) -> (pose:Model_Pose,ok:bool) {
    pose.zoom=1
    switch name {
    case "front":
    case "back": pose.orbit.x=math.PI
    case "left": pose.orbit.x=math.PI/2
    case "right","side": pose.orbit.x=-math.PI/2
    case "three_quarter": pose.orbit={math.PI/4,math.PI/12}
    case "top": pose.orbit.y=math.PI/2
    case "head": pose.zoom,pose.pan.y=3,0.30
    case: return {},false
    }
    return pose,true
}

@(private)
model_poses :: proc(p:^Model_Inspect_Params,out:^[16]Model_Pose) -> []Model_Pose {
    for n in p.size {if n<64 || n>1024 {return nil}}
    if p.turntable<0 || p.turntable>len(out) || len(p.views)>len(out) {return nil}
    if p.turntable>0 {
        for i in 0..<p.turntable {out[i]={zoom=1,orbit={2*math.PI*f32(i)/f32(p.turntable),0}}}
        return out[:p.turntable]
    }
    names:=p.views
    if len(names)==0 {names=[]string{"front","three_quarter","side","back"}}
    for name,i in names {
        pose,ok:=camera_pose_for_view(name)
        if !ok {return nil}
        out[i]=pose
    }
    return out[:len(names)]
}

Model_Data :: struct {
    result:Model_Inspect_Result,
    slots,morphs:[dynamic]string,
    vertices:[dynamic]editor.Thumbnail_Vertex,
    materials:[dynamic]erender.Material_Desc,
    matched:bool,
}

@(private)
model_point :: proc(r:^Model_Inspect_Result,p:mm.Vec3,uv:mm.Vec2) {
    if r.vertex_count==0 {r.bounds_min,r.bounds_max=p,p}
    r.bounds_min=linalg.min(r.bounds_min,p)
    r.bounds_max=linalg.max(r.bounds_max,p)
    r.dimensions_m=r.bounds_max-r.bounds_min
    r.has_uvs||=uv!={}
    r.vertex_count+=1
}

// The cooked mesh stores duplicate vertices at cluster boundaries and separate coarser levels.
inspect_mesh_metadata :: proc(m:^Model_Data,v:asset.Mesh_View,place:=mm.TRANSFORM_IDENTITY) -> bool {
    if len(v.levels)==0 {return false}
    r:=&m.result
    level:=v.levels[0]
    r.triangle_count+=int(level.triangle_count)
    r.has_skin||=len(v.skin)>0
    r.bone_count+=len(v.joints)
    for c in v.clusters[level.first_cluster:][:level.cluster_count] {
        for i in 0..<asset.cluster_vertex_count(c) {
            point:=asset.cluster_vertex(v.geometry,c,i)
            model_point(r,mm.transform_point(place,point.position),point.uv)
            if len(v.skin)>0 {
                count:=0
                for w in v.skin[c.vertex_first+i].weights {if w!=0 {count+=1}}
                r.max_influences=max(r.max_influences,count)
            }
        }
    }
    for &slot in v.slots {
        name,err:=strings.clone(base.text_get(slot.label[:]),m.slots.allocator)
        if err!=nil {return false}
        if _,e:=append(&m.slots,name);e!=nil {return false}
    }
    for &target in v.morphs {
        name,err:=strings.clone(base.text_get(target.name[:]),m.morphs.allocator)
        if err!=nil {return false}
        if _,e:=append(&m.morphs,name);e!=nil {return false}
    }
    r.slots,r.slot_count=m.slots[:],len(m.slots)
    r.morph_names,r.morph_count=m.morphs[:],len(m.morphs)
    return true
}

compute_bone_weight_colors :: proc(skin:asset.Skin_Vertex,joint:int) -> mm.Vec3 {
    w:f32
    for j,i in skin.joints {if int(j)==joint {w+=f32(skin.weights[i])/255}}
    return {w,1-abs(2*w-1),1-w}
}

compute_uv_colors :: proc(uv:mm.Vec2) -> mm.Vec3 {
    // Preserve the endpoints of the first tile so a 0..1 quad shows both gradients.
    color:=mm.Vec3{0,0,0.15}
    for x,i in uv {color[i]=x if x>=0 && x<=1 else x-math.floor(x)}
    return color
}

@(private)
model_joint :: proc(a:^host.Assets,v:asset.Mesh_View,name:string) -> int {
    file:asset.Asset
    if name=="" || len(v.skin)==0 || host.assets_file(a,v.info.skeleton,asset.KIND_SKELETON,&file)!=.None {return -1}
    defer asset.asset_close(&file)
    rig,err:=asset.skeleton_view(&file,&a.types)
    if err!=.None {return -1}
    for j,i in v.joints {
        if int(j.node)<len(rig.bones) && base.text_get(rig.bones[j.node].name[:])==name {return i}
    }
    return -1
}

@(private)
model_part :: proc(m:^Model_Data,a:^host.Assets,mesh:erender.Mesh_Renderer,place:mm.Transform,bone:string,tint:=erender.MATERIAL_VALUES_DEFAULT,slots:=erender.Material_Slots{}) -> bool {
    first:=len(m.vertices)
    if mesh.mesh=={} {
        if mesh.shape==.None {return true}
        built:geom.Mesh_Buffer
        geom.mesh_buffer_init(&built,context.temp_allocator)
        defer geom.mesh_buffer_destroy(&built)
        if !host.assets_geometry(a,{},mesh.shape,&built,true) {return false}
        for p,i in built.positions {model_point(&m.result,mm.transform_point(place,p),built.uvs[i])}
        m.result.triangle_count+=len(built.indices)/3
        if a.renderer==nil {return true}
        if editor.triangles_append(a,mesh,tint,place,max(int),&m.vertices,&m.materials,slots)!=.Added {return false}
        if bone!="" {for &v in m.vertices[first:] {v.tint={0,0,1}}}
        return true
    }
    file:asset.Asset
    if host.assets_file(a,mesh.mesh,asset.KIND_MESH,&file)!=.None {return false}
    defer asset.asset_close(&file)
    v,err:=asset.mesh_view(&file,&a.types)
    if err!=.None || !asset.mesh_check_indices(v) || !inspect_mesh_metadata(m,v,place) {return false}
    joint:=model_joint(a,v,bone)
    m.matched||=joint>=0
    if a.renderer==nil {return true}
    count:=int(v.levels[0].triangle_count)*3
    if editor.triangles_append(a,mesh,tint,place,count,&m.vertices,&m.materials,slots)!=.Added || len(m.vertices)-first!=count {return false}
    if bone!="" {
        at:=first
        for c in v.clusters[:v.levels[0].cluster_count] {
            for t in 0..<asset.cluster_triangle_count(c) {
                for i in asset.cluster_triangle(v.triangles,c,t) {
                    m.vertices[at].tint=compute_bone_weight_colors(v.skin[c.vertex_first+i],joint) if joint>=0 else {0,0,1}
                    at+=1
                }
            }
        }
    }
    return true
}

@(private)
model_prefab :: proc(m:^Model_Data,a:^host.Assets,id:base.Asset_Id,bone:string) -> bool {
    file:asset.Asset
    if host.assets_file(a,id,asset.KIND_PREFAB,&file)!=.None {return false}
    defer asset.asset_close(&file)
    v,err:=asset.scene_view(&file,&a.types)
    if err!=.None || asset.scene_view_check(v,context.temp_allocator)!=.None {return false}
    meshes,shown:=editor.document_column(&file,&v,&a.types,"Mesh_Renderer",erender.Mesh_Renderer)
    if meshes==nil {return false}
    identity:=core.TRANSFORM_IDENTITY
    locals,placed:=editor.document_column(&file,&v,&a.types,"Transform",core.Transform,&identity)
    values,tinted:=editor.document_column(&file,&v,&a.types,"Material_Values",erender.Material_Values)
    slots,slotted:=editor.document_column(&file,&v,&a.types,"Material_Slots",erender.Material_Slots)
    rows:=make(map[base.Entity_Id]int,len(v.ids),context.temp_allocator)
    for key,i in v.ids {rows[key]=i}
    hidden:=make([]bool,len(v.ids),context.temp_allocator)
    for &c in v.components {
        if c.name=="Hidden" {for i in c.entities {hidden[i]=true}}
    }
    chain:=make([]int,len(v.ids),context.temp_allocator)
    for mesh,i in meshes {
        if !shown[i] {continue}
        n:=0
        for row:=i;;row=rows[v.parents[row]] {
            if hidden[row] {n=0;break}
            chain[n]=row
            n+=1
            if v.parents[row]==0 {break}
        }
        if n==0 {continue}
        place:=mm.TRANSFORM_IDENTITY
        #reverse for row in chain[:n] {
            if placed!=nil && placed[row] {place=mm.transform_compose(place,core.to_math(locals[row]))}
        }
        tint:=erender.MATERIAL_VALUES_DEFAULT
        given:erender.Material_Slots
        if tinted!=nil && tinted[i] {tint=values[i]}
        if slotted!=nil && slotted[i] {given=slots[i]}
        if !model_part(m,a,mesh,place,bone,tint,given) {return false}
    }
    return m.result.vertex_count>0
}

// Orthographic clip coordinates. Clip before stepping so a close crop costs at most one cell per edge.
@(private)
model_line :: proc(pixels:[]u8,size:[2]int,clip:mm.Mat4,a,b:mm.Vec3) {
    p:=(clip*mm.Vec4{a.x,a.y,a.z,1}).xy
    d:=(clip*mm.Vec4{b.x,b.y,b.z,1}).xy-p
    lo,hi:=f32(0),f32(1)
    for x,i in p {
        if d[i]==0 {if abs(x)>1 {return};continue}
        l,h:=(-1-x)/d[i],(1-x)/d[i]
        lo,hi=max(lo,min(l,h)),min(hi,max(l,h))
    }
    if lo>hi {return}
    scale:=mm.Vec2{f32(size.x-1),f32(size.y-1)}*0.5
    start:=scale+(p+d*lo)*mm.Vec2{scale.x,-scale.y}
    delta:=d*(hi-lo)*mm.Vec2{scale.x,-scale.y}
    steps:=max(1,int(math.ceil(max(abs(delta.x),abs(delta.y)))))
    for i in 0..=steps {
        at:=start+delta*(f32(i)/f32(steps))
        k:=4*(clamp(int(at.y+0.5),0,size.y-1)*size.x+clamp(int(at.x+0.5),0,size.x-1))
        pixels[k],pixels[k+1],pixels[k+2],pixels[k+3]=42,220,255,255
    }
}

build_wireframe_overlay :: proc(pixels:[]u8,size:[2]int,clip:mm.Mat4,vertices:[]editor.Thumbnail_Vertex,bounds:^[2]mm.Vec3=nil) {
    if bounds==nil {
        for i:=0;i+2<len(vertices);i+=3 {
            for j in 0..<3 {model_line(pixels,size,clip,vertices[i+j].position,vertices[i+(j+1)%3].position)}
        }
    } else {
        for i in 0..<8 {
            p:=mm.Vec3{bounds[i&1].x,bounds[i>>1&1].y,bounds[i>>2&1].z}
            for axis in 0..<3 {
                if i&(1<<uint(axis))!=0 {continue}
                q:=p
                q[axis]=bounds[1][axis]
                model_line(pixels,size,clip,p,q)
            }
        }
    }
}

@(private)
model_strip :: proc(app:^host.App,m:^Model_Data,p:^Model_Inspect_Params,poses:[]Model_Pose,path:string) -> bool {
    w,h:=p.size.x,p.size.y
    pixels,err:=make([]u8,w*h*4,app.allocator)
    if err!=nil {return false}
    defer delete(pixels,app.allocator)
    image,no_image:=make([]u8,len(pixels)*len(poses),app.allocator)
    if no_image!=nil {return false}
    owned:=true
    defer if owned {delete(image,app.allocator)}
    diagnostic:=p.channel=="uv" || m.matched
    if diagnostic {
        m.materials[0]={info=asset.MATERIAL_DEFAULTS}
        for &v in m.vertices {
            v.material=0
            v.emission={}
            if p.channel=="uv" {v.tint=compute_uv_colors(v.uv0)}
        }
    }
    host.assets_commit(app.assets)
    targets:editor.Thumbnail_Targets
    defer editor.thumbnail_targets_destroy(app.renderer,&targets)
    scratch:virtual.Arena
    if virtual.arena_init_growing(&scratch)!=nil {return false}
    defer virtual.arena_destroy(&scratch)
    context.temp_allocator=virtual.arena_allocator(&scratch)
    fit:[2]mm.Vec3
    if p.channel=="bounds" {fit={m.result.bounds_min,m.result.bounds_max}}
    for pose,i in poses {
        free_all(context.temp_allocator)
        clip:mm.Mat4
        pan:=pose.pan
        if pose.zoom>1 {
            // The subject may fill the width before it fills the height.
            d:=m.result.dimensions_m
            pan.y*=d.y/max(d.y,d.x*f32(h)/f32(w),1e-6)
        }
        if !editor.thumbnail_draw(app.renderer,&targets,m.vertices[:],m.materials[:],u32(w),u32(h),pixels,fit,
            {orbit=pose.orbit,pan=pan,zoom=pose.zoom},.Albedo if diagnostic else .None,&clip) {return false}
        switch p.channel {
        case "wire": build_wireframe_overlay(pixels,p.size,clip,m.vertices[:])
        case "bounds": build_wireframe_overlay(pixels,p.size,clip,nil,&fit)
        }
        for y in 0..<h {copy(image[(y*len(poses)+i)*w*4:][:w*4],pixels[y*w*4:][:w*4])}
    }
    write:host.Png_Write
    owned=false
    host.app_png_write_start(app,&write,path,image,w*len(poses),h)
    return host.app_png_write_wait(app,&write)==nil
}

@(private)
model_inspect :: proc(s:^editor.Session,call:^api.Call) {
    p:=api.call_params(call,Model_Inspect_Params)
    storage:[16]Model_Pose
    poses:=model_poses(p,&storage)
    if len(poses)==0 {api.call_fail(call,api.INVALID_PARAMS,"Expected valid views, 0..16 angles and 64..1024 pixels per axis");return}
    bone:string
    switch p.channel {
    case "","lit","wire","uv","bounds":
    case:
        if !strings.has_prefix(p.channel,"weights:") || len(p.channel)<=8 {
            api.call_fail(call,api.INVALID_PARAMS,"Expected lit, wire, uv, bounds or weights:<bone>");return
        }
        bone=p.channel[8:]
    }
    if s.app==nil || s.app.assets==nil {api.call_fail(call,api.SERVER_ERROR,"No project assets");return}
    id,why:=editor.asset_resolve(s,p.asset,".mesh .prefab")
    if why!="" {api.call_fail(call,api.INVALID_PARAMS,why);return}
    a:=s.app.assets
    file,found:=asset.registry_find(&a.registry,id)
    if !found {api.call_fail(call,api.INVALID_PARAMS,"Unknown model");return}
    m:Model_Data
    m.slots.allocator,m.morphs.allocator=call.allocator,call.allocator
    m.vertices.allocator,m.materials.allocator=s.app.allocator,s.app.allocator
    defer delete(m.vertices)
    defer delete(m.materials)
    ok:=false
    switch file.kind {
    case asset.KIND_MESH: ok=model_part(&m,a,{mesh=id},mm.TRANSFORM_IDENTITY,bone)
    case asset.KIND_PREFAB: ok=model_prefab(&m,a,id,bone)
    }
    if !ok {api.call_fail(call,api.INVALID_PARAMS,"Could not read visible model geometry");return}
    if bone!="" && !m.matched {api.call_failf(call,api.INVALID_PARAMS,"No skin joint named %s",bone);return}
    result:=api.call_result(call,Model_Inspect_Result)
    result^=m.result
    if s.app.renderer==nil || a.renderer==nil {return}
    path,writable:=editor.api_capture_file(s,call,p.path,fmt.tprintf("model-%x-%x.png",id[0],id[1]),call.allocator)
    if !writable {return}
    if !model_strip(s.app,&m,p,poses,path) {api.call_fail(call,api.SERVER_ERROR,"Could not draw or write model strip");return}
    result.out_path=path
    api.call_image(call,path)
}
