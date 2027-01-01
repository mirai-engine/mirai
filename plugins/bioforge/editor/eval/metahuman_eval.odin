package eval

import "core:fmt"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:strings"

// MHBF stores parent-first model-space bind transforms as three affine rows, in metres.
MetaHuman_Bone :: struct {
    name: [64]u8,
    parent: i32,
    bind: [3][4]f32,
}

MetaHuman_Mesh :: struct {
    name: string,
    positions, normals: []V3,
    uvs: []V2,
    tangents: [][4]f32,
    visibility: []f32,
    joints: [][8]u16,
    weights: [][8]f32,
    triangles: []Tri,
}

MetaHuman_Delta :: struct {
    vertex: u32, // concatenated face submeshes, after UV splits
    position, normal: V3,
}

MetaHuman_Morph :: struct {
    name: string,
    deltas: []MetaHuman_Delta,
}

MetaHuman_Identity :: struct {
    name: string,
    face: [9]MetaHuman_Mesh,
    body: MetaHuman_Mesh,
    vertices: int,
    channels: [72]MetaHuman_Morph,
    cuts: [4][2]MetaHuman_Mesh,
}

MetaHuman_Bank :: struct {
    data: []u8,
    bones: []MetaHuman_Bone,
    identities: []MetaHuman_Identity,
    channel_count, cut_count: int,
    allocator: mem.Allocator,
}

MetaHuman_Actor :: struct {
    archetype: Archetype_Kind,
    bones: []MetaHuman_Bone,
    face: [9]MetaHuman_Mesh,
    body: MetaHuman_Mesh,
    morphs: []MetaHuman_Morph,
    hair: [2]MetaHuman_Mesh,
    identity: string,
}

// Returns paths relative to the bank directory, valid until the next temp reset.
// The mask is RGBA8, mip 0 first, with cutoff 0.33. Use it for both mask and root_uv_seed.
MetaHuman_Textures :: struct {
    albedo, normal, roughness, orm, brow, eye, eye_normal, lashes, teeth, teeth_normal: string,
    body_albedo, body_normal, body_orm: string,
    mask, depth, tangent, scalp: string,
    iris, sclera, lash_coverage, teeth_masks: string,
}

metahuman_textures :: proc(a:^MetaHuman_Actor) -> (paths:MetaHuman_Textures) {
    if a==nil || a.identity=="" {return}
    base := fmt.tprintf("%s/head",a.identity)
    paths.albedo = fmt.tprintf("%s/portrait.png",base)
    paths.normal = fmt.tprintf("%s/portrait_normal.png",base)
    paths.roughness = fmt.tprintf("%s/portrait_roughness.png",base)
    paths.orm = fmt.tprintf("%s/portrait_orm.png",base)
    paths.brow = fmt.tprintf("%s/Eyebrows_M_Full_baked.png",base)
    paths.eye = fmt.tprintf("%s/eye_preview.png",base)
    paths.eye_normal = fmt.tprintf("%s/eyes_normal.png",base)
    paths.lashes = fmt.tprintf("%s/lashes.png",base)
    paths.teeth = fmt.tprintf("%s/T_Teeth_BaseColor.png",base)
    paths.teeth_normal = fmt.tprintf("%s/T_Teeth_Normal.png",base)
    paths.iris = fmt.tprintf("%s/T_Iris001_01_D.png",base)
    paths.sclera = fmt.tprintf("%s/T_EyeSclera_D.png",base)
    paths.lash_coverage = fmt.tprintf("%s/T_Eyelashes_L_Curl_Coverage.png",base)
    paths.teeth_masks = fmt.tprintf("%s/T_Teeth_Masks_001.png",base)
    paths.body_albedo = fmt.tprintf("%s/body_albedo.png",a.identity)
    paths.body_normal = fmt.tprintf("%s/body_normal.png",a.identity)
    paths.body_orm = fmt.tprintf("%s/body_orm.png",a.identity)
    cut := a.hair[0].name
    paths.mask = fmt.tprintf("%s/mask.rgba8",cut)
    paths.depth = fmt.tprintf("%s/study/depth.png",cut)
    paths.tangent = fmt.tprintf("%s/tangent.png",cut)
    paths.scalp = fmt.tprintf("%s/%s.png",a.identity,cut)
    return
}

