package bioforge_editor

import "core:fmt"
import "core:math/linalg"
import "core:strings"
import "mirai:asset"
import "mirai:core"
import "mirai:editor"
import "mirai:engine/render"
import "mirai:std/base"
import lib "mirai:std/anim"
import mm "mirai:std/math"
import anim "plugins:animation/runtime"
import "eval"
import importer "mirai:cook/import"
import "mirai:cook/textures"

Output :: struct {path:string,id:base.Asset_Id}
Reuse :: struct {mesh:base.Asset_Id,audit:eval.Outfit_Audit}
Bake :: struct {
    s:^editor.Session,
    types:^asset.Types,
    prefix:string,
    files:[dynamic]Output,
    bytes:[dynamic][]u8,
    skeleton:asset.Skeleton_View,
    reuse:[dynamic]Reuse,
}

output :: proc(b:^Bake,suffix:string) -> Output {
    path:=fmt.tprintf("%s%s",b.prefix,suffix)
    return {path,asset.content_id("bioforge","asset",path)}
}

stage :: proc(b:^Bake,out:Output,data:[]u8) -> bool {
    file:asset.Asset
    if asset.asset_open(&file,data)!=.None || file.blob.header.id!=out.id {return false}
    t:=b.types
    if asset.verify(&file,t,"")!="" {return false}
    switch file.blob.header.kind {
    case asset.KIND_MESH:
        v,e:=asset.mesh_view(&file,t)
        if e!=.None || !asset.mesh_skeleton_check(v,b.skeleton) {return false}
    case asset.KIND_SKELETON:
        v,e:=asset.skeleton_view(&file,t)
        if e!=.None || !asset.skeleton_check(v) {return false}
        b.skeleton=v
    case asset.KIND_TEXTURE,asset.KIND_MATERIAL,asset.KIND_PREFAB:
    case:
        v,e:=anim.character_view(&file,t)
        if e!=.None || !anim.character_check(v) {return false}
    }
    _,e:=append(&b.files,out)
    _,f:=append(&b.bytes,data)
    return e==nil && f==nil
}

document :: proc(b:^Bake,out:Output,doc:^asset.Document,err:asset.Error) -> bool {
    if err!=.None {return false}
    data,e:=asset.document_bytes(doc)
    return e==.None && stage(b,out,data)
}

Actor_Geometry :: struct {
    vertices:[]asset.Vertex,
    normals:[][3]f32,
    indices:[]u32,
    skin:[]asset.Skin_Vertex,
    morphs:[]asset.Morph_Target,
    deltas:[]asset.Morph_Delta,
    flags:asset.Mesh_Flags,
}

