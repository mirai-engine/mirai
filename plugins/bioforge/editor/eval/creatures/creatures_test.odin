package creatures

import "core:testing"
import "core:fmt"
import "core:mem"
import "mirai:asset"
import "mirai:std/base"
import anim "mirai:std/anim"
import "core:strings"
import eval "plugins:bioforge/editor/eval"

@(test)
plans_build :: proc(t:^testing.T) {
    for id in ([]string{"dog","raptor","hybrid","alien","fish","whale","crab","beetle","snake","trex","mantis"}) {
        recipe:=Creature_Recipe{species=id}
        if id=="raptor" {recipe.detail=1}
        if id=="hybrid" {
            recipe.species="dog"
            recipe.grafts=make(map[string]string)
            recipe.grafts["limbs"]="alien"
        }
        defer delete(recipe.grafts)
        a,e:=evaluate_creature(&recipe,context.allocator)
        defer eval.evaluated_actor_destroy(&a)
        testing.expectf(t,e==.None,"%s %v",id,e)
        if e!=.None {continue}
        m:=a.body_mesh
        fmt.println(id,len(a.joints),len(m.positions),len(m.indices)/3,len(a.materials))
        testing.expect(t,a.report.valid && len(m.positions)>0 && len(m.indices)%3==0)
        testing.expect(t,len(m.positions)==len(a.body_skin_joints) &&
                         len(m.positions)==len(a.body_skin_weights))
        bones:=make([]asset.Skeleton_Bone,len(a.joints))
        defer delete(bones)
        feet:=0
        for j,i in a.joints {
            bone:=&bones[i]
            bone^={parent=j.parent,translation=j.head,rotation=1,scale={1,1,1}}
            path:=j.name
            if j.parent>=0 {
                bone.translation-=a.joints[j.parent].head
                path=fmt.tprintf("%s/%s",base.text_get(bones[j.parent].path[:]),j.name)
            }
            testing.expect(t,base.text_set(bone.name[:],j.name) && base.text_set(bone.path[:],path))
            bone.target=base.name_hash(path)
            testing.expect(t,finite(j.head) && finite(j.tail))
            testing.expect(t,(i==0 && j.parent== -1 && j.name=="root") ||
                             (j.parent>=0 && int(j.parent)<i))
            for other in a.joints[:i] {testing.expect(t,j.name!=other.name)}
            if strings.contains(j.name,"_leg_foot_") {feet+=1}
            if j.name=="head" {testing.expect(t,j.head.z<0)}
        }
        info:=asset.Skeleton_Info{bone_count=u32(len(bones))}
        testing.expect(t,asset.skeleton_check({info=&info,bones=bones}))
        if id=="dog" || id=="hybrid" || id=="raptor" || id=="trex" {
            body,ok:=asset.skeleton_body_detect(bones,anim.body_map_empty())
            testing.expect(t,ok && body.bones[.Pelvis]>=0 && body.bones[.Head]>=0 &&
                             body.bones[.Foot_L]>=0 && body.bones[.Foot_R]>=0)
            if ok && body.bones[.Foot_L]>=0 && body.bones[.Knee_L]>=0 {
                testing.expect_value(t,a.joints[body.bones[.Foot_L]].name,"back_ankle_l")
                testing.expect_value(t,a.joints[body.bones[.Knee_L]].name,"back_leg_lower_l")
            }
        }
        if id=="hybrid" || id=="alien" {testing.expect_value(t,feet,6)}
        if id=="dog" {testing.expect_value(t,feet,4)}
        if id=="snake" {testing.expect_value(t,feet,0)}
        if id=="trex" {testing.expect_value(t,feet,2)}
        if id=="mantis" {testing.expect_value(t,feet,4)}
        testing.expect_value(t,len(a.sockets),4)
        for s in a.sockets {
            found:=false
            for j in a.joints {if s.bone==j.name {found=true}}
            testing.expectf(t,found,"%s %s",s.name,s.bone)
        }
        floor:=f32(1000)
        valid:=true
        for p,i in m.positions {
            floor=min(floor,p.y)
            valid=valid && finite(p) && finite(m.normals[i]) && finite(m.uvs[i])
            total:=0
            for w,k in a.body_skin_weights[i] {
                total+=int(w)
                valid=valid && int(a.body_skin_joints[i][k])<len(a.joints)
            }
            valid=valid && total==255
        }
        testing.expect(t,valid && abs(floor)<0.00001)
        volume:f32
        for i:=0;i<len(m.indices);i+=3 {
            v:=m.indices[i:i+3]
            if int(max(v[0],v[1],v[2]))>=len(m.positions) {valid=false;break}
            p,q,r:=m.positions[v[0]],m.positions[v[1]],m.positions[v[2]]
            normal:=cross(q-p,r-p)
            valid=valid && normal!={}
            volume+=dot(p,normal)
        }
        testing.expectf(t,valid && volume>0,"%s signed volume %g",id,volume)
        testing.expect(t,len(m.positions)==len(m.colors) && len(m.positions)<len(m.indices))
        testing.expect(t,len(a.materials)>1 && len(a.materials)<=32 && a.skin_albedo.width==0)
        testing.expect_value(t,len(m.materials),len(m.indices)/3)
        counts:[32]int
        for slot in m.materials {counts[slot]+=1}
        for mat,i in a.materials {
            testing.expect(t,counts[i]>0 && mat.use_vertex_color && mat.metallic==0)
            for tex in ([3]eval.Evaluated_Texture{mat.albedo,mat.normal,mat.orm}) {
                testing.expect_value(t,len(tex.rgba8),int(tex.width*tex.height)*4)
            }
            if mat.name=="Membrane" {
                testing.expect(t,mat.two_sided && mat.alpha_mode==.Blend && mat.opacity==0.69)
            }
            if mat.name=="Cover" || mat.name=="Flight" {
                testing.expect(t,mat.two_sided && mat.alpha_mode==.Mask)
                low,high:=u8(255),u8(0)
                for k:=3;k<len(mat.albedo.rgba8);k+=4 {
                    alpha:=mat.albedo.rgba8[k]
                    low,high=min(low,alpha),max(high,alpha)
                }
                testing.expect(t,f32(low)<255*mat.alpha_cutoff && f32(high)>255*mat.alpha_cutoff)
            }
        }
        if id=="raptor" {check_raptor(t,&a,counts)}
    }
}

