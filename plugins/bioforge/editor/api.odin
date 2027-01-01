package bioforge_editor

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "mirai:asset"
import "eval/creatures"
import "core:strings"
import "mirai:core"
import "mirai:editor"
import "mirai:editor/api"
import "mirai:std/base"
import "eval"

Description :: struct {
    species:[1]string,
    archetypes:[]string,
    hair:[3]string,
    traits:[]string,
    trait_min,trait_max:f32,
    facs:[]string,
    fit_targets:[4]string,
}

Name :: struct {
    name:[64]u8 `mirai:"text"`,
    folder:[512]u8 `mirai:"optional,text,label=Folder under assets"`,
}

Skin :: struct {
    melanin,redness,freckles,age_tint,roughness_base,stylize_ao_opacity:f32 `mirai:"optional"`,
    lip_tint,hair_color,eye_color:[3]f32 `mirai:"optional"`,
}

Params :: struct {
    name:[64]u8 `mirai:"text"`,
    folder:[512]u8 `mirai:"optional,text"`,
    archetype:eval.Archetype_Kind `mirai:"optional"`,
    seed:u32 `mirai:"optional"`,
    stature_mm:f32 `mirai:"optional"`,
    hair:eval.Hair_Kind `mirai:"optional"`,
    hair_asset:[64]u8 `mirai:"optional,text"`,
    head_asset:[64]u8 `mirai:"optional,text"`,
    outfit_asset:[64]u8 `mirai:"optional,text"`,
    traits:[]eval.Trait_Entry `mirai:"optional"`,
    skin:Skin `mirai:"optional"`,
    fit:struct {
        stature_mm:f32 `mirai:"optional"`,
        shoulder_breadth_mm:f32 `mirai:"optional"`,
        waist_width:f32 `mirai:"optional"`,
        hip_width:f32 `mirai:"optional"`,
    } `mirai:"optional"`,
    reuse_outfit_prefab:[1024]u8 `mirai:"optional,text"`,
}

Recipe_Result :: struct {
    version:u32,name:string,species:eval.Species_Kind,archetype:eval.Archetype_Kind,
    seed:u32,stature_mm:f32,hair:eval.Hair_Kind,reuse_outfit_prefab:string,
    skin:eval.Skin_Params,traits:[]eval.Trait_Entry,parts:[]eval.Part_Slot,sockets:[]eval.Socket_Def,
}
Result :: struct {
    recipe:Recipe_Result,
    measurements:eval.Actor_Measurements,
    warnings:[]string,
    bones,morphs:[]string,
    vertices,triangles,bone_count,morph_count:int,
    baked:bool,
    sidecar:string,
    assets:[]Output,
    reuse:[]Reuse,
}

methods :: proc() -> [8]editor.Api_Method {
    result:=type_info_of(Result)
    return {
        {name="bioforge.describe",summary="List human presets, traits and supported measurements.",
         flags={.Read_Only},result=type_info_of(Description),run=describe},
        {name="bioforge.create",summary="Start a named human recipe in this editor.",
         params=type_info_of(Params),result=result,run=create},
        {name="bioforge.edit",summary="Patch the named recipe or reopen its baked sidecar.",
         params=type_info_of(Params),result=result,run=edit},
        {name="bioforge.bake",summary="Write native character assets and the editable recipe.",
         params=type_info_of(Name),result=result,run=bake},
        {name="bioforge.inspect",summary="Inspect the recipe, measurements, joints and expressions.",
         flags={.Read_Only},params=type_info_of(Name),result=result,run=inspect},
        {name="bioforge.export_glb",summary="Export a human recipe to source/ or bin/ as GLB.",
         params=type_info_of(Export_Params),result=type_info_of(Export_Result),run=export_glb},
        {name="bioforge.creature",summary="Bake a species or project JSON plan with optional grafts.",
         params=type_info_of(Creature_Params),result=type_info_of(Creature_Result),run=creature},
        {name="bioforge.import_capture",summary="Import Android MediaPipe .bfcap.json to native .anim.",
         params=type_info_of(Capture_Params),result=type_info_of(Capture_Result),run=import_capture},
    }
}