actor_geometry :: proc(a:^eval.Evaluated_Actor,hair:bool,head:int,s:^Actor_Geometry,
                       full_normals:=false) -> Export_Error {
    body_slots:=len(a.materials)
    if body_slots==0 || hair && (head<0 || head>=len(a.joints)) {return .Invalid}
    src:=&a.hair_mesh if hair else &a.body_mesh
    n:=len(src.positions)
    has_skin8:=!hair && len(a.body_joints8)==n && len(a.body_weights8)==n
    has_skin4:=!hair && len(a.body_skin_weights)==n && len(a.body_skin_joints)==n
    if n==0 || len(src.normals)!=n || len(src.uvs)!=n || len(src.indices)!=3*len(src.materials) ||
       (!hair && !has_skin8 && !has_skin4) {return .Invalid}
    vertices:=make([dynamic]asset.Vertex,n)
    skin:=make([dynamic]asset.Skin_Vertex,n)
    indices:=make([]u32,len(src.indices))
    if vertices==nil || skin==nil || indices==nil {return .Out_Of_Memory}
    copy(indices,src.indices[:])
    for i in indices {if int(i)>=n {return .Invalid}}
    for slot in src.materials {if int(slot)>=(1 if hair else body_slots) {return .Invalid}}
    if len(src.colors)!=0 && len(src.colors)!=n {return .Invalid}
    has_colors:=len(src.colors)==n
    for &v,i in vertices {
        normal:=src.normals[i]
        if normal-normal!={} || !(linalg.length(normal)>0) ||
           src.positions[i]-src.positions[i]!={} ||
           src.uvs[i]-src.uvs[i]!={} {return .Invalid}
        color:=mm.rgba8_pack(src.colors[i]) if has_colors else u32(0xffffffff)
        v={position=src.positions[i],normal=mm.normal_pack(normal),uv=src.uvs[i],color=color}
        if hair {skin[i].joints[0]=u16(head);skin[i].weights[0]=255}
        else if has_skin8 {
            for w,k in a.body_weights8[i] {
                if w==0 {continue}
                if int(a.body_joints8[i][k])>=len(a.joints) {return .Invalid}
                skin[i].weights[k],skin[i].joints[k]=w,a.body_joints8[i][k]
            }
        } else {
            for w,k in a.body_skin_weights[i] {
                if w==0 {continue}
                if int(a.body_skin_joints[i][k])>=len(a.joints) {return .Invalid}
                skin[i].weights[k],skin[i].joints[k]=w,u16(a.body_skin_joints[i][k])
            }
        }
    }
    if !asset.mesh_tangents(&vertices,indices,&skin,src.materials[:]) {return .Invalid}
    s^={vertices=vertices[:],indices=indices,skin=skin[:]}
    if has_colors {s.flags={.Has_Colors}}
    if full_normals {
        s.normals=make([][3]f32,len(vertices))
        if s.normals==nil {return .Out_Of_Memory}
        for index,k in indices {s.normals[index]=linalg.normalize(src.normals[src.indices[k]])}
    }
    if hair || len(a.morphs)==0 {return .None}
    // A tangent seam can give a single evaluated vertex several render vertices.
    origin:=make([]u32,len(vertices))
    if origin==nil {return .Out_Of_Memory}
    for &index,i in origin {index=u32(i)}
    for index,k in indices {origin[index]=src.indices[k]}
    if len(a.morphs)>asset.MESH_MAX_MORPHS {return .Invalid}
    s.morphs=make([]asset.Morph_Target,len(a.morphs))
    offsets:=make([][3]f32,n)
    if offsets==nil || len(s.morphs)!=len(a.morphs) {return .Out_Of_Memory}
    deltas:[dynamic]asset.Morph_Delta
    for &m,t in a.morphs {
        target:=&s.morphs[t]
        if len(m.positions)!=len(m.vertices) || m.name=="" ||
           !base.text_set(target.name[:],m.name) {return .Invalid}
        for index,k in m.vertices {
            if int(index)>=n || m.positions[k]-m.positions[k]!={} {return .Invalid}
            offsets[index]=m.positions[k]
        }
        target.first=u32(len(deltas))
        for index,i in origin {
            if offsets[index]=={} {continue}
            d:=asset.Morph_Delta{vertex=u32(i),position=offsets[index]}
            if _,e:=append(&deltas,d);e!=nil {return .Out_Of_Memory}
        }
        for index in m.vertices {offsets[index]={}}
        target.count=u32(len(deltas))-target.first
    }
    s.deltas=deltas[:]
    return .None
}

build_mesh :: proc(b:^Bake,a:^eval.Evaluated_Actor,hair:bool,rig:[]asset.Rig_Joint,
                   head:int,materials:[]string) -> bool {
    data:Actor_Geometry
    if actor_geometry(a,hair,head,&data)!=.None {return false}
    parts:[dynamic]importer.Submesh
    for at:=0;at<len(data.indices);at+=3 {
        slot:=data.vertices[data.indices[at]].material
        if int(slot)>=len(materials) {return false}
        if len(parts)==0 || parts[len(parts)-1].slot!=slot {
            part:=importer.Submesh{first_index=u32(at),slot=slot}
            if _,err:=append(&parts,part);err!=nil {return false}
        }
        parts[len(parts)-1].index_count+=3
    }
    levels:=importer.mesh_levels(data.vertices,data.indices,data.skin,parts[:],
        morphs=data.morphs,morph_deltas=data.deltas)
    if levels.failed {return false}
    out:=output(b,"_hair.mesh" if hair else ".mesh")
    desc:=asset.Mesh_Desc{id=out.id,joints=rig,skeleton=output(b,".skeleton").id}
    desc.slots=make([]asset.Material_Slot,len(materials))
    if desc.slots==nil {return false}
    for name,i in materials {
        desc.slots[i]={id=u32(i),material=output(b,fmt.tprintf("_%s.mat",name)).id}
        base.text_set(desc.slots[i].label[:],name)
    }
    if !importer.levels_geometry(levels,data.flags,&desc.geometry) {return false}
    doc:asset.Document
    return document(b,out,&doc,asset.mesh_document(&doc,b.types,desc))
}