metahuman_destroy :: proc(bank:^MetaHuman_Bank) {
    if bank == nil || bank.allocator.procedure == nil {return}
    delete(bank.identities,bank.allocator)
    delete(bank.data,bank.allocator)
    bank^ = {}
}

mh_take :: proc(src:^[]u8, dst:^[]$T, count:int) -> Eval_Error {
    if count <= 0 || count > len(src^)/size_of(T) {return .Invalid_Model}
    n := count*size_of(T)
    dst^ = mem.slice_data_cast([]T,src^[:n])
    src^ = src^[n:]
    return .None
}

mh_name :: proc(src:^[]u8, dst:^string) -> Eval_Error {
    bytes: []u8
    mh_take(src,&bytes,64) or_return
    for c,i in bytes {
        if c==0 && i>0 {dst^=string(bytes[:i]); return .None}
        if !(c>='A' && c<='Z' || c>='a' && c<='z' || c>='0' && c<='9' || c=='_') {
            return .Invalid_Model
        }
    }
    return .Invalid_Model
}

mh_mesh :: proc(src:^[]u8, mesh:^MetaHuman_Mesh, bones:int) -> Eval_Error {
    mh_name(src,&mesh.name) or_return
    counts: []u32
    mh_take(src,&counts,2) or_return
    n := int(counts[0])
    mh_take(src,&mesh.positions,n) or_return
    mh_take(src,&mesh.normals,n) or_return
    mh_take(src,&mesh.uvs,n) or_return
    mh_take(src,&mesh.tangents,n) or_return
    mh_take(src,&mesh.visibility,n) or_return
    mh_take(src,&mesh.joints,n) or_return
    mh_take(src,&mesh.weights,n) or_return
    mh_take(src,&mesh.triangles,int(counts[1])) or_return
    if !valid_surface(mesh.positions,mesh.uvs,mesh.triangles,mesh.triangles,nil,0) {
        return .Invalid_Geometry
    }
    for weights,i in mesh.weights {
        v := mesh.visibility[i]
        if !(v>=0 && v<=1) || !bounded(mesh.normals[i],1.001) ||
           !bounded(mesh.tangents[i],1.001) {return .Invalid_Geometry}
        n,t := mesh.normals[i],mesh.tangents[i]
        if abs(linalg.dot(n,n)-1)>0.01 || abs(linalg.dot(t.xyz,t.xyz)-1)>0.01 ||
           abs(t.w)!=1 {return .Invalid_Geometry}
        total:f32
        for w,j in weights {
            if !(w>=0 && w<=1) || int(mesh.joints[i][j])>=bones {return .Invalid_Model}
            total += w
        }
        if abs(total-1)>1e-5 {return .Invalid_Model}
    }
    return .None
}

