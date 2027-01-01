package bioforge_editor

import "core:encoding/json"
import "core:fmt"
import "core:math/linalg"
import "core:os"
import "core:testing"
import "mirai:asset"
import importer "mirai:cook/import"
import "mirai:cook/import/gltf"
import "mirai:editor"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"
import "eval"
import "eval/creatures"

@(test)
glb_raptor_materials :: proc(t:^testing.T) {
    recipe:=creatures.Creature_Recipe{species="raptor",seed=1,detail=0}
    actor,err:=creatures.evaluate_creature(&recipe,context.allocator)
    if !testing.expect_value(t,err,.None) {return}
    defer eval.evaluated_actor_destroy(&actor)
    path:=fmt.tprintf("%s/raptor.glb",base.test_folder(t,"glb-raptor"))
    if !testing.expect_value(t,export_evaluated_actor_glb(&actor,path),.None) {return}
    bytes,read:=os.read_entire_file(path,context.temp_allocator)
    if !testing.expect(t,read==nil && len(bytes)>28) {return}
    size:=int((cast(^u32le)raw_data(bytes[12:]))^)
    doc:struct {materials:[]struct {alphaMode:string,alphaCutoff:f32}}
    if !testing.expect(t,size<=len(bytes)-28 &&
        json.unmarshal(bytes[20:][:size],&doc,allocator=context.temp_allocator)==nil &&
        len(doc.materials)==len(actor.materials)) {return}
    model,failure:=importer.import_model(path,[]importer.Format{gltf.FORMAT})
    defer importer.model_destroy(&model)
    if !testing.expectf(t,failure.code==.None,"%v %s",failure.code,failure.message) {return}
    if !testing.expect(t,len(model.meshes)==1 && len(model.materials)>=len(actor.materials)) {return}
    testing.expect(t,.Has_Colors in model.meshes[0].flags)
    for m,i in actor.materials {
        slot:=&model.materials[i]
        testing.expect_value(t,slot.name,m.name)
        testing.expect_value(t,slot.info.roughness,m.roughness)
        testing.expect_value(t,slot.info.two_sided,m.two_sided)
        if m.normal.width>0 {testing.expect_value(t,slot.info.normal_scale,m.normal_scale)}
        if m.alpha_mode==.Mask {
            testing.expect_value(t,doc.materials[i].alphaMode,"MASK")
            testing.expect_value(t,doc.materials[i].alphaCutoff,m.alpha_cutoff)
            // The importer can cut all feathers to their mask outlines.
            image:=slot.images[.Base_Color]
            outlined:=slot.info.alpha_mode==.Opaque && image>=0 &&
                model.images[image].alpha_fill==m.alpha_cutoff &&
                len(model.meshes[0].outlines.cards)>0
            testing.expect(t,slot.info.alpha_mode==.Mask || outlined)
            testing.expect_value(t,slot.info.alpha_cutoff,m.alpha_cutoff)
        }
        if m.albedo.width>0 {testing.expect(t,slot.images[.Base_Color]>=0)}
    }
}