register :: proc(s:^editor.Session) {
    for m in methods() {editor.api_method_register(s,m)}
    editor.tool_entry(s,"bioforge","BioForge",.Sparkle)
}

describe :: proc(s:^editor.Session,c:^api.Call) {
    context.allocator=context.temp_allocator
    cat:=eval.describe_catalog()
    traits:=make([]string,len(cat.traits))
    for t,i in cat.traits {traits[i]=t.name}
    api.call_result(c,Description)^={
        species=cat.species,archetypes=cat.archetypes,
        hair=cat.hair_styles,traits=traits,trait_min= -1,trait_max=1,
        facs={},fit_targets=cat.fit_targets,
    }
}

valid_part :: proc(name:string) -> bool {
    for ch in name {
        if !('a'<=ch && ch<='z' || 'A'<=ch && ch<='Z' || '0'<=ch && ch<='9' ||
             ch=='_' || ch=='-') {return false}
    }
    return name!=""
}

valid_recipe :: proc(r:^eval.Recipe) -> bool {
    if r.version!=1 || r.species!=.Human || !valid_part(r.name) ||
       r.archetype>max(eval.Archetype_Kind) || r.hair>max(eval.Hair_Kind) ||
       !eval.stature_valid(r.stature_mm) ||
       len(r.traits)>len(eval.HUMAN_TRAIT_NAMES) || len(r.sockets)>32 {return false}
    for v,i in r.traits {
        if !eval.is_valid_human_trait(v.name) {return false}
        if !(v.value>=-1 && v.value<=1) {return false}
        for prior in r.traits[:i] {if prior.name==v.name {return false}}
    }
    skin:=r.skin
    if skin.stylize_ao_opacity>0.35 {return false}
    for v in transmute([15]f32)skin {if !(v>=0 && v<=1) {return false}}
    return true
}

patch :: proc(r:^eval.Recipe,p:^Params,c:^api.Call) {
    if api.call_given(c,"archetype") {r.archetype=p.archetype}
    if api.call_given(c,"hair") {r.hair=p.hair}
    if api.call_given(c,"hair_asset") {
        asset_name:=base.text_get(p.hair_asset[:])
        found_hair:=false
        for &part in r.parts {
            if part.slot=="hair" {part.asset=asset_name; part.mode="built_in"; found_hair=true; break}
        }
        if !found_hair && asset_name!="" {append(&r.parts,eval.Part_Slot{"hair",asset_name,"built_in"})}
        if r.hair==.None && asset_name!="" {r.hair=.Sculpted_Short}
    }
    if api.call_given(c,"head_asset") {
        asset_name:=base.text_get(p.head_asset[:])
        found_head:=false
        for &part in r.parts {
            if part.slot=="head" {part.asset=asset_name; part.mode="built_in"; found_head=true; break}
        }
        if !found_head && asset_name!="" {append(&r.parts,eval.Part_Slot{"head",asset_name,"built_in"})}
    }
    if api.call_given(c,"outfit_asset") {
        asset_name:=base.text_get(p.outfit_asset[:])
        found_outfit:=false
        for &part in r.parts {
            if part.slot=="outfit" {part.asset=asset_name; part.mode="built_in"; found_outfit=true; break}
        }
        if !found_outfit && asset_name!="" {append(&r.parts,eval.Part_Slot{"outfit",asset_name,"built_in"})}
    }
    if api.call_given(c,"seed") {r.seed=p.seed}
    if api.call_given(c,"stature_mm") {r.stature_mm=p.stature_mm}
    if api.call_given(c,"reuse_outfit_prefab") {r.reuse_outfit_prefab=base.text_get(p.reuse_outfit_prefab[:])}
    if len(p.traits)>len(eval.HUMAN_TRAIT_NAMES) || reserve(&r.traits,len(eval.HUMAN_TRAIT_NAMES))!=nil {
        api.call_fail(c,api.INVALID_PARAMS,"Cannot store this many traits");return
    }
    for trait in p.traits {
        found:=false
        for &v in r.traits {if trait.name==v.name {v.value=trait.value;found=true;break}}
        if !found {append(&r.traits,trait)}
    }
    if api.call_given(c,"skin") {
        raw:=api.json_member(c.raw,"skin")
        if api.json_member(raw,"melanin")!="" {r.skin.melanin=p.skin.melanin}
        if api.json_member(raw,"redness")!="" {r.skin.redness=p.skin.redness}
        if api.json_member(raw,"freckles")!="" {r.skin.freckles=p.skin.freckles}
        if api.json_member(raw,"age_tint")!="" {r.skin.age_tint=p.skin.age_tint}
        if api.json_member(raw,"roughness_base")!="" {r.skin.roughness_base=p.skin.roughness_base}
        if api.json_member(raw,"stylize_ao_opacity")!="" {r.skin.stylize_ao_opacity=p.skin.stylize_ao_opacity}
        if api.json_member(raw,"lip_tint")!="" {r.skin.lip_tint=p.skin.lip_tint}
        if api.json_member(raw,"hair_color")!="" {r.skin.hair_color=p.skin.hair_color}
        if api.json_member(raw,"eye_color")!="" {r.skin.eye_color=p.skin.eye_color}
    }
    if api.call_given(c,"fit") {
        if p.fit.stature_mm!=0 {
            if !eval.stature_valid(p.fit.stature_mm) {
                api.call_fail(c,api.INVALID_PARAMS,"Fit target out of bounds");return
            }
            r.stature_mm=p.fit.stature_mm
        }
    }
}

