package bioforge_editor

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:math/linalg"
import "core:mem"
import stbi "vendor:stb/image"
import "mirai:asset"
import "mirai:std/base"
import mm "mirai:std/math"
import "eval"

Export_Error :: enum {None, Invalid, Out_Of_Memory, Texture, Too_Large, Write}

Glb_Node :: struct {
    name:string,
    children:[dynamic]int `json:",omitempty"`,
    translation,scale:[]f32 `json:",omitempty"`,
    rotation:[]f32 `json:",omitempty"`,
    mesh,skin:any `json:",omitempty"`,
}
Glb_Texture :: union {Glb_Map}
Glb_Map :: struct {
    index:int,
    scale:f32 `json:",omitempty"`,
}
Glb_Material :: struct {
    name:string,
    pbrMetallicRoughness:struct {
        metallicFactor,roughnessFactor:f32,
        baseColorFactor:[4]f32,
        baseColorTexture,metallicRoughnessTexture:Glb_Texture `json:",omitempty"`,
    },
    normalTexture,occlusionTexture:Glb_Texture `json:",omitempty"`,
    alphaCutoff:f32 `json:",omitempty"`,
    alphaMode:string,
    doubleSided:bool,
}
Glb_Primitive :: struct {
    attributes:map[string]int,
    indices,material:int,
    targets:[]map[string]int `json:",omitempty"`,
}
Glb_Mesh :: struct {
    name:string,
    primitives:[dynamic]Glb_Primitive,
    weights:[]f32 `json:",omitempty"`,
    extras:map[string][]string `json:",omitempty"`,
}
Glb_View :: struct {buffer,byteOffset,byteLength:int}
Glb_Accessor :: struct {
    bufferView,componentType,count:int,
    kind:string `json:"type"`,
    normalized:bool,
    min,max:[]f32 `json:",omitempty"`,
}
Glb_Image :: struct {bufferView:int,mimeType:string}
Glb_Source :: struct {source:int}
Glb :: struct {
    bin:[dynamic]u8,
    err:Export_Error,
    doc:struct {
        asset:struct {version:string},
        scene:int,
        scenes:[1]struct {nodes:[dynamic]int},
        nodes:[]Glb_Node,
        skins:[1]struct {joints:[]u32,inverseBindMatrices:int},
        meshes:[]Glb_Mesh,
        materials:[]Glb_Material,
        images:[dynamic]Glb_Image `json:",omitempty"`,
        textures:[dynamic]Glb_Source `json:",omitempty"`,
        buffers:[1]struct {byteLength:int},
        bufferViews:[dynamic]Glb_View,
        accessors:[dynamic]Glb_Accessor,
    },
}

glb_view :: proc(g:^Glb,data:[]u8) -> int {
    index:=len(g.doc.bufferViews)
    if g.err!=.None {return 0}
    offset:=len(g.bin)
    if offset+len(data)>int(max(u32))-3 {g.err=.Too_Large;return 0}
    pad:[3]u8
    if _,e:=append(&g.bin,..data);e!=nil {g.err=.Out_Of_Memory}
    if _,e:=append(&g.bin,..pad[:(-len(data))&3]);e!=nil {g.err=.Out_Of_Memory}
    if _,e:=append(&g.doc.bufferViews,Glb_View{0,offset,len(data)});e!=nil {g.err=.Out_Of_Memory}
    return index
}

glb_accessor :: proc(g:^Glb,rows:[]$T,kind:string,component:=5126,bounds:=false) -> int {
    a:=Glb_Accessor{bufferView=glb_view(g,mem.slice_to_bytes(rows)),componentType=component,
                    count=len(rows),kind=kind,normalized=component==5121}
    when T==[3]f32 {
        if bounds {
            a.min,a.max=make([]f32,3),make([]f32,3)
            if a.min==nil || a.max==nil {g.err=.Out_Of_Memory;return 0}
            for v,i in rows {
                for x,k in v {
                    if i==0 || x<a.min[k] {a.min[k]=x}
                    if i==0 || x>a.max[k] {a.max[k]=x}
                }
            }
        }
    }
    index:=len(g.doc.accessors)
    if _,e:=append(&g.doc.accessors,a);e!=nil {g.err=.Out_Of_Memory}
    return index
}