safe_slot_name :: proc(name:string,index:int) -> string {
    if name=="" {return fmt.tprintf("slot_%d",index)}
    out:=strings.builder_make(context.temp_allocator)
    for ch in name {
        switch {
        case 'a'<=ch && ch<='z', '0'<=ch && ch<='9', ch=='_', ch=='-': strings.write_rune(&out,ch)
        case 'A'<=ch && ch<='Z': strings.write_rune(&out,ch+('a'-'A'))
        case: strings.write_byte(&out,'_')
        }
    }
    s:=strings.to_string(out)
    return s if s!="" else fmt.tprintf("slot_%d",index)
}

write_texture :: proc(b:^Bake,suffix:string,image:^eval.Evaluated_Texture,
                      options:textures.Build_Options) -> (base.Asset_Id,bool) {
    out:=output(b,suffix)
    src:=textures.rgba8(image.rgba8[:],int(image.width),int(image.height))
    options:=options
    options.encoding=.Uncompressed
    tex,err:=textures.build(src,options)
    if err!=.None {return {},false}
    defer textures.built_destroy(&tex)
    desc:=textures.built_desc(&tex,out.id,nil)
    doc:asset.Document
    if !document(b,out,&doc,asset.texture_document(&doc,b.types,desc)) {return {},false}
    return out.id,true
}