glb_round_trip :: proc(t:^testing.T,baked:bool) {
    root:=base.test_folder(t,"glb")
    path:=fmt.tprintf("%s/Human.glb",root)
    r:=eval.recipe_default(.Grounded,15,context.temp_allocator)
    a,ok:=evaluate(&r,128,context.temp_allocator)
    if !ok {
        // CI without local Epic MetaHuman bank: exercise the same bake & GLB round-trip on a creature.
        rec:=creatures.Creature_Recipe{species="dog",seed=15,detail=0}
        cerr:creatures.Creature_Error
        a,cerr=creatures.evaluate_creature(&rec,context.temp_allocator)
        if !testing.expect_value(t,cerr,.None) {return}
        r.species=a.species
    }
    native:asset.Mesh_View
    vertices:[dynamic]asset.Vertex
    indices:[dynamic]u32
    defer delete(vertices)
    defer delete(indices)
    if baked {
        f:=new(Fixture)
        defer free(f)
        ready:=host.assets_init(&f.assets,{root=root,capacity=32,error_capacity=8})
        if !testing.expect(t,ready) {return}
        defer host.assets_destroy(&f.assets)
        f.app.assets,f.app.allocator=&f.assets,context.allocator
        defer host.app_content_destroy(&f.app)
        f.session.app,f.session.assets_root=&f.app,root
        recipe,encoded:=eval.recipe_to_json(&r,context.temp_allocator)
        if !testing.expect_value(t,encoded,.None) {return}
        b,problem:=bake_actor(&f.session,&a,&r,"actor",recipe)
        if !testing.expect(t,problem=="",problem) {return}
        mesh,skeleton:[]u8
        for file,i in b.files {
            if file.path==fmt.tprintf("%s%s",b.prefix,".mesh") {mesh=b.bytes[i]}
            if file.path==fmt.tprintf("%s%s",b.prefix,".skeleton") {skeleton=b.bytes[i]}
        }
        err:=export_mirai_character_glb(b.types,mesh,skeleton,path)
        if !testing.expect_value(t,err,.None) {return}
        testing.expect_value(t,export_mirai_character_glb(b.types,mesh[:8],skeleton,path),.Invalid)
        file:=new(asset.Asset,context.temp_allocator)
        if !testing.expect(t,asset.asset_open(file,mesh,context.temp_allocator)==.None) {return}
        e:asset.Error
        native,e=asset.mesh_view(file,b.types)
        if !testing.expect(t,e==.None &&
            asset.mesh_level_decode(native.geometry,0,&vertices,&indices)) {return}
    } else {
        if !testing.expect_value(t,export_evaluated_actor_glb(&a,path),.None) {return}
        first:=a.body_mesh.indices[0]
        weights:=a.body_skin_weights[first]
        a.body_skin_weights[first]={}
        has8:=len(a.body_weights8)>int(first)
        var_w8:[8]u8
        if has8 {var_w8=a.body_weights8[first]; a.body_weights8[first]={}}
        testing.expect_value(t,export_evaluated_actor_glb(&a,path),.Invalid)
        a.body_skin_weights[first]=weights
        if has8 {a.body_weights8[first]=var_w8}
    }
    bytes,read:=os.read_entire_file(path,context.temp_allocator)
    if !testing.expect(t,read==nil && len(bytes)>28 && len(bytes)%4==0) {return}
    words:=([^]u32le)(raw_data(bytes))[:len(bytes)/4]
    if !testing.expect(t,string(bytes[:4])=="glTF" && words[1]==2 && int(words[2])==len(bytes) &&
        words[3]%4==0 && words[4]==0x4e4f534a) {return}
    end:=20+int(words[3])
    if !testing.expect(t,end+8<=len(bytes) && json.is_valid(bytes[20:end]) &&
        int(words[end/4])+end+8==len(bytes) && words[end/4+1]==0x004e4942) {return}
    result,failure:=importer.import_model(path,[]importer.Format{gltf.FORMAT})
    defer importer.model_destroy(&result)
    if !testing.expectf(t,failure.code==.None,"%v %s",failure.code,failure.message) {return}
    expected_meshes:=1 if (baked || len(a.hair_mesh.positions)==0) else 2
    if !testing.expect(t,len(result.skeletons)==1 &&
        len(result.meshes)==expected_meshes) {return}
    if !baked && len(a.hair_mesh.positions)>0 {testing.expect(t,len(result.images)>=2)}
    bones:=result.skeletons[0].bones
    if !testing.expect(t,len(bones)==len(a.joints) && len(a.joints)>=65) {return}
    for &m,mi in result.meshes {
        if !testing.expect(t,len(m.joints)==len(a.joints) && len(m.skin)==len(m.vertices)) {return}
        head:=-1
        for j,i in a.joints {
            joint:=m.joints[i]
            bone:=&bones[joint.node]
            testing.expect_value(t,base.text_get(bone.name[:]),j.name)
            if j.name=="head" {head=i}
            for x,k in j.head {testing.expect(t,abs(joint.inverse_bind[k,3]+x)<1e-6)}
        }
        if mi==0 {
            if !testing.expect(t,len(m.morphs)==len(a.morphs)) {return}
            for &target,i in m.morphs {
                testing.expect_value(t,base.text_get(target.name[:]),a.morphs[i].name)
                testing.expect(t,target.count>0)
            }
        }
        src:=&a.body_mesh if mi==0 else &a.hair_mesh
        // The glTF reader rejects zero-area faces after cluster quantization.
        source_indices:=indices[:] if baked else src.indices[:]
        expected_indices:=make([dynamic]u32,0,len(source_indices),context.temp_allocator)
        expected_slots:=make([dynamic]u32,0,len(source_indices)/3,context.temp_allocator)
        for at:=0;at<len(source_indices);at+=3 {
            face:=source_indices[at:][:3]
            x:[3][3]f32
            for i,k in face {x[k]=vertices[i].position if baked else src.positions[i]}
            if linalg.length(linalg.cross(x[1]-x[0],x[2]-x[0]))<1e-9 {continue}
            append(&expected_indices,..face)
            append(&expected_slots,vertices[face[0]].material if baked else src.materials[at/3])
        }
        if !testing.expect(t,len(m.indices)>0) ||
           !testing.expect_value(t,len(m.indices),len(expected_indices)) {return}
        for skin in m.skin {
            sum:=0
            for w in skin.weights {sum+=int(w)}
            if !testing.expect_value(t,sum,255) {return}
        }
        origin:=make([]u32,len(m.vertices),context.temp_allocator)
        matched:=0
        for slot in 0..<(len(a.materials) if mi==0 else 1) {
            at:=0
            for index in m.indices {
                v:=m.vertices[index]
                if int(v.material)!=slot {continue}
                expected:asset.Skin_Vertex
                pos,normal:[3]f32
                uv:[2]f32
                for at<len(expected_indices) && int(expected_slots[at/3])!=slot {at+=1}
                if !testing.expect(t,at<len(expected_indices)) {return}
                i:=expected_indices[at]
                if baked {
                    orig:=vertices[i]
                    pos,normal,uv=orig.position,mm.normal_unpack(orig.normal),orig.uv
                    expected=native.skin[i]
                } else {
                    pos,normal,uv=src.positions[i],src.normals[i],src.uvs[i]
                    if mi==1 {expected.joints[0]=u16(head);expected.weights[0]=255}
                    else if len(a.body_joints8)==len(src.positions) {
                        for w,k in a.body_weights8[i] {
                            if w==0 {continue}
                            expected.joints[k]=a.body_joints8[i][k]
                            expected.weights[k]=w
                        }
                    } else {
                        for w,k in a.body_skin_weights[i] {
                            if w==0 {continue}
                            expected.joints[k]=u16(a.body_skin_joints[i][k])
                            expected.weights[k]=w
                        }
                    }
                }
                origin[index]=i
                matched+=1
                at+=1
                if !testing.expectf(t,v.position==pos && v.uv==uv && m.skin[index]==expected &&
                    linalg.dot(mm.normal_unpack(v.normal),normal)>0.9999,
                    "%v slot %d corner %d: %v %v, %v %v, %v %v",baked,slot,at,
                    pos,v.position,uv,v.uv,m.skin[index],expected) {return}
            }
        }
        testing.expect_value(t,matched,len(m.indices))
        if mi!=0 {continue}
        n:=len(vertices) if baked else len(src.positions)
        expected:=make([][3]f32,n,context.temp_allocator)
        actual:=make([][3]f32,len(m.vertices),context.temp_allocator)
        for target,k in m.morphs {
            for &v in expected {v={}}
            for &v in actual {v={}}
            if baked {
                original:=native.morphs[k]
                for q in native.morph_deltas[original.first:][:original.count] {
                    if int(q.vertex)<n {
                        expected[q.vertex]=asset.morph_decode(q,native.morph_step).position
                    }
                }
            } else {
                for index,i in a.morphs[k].vertices {expected[index]=a.morphs[k].positions[i]}
            }
            for d in m.morph_deltas[target.first:][:target.count] {actual[d.vertex]=d.position}
            for v,i in actual {
                if v!=expected[origin[i]] {
                    testing.expectf(t,false,"target %d vertex %d changed",k,i)
                    return
                }
            }
        }
    }
}

@(test)
glb_evaluated_actor :: proc(t:^testing.T) {glb_round_trip(t,false)}

@(test)
glb_baked_character :: proc(t:^testing.T) {glb_round_trip(t,true)}