// Biomodeling GLB, seed 1 and detail 1. All primitives share one accessor per stream.
check_raptor :: proc(t:^testing.T,a:^eval.Evaluated_Actor,counts:[32]int) {
    m:=a.body_mesh
    testing.expect_value(t,len(m.positions),124132)
    testing.expect_value(t,len(m.indices)/3,155200)
    testing.expect_value(t,len(a.materials),5)
    if len(a.materials)!=5 {return}
    Slot :: struct {name:string,tris:int,size:u32,rough,cutoff,strength:f32}
    for slot,i in ([]Slot{
        {"Surface",42640,512,0.807,0,0.640406},
        {"Features",26408,256,0.584,0,0.320203},
        {"Cover",38608,1024,0.83,0.44,0},
        {"Eyes",1848,1024,0.247,0,0},
        {"Flight",45696,1024,0.78,0.47,0},
    }) {
        mat:=a.materials[i]
        testing.expect_value(t,mat.name,slot.name)
        testing.expect_value(t,counts[i],slot.tris)
        testing.expect_value(t,mat.roughness,slot.rough)
        testing.expect_value(t,mat.alpha_cutoff,slot.cutoff)
        testing.expect(t,mat.albedo.width==slot.size && mat.albedo.height==slot.size)
        if slot.strength>0 {
            testing.expect(t,mat.normal.width==slot.size && mat.orm.width==slot.size)
            testing.expect(t,abs(mat.normal_scale-slot.strength)<1e-6)
        }
    }
    eyes:=&a.materials[3]
    testing.expect_value(t,eyes.iris_uv,RAPTOR_IRIS)
    seen:=0
    for slot,triangle in m.materials {
        if slot!=3 {continue}
        for vertex in m.indices[3*triangle:][:3] {
            d:=m.uvs[vertex]-eyes.iris_uv.xy
            if d.x*d.x+d.y*d.y<=eyes.iris_uv.z*eyes.iris_uv.z+1e-6 {seen+=1}
        }
    }
    testing.expect_value(t,seen,counts[3]*3)
    testing.expect(t,abs(m.uvs[0].x+0.014443365)<1e-6 && abs(m.uvs[0].y+1.6364789)<1e-6)
    testing.expect(t,abs(m.colors[0].r-0.35766178)<1e-6 && m.colors[0].a==1)
}