glb_write :: proc(g:^Glb,path:string) -> Export_Error {
    if g.err!=.None {return g.err}
    g.doc.asset.version="2.0"
    g.doc.buffers[0].byteLength=len(g.bin)
    data,e:=json.marshal(g.doc,{sort_maps_by_key=true})
    if e!=nil {return .Invalid}
    pad:=[3]u8{' ',' ',' '}
    padding:=(-len(data))&3
    size:=len(data)+padding
    total:=28+size+len(g.bin)
    if total>int(max(u32)) {return .Too_Large}
    header:=[5]u32le{0x46546c67,2,u32le(total),u32le(size),0x4e4f534a}
    chunk:=[2]u32le{u32le(len(g.bin)),0x004e4942}
    f,err:=base.file_atomic_begin(path)
    if err!=.None {return .Write}
    for part in ([][]u8{mem.slice_to_bytes(header[:]),data,pad[:padding],
                        mem.slice_to_bytes(chunk[:]),g.bin[:]}) {
        if !base.file_atomic_write(&f,part) {base.file_atomic_abort(&f);return .Write}
    }
    if base.file_atomic_commit(&f,false)!=.None {return .Write}
    return .None
}

glb_png :: proc(g:^Glb,w,h:int,pixels:[]u8) -> Glb_Map {
    Sink :: struct {bytes:[dynamic]u8,failed:bool}
    write :: proc "c" (user,data:rawptr,size:c.int) {
        context=runtime.default_context()
        sink:=(^Sink)(user)
        if _,e:=append(&sink.bytes,..([^]u8)(data)[:size]);e!=nil {sink.failed=true}
    }
    if w<=0 || h<=0 || w>asset.TEXTURE_MAX_SIZE || h>asset.TEXTURE_MAX_SIZE ||
       len(pixels)!=4*w*h {g.err=.Texture;return {}}
    sink:=Sink{bytes=make([dynamic]u8)}
    ok:=stbi.write_png_to_func(write,&sink,c.int(w),c.int(h),4,raw_data(pixels),c.ptrdiff_t(w*4))
    if ok==0 || sink.failed {g.err=.Texture;return {}}
    tex:=Glb_Map{index=len(g.doc.images)}
    view:=glb_view(g,sink.bytes[:])
    if _,e:=append(&g.doc.images,Glb_Image{view,"image/png"});e!=nil {g.err=.Out_Of_Memory}
    if _,e:=append(&g.doc.textures,Glb_Source{tex.index});e!=nil {g.err=.Out_Of_Memory}
    return tex
}

glb_material :: proc(name:string) -> (m:Glb_Material) {
    m.name,m.alphaMode=name,"OPAQUE"
    m.pbrMetallicRoughness.baseColorFactor={1,1,1,1}
    m.pbrMetallicRoughness.roughnessFactor=1
    return
}

glb_rig :: proc(g:^Glb,bones:[]asset.Skeleton_Bone,rig:[]asset.Rig_Joint) -> Export_Error {
    if len(bones)==0 || len(rig)==0 || len(rig)>asset.SKELETON_MAX_BONES {return .Invalid}
    nodes:=make([]Glb_Node,len(bones)+len(g.doc.meshes))
    matrices:=make([]mm.Mat4,len(rig))
    skin:=&g.doc.skins[0]
    skin.joints=make([]u32,len(rig))
    if nodes==nil || matrices==nil || skin.joints==nil {return .Out_Of_Memory}
    g.doc.nodes=nodes
    roots:=&g.doc.scenes[0].nodes
    for &b,i in bones {
        n:=&nodes[i]
        n.name=base.text_get(b.name[:])
        n.translation,n.scale=b.translation[:],b.scale[:]
        n.rotation=([^]f32)(&b.rotation)[:4]
        list:=roots
        if b.parent>=0 {list=&nodes[b.parent].children}
        if _,e:=append(list,i);e!=nil {return .Out_Of_Memory}
    }
    for j,i in rig {skin.joints[i],matrices[i]=j.node,j.inverse_bind}
    skin.inverseBindMatrices=glb_accessor(g,matrices,"MAT4")
    for &mesh,i in g.doc.meshes {
        n:=&nodes[len(bones)+i]
        ids:=make([]int,2)
        if ids==nil {return .Out_Of_Memory}
        ids[0]=i
        n.name=mesh.name
        n.mesh=any{&ids[0],typeid_of(int)}
        n.skin=any{&ids[1],typeid_of(int)}
        if _,e:=append(roots,len(bones)+i);e!=nil {return .Out_Of_Memory}
    }
    return g.err
}

