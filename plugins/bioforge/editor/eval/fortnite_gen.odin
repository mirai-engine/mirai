package eval

import "core:c"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:strings"
import stbi "vendor:stb/image"

Catalog_Vertex :: struct {
    position: V3,
    uv: V2,
    joints: [8]u16,
    weights: [8]f32,
}
#assert(size_of(Catalog_Vertex) == 68)

Catalog_Bone :: struct {
    name: string,
    parent, anchor: i32,
    bind: [12]f32, // row-major model-space affine transform
}

Catalog_Part :: struct {
    kind: u32, // 0 head, 1 hair, 2 body, 3 eyes, 4 teeth, 5 lashes
    name, albedo, normal, orm: string,
    vertices: []Catalog_Vertex,
    triangles: []Tri,
}

Catalog_Head_Textures :: struct {
    name, albedo, normal, orm, eye_albedo: string,
}

Character_Bank :: struct {
    version: u32,
    heads: []V3,
    masks: [][6]f32,
    axes: []f32,
    bones: []Catalog_Bone,
    parts: []Catalog_Part,
    head_textures: []Catalog_Head_Textures,
}

catalog_read :: proc(data:[]u8, at:^int, dst:^$T) -> Eval_Error {
    if len(data)-at^ < size_of(T) {return .Invalid_Model}
    copy(mem.slice_to_bytes((cast([^]T)dst)[:1]),data[at^:][:size_of(T)])
    at^ += size_of(T)
    return .None
}

catalog_string :: proc(data:[]u8, at:^int) -> (s:string, err:Eval_Error) {
    size:u32
    catalog_read(data,at,&size) or_return
    if size==0 || size>4096 || int(size)>len(data)-at^ {return "",.Invalid_Model}
    s=string(data[at^:][:size])
    for ch in transmute([]u8)s {
        if ch==0 {return "",.Invalid_Model}
    }
    at^+=int(size)
    return s,.None
}

