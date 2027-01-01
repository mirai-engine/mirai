package bioforge_editor

import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:os"
import "core:testing"
import "mirai:asset"
import importer "mirai:cook/import"
import "mirai:cook/import/gltf"
import "mirai:editor"
import "mirai:host"
import "mirai:std/anim"
import "mirai:std/base"
import "eval"
import "eval/creatures"

Creature_Case :: struct {species,slot,donor:string,feet:int}

@(test)
creature_matrix :: proc(t:^testing.T) {
    root:=base.test_folder(t,"creature-matrix")
    f:=new(Fixture)
    defer free(f)
    ready:=host.assets_init(&f.assets,{root=root,capacity=64,error_capacity=8})
    if !testing.expect(t,ready) {return}
    defer host.assets_destroy(&f.assets)
    f.app.assets,f.app.allocator=&f.assets,context.allocator
    defer host.app_content_destroy(&f.app)
    f.session.app,f.session.assets_root=&f.app,root
    f.session.project_root=root
    audit_project_plan(t,f)
    for c in ([]Creature_Case{
        {"dog","","",4},{"alien","","",6},{"raptor","","",2},{"whale","","",0},
        {"fish","","",0},{"beetle","","",6},{"crab","","",8},
        {"snake","","",0},{"trex","","",2},{"mantis","","",4},
        {"dog","limbs","alien",6},{"raptor","tail","dog",2},{"whale","tail","fish",0},
        {"beetle","limbs","crab",8},{"alien","head","raptor",6},{"dog","limbs","raptor",2},
    }) {
        for seed in ([2]int{1,71}) {
            for activation in ([2]f32{0,0.85}) {
                audit_creature(t,f,c,seed,activation)
            }
        }
    }
}