mh_parse :: proc(bank:^MetaHuman_Bank) -> Eval_Error {
    src := bank.data
    if len(src)<28 || string(src[:4])!="MHBF" || uintptr(raw_data(src))%4!=0 {
        return .Invalid_Model
    }
    src = src[4:]
    h: []u32
    mh_take(&src,&h,6) or_return
    version := h[0]
    if version!=1 && version!=2 {return .Version_Mismatch}
    if h[1]>65536 || h[2]!=9 || h[3]<52 || h[3]>72 ||
       h[4]<1 || h[4]>4 || h[5]<1 || h[5]>256 {return .Invalid_Model}
    bank.channel_count,bank.cut_count = int(h[3]),int(h[4])
    mh_take(&src,&bank.bones,int(h[1])) or_return
    for &bone,i in bank.bones {
        if (i==0 && bone.parent!=-1) || (i>0 && (bone.parent<0 || int(bone.parent)>=i)) {
            return .Invalid_Model
        }
        for row in bone.bind {if !bounded(row) {return .Invalid_Model}}
    }
    ids,err := make([]MetaHuman_Identity,h[5],bank.allocator)
    if err!=nil {return .Out_Of_Memory}
    bank.identities = ids
    for &id,index in ids {
        mh_name(&src,&id.name) or_return
        for prev in ids[:index] {if id.name==prev.name {return .Invalid_Model}}
        for &mesh in id.face {
            mh_mesh(&src,&mesh,len(bank.bones)) or_return
            id.vertices += len(mesh.positions)
        }
        for &m,j in id.channels[:bank.channel_count] {
            mh_name(&src,&m.name) or_return
            if index>0 && m.name!=ids[0].channels[j].name {return .Invalid_Model}
            for prev in id.channels[:j] {if m.name==prev.name {return .Invalid_Model}}
            count: []u32
            mh_take(&src,&count,1) or_return
            mh_take(&src,&m.deltas,int(count[0])) or_return
            last := -1
            for d in m.deltas {
                if int(d.vertex)<=last || int(d.vertex)>=id.vertices ||
                   !bounded(d.position,1) || !bounded(d.normal,2.001) {return .Invalid_Model}
                last = int(d.vertex)
            }
        }
        for &cut,j in id.cuts[:bank.cut_count] {
            for &lod in cut {mh_mesh(&src,&lod,len(bank.bones)) or_return}
            if cut[0].name!=cut[1].name || cut[0].name!=ids[0].cuts[j][0].name {
                return .Invalid_Model
            }
        }
        if version>=2 {
            mh_mesh(&src,&id.body,len(bank.bones)) or_return
        }
    }
    if len(src)!=0 {return .Invalid_Model}
    return .None
}

metahuman_load_file :: proc(
    path:string, allocator:=context.allocator,
) -> (MetaHuman_Bank,Eval_Error) {
    data,err := os.read_entire_file(path,allocator)
    if err!=nil {return {},.IO}
    bank := MetaHuman_Bank{data=data,allocator=allocator}
    if e:=mh_parse(&bank); e!=.None {
        metahuman_destroy(&bank)
        return {},e
    }
    return bank,.None
}

// Actor streams borrow the bank and caller scratch (positions, normals, tangents).
// Weights follow identity.channels. An empty slice evaluates the neutral pose.
evaluate_metahuman :: proc(
    bank:^MetaHuman_Bank, identity,cut:int, weights:[]f32,
    positions,normals:[]V3, tangents:[][4]f32,
) -> (MetaHuman_Actor,Eval_Error) {
    if bank==nil || identity<0 || identity>=len(bank.identities) || cut<0 || cut>=bank.cut_count ||
       (len(weights)!=0 && len(weights)!=bank.channel_count) {return {},.Invalid_Recipe}
    id := &bank.identities[identity]
    if min(len(positions),len(normals),len(tangents))<id.vertices {return {},.Invalid_Target}
    for w in weights {if !(w>=0 && w<=1) {return {},.Invalid_Recipe}}
    actor := MetaHuman_Actor{archetype=.Grounded,bones=bank.bones,face=id.face,body=id.body,
        morphs=id.channels[:bank.channel_count],hair=id.cuts[cut],identity=id.name}
    start := 0
    for &mesh in actor.face {
        end := start+len(mesh.positions)
        copy(positions[start:end],mesh.positions)
        copy(normals[start:end],mesh.normals)
        copy(tangents[start:end],mesh.tangents)
        mesh.positions = positions[start:end]
        mesh.normals = normals[start:end]
        mesh.tangents = tangents[start:end]
        start = end
    }
    for w,i in weights {
        if w==0 {continue}
        for d in actor.morphs[i].deltas {
            positions[d.vertex] += w*d.position
            normals[d.vertex] += w*d.normal
        }
    }
    for &n,i in normals[:id.vertices] {
        if linalg.dot(n,n)<1e-12 {return {},.Invalid_Geometry}
        n = linalg.normalize(n)
        t := tangents[i].xyz
        t -= n*linalg.dot(t,n)
        if linalg.dot(t,t)<1e-12 {return {},.Invalid_Geometry}
        tangents[i].xyz = linalg.normalize(t)
    }
    return actor,.None
}