surfaces :: proc(b:^Bake,a:^eval.Evaluated_Actor,slots:[]string) -> bool {
    write_mat :: proc(b:^Bake,name:string,info:asset.Material_Info,
                      parameters:[]asset.Material_Parameter=nil) -> bool {
        out:=output(b,fmt.tprintf("_%s.mat",name))
        doc:asset.Document
        return document(b,out,&doc,asset.material_document(&doc,b.types,
                        {id=out.id,info=info,parameters=parameters}))
    }
    for &m,i in a.materials {
        slot:=slots[i]
        info:=asset.MATERIAL_DEFAULTS
        info.base_color=m.base_color
        info.opacity=m.opacity
        info.roughness=m.roughness
        info.metallic=m.metallic
        info.two_sided=m.two_sided
        switch m.alpha_mode {
        case .Opaque: info.alpha_mode=.Opaque
        case .Mask: info.alpha_mode=.Mask; info.alpha_cutoff=m.alpha_cutoff
        case .Blend: info.alpha_mode=.Blend
        }
        if m.albedo.width>0 {
            id,ok:=write_texture(b,fmt.tprintf("_%s_albedo.tex",slot),
                                 &m.albedo,{srgb=true,alpha_coverage=m.alpha_cutoff})
            if !ok {return false}
            info.maps.base_color.texture=id
        }
        if m.orm.width>0 {
            id,ok:=write_texture(b,fmt.tprintf("_%s_orm.tex",slot),&m.orm,{})
            if !ok {return false}
            info.maps.metallic_roughness.texture=id
            info.maps.occlusion.texture=id
        }
        if m.normal.width>0 {
            id,ok:=write_texture(b,fmt.tprintf("_%s_normal.tex",slot),
                                 &m.normal,{normal_map=true})
            if !ok {return false}
            info.maps.normal.texture=id
            info.normal_scale=m.normal_scale
        }
        parameters:[]asset.Material_Parameter
        iris,gain:=asset.Material_Parameter{components=3},asset.Material_Parameter{components=3}
        if m.iris_uv.z>0 {
            base.text_set(info.program[:],"BioForge_Eye")
            base.text_set(iris.name[:],"iris_uv")
            base.text_set(gain.name[:],"iris_gain")
            for value,k in m.iris_uv {iris.value[k]=f64(value)}
            for value,k in m.iris_gain {gain.value[k]=f64(value)}
            parameters={iris,gain}
        }
        if !write_mat(b,slot,info,parameters) {return false}
    }
    if len(a.hair_mesh.positions)==0 {return true}
    hair_info:=asset.MATERIAL_DEFAULTS
    base.text_set(hair_info.program[:],"Hair_Fiber")
    hair_params:[]asset.Material_Parameter
    if a.hair_is_cards {
        hair_info.base_color={1,1,1}
        hair_info.alpha_cutoff=0.33
        id,ok:=write_texture(b,"_hair.tex",&a.hair_albedo,
                             {srgb=true,alpha_coverage=hair_info.alpha_cutoff})
        if !ok {return false}
        hair_info.maps.base_color.texture=id
        hair_info.alpha_mode=.Mask
        hair_info.two_sided=true
        hair_info.roughness=0.58
    } else {
        if a.hair_albedo.width>0 {
            hair_info.base_color={1,1,1}
            id,ok:=write_texture(b,"_hair_albedo.tex",&a.hair_albedo,{srgb=true})
            if !ok {return false}
            hair_info.maps.base_color.texture=id
        } else {
            hair_info.base_color=mm.srgb_to_linear(a.hair_color)
        }
        if a.hair_orm.width>0 {
            id,ok:=write_texture(b,"_hair_orm.tex",&a.hair_orm,{})
            if !ok {return false}
            hair_info.maps.metallic_roughness.texture=id
            hair_info.maps.occlusion.texture=id
        }
        if a.hair_normal.width>0 {
            id,ok:=write_texture(b,"_hair_normal.tex",&a.hair_normal,{normal_map=true})
            if !ok {return false}
            hair_info.maps.normal.texture=id
        }
        hair_info.roughness=1.0 if a.hair_orm.width>0 else 0.36
        hair_info.metallic=1.0 if a.hair_orm.width>0 else 0.0
        param :: proc(name:string,v:f64) -> (p:asset.Material_Parameter) {
            p.components=1
            base.text_set(p.name[:],name)
            p.value[0]=v
            return
        }
        root_dark:=0.0 if a.hair_albedo.width>0 else 0.42
        p_arr:=[5]asset.Material_Parameter{
            param("primary_roughness",0.34 if a.hair_albedo.width>0 else 0.26),
            param("secondary_roughness",0.48 if a.hair_albedo.width>0 else 0.42),
            param("secondary_weight",0.48),
            param("backscatter",0.42),
            param("root_darkening",root_dark),
        }
        hair_params=p_arr[:]
        return write_mat(b,"hair",hair_info,hair_params)
    }
    return write_mat(b,"hair",hair_info)
}

rig_build :: proc(b:^Bake,a:^eval.Evaluated_Actor) -> (rig:[]asset.Rig_Joint,head:int,ok:bool) {
    head=-1
    out:=output(b,".skeleton")
    desc:=asset.Skeleton_Desc{id=out.id}
    desc.bones=make([]asset.Skeleton_Bone,len(a.joints))
    desc.sockets=make([]asset.Skeleton_Socket,len(a.sockets))
    rig=make([]asset.Rig_Joint,len(a.joints))
    if desc.bones==nil || rig==nil || len(desc.sockets)!=len(a.sockets) {return}
    for j,i in a.joints {
        if j.parent< -1 || int(j.parent)>=i || len(j.name)>=64 {return}
        bone:=&desc.bones[i]
        bone^={parent=j.parent,translation=j.head,rotation=1,scale={1,1,1}}
        path:=j.name
        if j.parent>=0 {
            bone.translation-=a.joints[j.parent].head
            path=fmt.tprintf("%s/%s",base.text_get(desc.bones[j.parent].path[:]),j.name)
        }
        if len(path)>=len(bone.path) {return}
        base.text_set(bone.name[:],j.name)
        base.text_set(bone.path[:],path)
        bone.target=base.name_hash(path)
        if j.name=="head" {head=i}
        rig[i]={node=u32(i),inverse_bind=1}
        for v,k in j.head {rig[i].inverse_bind[k,3]= -v}
    }
    for socket,i in a.sockets {
        row:=&desc.sockets[i]
        if !base.text_set(row.name[:],socket.name) {return}
        for &bone in desc.bones {if base.text_get(bone.name[:])==socket.bone {row.bone=bone.path}}
        row.offset=mm.TRANSFORM_IDENTITY
        row.offset.position=socket.offset
    }
    body:asset.Skeleton_Body
    parts:[len(lib.Body_Part)]asset.Skeleton_Body_Part
    if detected,found:=asset.skeleton_body_detect(desc.bones,lib.body_map_empty());found {
        if count,valid:=asset.skeleton_body_rows(desc.bones,detected,&body,&parts);valid {
            desc.body,desc.body_parts=&body,parts[:count]
        }
    }
    doc:asset.Document
    ok=head>=0 && document(b,out,&doc,asset.skeleton_document(&doc,b.types,desc))
    return
}