audit_creature :: proc(t:^testing.T,f:^Fixture,c:Creature_Case,seed:int,activation:f32) {
    arena:virtual.Arena
    if !testing.expect(t,virtual.arena_init_growing(&arena)==nil) {return}
    defer virtual.arena_destroy(&arena)
    context.temp_allocator=virtual.arena_allocator(&arena)
    tag:=fmt.tprintf("%v %d %.2f",c,seed,activation)
    r:=creatures.Creature_Recipe{species=c.species,detail=1,seed=seed,activation=activation}
    if c.slot!="" {r.grafts=make(map[string]string);r.grafts[c.slot]=c.donor}
    defer delete(r.grafts)
    a,e:=creatures.evaluate_creature(&r,context.allocator)
    if !testing.expectf(t,e==.None,"%s %v",tag,e) {return}
    defer eval.evaluated_actor_destroy(&a)
    m:=&a.body_mesh
    n:=len(m.positions)
    if !testing.expect(t,a.report.valid && n>0 && len(m.normals)==n && len(m.uvs)==n &&
        len(a.body_skin_joints)==n && len(a.body_skin_weights)==n &&
        len(a.materials)<=32 && len(m.indices)==3*len(m.materials),tag) {return}
    feet:=0
    soles:[256]f32
    for &h in soles {h=100}
    for j,i in a.joints {
        if !testing.expect(t,creatures.norm(j.head)<100 && creatures.norm(j.tail)<100 &&
            ((i==0 && j.parent== -1) || (j.parent>=0 && int(j.parent)<i)),tag) {return}
        if !strings.contains(j.name,"_foot_") {continue}
        if !testing.expect(t,j.parent>=0,tag) {return}
        feet+=1
        parent:=a.joints[j.parent]
        if !testing.expect(t,parent.parent>=0,tag) {return}
        u,v:=j.head-parent.head,parent.head-a.joints[parent.parent].head
        testing.expect(t,creatures.norm(creatures.cross(u,v))>0,tag)
    }
    testing.expectf(t,feet==c.feet,"%s feet %d",tag,feet)
    low,high:=f32(100),f32(0)
    for p,i in m.positions {
        soles[a.body_skin_joints[i].x]=min(soles[a.body_skin_joints[i].x],p.y)
        total:=0
        for w,k in a.body_skin_weights[i] {
            total+=int(w)
            if int(a.body_skin_joints[i][k])>=len(a.joints) {
                testing.expectf(t,false,"%s vertex %d joint %d",tag,i,k)
                return
            }
        }
        low,high=min(low,p.y),max(high,p.y)
        if !(creatures.norm(p)<100 && abs(creatures.norm(m.normals[i])-1)<1e-4 &&
            abs(m.uvs[i].x)<1e4 && abs(m.uvs[i].y)<1e4 && total==255) {
            testing.expectf(t,false,"%s vertex %d %v %v %d",tag,i,p,m.normals[i],total)
            return
        }
    }
    testing.expect(t,abs(low)<1e-6 && high>0,tag)
    volume:f64
    flipped,areas:[32]f64
    for slot,i in m.materials {
        v:=m.indices[3*i:][:3]
        if int(max(v[0],v[1],v[2]))>=n || int(slot)>=len(a.materials) {
            testing.expect(t,false,tag)
            return
        }
        p,q,s:=m.positions[v[0]],m.positions[v[1]],m.positions[v[2]]
        normal:=creatures.cross(q-p,s-p)
        if normal=={} {testing.expect(t,false,tag);return}
        volume+=f64(creatures.dot(p,normal))
        area:=f64(creatures.norm(normal))
        areas[slot]+=area
        if creatures.dot(normal,m.normals[v[0]]+m.normals[v[1]]+m.normals[v[2]])<0 {
            flipped[slot]+=area
        }
    }
    testing.expect(t,volume>0,tag)
    eyes:=false
    for &mat,i in a.materials {
        if mat.name=="Eyes" {
            eyes=mat.roughness<0.4 && areas[i]>0
            if r.grafts["head"]=="raptor" || c.species=="raptor" && c.slot!="head" {
                testing.expect(t,mat.iris_uv==creatures.RAPTOR_IRIS && mat.albedo.width==1024,tag)
            }
        }
        for tex in ([3]eval.Evaluated_Texture{mat.albedo,mat.normal,mat.orm}) {
            testing.expect(t,len(tex.rgba8)==4*int(tex.width*tex.height),tag)
        }
        // Smooth normals can turn across a sharp crease on a thin plate.
        testing.expect(t,areas[i]>0 && (mat.two_sided || flipped[i]<0.002*areas[i]),tag)
        switch mat.name {
        case "Cover","Flight":
            testing.expect(t,mat.two_sided && mat.alpha_mode==.Mask && mat.alpha_cutoff>0,tag)
        case "Membrane": testing.expect(t,mat.two_sided && mat.alpha_mode==.Blend,tag)
        case: testing.expect(t,mat.alpha_mode==.Opaque,tag)
        }
        testing.expect(t,mat.roughness>0 && mat.roughness<=1 && mat.metallic==0,tag)
        valid:=true
        roughness:u64
        for k:=0;k<len(mat.orm.rgba8);k+=4 {
            roughness+=u64(mat.orm.rgba8[k+1])
            valid=valid && mat.orm.rgba8[k]==255 && mat.orm.rgba8[k+2]==0
        }
        if pixels:=len(mat.orm.rgba8)/4;pixels>0 {
            testing.expect(t,valid && roughness>0 && roughness<255*u64(pixels),tag)
        }
    }
    testing.expect(t,eyes,tag)
    for j,i in a.joints {
        if !strings.contains(j.name,"_foot_") {continue}
        // The crab's rigid walking tip rotates about the propodus.
        bone:=int(j.parent) if strings.contains(a.joints[j.parent].name,"propodus") else i
        testing.expectf(t,soles[bone]<high*0.01,"%s %s gap %g",tag,j.name,soles[bone]/high)
    }
    if seed==1 && activation==0.85 {
        recipe,err:=json.marshal(r,allocator=context.temp_allocator)
        if testing.expect(t,err==nil,tag) {audit_creature_files(t,f,&a,c,recipe,tag)}
    }
}