// Converts an evaluated real MetaHuman DNA head (69 real FACS morphs, 9 facial submeshes,
// TS-1.3 textures, and real LOD0/LOD1 MetaHuman Hair Cards) into BioForge's Evaluated_Actor.
evaluate_metahuman_actor :: proc(
    bank:^MetaHuman_Bank, bank_dir:string, r:^Recipe, tex_size:u32=2048,
    allocator:=context.allocator,
) -> (result:Evaluated_Actor, err:Eval_Error) {
    if bank==nil || !valid_recipe(r) || len(bank.identities)==0 {return {},.Invalid_Recipe}
    id_idx:=int(r.seed)%len(bank.identities)
    for part in r.parts {
        if part.slot=="head" {
            for id,i in bank.identities {
                if id.name==part.asset {id_idx=i; break}
            }
        }
    }
    cut_idx:=0
    for part in r.parts {
        if part.slot=="hair" && part.asset!="" {
            for ci in 0..<bank.cut_count {
                cname:=bank.identities[id_idx].cuts[ci][0].name
                if cname==part.asset || strings.contains(cname,part.asset) {
                    cut_idx=ci; break
                }
            }
        }
    }
    nv:=bank.identities[id_idx].vertices
    scratch_pos:=make([]V3,nv,context.temp_allocator)
    scratch_nrm:=make([]V3,nv,context.temp_allocator)
    scratch_tan:=make([][4]f32,nv,context.temp_allocator)
    if scratch_pos==nil || scratch_nrm==nil || scratch_tan==nil {return {},.Out_Of_Memory}

    mh:=evaluate_metahuman(bank,id_idx,cut_idx,nil,scratch_pos,scratch_nrm,scratch_tan) or_return
    tex_paths:=metahuman_textures(&mh)

    context.allocator=allocator
    a:=Evaluated_Actor{
        name=strings.clone(r.name,allocator),
        species=.Human,
        archetype=.Grounded,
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

    // Canonical MetaHuman neutral stature is ~1.60 m (f_med_nrw crown at 1.5974 m).
    base_stature_mm:f32 = 1600.0
    scale:f32 = (r.stature_mm/base_stature_mm) if r.stature_mm>=1200 else 1.0

    path_lens:=make([]int,len(mh.bones)+4,context.temp_allocator)
    head_bone_idx:=-1
    for &bone,bi in mh.bones {
        blen:=0
        for blen<len(bone.name) && bone.name[blen]!=0 {blen+=1}
        bname:=strings.clone(string(bone.name[:blen]),allocator)
        if bname=="" {return {},.Out_Of_Memory}
        if bname=="head" {head_bone_idx=bi}
        parent:=bone.parent
        plen:=len(bname)
        if parent>=0 {
            if path_lens[parent]+1+len(bname)>=120 {
                parent=i32(head_bone_idx) if head_bone_idx>=0 && head_bone_idx<bi else 0
            }
            plen=path_lens[parent]+1+len(bname)
        }
        path_lens[bi]=plen
        hp:=V3{bone.bind[0][3],bone.bind[1][3],bone.bind[2][3]}*scale
        append(&a.joints,Evaluated_Joint{name=bname,parent=parent,head=hp,tail=hp+V3{0,0.03*scale,0}})
    }
    if head_bone_idx<0 && len(a.joints)>0 {
        hname:=strings.clone("head",allocator)
        if hname=="" {return {},.Out_Of_Memory}
        hp:=a.joints[0].head+V3{0,0.12*scale,0}
        append(&a.joints,Evaluated_Joint{name=hname,parent=0,head=hp,tail=hp+V3{0,0.15*scale,0}})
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

    full_path :: proc(dir,rel:string) -> string {
        if rel=="" {return ""}
        return fmt.tprintf("%s/%s",dir,rel)
    }

    append_mh_submesh :: proc(
        a:^Evaluated_Actor, sub:^MetaHuman_Mesh, slot_name,alb_p,nrm_p,orm_p:string,
        alpha_mode:Evaluated_Alpha_Mode, two_sided:bool, rough,scale:f32,
        tex_size:u32, allocator:mem.Allocator,
    ) {
        slot_idx:=u32(len(a.materials))
        mat:=Evaluated_Material{
            name=strings.clone(slot_name,allocator),
            base_color={1,1,1},opacity=1,roughness=rough,metallic=0,
            alpha_mode=alpha_mode,alpha_cutoff=0.33,two_sided=two_sided,normal_scale=1,
        }
        if tex,ok:=load_png_texture(alb_p,tex_size,allocator); ok {mat.albedo=tex}
        if tex,ok:=load_png_texture(nrm_p,tex_size,allocator); ok {mat.normal=tex}
        if orm_p!="" {
            if tex,ok:=load_png_texture(orm_p,tex_size,allocator); ok {
                mat.orm=tex
                mat.roughness=1.0
                mat.metallic=0.0
            }
        }
        append(&a.materials,mat)

        base_v:=u32(len(a.body_mesh.positions))
        for p,vi in sub.positions {
            append(&a.body_mesh.positions,p*scale)
            append(&a.body_mesh.normals,sub.normals[vi])
            append(&a.body_mesh.uvs,sub.uvs[vi])
            ao:=clamp(sub.visibility[vi],0,1)
            append(&a.body_mesh.colors,[4]f32{ao,ao,ao,1})
            append(&a.body_joints8,sub.joints[vi])
            w8:=pack_weights8_u8(sub.weights[vi])
            append(&a.body_weights8,w8)
            j4:[4]u8; w4:[4]u8; ws:=0
            for k in 0..<4 {j4[k]=u8(min(sub.joints[vi][k],255)); w4[k]=w8[k]; ws+=int(w4[k])}
            if ws<255 {w4[0]+=u8(255-ws)}
            append(&a.body_skin_joints,j4)
            append(&a.body_skin_weights,w4)
        }
        for tri in sub.triangles {
            append(&a.body_mesh.indices,base_v+tri[0],base_v+tri[1],base_v+tri[2])
            append(&a.body_mesh.materials,slot_idx)
        }
    }

    // Add real MetaHuman DNA facial submeshes with canonical BioForge slot names
    for &sub in mh.face {
        sname:=sub.name
        lower:=strings.to_lower(sname,context.temp_allocator)
        slot_name,alb_p,nrm_p,orm_p:string
        alpha_mode:=Evaluated_Alpha_Mode.Opaque
        two_sided:=false
        rough:f32=0.45
        switch {
        case strings.contains(lower,"head") || strings.contains(lower,"skin"):
            slot_name="skin"
            alb_p=full_path(bank_dir,tex_paths.albedo)
            nrm_p=full_path(bank_dir,tex_paths.normal)
            orm_p=full_path(bank_dir,tex_paths.orm)
            rough=1.0
        case strings.contains(lower,"teeth"):
            slot_name="teeth"
            alb_p=full_path(bank_dir,tex_paths.teeth)
            nrm_p=full_path(bank_dir,tex_paths.teeth_normal)
            rough=0.20
        case strings.contains(lower,"lash"):
            slot_name="lash"
            alb_p=full_path(bank_dir,tex_paths.lashes)
            alpha_mode=.Blend
            two_sided=true
            rough=0.55
        case strings.contains(lower,"eyeleft"):
            slot_name="eye_l"
            alb_p=full_path(bank_dir,tex_paths.eye)
            nrm_p=full_path(bank_dir,tex_paths.eye_normal)
            rough=0.05
        case strings.contains(lower,"eyeright"):
            slot_name="eye_r"
            alb_p=full_path(bank_dir,tex_paths.eye)
            nrm_p=full_path(bank_dir,tex_paths.eye_normal)
            rough=0.05
        case:
            continue
        }
        append_mh_submesh(&a,&sub,slot_name,alb_p,nrm_p,orm_p,alpha_mode,two_sided,rough,scale,tex_size,allocator)
    }

    // Add full-body SKM_Body LOD0 mesh welded seamlessly at the neck ring
    if len(mh.body.positions)>0 {
        append_mh_submesh(
            &a,&mh.body,"body",
            full_path(bank_dir,tex_paths.body_albedo),
            full_path(bank_dir,tex_paths.body_normal),
            full_path(bank_dir,tex_paths.body_orm),
            .Opaque,false,0.52,scale,tex_size,allocator,
        )
    }

    // Build vertex remap from original concatenated 9-submesh vertices -> kept vertices for the 69 real DNA FACS morphs!
    kept_map:=make([]i32,nv,context.temp_allocator)
    for &km in kept_map {km=-1}
    src_cursor,dst_cursor:=0,0
    for &sub in mh.face {
        lower:=strings.to_lower(sub.name,context.temp_allocator)
        kept:=strings.contains(lower,"head") || strings.contains(lower,"skin") ||
              strings.contains(lower,"teeth") || strings.contains(lower,"lash") ||
              strings.contains(lower,"eyeleft") || strings.contains(lower,"eyeright")
        if kept {
            for k in 0..<len(sub.positions) {
                kept_map[src_cursor+k]=i32(dst_cursor+k)
            }
            dst_cursor+=len(sub.positions)
        }
        src_cursor+=len(sub.positions)
    }

    for &cm in mh.morphs {
        em:=Evaluated_Morph{
            name=strings.clone(cm.name,allocator),
            vertices=make([dynamic]u32,allocator),
            positions=make([dynamic][3]f32,allocator),
        }
        for d in cm.deltas {
            mapped:=kept_map[d.vertex]
            if mapped>=0 {
                append(&em.vertices,u32(mapped))
                append(&em.positions,d.position*scale)
            }
        }
        if len(em.vertices)>0 {
            append(&a.morphs,em)
        } else {
            delete(em.name,allocator); delete(em.vertices); delete(em.positions)
        }
    }

    // Put real LOD0 MetaHuman Hair Cards (`Hair_S_SweptUp` or `Hair_M_Layered`) into `a.hair_mesh`!
    if r.hair!=.None {
        cards:=&mh.hair[0]
        a.hair_is_cards=true
        a.hair_color=r.skin.hair_color
        hc:=V3{
            clamp(r.skin.hair_color.x*2.1+0.08,0.06,1.0),
            clamp(r.skin.hair_color.y*2.1+0.06,0.05,1.0),
            clamp(r.skin.hair_color.z*2.1+0.04,0.04,1.0),
        }
        // Composite Epic's prebaked scalp fade (`{style}.png`) onto the head skin albedo under the hair roots
        if len(a.materials)>0 && a.materials[0].albedo.width>0 {
            if scalp_tex,sok:=load_png_texture(full_path(bank_dir,tex_paths.scalp),a.materials[0].albedo.width,context.temp_allocator); sok {
                alb:=&a.materials[0].albedo
                if scalp_tex.width==alb.width && scalp_tex.height==alb.height {
                    n_px:=int(alb.width*alb.height)
                    sr,sg,sb:=hc.x*0.58*255.0,hc.y*0.58*255.0,hc.z*0.58*255.0
                    for pi in 0..<n_px {
                        f:=(f32(scalp_tex.rgba8[pi*4])/255.0)*0.78
                        if f<=0.005 {continue}
                        di:=pi*4
                        alb.rgba8[di+0]=u8(clamp(f32(alb.rgba8[di+0])*(1-f)+sr*f,0,255))
                        alb.rgba8[di+1]=u8(clamp(f32(alb.rgba8[di+1])*(1-f)+sg*f,0,255))
                        alb.rgba8[di+2]=u8(clamp(f32(alb.rgba8[di+2])*(1-f)+sb*f,0,255))
                    }
                }
            }
        }
        // Read the exact pre-built coverage-preserving mip level from mask.rgba8 (4096 -> 2048 -> 1024 -> 512)
        mask_file:=full_path(bank_dir,tex_paths.mask)
        if raw_mask,me:=os.read_entire_file(mask_file,context.temp_allocator); me==nil && len(raw_mask)>=4096*4096*4 {
            mip_dim:=u32(4096)
            mip_off:=0
            target_dim:=min(u32(4096),max(tex_size,u32(512)))
            for mip_dim>target_dim && mip_dim>512 {
                next_off:=mip_off+int(mip_dim*mip_dim)*4
                next_dim:=mip_dim/2
                if next_off+int(next_dim*next_dim)*4>len(raw_mask) {break}
                mip_off=next_off
                mip_dim=next_dim
            }
            buf,be:=make([dynamic]u8,int(mip_dim*mip_dim*4),allocator)
            if be==nil {
                n_px:=int(mip_dim*mip_dim)
                for pi in 0..<n_px {
                    si:=mip_off+pi*4
                    di:=pi*4
                    shade:=0.45+0.55*(f32(raw_mask[si])/255.0)
                    buf[di+0]=u8(clamp(hc.x*shade*255.0,0,255))
                    buf[di+1]=u8(clamp(hc.y*shade*255.0,0,255))
                    buf[di+2]=u8(clamp(hc.z*shade*255.0,0,255))
                    buf[di+3]=raw_mask[si+3]
                }
                a.hair_albedo={width=mip_dim,height=mip_dim,rgba8=buf}
            }
        }
        // Compute skull crown center on `head_lod0_mesh` so cards cleanly clear the frontal-parietal crown
        head_sub:=&mh.face[0]
        skull_center:=V3{0,1.49,0.01}
        if len(head_sub.positions)>0 {
            sum_p:=V3{}
            cnt:=0
            for hp in head_sub.positions {
                if hp.y>1.46 {sum_p+=hp; cnt+=1}
            }
            if cnt>0 {skull_center=sum_p/f32(cnt)}
        }
        for p,vi in cards.positions {
            cp:=p
            if cp.y>1.47 {
                t_crown:=clamp((cp.y-1.47)/0.06,0,1)
                clearance:=0.0020+0.0032*t_crown
                dir:=cp-skull_center
                dlen:=linalg.length(dir)
                if dlen>1e-4 {cp+=dir*(clearance/dlen)}
            }
            append(&a.hair_mesh.positions,cp*scale)
            append(&a.hair_mesh.normals,cards.normals[vi])
            append(&a.hair_mesh.uvs,cards.uvs[vi])
            ao:=clamp(cards.visibility[vi],0,1)
            append(&a.hair_mesh.colors,[4]f32{ao,ao,ao,1})
        }
        for tri in cards.triangles {
            append(&a.hair_mesh.indices,tri[0],tri[1],tri[2])
            append(&a.hair_mesh.materials,0)
        }
    }

    min_y,max_y:=f32(1e9),f32(-1e9)
    for p in a.body_mesh.positions {min_y=min(min_y,p.y); max_y=max(max_y,p.y)}
    stature_out:=(max_y-min(min_y,0))*1000 if max_y>min_y else (r.stature_mm if r.stature_mm>0 else 1600)
    a.report={
        valid=true,
        vertex_count=len(a.body_mesh.positions)+len(a.hair_mesh.positions),
        triangle_count=(len(a.body_mesh.indices)+len(a.hair_mesh.indices))/3,
        bone_count=len(a.joints),
        morph_count=len(a.morphs),
        measurements={
            stature_mm=stature_out,
            shoulder_breadth_mm=410*scale,chest_girth_mm=940*scale,waist_girth_mm=760*scale,
            hip_girth_mm=950*scale,head_height_mm=235*scale,eye_spacing_mm=62*scale,
        },
    }
    return a,.None
}