Action :: enum {Create,Edit,Bake,Inspect,Export}
export_glb :: proc(s:^editor.Session,c:^api.Call) {run(s,c,.Export)}
create :: proc(s:^editor.Session,c:^api.Call) {run(s,c,.Create)}
edit :: proc(s:^editor.Session,c:^api.Call) {run(s,c,.Edit)}
bake :: proc(s:^editor.Session,c:^api.Call) {run(s,c,.Bake)}
inspect :: proc(s:^editor.Session,c:^api.Call) {run(s,c,.Inspect)}

run :: proc(s:^editor.Session,c:^api.Call,action:Action) {
    context.allocator=context.temp_allocator
    state:=core.world_storage_of(core.world_ref(s.editor_world,s.info,.Editor),Bioforge_Recipes)
    if state==nil {api.call_fail(c,api.SERVER_ERROR,"Missing Bioforge editor storage");return}
    key:Name
    if action==.Create || action==.Edit {
        p:=api.call_params(c,Params)
        key={p.name,p.folder}
    } else if action==.Export {
        p:=api.call_params(c,Export_Params)
        key={p.name,p.folder}
    } else {key=api.call_params(c,Name)^}
    name:=strings.clone(base.text_get(key.name[:]))
    if !valid_part(name) {api.call_fail(c,api.INVALID_PARAMS,"Use letters, numbers, '-' or '_'");return}
    slot,free:^Recipe_Slot
    for &item in state.slots {
        if item.name==key.name {slot=&item;break}
        if free==nil && item.size==0 {free=&item}
    }
    folder:=strings.trim_suffix(strings.trim_prefix(base.text_get(key.folder[:]),"assets/"),"/")
    if folder=="" && slot!=nil {folder=base.text_get(slot.folder[:])}
    if folder=="" {folder=fmt.tprintf("bioforge/%s",name)}
    for part in strings.split(folder,"/") {
        if !valid_part(part) {api.call_fail(c,api.INVALID_PARAMS,"Invalid folder under assets");return}
    }
    relative:=fmt.tprintf("%s/%s.bioforge.json",folder,name)
    path:=fmt.tprintf("%s/%s",s.assets_root,relative)
    r:=eval.Recipe{version=1,name=name,skin={melanin=0.33,redness=0.45,roughness_base=0.5,
        stylize_ao_opacity=0.16,hair_color={0.18,0.105,0.065},eye_color={0.21,0.34,0.31},
        lip_tint={0.76,0.35,0.34}}}
    baked:=false
    if action==.Create {
        if slot!=nil || editor.file_exists(s,path) {api.call_fail(c,api.INVALID_PARAMS,"Recipe already exists");return}
        if _,e:=append(&r.sockets,..([]eval.Socket_Def{{"hat","head",{0,0.13,0}},{"cape","spine_03",{0,0,0.09}},
            {"Backpack_BR","spine_03",{0,0,0.14}},{"hand_r_grip","hand_r",{}},{"hand_l_grip","hand_l",{}}}));e!=nil {
            api.call_fail(c,api.SERVER_ERROR,"Out of memory creating sockets");return
        }
    } else {
        data:[]u8
        if slot!=nil {data=slot.data[:slot.size];baked=slot.baked}
        else {data,baked=editor.file_read(s,path)}
        r={}
        if len(data)==0 || len(data)>8192 || json.unmarshal(data,&r)!=nil || r.name!=name || !valid_recipe(&r) {
            api.call_fail(c,api.INVALID_PARAMS,"Unknown or invalid recipe");return
        }
    }
    if action==.Create || action==.Edit {patch(&r,api.call_params(c,Params),c);baked=false}
    if c.failed {return}
    if !valid_recipe(&r) {api.call_fail(c,api.INVALID_PARAMS,"Invalid trait, skin or stature");return}
    if action==.Export {
        p:=api.call_params(c,Export_Params)
        problem:=write_glb(s,&r,base.text_get(p.path[:]),api.call_result(c,Export_Result))
        if problem!="" {api.call_fail(c,api.INVALID_PARAMS,problem)}
        return
    }
    tex_size:u32=2048 if action==.Bake else 32
    a,ok:=evaluate(&r,tex_size,context.temp_allocator)
    if !ok || !a.report.valid {api.call_fail(c,api.INVALID_PARAMS,"Actor evaluation failed");return}
    result:=api.call_result(c,Result)
    if action!=.Inspect {
        if slot==nil {slot=free}
        if slot==nil {api.call_fail(c,api.SERVER_ERROR,"Recipe cache full");return}
        data,e:=json.marshal(r)
        if e!=nil || len(data)>len(slot.data) {api.call_fail(c,api.SERVER_ERROR,"Cannot encode recipe");return}
        if action==.Bake {
            b,problem:=bake_actor(s,&a,&r,folder,data)
            if problem!="" {api.call_failf(c,api.SERVER_ERROR,"Bake failed: %s",problem);return}
            result.assets,result.reuse=b.files[:],b.reuse[:]
            baked=true
        }
        slot^={name=key.name,size=len(data),baked=baked}
        copy(slot.data[:],data)
        base.text_set(slot.folder[:],folder)
    }
    result.recipe={r.version,r.name,r.species,r.archetype,r.seed,r.stature_mm,r.hair,
                   r.reuse_outfit_prefab,r.skin,r.traits[:],r.parts[:],a.sockets[:]}
    result.baked,result.sidecar=baked,relative
    result.measurements,result.warnings=a.report.measurements,a.report.warnings[:]
    result.vertices,result.triangles=len(a.body_mesh.positions),len(a.body_mesh.indices)/3
    result.bone_count,result.morph_count=len(a.joints),len(a.morphs)
    result.bones=make([]string,len(a.joints))
    result.morphs=make([]string,len(a.morphs))
    if len(result.bones)!=len(a.joints) || len(result.morphs)!=len(a.morphs) {
        api.call_fail(c,api.SERVER_ERROR,"Out of memory returning rig");return
    }
    for j,i in a.joints {result.bones[i]=j.name}
    for m,i in a.morphs {result.morphs[i]=m.name}
}

