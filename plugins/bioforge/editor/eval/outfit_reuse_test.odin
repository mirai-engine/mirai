package eval

import "core:fmt"
import "core:os"
import "core:testing"
import "mirai:asset"
import anim "mirai:std/anim"
import mm "mirai:std/math"

@(test)
outfit_reuse :: proc(t:^testing.T) {
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    root,found:=os.lookup_env("MIRAI_ROOT",context.temp_allocator)
    if !testing.expect(t,found) {return}
    demo:=fmt.tprintf("%s/demo/assets/characters/mirai",root)
    jonesy,_:=os.lookup_env("MIRAI_JONESY",context.temp_allocator)
    for folder,k in ([2]string{demo,jonesy}) {
        if folder=="" {continue}
        path:="Armature.skeleton" if k==0 else "M_MED_Rebirth_Soldier.ao/root skeleton.skeleton"
        files:[2]asset.Asset
        defer {for &f in files {asset.asset_close(&f)}}
        rigs:[2]asset.Skeleton_View
        for p,i in ([2]string{fmt.tprintf("%s/%s",folder,path),
                             fmt.tprintf("%s/Armature.skeleton",demo)}) {
            if !testing.expect(t,asset.asset_load(&files[i],p)==.None) {return}
            view,err:=asset.skeleton_view(&files[i],&types)
            if !testing.expect(t,err==.None) {return}
            rigs[i]=view
        }
        source,target:=rigs[0],rigs[1]
        pairs:=make([]anim.Follow_Bone,len(source.bones),context.temp_allocator)
        names:=[]string{"output_unwrapped"}
        if k==1 {
            names=[]string{"M_MED_Rebirth_Soldier","M_MED_CAU_Jonesy_Rebirth_Head_01",
                           "M_MED_Rebirth_Soldier_FaceAcc"}
        }
        for name,index in names {
            f:asset.Asset
            p:=fmt.tprintf("%s/%s.mesh",folder,name)
            if !testing.expect(t,asset.asset_load(&f,p)==.None) {return}
            defer asset.asset_close(&f)
            mesh,err:=asset.mesh_view(&f,&types)
            if !testing.expect(t,err==.None) {return}
            same,valid:=outfit_audit(source,source,mesh,pairs)
            if !testing.expect(t,valid && same.matched==len(pairs) && same.missing_body==0 &&
                same.max_length_delta==0 && same.max_angle<1e-5) {return}
            if k==0 {
                target.bones[2].translation.x+=10
                target.bones[2].rotation*=mm.quat_axis_angle({1,0,0},0.5)
            }
            audit,ok:=outfit_audit(source,target,mesh,pairs)
            if !testing.expect(t,ok) {return}
            if k==0 {
                testing.expect(t,audit.max_length_delta>0 && abs(audit.max_angle-0.5)<1e-5)
                continue
            }
            fmt.println(name,audit)
            weighted:=[3]int{115,34,4}
            testing.expect(t,len(pairs)==196 && len(mesh.joints)==195 && audit.matched==0 &&
                audit.missing_body==19 && audit.missing_twists==14 && audit.possible_fusion &&
                audit.weighted==weighted[index] && audit.dynamic_candidates==63 &&
                audit.weighted_dynamic==(32 if index==0 else 0) &&
                audit.morphs==(4 if index==0 else 0))
            if index!=0 {continue}
            body,detected:=asset.skeleton_body_detect(source.bones,anim.body_map_empty())
            if !testing.expect(t,detected) {return}
            local:=make([]mm.Transform,len(pairs),context.temp_allocator)
            world:=make([]mm.Transform,len(pairs),context.temp_allocator)
            for b,i in source.bones {local[i]={b.translation,b.rotation,b.scale}}
            s,_,ready:=outfit_topology(source.bones)
            if !testing.expect(t,ready && anim.pose_world(s.parents,local,world)) {return}
            shoulder:=world[body.bones[.Shoulder_L]].position
            hand:=world[body.bones[.Hand_L]].position
            testing.expect(t,body.up.y>0.99 && hand.y<shoulder.y-0.3 && hand.x<shoulder.x)
        }
    }
}