character :: proc(b:^Bake) -> bool {
    set:=anim.character_set_make({})
    twists:[dynamic]anim.Twist_Constraint
    for side in ([]string{"l","r"}) {
        for arm,i in ([]string{"upperarm","lowerarm"}) {
            name:=fmt.tprintf("%s_twist_01_%s",arm,side)
            for &bone in b.skeleton.bones {
                if base.text_get(bone.name[:])!=name || bone.parent<0 {continue}
                twist:=anim.TWIST_CONSTRAINT_DEFAULT
                base.text_set(twist.name[:],name)
                twist.root.path=b.skeleton.bones[bone.parent].path
                twist.end.path=bone.path
                twist.source=anim.bone_ref(fmt.tprintf("%s_%s","lowerarm" if i==0 else "hand",side))
                twist.axis={1,0,0}
                twist.amount_count=2
                twist.amounts[1]=1
                if _,e:=append(&twists,twist);e!=nil {return false}
            }
        }
    }
    set.pose.twist=twists[:]
    doc:asset.Document
    out:=output(b,".character")
    return document(b,out,&doc,anim.character_document(&doc,b.types,out.id,set))
}

reuse_mesh :: proc(b:^Bake,id:base.Asset_Id) -> bool {
    registry:=&b.s.app.assets.registry
    mesh_file,found:=asset.registry_find(registry,id)
    if !found {return false}
    bytes,e:=asset.registry_read(registry,mesh_file.path)
    file:asset.Asset
    if e!=.None || asset.asset_open(&file,bytes)!=.None {return false}
    mesh,me:=asset.mesh_view(&file,b.types)
    if me!=.None {return false}
    if mesh.info.skeleton=={} {return true}
    source,known:=asset.registry_find(registry,mesh.info.skeleton)
    if !known {return false}
    data,se:=asset.registry_read(registry,source.path)
    bones:asset.Asset
    if se!=.None || asset.asset_open(&bones,data)!=.None {return false}
    rig,re:=asset.skeleton_view(&bones,b.types)
    if re!=.None {return false}
    pairs,pe:=make([]lib.Follow_Bone,len(rig.bones))
    if pe!=nil {return false}
    audit,valid:=eval.outfit_audit(rig,b.skeleton,mesh,pairs)
    if !valid {return false}
    _,ae:=append(&b.reuse,Reuse{id,audit})
    return ae==nil
}

reuse_outfit :: proc(b:^Bake,path:string) -> bool {
    if path=="" {return true}
    registry:=&b.s.app.assets.registry
    record,found:=asset.registry_find_path(registry,strings.trim_prefix(path,"assets/"))
    if !found {return false}
    if record.kind==asset.KIND_MESH {return reuse_mesh(b,record.id) && len(b.reuse)>0}
    if record.kind!=asset.KIND_PREFAB {return false}
    data,e:=asset.registry_read(registry,record.path)
    scene:asset.Scene
    if e!=.None || asset.scene_read(&scene,b.types,data)!=.None {return false}
    for row in 0..<asset.scene_entity_count(&scene) {
        id:=asset.scene_entity(&scene,row).id
        if v,ok:=asset.scene_get(&scene,id,"Mesh_Renderer",render.Mesh_Renderer);ok && v.mesh!={} {
            if !reuse_mesh(b,v.mesh) {return false}
        }
    }
    return len(b.reuse)>0
}