Export_Params :: struct {
    name:[64]u8 `mirai:"text"`,
    folder:[512]u8 `mirai:"optional,text"`,
    path:[512]u8 `mirai:"text"`,
}
Export_Result :: struct {path:string,bytes:u64,vertices,triangles,bones,morphs:int}

write_glb :: proc(s:^editor.Session,r:^eval.Recipe,path:string,
                  result:^Export_Result) -> string {
    if s.project_root=="" || !strings.has_suffix(path,".glb") ||
       !(strings.has_prefix(path,"source/") || strings.has_prefix(path,"bin/")) {
        return "Use source/ or bin/ and a .glb filename"
    }
    for part in strings.split(strings.trim_suffix(path,".glb"),"/") {
        if !valid_part(part) {return "Invalid GLB path component"}
    }
    full:=fmt.tprintf("%s/%s",s.project_root,path)
    for ch,i in path {
        if ch!='/' {continue}
        dir:=full[:len(s.project_root)+1+i]
        info,e:=os.lstat(dir,context.temp_allocator)
        if e==.Not_Exist {
            if os.make_directory(dir)!=nil {return "Cannot create export directory"}
        } else if e!=nil || info.type!=.Directory {return "Unsafe export directory"}
    }
    info,e:=os.lstat(full,context.temp_allocator)
    if e!=.Not_Exist && (e!=nil || info.type!=.Regular) {return "Unsafe export target"}
    a,ok:=evaluate(r,2048,context.temp_allocator)
    if !ok || !a.report.valid {return "Actor evaluation failed"}
    if export_evaluated_actor_glb(&a,full)!=.None {return "Cannot write GLB"}
    state,err:=base.file_state(full)
    if err!=nil {return "Cannot read GLB size"}
    result^={path,state.size,len(a.body_mesh.positions)+len(a.hair_mesh.positions),
             (len(a.body_mesh.indices)+len(a.hair_mesh.indices))/3,len(a.joints),len(a.morphs)}
    return ""
}