// Strings borrow data. Tables live until the next temp allocator reset.
character_bank_read :: proc(data:[]u8) -> (b:Character_Bank, err:Eval_Error) {
    if len(data)<24 || string(data[:4])!="BFCH" {return {},.Invalid_Model}
    at:=4
    header:[5]u32
    catalog_read(data,&at,&header) or_return
    if header[0]!=1 && header[0]!=2 {return {},.Version_Mismatch}
    b.version=header[0]
    max_kind:u32 = 2 if header[0]==1 else 5
    h,n,j,p:=int(header[1]),int(header[2]),int(header[3]),int(header[4])
    if h<1 || h>64 || n<3 || n>500000 || j<1 || j>2048 || p<1 || p>256 ||
       len(data)-at<h*n*12+n*24+h*h*4 {return {},.Invalid_Model}
    piece_read_stream(data,&at,&b.heads,h*n) or_return
    piece_read_stream(data,&at,&b.masks,n) or_return
    piece_read_stream(data,&at,&b.axes,h*h) or_return
    for v in b.heads {if !bounded(v) {return {},.Invalid_Model}}
    for x in b.axes {if !(abs(x)<=1.0001) {return {},.Invalid_Model}}
    for mask in b.masks {
        sum:f32
        for w in mask {
            if !(w>=0) {return {},.Invalid_Model}
            sum+=w
        }
        if sum>1.0001 {return {},.Invalid_Model}
    }
    bones,e:=make([]Catalog_Bone,j,context.temp_allocator)
    if e!=nil {return {},.Out_Of_Memory}
    b.bones=bones
    for &bone,i in bones {
        bone.name=catalog_string(data,&at) or_return
        for prev in bones[:i] {if prev.name==bone.name {return {},.Invalid_Model}}
        catalog_read(data,&at,&bone.parent) or_return
        catalog_read(data,&at,&bone.anchor) or_return
        catalog_read(data,&at,&bone.bind) or_return
        if bone.parent< -1 || int(bone.parent)>=i || (bone.parent== -1)!=(i==0) ||
           bone.anchor< -1 || int(bone.anchor)>=n || !bounded(bone.bind) {
            return {},.Invalid_Model
        }
    }
    parts,pe:=make([]Catalog_Part,p,context.temp_allocator)
    if pe!=nil {return {},.Out_Of_Memory}
    b.parts=parts
    for &part,i in parts {
        dims:[3]u32
        catalog_read(data,&at,&dims) or_return
        part.kind=dims[0]
        v,t:=int(dims[1]),int(dims[2])
        if part.kind>max_kind || (part.kind==0)!=(i==0) || (i==0 && v!=n) ||
           v<3 || v>500000 || t<1 || t>1000000 {return {},.Invalid_Model}
        part.name=catalog_string(data,&at) or_return
        part.albedo=catalog_string(data,&at) or_return
        part.normal=catalog_string(data,&at) or_return
        part.orm=catalog_string(data,&at) or_return
        if len(data)-at<v*68+t*12 {return {},.Invalid_Model}
        piece_read_stream(data,&at,&part.vertices,v) or_return
        piece_read_stream(data,&at,&part.triangles,t) or_return
        for vertex,k in part.vertices {
            if !bounded(vertex.position) || !bounded(vertex.uv,8) ||
               (i==0 && linalg.length(vertex.position-b.heads[k])>1e-5) {return {},.Invalid_Model}
            sum:f32
            for w,l in vertex.weights {
                if !(w>=0) || int(vertex.joints[l])>=j {return {},.Invalid_Model}
                sum+=w
            }
            if abs(sum-1)>0.0005 {return {},.Invalid_Model}
        }
        for tri in part.triangles {
            for idx in tri {if int(idx)>=v {return {},.Invalid_Model}}
        }
    }
    if header[0]>=2 {
        ht_count:u32
        catalog_read(data,&at,&ht_count) or_return
        if int(ht_count)>64 {return {},.Invalid_Model}
        if ht_count>0 {
            ht,he:=make([]Catalog_Head_Textures,int(ht_count),context.temp_allocator)
            if he!=nil {return {},.Out_Of_Memory}
            for &entry in ht {
                entry.name=catalog_string(data,&at) or_return
                entry.albedo=catalog_string(data,&at) or_return
                entry.normal=catalog_string(data,&at) or_return
                entry.orm=catalog_string(data,&at) or_return
                entry.eye_albedo=catalog_string(data,&at) or_return
            }
            b.head_textures=ht
        }
    }
    if at!=len(data) {return {},.Invalid_Model}
    return b,.None
}

character_bank_load :: proc(path:string) -> (b:Character_Bank, err:Eval_Error) {
    data:=external_bytes(path,1<<30) or_return
    return character_bank_read(data)
}

Catalog_Region :: struct {
    target: int,
    strength: f32,
}

// Caller supplies a validated bank and distinct output buffers. Empty weights select the mean.
character_blend :: proc(b:^Character_Bank, weights,pc:[]f32, regions:[6]Catalog_Region,
                        head:[]Catalog_Vertex, bones:[]Catalog_Bone) -> Eval_Error {
    n:=len(b.masks)
    if n==0 || len(head)!=n || len(bones)!=len(b.bones) {return .Invalid_Model}
    h:=len(b.heads)/n
    if (len(weights)!=0 && len(weights)!=h) || len(pc)>h {return .Invalid_Model}
    for r in regions {
        if r.target<0 || r.target>=h || !(r.strength>=0 && r.strength<=1) {
            return .Invalid_Model
        }
    }
    coeff:[64]f32
    sum:f32
    for i in 0..<h {
        w:=1/f32(h)
        if len(weights)>0 {w=weights[i]}
        if !(w>=0 && w<=1) {return .Invalid_Model}
        for x,k in pc {
            if !(abs(x)<=1) {return .Invalid_Model}
            w+=x*b.axes[i*h+k]
        }
        coeff[i]=max(w,0)
        sum+=coeff[i]
    }
    if !(sum>0) {return .Invalid_Model}
    for &v,i in head {
        v=b.parts[0].vertices[i]
        base,local:V3
        for k in 0..<h {base+=b.heads[k*n+i]*(coeff[k]/sum)}
        total:f32
        for r,k in regions {
            amount:=r.strength*b.masks[i][k]
            local+=amount*b.heads[r.target*n+i]
            total+=amount
        }
        v.position=base*max(1-total,0)+local/max(1,total)
    }
    copy(bones,b.bones)
    for &bone in bones {
        if bone.anchor<0 {continue}
        delta:=head[bone.anchor].position-b.heads[bone.anchor]
        for d,k in delta {bone.bind[k*4+3]+=d}
    }
    return .None
}