glb_geometry :: proc(g:^Glb,m:^Glb_Mesh,s:Actor_Geometry,first,count:int) -> Export_Error {
    if len(s.indices)==0 || len(s.skin)!=len(s.vertices) {return .Invalid}
    if len(s.morphs)>0 {
        m.extras=make(map[string][]string,1)
        if m.extras==nil {return .Out_Of_Memory}
        m.extras["targetNames"]=make([]string,len(s.morphs))
        m.weights=make([]f32,len(s.morphs))
        if m.weights==nil || m.extras["targetNames"]==nil {return .Out_Of_Memory}
        for &target,i in s.morphs {
            m.extras["targetNames"][i]=base.text_get(target.name[:])
            m.weights[i]=target.weight
        }
    }
    // A primitive owns only its referenced vertices. Zero means absent in the one-based map.
    local:=make([]int,len(s.vertices))
    if local==nil {return .Out_Of_Memory}
    joint_count:=len(g.doc.skins[0].joints)
    for slot in 0..<count {
        for &value in local {value={}}
        indices:[dynamic]u32
        original:[dynamic]u32
        for index in s.indices {
            if int(s.vertices[index].material)!=slot {continue}
            if local[index]==0 {
                if _,e:=append(&original,index);e!=nil {return .Out_Of_Memory}
                local[index]=len(original)
            }
            if _,e:=append(&indices,u32(local[index]-1));e!=nil {return .Out_Of_Memory}
        }
        n:=len(original)
        if n==0 {continue}
        p:=Glb_Primitive{material=first+slot,indices=glb_accessor(g,indices[:],"SCALAR",5125)}
        pos,norm:=make([][3]f32,n),make([][3]f32,n)
        uv,tan:=make([][2]f32,n),make([][4]f32,n)
        joints,weights:=make([][4]u16,n),make([][4]u8,n)
        if pos==nil || norm==nil || uv==nil || tan==nil || joints==nil || weights==nil {
            return .Out_Of_Memory
        }
        second:=false
        for index,i in original {
            v:=s.vertices[index]
            pos[i],uv[i]=v.position,v.uv
            norm[i]=mm.normal_unpack(v.normal) if s.normals==nil else s.normals[index]
            tan[i].xyz,tan[i].w=mm.tangent_unpack(v.tangent)
            sum:=0
            for w,k in s.skin[index].weights {
                sum+=int(w)
                if w!=0 && int(s.skin[index].joints[k])>=joint_count {return .Invalid}
                second ||= k>=4 && w!=0
            }
            if sum!=255 {return .Invalid}
        }
        a:=&p.attributes
        a["POSITION"]=glb_accessor(g,pos,"VEC3",bounds=true)
        a["NORMAL"]=glb_accessor(g,norm,"VEC3")
        a["TANGENT"]=glb_accessor(g,tan,"VEC4")
        a["TEXCOORD_0"]=glb_accessor(g,uv,"VEC2")
        if .Has_Uv1 in s.flags {
            for index,i in original {uv[i]=s.vertices[index].uv1}
            a["TEXCOORD_1"]=glb_accessor(g,uv,"VEC2")
        }
        if .Has_Colors in s.flags {
            colors:=make([]u32,n)
            if colors==nil {return .Out_Of_Memory}
            for index,i in original {colors[i]=s.vertices[index].color}
            a["COLOR_0"]=glb_accessor(g,colors,"VEC4",5121)
        }
        for set in 0..<(2 if second else 1) {
            for index,i in original {
                skin:=s.skin[index]
                for k in 0..<4 {
                    w:=skin.weights[4*set+k]
                    weights[i][k]=w
                    joints[i][k]=skin.joints[4*set+k] if w!=0 else 0
                }
            }
            a["JOINTS_0" if set==0 else "JOINTS_1"]=glb_accessor(g,joints,"VEC4",5123)
            a["WEIGHTS_0" if set==0 else "WEIGHTS_1"]=glb_accessor(g,weights,"VEC4",5121)
        }
        p.targets=make([]map[string]int,len(s.morphs))
        if len(p.targets)!=len(s.morphs) {return .Out_Of_Memory}
        for target,t in s.morphs {
            for attr,k in ([]string{"POSITION","NORMAL","TANGENT"}) {
                for &value in pos {value={}}
                used:=k==0
                for d in s.deltas[target.first:][:target.count] {
                    if int(d.vertex)>=len(local) || local[d.vertex]==0 {continue}
                    v:=d.position if k==0 else (d.normal if k==1 else d.tangent)
                    pos[local[d.vertex]-1]=v
                    used ||= v!={}
                }
                if used {p.targets[t][attr]=glb_accessor(g,pos,"VEC3",bounds=k==0)}
            }
        }
        if _,e:=append(&m.primitives,p);e!=nil {return .Out_Of_Memory}
        if g.err!=.None {return g.err}
    }
    if len(m.primitives)==0 {return .Invalid}
    return .None
}