Species :: enum {dog,raptor,alien,fish,whale,crab,beetle,snake,trex,mantis}
Donor :: enum {None,dog,raptor,alien,fish,whale,crab,beetle,snake,trex,mantis}
Creature_Params :: struct {
    name:[64]u8 `mirai:"text"`,
    species:Species `mirai:"optional"`,
    plan_path:[512]u8 `mirai:"optional,text"`,
    folder:[512]u8 `mirai:"optional,text"`,
    seed:u32 `mirai:"optional"`,
    detail:int `mirai:"optional,min=0,max=2"`,
    activation:f32 `mirai:"optional,min=0,max=1"`,
    grafts:struct {head,limbs,tail:Donor `mirai:"optional"`} `mirai:"optional"`,
}
Creature_Result :: struct {assets:[]Output,vertices,triangles,bones:int,sidecar:string}

creature :: proc(s:^editor.Session,c:^api.Call) {
    context.allocator=context.temp_allocator
    problem:=write_creature(s,api.call_params(c,Creature_Params),api.call_result(c,Creature_Result))
    if problem!="" {api.call_fail(c,api.INVALID_PARAMS,problem)}
}

read_creature_plan :: proc(root,path:string) -> (string,string) {
    if root=="" || !strings.has_suffix(path,".json") {return "","Expected project JSON path"}
    for part in strings.split(strings.trim_suffix(path,".json"),"/",context.temp_allocator) {
        if !valid_part(part) {return "","Invalid creature plan path"}
    }
    // Resolve against a directory handle so symlinks cannot escape the project.
    dir,e:=os.open(root)
    if e!=nil {return "","Cannot open project directory"}
    defer os.close(dir)
    info,err:=os.stat(path,context.temp_allocator,vfs=dir)
    if err!=nil || info.type!=.Regular || info.size<=0 || info.size>creatures.MAX_PLAN_BYTES {
        return "","Expected a regular project plan up to 256 KiB"
    }
    file,open_err:=os.open(path,vfs=dir)
    if open_err!=nil {return "","Cannot open creature plan"}
    defer os.close(file)
    data,alloc_err:=make([]u8,int(info.size),context.temp_allocator)
    if alloc_err!=nil {return "","Cannot allocate creature plan"}
    n,read_err:=os.read_full(file,data)
    if read_err!=nil || n!=len(data) {return "","Cannot read creature plan"}
    return string(data),""
}