prefab :: proc(b:^Bake,r:^eval.Recipe,has_hair_entity:bool) -> bool {
    out:=output(b,".prefab")
    scene:asset.Scene
    if asset.scene_init(&scene,b.types,out.id,kind=asset.KIND_PREFAB)!=.None {return false}
    entity :: proc(scene:^asset.Scene,parent:base.Entity_Id,name:string,mesh:base.Asset_Id) -> (base.Entity_Id,bool) {
        id:=asset.scene_new_id(scene)
        transform:=core.TRANSFORM_DEFAULT
        if _,e:=asset.scene_entity_add(scene,id,parent,name);e!=.None {return 0,false}
        if asset.scene_set(scene,id,"Transform",&transform)!=.None {return 0,false}
        if mesh!={} {
            renderer:=render.Mesh_Renderer{mesh=mesh,shadows=true,shape=.None}
            if asset.scene_set(scene,id,"Mesh_Renderer",&renderer)!=.None {return 0,false}
            if parent!=0 {
                pose:=anim.Pose_Source{rig=core.Entity(parent)}
                if asset.scene_set(scene,id,"Pose_Source",&pose)!=.None {return 0,false}
            }
        }
        return id,true
    }
    root,ok:=entity(&scene,0,r.name,output(b,".mesh").id)
    playback:=anim.ANIMATION_DEFAULT
    playback.asset=output(b,".character").id
    if !ok || asset.scene_set(&scene,root,"Animation",&playback)!=.None {return false}
    if has_hair_entity {
        if _,made:=entity(&scene,root,"Hair",output(b,"_hair.mesh").id);!made {return false}
    }
    for item,i in b.reuse {
        if _,made:=entity(&scene,root,fmt.tprintf("Outfit_%d",i),item.mesh);!made {return false}
    }
    for &socket in b.skeleton.sockets {
        child,made:=entity(&scene,root,base.text_get(socket.name[:]),{})
        attachment:=anim.BONE_ATTACHMENT_DEFAULT
        attachment.socket,attachment.rig=socket.name,core.Entity(root)
        if !made || asset.scene_set(&scene,child,"Bone_Attachment",&attachment)!=.None {return false}
    }
    data,e:=asset.scene_bytes(&scene)
    return e==.None && stage(b,out,data)
}

bake_actor :: proc(s:^editor.Session,a:^eval.Evaluated_Actor,r:^eval.Recipe,folder:string,
                   recipe:[]u8) -> (b:Bake,problem:string) {
    context.allocator=context.temp_allocator
    b.s,b.types,b.prefix=s,&s.app.assets.types,fmt.tprintf("%s/%s",folder,r.name)
    rig,head,ok:=rig_build(&b,a)
    if !ok {return b,"Invalid skeleton or socket"}
    if !reuse_outfit(&b,r.reuse_outfit_prefab) {return b,"Cannot load or audit skinned outfit"}
    slots,se:=make([]string,len(a.materials))
    if se!=nil || len(slots)==0 {return b,"Missing body materials"}
    for mat,i in a.materials {
        slots[i]=safe_slot_name(mat.name,i)
        for prior in slots[:i] {if prior==slots[i] {return b,"Duplicate material name"}}
    }
    if !surfaces(&b,a,slots) {return b,"Invalid textures or materials"}
    has_hair_entity:=r.hair!=.None && len(a.hair_mesh.positions)>0
    if !build_mesh(&b,a,false,rig,head,slots) {return b,"Invalid body mesh"}
    if has_hair_entity && !build_mesh(&b,a,true,rig,head,{"hair"}) {return b,"Invalid hair mesh"}
    if !character(&b) {return b,"Invalid twist profile"}
    if !prefab(&b,r,has_hair_entity) {return b,"Invalid actor prefab"}
    for file in b.files {
        if prior,found:=asset.registry_find_path(&s.app.assets.registry,file.path);found && prior.id!=file.id {
            return b,fmt.tprintf("Another asset already owns %s",file.path)
        }
    }
    for file,i in b.files {
        path:=fmt.tprintf("%s/%s",s.assets_root,file.path)
        if !editor.file_set(s,path,b.bytes[i]) {return b,path}
    }
    path:=fmt.tprintf("%s/%s.bioforge.json",s.assets_root,b.prefix)
    if !editor.file_set(s,path,recipe) {return b,path}
    return
}