export_evaluated_actor_glb :: proc(actor:^eval.Evaluated_Actor,out_path:string,
                                   allocator:=context.allocator) -> Export_Error {
    if actor==nil || out_path=="" {return .Invalid}
    arena:mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena,allocator,allocator)
    defer mem.dynamic_arena_destroy(&arena)
    context.allocator=mem.dynamic_arena_allocator(&arena)
    context.temp_allocator=context.allocator
    a:=actor
    hair:=len(a.hair_mesh.positions)>0
    if len(a.joints)==0 || len(a.joints)>asset.SKELETON_MAX_BONES ||
       !hair && len(a.hair_mesh.indices)>0 {return .Invalid}
    body_slots:=len(a.materials)
    g:Glb
    g.doc.meshes=make([]Glb_Mesh,2 if hair else 1)
    bones:=make([]asset.Skeleton_Bone,len(a.joints))
    rig:=make([]asset.Rig_Joint,len(a.joints))
    if g.doc.meshes==nil || bones==nil || rig==nil {return .Out_Of_Memory}
    g.doc.meshes[0].name="Body"
    if hair {g.doc.meshes[1].name="Hair"}
    head:=-1
    for j,i in a.joints {
        b:=&bones[i]
        if j.parent< -1 || int(j.parent)>=i || j.name=="" || j.head-j.head!={} ||
           !base.text_set(b.name[:],j.name) {return .Invalid}
        b.parent,b.translation,b.rotation,b.scale=j.parent,j.head,1,{1,1,1}
        if j.parent>=0 {b.translation-=a.joints[j.parent].head}
        rig[i]={node=u32(i),inverse_bind=1}
        for x,k in j.head {rig[i].inverse_bind[k,3]= -x}
        if j.name=="head" {head=i}
    }
    glb_rig(&g,bones,rig) or_return
    body:Actor_Geometry
    actor_geometry(a,false,head,&body,true) or_return
    glb_geometry(&g,&g.doc.meshes[0],body,0,body_slots) or_return
    if hair {
        groom:Actor_Geometry
        actor_geometry(a,true,head,&groom,true) or_return
        glb_geometry(&g,&g.doc.meshes[1],groom,body_slots,1) or_return
    }
    g.doc.materials=make([]Glb_Material,body_slots+(1 if hair else 0))
    if g.doc.materials==nil {return .Out_Of_Memory}
    if hair {g.doc.materials[body_slots]=glb_material("hair")}
    image :: proc(g:^Glb,t:^eval.Evaluated_Texture) -> Glb_Map {
        return glb_png(g,int(t.width),int(t.height),t.rgba8[:])
    }
    for &src,i in a.materials {
        m:=&g.doc.materials[i]
        m^=glb_material(src.name)
        m.doubleSided=src.two_sided
        p:=&m.pbrMetallicRoughness
        p.baseColorFactor.xyz,p.baseColorFactor.w=src.base_color,src.opacity
        p.roughnessFactor,p.metallicFactor=src.roughness,src.metallic
        switch src.alpha_mode {
        case .Opaque:
        case .Mask: m.alphaMode,m.alphaCutoff="MASK",src.alpha_cutoff
        case .Blend: m.alphaMode="BLEND"
        }
        if src.albedo.width>0 {p.baseColorTexture=image(&g,&src.albedo)}
        if src.orm.width>0 {
            p.metallicRoughnessTexture=image(&g,&src.orm)
            m.occlusionTexture=p.metallicRoughnessTexture
        }
        if src.normal.width>0 {
            normal:=image(&g,&src.normal)
            normal.scale=src.normal_scale
            m.normalTexture=normal
        }
    }
    if hair {
        m:=&g.doc.materials[body_slots]
        if a.hair_is_cards {
            // Mirai cuts MASK cards into new triangles on import. Keep editable card topology.
            m.alphaMode,m.doubleSided="BLEND",true
            m.pbrMetallicRoughness.baseColorTexture=image(&g,&a.hair_albedo)
        } else {m.pbrMetallicRoughness.baseColorFactor.xyz=a.hair_color}
    }
    return glb_write(&g,out_path)
}