write_creature :: proc(s:^editor.Session,p:^Creature_Params,result:^Creature_Result) -> string {
    name:=base.text_get(p.name[:])
    if !valid_part(name) {return "Invalid creature name"}
    folder:=strings.trim_suffix(strings.trim_prefix(base.text_get(p.folder[:]),"assets/"),"/")
    if folder=="" {folder=fmt.tprintf("bioforge/%s",name)}
    for part in strings.split(folder,"/") {
        if !valid_part(part) {return "Invalid folder under assets"}
    }
    rec:=creatures.Creature_Recipe{seed=int(p.seed),detail=p.detail,activation=p.activation}
    path:=base.text_get(p.plan_path[:])
    if path!="" {
        source,problem:=read_creature_plan(s.project_root,path)
        if problem!="" {return problem}
        rec.custom_plan_json=source
    } else {
        rec.species=fmt.tprintf("%v",p.species)
    }
    rec.grafts=make(map[string]string)
    slots:=creatures.SLOTS
    for donor,i in ([3]Donor{p.grafts.head,p.grafts.limbs,p.grafts.tail}) {
        if donor!=.None {rec.grafts[slots[i]]=fmt.tprintf("%v",donor)}
    }
    a,err:=creatures.evaluate_creature(&rec,context.temp_allocator)
    if err!=.None {return fmt.tprintf("Creature evaluation failed: %v",err)}
    data,e:=json.marshal(rec)
    if e!=nil {return "Cannot encode creature recipe"}
    r:=eval.Recipe{name=name,species=a.species}
    b,problem:=bake_actor(s,&a,&r,folder,data)
    if problem!="" {return problem}
    result^={b.files[:],len(a.body_mesh.positions),len(a.body_mesh.indices)/3,len(a.joints),
             fmt.tprintf("%s.bioforge.json",b.prefix)}
    return ""
}

Capture_Params :: struct {
    input:[512]u8 `mirai:"text"`,
    output:[512]u8 `mirai:"text"`,
    skeleton:[512]u8 `mirai:"optional,text"`,
}
Capture_Result :: struct {path:string,id:base.Asset_Id}

import_capture :: proc(s:^editor.Session,c:^api.Call) {
    context.allocator=context.temp_allocator
    p:=api.call_params(c,Capture_Params)
    in_rel:=base.text_get(p.input[:])
    out_rel:=strings.trim_prefix(base.text_get(p.output[:]),"assets/")
    if s.project_root=="" || in_rel=="" || !strings.has_suffix(out_rel,".anim") {
        api.call_fail(c,api.INVALID_PARAMS,"Provide project input .bfcap.json and assets output .anim");return
    }
    for part in strings.split(strings.trim_suffix(out_rel,".anim"),"/") {
        if !valid_part(part) {api.call_fail(c,api.INVALID_PARAMS,"Invalid output path");return}
    }
    in_full:=in_rel if strings.has_prefix(in_rel,"/") else fmt.tprintf("%s/%s",s.project_root,in_rel)
    out_full:=fmt.tprintf("%s/%s",s.assets_root,out_rel)
    tmp_full:=fmt.tprintf("%s/.bioforge_capture_tmp.anim",s.project_root)
    id:=asset.content_id("bioforge","asset",out_rel)
    skel:base.Asset_Id
    if skel_path:=strings.trim_prefix(base.text_get(p.skeleton[:]),"assets/");skel_path!="" {
        if rec,found:=asset.registry_find_path(&s.app.assets.registry,skel_path);found {skel=rec.id}
    }
    if err:=import_android_capture_anim(in_full,tmp_full,id,skel);err!=.None {
        api.call_failf(c,api.INVALID_PARAMS,"Capture import failed: %v",err);return
    }
    bytes,read_err:=os.read_entire_file(tmp_full,context.temp_allocator)
    _=os.remove(tmp_full)
    if read_err!=nil || !editor.file_set(s,out_full,bytes) {
        api.call_fail(c,api.SERVER_ERROR,"Cannot write capture animation");return
    }
    api.call_result(c,Capture_Result)^={path=out_rel,id=id}
}