@(test)
muscles :: proc(t:^testing.T) {
    testing.expect_value(t,muscle_width(4,0),f32(0.5))
    testing.expect_value(t,muscle_width(1,1),f32(1.25))
    r:=Creature_Recipe{species="dog"}
    r.traits=make(map[string]f32)
    defer delete(r.traits)
    r.traits["cover"]=0
    rest,e:=evaluate_creature(&r,context.allocator)
    defer eval.evaluated_actor_destroy(&rest)
    r.activation=1
    flex,f:=evaluate_creature(&r,context.allocator)
    defer eval.evaluated_actor_destroy(&flex)
    testing.expect(t,e==.None && f==.None)
    // Outer width at the elbow, below the torso and clear of the paws.
    width :: proc(a:^eval.Evaluated_Actor) -> f32 {
        elbow:V
        for j in a.joints {if j.name=="front_leg_lower_l" {elbow=j.head}}
        radius:f32
        for p in a.body_mesh.positions {
            if abs(p.y-elbow.y)<0.006 && abs(p.z-elbow.z)<0.02 {
                radius=max(radius,elbow.x-p.x)
            }
        }
        return radius
    }
    testing.expect(t,width(&rest)>0 && width(&flex)>1.1*width(&rest))
}

@(test)
invalid_requests :: proc(t:^testing.T) {
    r:=Creature_Recipe{species="dog",detail=3}
    _,e:=evaluate_creature(&r,context.allocator)
    testing.expect_value(t,e,Creature_Error.Invalid_Recipe)
    r.detail=0
    _,e=evaluate_creature(&r,mem.nil_allocator())
    testing.expect_value(t,e,Creature_Error.Out_Of_Memory)
    r.grafts=make(map[string]string)
    defer delete(r.grafts)
    r.grafts["limbs"]="whale"
    _,e=evaluate_creature(&r,context.allocator)
    testing.expect_value(t,e,Creature_Error.Invalid_Recipe)
}

@(test)
custom_plans :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    source:=string(#load("plans/snake.json"))
    for row in ([][2]string{
        {"{","!"},{"0.012","-1"},{"0.012","1e400"},{"land","wrong"},{"scale","wrong"},
        {"snake","whale"},{"[6,4.92,6]","[999,4,6]"},{"0.012","0"},
        {"[6,4.92,6]","[-1,4,6]"},{`"parent":"pelvis"`,`"parent":"absent"`},
        {`"parent":""`,`"parent":"loin"`},{`"tone":3`,`"tone":4`},
        {`"kind":"eye"`,`"kind":"crest"`},{`"body"`,`"body":{},"unknown"`},
    }) {
        bad,_:=strings.replace_all(source,row[0],row[1])
        _,ok:=parse_plan(transmute([]u8)bad,context.allocator)
        testing.expectf(t,!ok,"accepted %v",row)
    }
    _,empty:=parse_plan(transmute([]u8)string(`{"id":"x","unit":1,"family":"land",
        "coat":"scale","body":{"nodes":[]}}`),context.allocator)
    testing.expect(t,!empty)
    custom,_:=strings.replace_all(source,"snake","adder")
    r:=Creature_Recipe{custom_plan_json=custom}
    actor,e:=evaluate_creature(&r,context.allocator)
    defer eval.evaluated_actor_destroy(&actor)
    testing.expect(t,e==.None && actor.name=="adder" && len(actor.joints)>20)
    if e==.None {
        for mat in actor.materials {
            if mat.name=="Surface" {
                testing.expect(t,mat.albedo.width>0 && mat.normal.width>0 && mat.orm.width>0)
            }
        }
    }
}

@(test)
ground_support :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    lib,loaded:=library()
    if !testing.expect(t,loaded) {return}
    for id in ([]string{"snake","trex","mantis"}) {
        for seed in ([2]int{1,71}) {
            detail:=2 if seed==71 else 1
            _,report,why:=build(lib,defaults(id,seed),detail,false)
            testing.expectf(t,report.valid && report.support=="inside",
                "%s %d %s %s margin %g",id,seed,why,report.support,report.support_margin_mm)
        }
    }
}