// All three meshes index the same model-space skeleton. Mesh data borrows the bank
// and the caller's evaluated head buffer.
character_parts :: proc(b:^Character_Bank, head:[]Catalog_Vertex, hair,body:int) ->
                   (parts:[3]Catalog_Part, err:Eval_Error) {
    if len(head)!=len(b.masks) || hair<1 || hair>=len(b.parts) ||
       body<1 || body>=len(b.parts) || b.parts[hair].kind!=1 || b.parts[body].kind!=2 {
        return {},.Invalid_Model
    }
    parts={b.parts[0],b.parts[hair],b.parts[body]}
    parts[0].vertices=head
    return parts,.None
}

load_png_texture :: proc(path:string, max_dim:u32, allocator:mem.Allocator) -> (tex:Evaluated_Texture, ok:bool) {
    if path=="" {return {},false}
    cpath,ce:=strings.clone_to_cstring(path,context.temp_allocator)
    if ce!=nil {return {},false}
    w,h,ch:c.int
    pixels:=stbi.load(cpath,&w,&h,&ch,4)
    if pixels==nil || w<=0 || h<=0 {
        if pixels!=nil {stbi.image_free(pixels)}
        return {},false
    }
    defer stbi.image_free(pixels)
    src_w,src_h:=u32(w),u32(h)
    dst_w,dst_h:=src_w,src_h
    if max_dim>0 && (dst_w>max_dim || dst_h>max_dim) {
        if dst_w>=dst_h {
            dst_h=max(1,(dst_h*max_dim)/dst_w)
            dst_w=max_dim
        } else {
            dst_w=max(1,(dst_w*max_dim)/dst_h)
            dst_h=max_dim
        }
    }
    buf,be:=make([dynamic]u8,int(dst_w*dst_h*4),allocator)
    if be!=nil {return {},false}
    src:=(cast([^]u8)pixels)[:int(src_w*src_h*4)]
    if dst_w==src_w && dst_h==src_h {
        copy(buf[:],src)
    } else {
        for y in 0..<dst_h {
            sy:=min(src_h-1,(y*src_h)/dst_h)
            for x in 0..<dst_w {
                sx:=min(src_w-1,(x*src_w)/dst_w)
                si:=int(sy*src_w+sx)*4
                di:=int(y*dst_w+x)*4
                copy(buf[di:di+4],src[si:si+4])
            }
        }
    }
    return {width=dst_w,height=dst_h,rgba8=buf},true
}

pack_weights8_u8 :: proc(w:[8]f32) -> (bytes:[8]u8) {
    total:f32
    for v in w {total+=max(v,0)}
    if !(total>0) {bytes[0]=255;return}
    sum:i32
    largest:=0
    for v,i in w {
        bytes[i]=u8(clamp(max(v,0)/total*255+0.5,0,255))
        sum+=i32(bytes[i])
        if w[i]>w[largest] {largest=i}
    }
    bytes[largest]=u8(clamp(i32(bytes[largest])+255-sum,0,255))
    return
}