audit_creature_files :: proc(t:^testing.T,f:^Fixture,a:^eval.Evaluated_Actor,c:Creature_Case,
                             recipe:[]u8,tag:string) {
    r:=eval.Recipe{name="Creature",species=a.species}
    b,problem:=bake_actor(&f.session,a,&r,"audit",recipe)
    if !testing.expectf(t,problem=="","%s %s",tag,problem) {return}
    if c.species=="dog" || c.species=="alien" || c.species=="raptor" || c.species=="trex" {
        body,ok:=asset.skeleton_body_detect(b.skeleton.bones,anim.body_map_empty())
        testing.expect(t,ok && body.bones[.Hip_L]>=0 && body.bones[.Knee_L]>=0 &&
            body.bones[.Foot_L]>=0 && body.bones[.Hip_R]>=0 && body.bones[.Knee_R]>=0 &&
            body.bones[.Foot_R]>=0,tag)
        if c.feet==2 {
            testing.expect(t,body.bones[.Shoulder_L]>=0 && body.bones[.Elbow_L]>=0 &&
                body.bones[.Hand_L]>=0 && body.bones[.Shoulder_R]>=0 &&
                body.bones[.Elbow_R]>=0 && body.bones[.Hand_R]>=0,tag)
        }
    }
    mats,tex:=0,0
    for file in b.files {
        full:=fmt.tprintf("%s/%s",f.session.assets_root,file.path)
        bytes,read:=editor.file_read(&f.session,full)
        data:=new(asset.Asset,context.temp_allocator)
        if !testing.expect(t,read && asset.asset_open(data,bytes,context.temp_allocator)==.None,
                           file.path) {return}
        testing.expect_value(t,asset.verify(data,b.types,file.path),"")
        switch data.blob.header.kind {
        case asset.KIND_TEXTURE:
            view,e:=asset.texture_view(data,b.types)
            testing.expect(t,e==.None && (.Srgb in view.info.flags)==
                           strings.has_suffix(file.path,"_albedo.tex"),file.path)
            tex+=1
        case asset.KIND_MATERIAL: mats+=1
        }
    }
    testing.expect(t,mats==len(a.materials) && tex>=3 && len(b.files)==4+mats+tex,tag)
    path:=fmt.tprintf("%s/creature.glb",f.session.assets_root)
    if !testing.expect_value(t,export_evaluated_actor_glb(a,path),.None) {return}
    model,failure:=importer.import_model(path,[]importer.Format{gltf.FORMAT})
    defer importer.model_destroy(&model)
    if !testing.expectf(t,failure.code==.None,"%s %v %s",tag,failure.code,failure.message) {return}
    if !testing.expect(t,len(model.meshes)==1 && len(model.skeletons)==1 &&
        len(model.materials)>=mats,tag) {return}
    mesh:=&model.meshes[0]
    testing.expect(t,len(mesh.skin)==len(mesh.vertices) && len(mesh.joints)==len(a.joints) &&
        .Has_Colors in mesh.flags,tag)
    for joint,i in mesh.joints {
        bone:=&model.skeletons[0].bones[joint.node]
        testing.expect_value(t,base.text_get(bone.name[:]),a.joints[i].name)
    }
    for &mat,i in a.materials {
        slot:=&model.materials[i]
        testing.expect(t,slot.name==mat.name && slot.info.roughness==mat.roughness &&
            slot.info.two_sided==mat.two_sided,tag)
    }
}

audit_project_plan :: proc(t:^testing.T,f:^Fixture) {
    context.allocator=context.temp_allocator
    root:=f.session.project_root
    outside:=base.test_folder(t,"outside-plans")
    source,_:=strings.replace_all(string(#load("eval/creatures/plans/snake.json")),"snake","cobra")
    for folder in ([2]string{root,outside}) {
        path:=fmt.tprintf("%s/cobra.json",folder)
        if !testing.expect(t,os.write_entire_file(path,transmute([]u8)source)==nil) {return}
    }
    for path in ([]string{"../cobra.json","/cobra.json","cobra.txt","a/../cobra.json",
                            "missing.json","..\\cobra.json"}) {
        _,why:=read_creature_plan(root,path)
        testing.expect(t,why!="",path)
    }
    if os.symlink(outside,fmt.tprintf("%s/escape",root))==nil {
        _,why:=read_creature_plan(root,"escape/cobra.json")
        testing.expect(t,why!="")
    }
    params:Creature_Params
    result:Creature_Result
    testing.expect(t,base.text_set(params.name[:],"Cobra") &&
                     base.text_set(params.plan_path[:],"cobra.json"))
    why:=write_creature(&f.session,&params,&result)
    testing.expect(t,why=="" && result.vertices>0 && result.bones==26,why)
}