export_mirai_character_glb :: proc(types:^asset.Types,mesh_bytes,skeleton_bytes:[]u8,
                                   out_path:string,allocator:=context.allocator) -> Export_Error {
    if types==nil || out_path=="" {return .Invalid}
    arena:mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena,allocator,allocator)
    defer mem.dynamic_arena_destroy(&arena)
    context.allocator=mem.dynamic_arena_allocator(&arena)
    context.temp_allocator=context.allocator
    mf,sf:=new(asset.Asset),new(asset.Asset)
    if mf==nil || sf==nil {return .Out_Of_Memory}
    if asset.asset_open(mf,mesh_bytes)!=.None || asset.asset_open(sf,skeleton_bytes)!=.None {
        return .Invalid
    }
    m,me:=asset.mesh_view(mf,types)
    s,se:=asset.skeleton_view(sf,types)
    if me!=.None || se!=.None || m.info.skeleton!=sf.blob.header.id ||
       !asset.mesh_skeleton_check(m,s) || !asset.mesh_check_indices(m) {return .Invalid}
    g:Glb
    g.doc.meshes=make([]Glb_Mesh,1)
    g.doc.materials=make([]Glb_Material,max(1,len(m.slots)))
    if g.doc.meshes==nil || g.doc.materials==nil {return .Out_Of_Memory}
    g.doc.meshes[0].name="Character"
    g.doc.materials[0]=glb_material("Material")
    for &slot,i in m.slots {g.doc.materials[i]=glb_material(base.text_get(slot.label[:]))}
    glb_rig(&g,s.bones,m.joints) or_return
    vertices:[dynamic]asset.Vertex
    indices:[dynamic]u32
    if !asset.mesh_level_decode(m.geometry,0,&vertices,&indices) {return .Out_Of_Memory}
    // Level zero vertices address skin and morph rows by their cluster offsets.
    next:=0
    for cluster in m.clusters[:m.levels[0].cluster_count] {
        if int(cluster.vertex_first)!=next {return .Invalid}
        next+=int(asset.cluster_vertex_count(cluster))
    }
    if len(m.skin)<len(vertices) {return .Invalid}
    input:=Actor_Geometry{vertices=vertices[:],indices=indices[:],skin=m.skin[:len(vertices)],
                     flags=m.flags,morphs=m.morphs}
    input.deltas=make([]asset.Morph_Delta,len(m.morph_deltas))
    if len(input.deltas)!=len(m.morph_deltas) {return .Out_Of_Memory}
    for d,i in m.morph_deltas {input.deltas[i]=asset.morph_decode(d,m.morph_step)}
    glb_geometry(&g,&g.doc.meshes[0],input,0,len(g.doc.materials)) or_return
    return glb_write(&g,out_path)
}