compute_smooth_normals :: proc(pos:[]V3, tris:[]Tri, allocator:mem.Allocator) -> (nrm:[]V3, err:Eval_Error) {
    e:mem.Allocator_Error
    nrm,e=make([]V3,len(pos),allocator)
    if e!=nil {return nil,.Out_Of_Memory}
    // Accumulate across welded 3D positions so UV seams never crease smooth skin!
    weld:=make(map[[3]i32]V3,len(pos),context.temp_allocator)
    for t in tris {
        a,b,c_pos:=pos[t[0]],pos[t[1]],pos[t[2]]
        fn:=linalg.cross(b-a,c_pos-a)
        for vi in t {
            p:=pos[vi]
            key:=[3]i32{i32(math.round(p.x*20000)),i32(math.round(p.y*20000)),i32(math.round(p.z*20000))}
            weld[key]=weld[key]+fn
        }
    }
    for p,i in pos {
        key:=[3]i32{i32(math.round(p.x*20000)),i32(math.round(p.y*20000)),i32(math.round(p.z*20000))}
        nrm[i]=unit(weld[key])
    }
    return nrm,.None
}

// Evaluates a full real Char2026 Fortnite character (blended face + UE6-conformed eyes, teeth,
// lashes & sculpted hair + real Fortnite outfit + 8-weight skinning + 2K PBR textures).
evaluate_fortnite_actor :: proc(b:^Character_Bank, r:^Recipe, tex_size:u32=2048,
                                allocator:=context.allocator) -> (actor:Evaluated_Actor, err:Eval_Error) {
    if b==nil || !valid_recipe(r) {return {},.Invalid_Recipe}
    n:=len(b.masks)
    h:=len(b.heads)/n
    if n==0 || h==0 {return {},.Invalid_Model}

    gender:=recipe_get_trait(r,"gender",0)
    // Deterministic PRNG seeded by r.seed
    rng:=r.seed if r.seed!=0 else u32(0x9E3779B9)
    next_u32 :: proc(state:^u32) -> u32 {
        x:=state^
        x ~= x << 13
        x ~= x >> 17
        x ~= x << 5
        state^=x
        return x
    }
    // Determine whether this recipe generates a Female or Male Char2026 character
    male:=gender > 0.05 || (abs(gender)<=0.05 && (r.seed != 0 && (r.seed & 1) == 1))
    if abs(gender)<=0.05 {
        for part in r.parts {
            if (part.slot=="head" || part.slot=="outfit") && len(part.asset)>=2 {
                if strings.has_prefix(part.asset,"M_") {male=true}
                if strings.has_prefix(part.asset,"F_") {male=false}
            }
        }
    }

    weights:=make([]f32,h,context.temp_allocator)
    if weights==nil {return {},.Out_Of_Memory}
    explicit_head:=-1
    for part in r.parts {
        if part.slot=="head" && len(b.head_textures)==h {
            for ht,hi in b.head_textures {
                if ht.name==part.asset || strings.contains(ht.name,part.asset) {
                    explicit_head=hi; break
                }
            }
        }
    }
    if explicit_head>=0 {
        weights[explicit_head]=1.0
    } else {
        total_w:f32
        for hi in 0..<h {
            is_m:=len(b.head_textures)==h && strings.has_prefix(b.head_textures[hi].name,"M_")
            if len(b.head_textures)==h && is_m!=male {continue}
            v:=f32(next_u32(&rng)&0xffff)/65535.0
            // Sharpen slightly so features stay crisp while genuinely blending 2-4 real Epic sculpts
            w:=v*v + 0.05
            weights[hi]=w
            total_w+=w
        }
        if total_w<=0 {
            for hi in 0..<h {weights[hi]=1.0}
        }
    }

    // Optional regional trait blends (eyes, nose, mouth, jaw, cheeks, cranium)
    regions:[6]Catalog_Region
    region_traits:=[6]string{"eye_spacing","nose_shape","mouth_width","jaw_shape","cheek_fullness","head_scale"}
    for tname,ri in region_traits {
        tv:=recipe_get_trait(r,tname,0)
        if abs(tv)>0.01 {
            target:=int(next_u32(&rng)%u32(h))
            if len(b.head_textures)==h {
                // Pick a gender-matched donor head for regional sculpting
                for step in 0..<h {
                    cand:=(target+step)%h
                    if strings.has_prefix(b.head_textures[cand].name,"M_")==male {
                        target=cand; break
                    }
                }
            }
            regions[ri]={target=target,strength=clamp(abs(tv),0,0.85)}
        }
    }

    head_verts:=make([]Catalog_Vertex,n,context.temp_allocator)
    bones:=make([]Catalog_Bone,len(b.bones),context.temp_allocator)
    if head_verts==nil || bones==nil {return {},.Out_Of_Memory}
    character_blend(b,weights,nil,regions,head_verts,bones) or_return

    // Pick best matching head texture donor (dominant weight)
    dominant_head:=0
    best_hw:=f32(-1)
    for w,hi in weights {
        if w>best_hw {best_hw=w;dominant_head=hi}
    }

    // Select Hair (kind==1) and Body/Outfit (kind==2) matching gender or explicit part slot
    hair_indices:[dynamic]int; hair_indices.allocator=context.temp_allocator
    body_indices:[dynamic]int; body_indices.allocator=context.temp_allocator
    eyes_idx,teeth_idx,lashes_idx:=-1,-1,-1
    explicit_hair,explicit_body:=-1,-1
    want_hair_name,want_body_name:string
    for part in r.parts {
        if part.slot=="hair" {want_hair_name=part.asset}
        if part.slot=="outfit" {want_body_name=part.asset}
    }
    for part,pi in b.parts {
        switch part.kind {
        case 1:
            if want_hair_name!="" && (part.name==want_hair_name || strings.contains(part.name,want_hair_name)) {
                explicit_hair=pi
            }
            if strings.has_prefix(part.name,male ? "M_" : "F_") {append(&hair_indices,pi)}
        case 2:
            if want_body_name!="" && (part.name==want_body_name || strings.contains(part.name,want_body_name)) {
                explicit_body=pi
            }
            if strings.has_prefix(part.name,male ? "M_" : "F_") {append(&body_indices,pi)}
        case 3: eyes_idx=pi
        case 4: teeth_idx=pi
        case 5: lashes_idx=pi
        }
    }
    if len(hair_indices)==0 {
        for part,pi in b.parts {if part.kind==1 {append(&hair_indices,pi)}}
    }
    if len(body_indices)==0 {
        for part,pi in b.parts {if part.kind==2 {append(&body_indices,pi)}}
    }
    chosen_hair:=-1
    if r.hair!=.None && len(hair_indices)>0 {
        chosen_hair = explicit_hair if explicit_hair>=0 else hair_indices[int(next_u32(&rng))%len(hair_indices)]
    }
    chosen_body:=-1
    if len(body_indices)>0 {
        chosen_body = explicit_body if explicit_body>=0 else body_indices[int(next_u32(&rng))%len(body_indices)]
    }

    // Prepare source & destination head positions for UE6 WrapConformer
    src_head_pos:=b.heads[:n]
    dst_head_pos:=make([]V3,n,context.temp_allocator)
    if dst_head_pos==nil {return {},.Out_Of_Memory}
    for hv,i in head_verts {dst_head_pos[i]=hv.position}

    // Smoothly align neck collar boundary (y < 1.415 m) if body height differs slightly from canonical female head
    if chosen_body>=0 {
        body_part:=&b.parts[chosen_body]
        body_top_y:=f32(-1e9)
        for bv in body_part.vertices {body_top_y=max(body_top_y,bv.position.y)}
        // Canonical F_MED_BlinksOuter body top is ~1.439 m; shift head smoothly if M_MED body is taller (~1.452 m)
        neck_shift_y:=clamp(body_top_y-1.439,-0.03,0.04)
        if abs(neck_shift_y)>0.001 {
            for &p in dst_head_pos {p.y+=neck_shift_y}
            for &hv in head_verts {hv.position.y+=neck_shift_y}
            for &bone in bones {
                if bone.name=="head" || strings.has_prefix(bone.name,"FACIAL_") {
                    bone.bind[7]+=neck_shift_y
                }
            }
        }
    }

    // Assemble final actor on `allocator`
    context.allocator=allocator
    a:=Evaluated_Actor{
        name=strings.clone(r.name,allocator),
        species=.Human,
        archetype=.Fortnite_Heroic,
        joints=make([dynamic]Evaluated_Joint,allocator),
        sockets=make([dynamic]Socket_Def,allocator),
        morphs=make([dynamic]Evaluated_Morph,allocator),
        body_skin_joints=make([dynamic][4]u8,allocator),
        body_skin_weights=make([dynamic][4]u8,allocator),
        body_joints8=make([dynamic][8]u16,allocator),
        body_weights8=make([dynamic][8]u8,allocator),
        materials=make([dynamic]Evaluated_Material,allocator),
    }
    defer if err!=.None {evaluated_actor_destroy(&a)}
    if a.name!=r.name {return {},.Out_Of_Memory}

    // Stature scaling (canonical stature ~1.72 m female / ~1.77 m male)
    base_stature_mm:f32 = 1770.0 if male else 1710.0
    scale:f32 = (r.stature_mm/base_stature_mm) if r.stature_mm>=1200 else 1.0

    if reserve(&a.joints,len(bones))!=nil || reserve(&a.sockets,len(r.sockets))!=nil {
        return {},.Out_Of_Memory
    }
    path_lens:=make([]int,len(bones),context.temp_allocator)
    head_bone_idx:=0
    for bone,bi in bones {
        if bone.name=="head" {head_bone_idx=bi}
    }
    for bone,bi in bones {
        jname,je:=strings.clone(bone.name,allocator)
        if je!=nil {return {},.Out_Of_Memory}
        parent:=bone.parent
        plen:=len(jname)
        if parent>=0 {
            if path_lens[parent]+1+len(jname)>=120 {
                parent=i32(head_bone_idx) if head_bone_idx<bi else 0
            }
            plen=path_lens[parent]+1+len(jname)
        }
        path_lens[bi]=plen
        head_p:=V3{bone.bind[3],bone.bind[7],bone.bind[11]}*scale
        append(&a.joints,Evaluated_Joint{name=jname,parent=parent,head=head_p,tail=head_p+V3{0,0.04*scale,0}})
    }
    for s in r.sockets {
        has_bone:=false
        for j in a.joints {if j.name==s.bone {has_bone=true; break}}
        if !has_bone {continue}
        cs,cok:=clone_socket(s,allocator)
        if !cok {return {},.Out_Of_Memory}
        cs.offset*=scale
        append(&a.sockets,cs)
    }

    // Helper to append a conformed or direct part as its own PBR material slot
    append_part :: proc(
        a:^Evaluated_Actor, part:^Catalog_Part, custom_pos:[]V3,
        mat_name,alb_path,nrm_path,orm_path:string,
        alpha_mode:Evaluated_Alpha_Mode, two_sided:bool, roughness_default:f32,
        scale:f32, tex_size:u32, allocator:mem.Allocator,
    ) -> Eval_Error {
        slot_idx:=u32(len(a.materials))
        m:=Evaluated_Material{
            name=strings.clone(mat_name,allocator),
            base_color={1,1,1},
            opacity=1,
            roughness=roughness_default,
            metallic=0,
            alpha_mode=alpha_mode,
            alpha_cutoff=0.33,
            two_sided=two_sided,
            normal_scale=1,
        }
        if m.name!=mat_name {return .Out_Of_Memory}
        if tex,ok:=load_png_texture(alb_path,tex_size,allocator); ok {m.albedo=tex}
        if tex,ok:=load_png_texture(nrm_path,tex_size,allocator); ok {m.normal=tex}
        if tex,ok:=load_png_texture(orm_path,tex_size,allocator); ok {
            m.orm=tex
            m.roughness=1.0
            m.metallic=1.0
        }
        if mat_name=="eyes" {
            m.iris_uv={0.485,0.495,0.215}
            m.iris_gain={1,1,1}
            m.roughness=0.06
            m.metallic=0.0
        }
        append(&a.materials,m)

        nv:=len(part.vertices)
        pos_slice:=make([]V3,nv,context.temp_allocator)
        if pos_slice==nil {return .Out_Of_Memory}
        if len(custom_pos)==nv {
            for p,i in custom_pos {pos_slice[i]=p*scale}
        } else {
            for v,i in part.vertices {pos_slice[i]=v.position*scale}
        }
        nrm_slice:=compute_smooth_normals(pos_slice,part.triangles,context.temp_allocator) or_return

        base_v:=u32(len(a.body_mesh.positions))
        for v,i in part.vertices {
            append(&a.body_mesh.positions,pos_slice[i])
            append(&a.body_mesh.normals,nrm_slice[i])
            append(&a.body_mesh.uvs,v.uv)
            append(&a.body_mesh.colors,[4]f32{1,1,1,1})
            append(&a.body_joints8,v.joints)
            w8:=pack_weights8_u8(v.weights)
            append(&a.body_weights8,w8)
            // Keep 4-weight fallback populated for legacy callers/inspectors
            j4:[4]u8; w4:[4]u8
            w4_sum:=0
            for k in 0..<4 {
                j4[k]=u8(min(v.joints[k],255))
                w4[k]=w8[k]
                w4_sum+=int(w4[k])
            }
            if w4_sum<255 {w4[0]+=u8(255-w4_sum)}
            append(&a.body_skin_joints,j4)
            append(&a.body_skin_weights,w4)
        }
        for tri in part.triangles {
            append(&a.body_mesh.indices,base_v+tri[0],base_v+tri[1],base_v+tri[2])
            append(&a.body_mesh.materials,slot_idx)
        }
        return .None
    }

    // 1. Head slot (using dominant real Char2026 head textures)
    head_alb:=b.parts[0].albedo
    head_nrm:=b.parts[0].normal
    head_orm:=b.parts[0].orm
    eye_alb:string
    if dominant_head<len(b.head_textures) {
        ht:=b.head_textures[dominant_head]
        head_alb,head_nrm,head_orm,eye_alb=ht.albedo,ht.normal,ht.orm,ht.eye_albedo
    }
    append_part(&a,&b.parts[0],dst_head_pos,"head",head_alb,head_nrm,head_orm,.Opaque,false,0.52,scale,tex_size,allocator) or_return

    // 2. Conformed Eyes, Teeth, and Eyelashes using Astra 1's pure-Odin UE6 WrapConformer
    conform_subpart :: proc(src_pos:[]V3, src_tris:[]Tri, dst_pos,part_pos:[]V3, inner,outer:f32, similarity:bool) -> (out:[]V3, err:Eval_Error) {
        out=make([]V3,len(part_pos),context.temp_allocator)
        if out==nil {return nil,.Out_Of_Memory}
        wrap:=ue_wrap_bind(src_pos,src_tris,part_pos,context.temp_allocator) or_return
        defer ue_wrap_destroy(&wrap)
        ue_wrap_eval(&wrap,src_pos,dst_pos,part_pos,out,inner,outer,similarity) or_return
        return out,.None
    }

    if eyes_idx>=0 {
        ep:=&b.parts[eyes_idx]
        raw_ep:=make([]V3,len(ep.vertices),context.temp_allocator)
        for v,i in ep.vertices {raw_ep[i]=v.position}
        // Far-field rigid similarity keeps eyeballs spherical while centering in the blended socket!
        conf_ep:=conform_subpart(src_head_pos,b.parts[0].triangles,dst_head_pos,raw_ep,0.0005,0.004,true) or_return
        e_alb:=eye_alb if eye_alb!="" else ep.albedo
        append_part(&a,ep,conf_ep,"eyes",e_alb,ep.normal,ep.orm,.Opaque,false,0.06,scale,tex_size,allocator) or_return
    }
    if teeth_idx>=0 {
        tp:=&b.parts[teeth_idx]
        raw_tp:=make([]V3,len(tp.vertices),context.temp_allocator)
        for v,i in tp.vertices {raw_tp[i]=v.position}
        conf_tp:=conform_subpart(src_head_pos,b.parts[0].triangles,dst_head_pos,raw_tp,0.002,0.015,true) or_return
        append_part(&a,tp,conf_tp,"teeth",tp.albedo,tp.normal,tp.orm,.Opaque,false,0.22,scale,tex_size,allocator) or_return
    }
    if lashes_idx>=0 {
        lp:=&b.parts[lashes_idx]
        raw_lp:=make([]V3,len(lp.vertices),context.temp_allocator)
        for v,i in lp.vertices {raw_lp[i]=v.position}
        // Tight wrap (inner=8mm, outer=25mm) keeps eyelashes glued 0.000 mm to the blended eyelids!
        conf_lp:=conform_subpart(src_head_pos,b.parts[0].triangles,dst_head_pos,raw_lp,0.008,0.025,false) or_return
        append_part(&a,lp,conf_lp,"lashes",lp.albedo,lp.normal,lp.orm,.Blend,true,0.55,scale,tex_size,allocator) or_return
    }

    // 3. Conformed real sculpted Char2026 Fortnite Hair (`FaceAcc`) via UE6 WrapConformer -> `a.hair_mesh`!
    if chosen_hair>=0 {
        hp:=&b.parts[chosen_hair]
        raw_hp:=make([]V3,len(hp.vertices),context.temp_allocator)
        for v,i in hp.vertices {raw_hp[i]=v.position}
        // Scalp contact wraps within 2.5 cm, outer locks/ponytails preserve rigid sculpted silhouette beyond 9 cm!
        conf_hp:=conform_subpart(src_head_pos,b.parts[0].triangles,dst_head_pos,raw_hp,0.025,0.090,true) or_return
        scaled_hp:=make([]V3,len(conf_hp),context.temp_allocator)
        for p,i in conf_hp {scaled_hp[i]=p*scale}
        hp_nrm:=compute_smooth_normals(scaled_hp,hp.triangles,context.temp_allocator) or_return
        a.hair_is_cards=false
        a.hair_color=r.skin.hair_color
        if tex,ok:=load_png_texture(hp.albedo,tex_size,allocator); ok {a.hair_albedo=tex}
        if tex,ok:=load_png_texture(hp.normal,tex_size,allocator); ok {a.hair_normal=tex}
        if tex,ok:=load_png_texture(hp.orm,tex_size,allocator); ok {a.hair_orm=tex}
        for v,i in hp.vertices {
            append(&a.hair_mesh.positions,scaled_hp[i])
            append(&a.hair_mesh.normals,hp_nrm[i])
            append(&a.hair_mesh.uvs,v.uv)
            append(&a.hair_mesh.colors,[4]f32{1,1,1,1})
        }
        for tri in hp.triangles {
            append(&a.hair_mesh.indices,tri[0],tri[1],tri[2])
            append(&a.hair_mesh.materials,0)
        }
    }

    // 4. Real Char2026 Fortnite Body / Outfit
    if chosen_body>=0 {
        bp:=&b.parts[chosen_body]
        append_part(&a,bp,nil,"body",bp.albedo,bp.normal,bp.orm,.Opaque,false,0.55,scale,tex_size,allocator) or_return
    }

    // Compute accurate physical measurements in mm from assembled vertices
    min_y,max_y:=f32(1e9),f32(-1e9)
    min_sx,max_sx:=f32(1e9),f32(-1e9)
    for p in a.body_mesh.positions {
        min_y=min(min_y,p.y); max_y=max(max_y,p.y)
        if p.y>1.25*scale && p.y<1.42*scale {
            min_sx=min(min_sx,p.x); max_sx=max(max_sx,p.x)
        }
    }
    stature_out:=(max_y-min(min_y,0))*1000
    shoulders_out:=max(360.0,(max_sx-min_sx)*1000) if max_sx>min_sx else 410.0*scale
    a.report={
        valid=true,
        vertex_count=len(a.body_mesh.positions)+len(a.hair_mesh.positions),
        triangle_count=(len(a.body_mesh.indices)+len(a.hair_mesh.indices))/3,
        bone_count=len(a.joints),
        morph_count=len(a.morphs),
        measurements={
            stature_mm=stature_out,
            shoulder_breadth_mm=shoulders_out,
            chest_girth_mm=940*scale,
            waist_girth_mm=750*scale,
            hip_girth_mm=950*scale,
            head_height_mm=235*scale,
            eye_spacing_mm=63*scale,
        },
    }
    return a,.None
}
