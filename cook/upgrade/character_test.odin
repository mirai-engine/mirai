package upgrade

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:std/base"
import mm "mirai:std/math"

// The spheres the springs of version 12 met were placed in the world: a collider of version 13
// rides a bone, so they go, and whoever upgrades the file is told.
@(test)
character_12_upgrades_path_settings_and_leaves_the_spheres_of_the_world :: proc(t:^testing.T) {
    kind:=asset.Fourcc(0x52414843)
    id:=base.Asset_Id{918,281}
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    doc:asset.Document
    asset.document_init(&doc,kind,id)
    defer asset.document_destroy(&doc)
    doc.kind_version=12
    old:=[2]Character_Spring_12{}
    for &row,i in old {
        base.text_set(row.name[:],"first" if i==0 else "second")
        base.text_set(row.root.path[:],"scalp")
        base.text_set(row.end.path[:],"tip_a" if i==0 else "tip_b")
        row.enabled,row.weight=true,.7
        row.settings.gravity,row.settings.force={0,-4,0},{0,0,2}
        row.settings.stiffness,row.settings.damping,row.settings.radius=55,3,.02
        row.settings.max_step,row.settings.reset_distance=1.0/90,3
        row.collisions[0].position,row.collisions[0].radius={.1,.2,.3},.15
        row.collision_count=1
    }
    _,error:=asset.document_put(&doc,&types,"springs",old[:])
    if !testing.expect_value(t,error,asset.Error.None) {return}
    original,encode:=asset.document_bytes(&doc)
    defer delete(original)
    if !testing.expect_value(t,encode,asset.Error.None) {return}
    c:=Context{types=&types}
    migrated,changed,upgrade_error:=bytes(original,&c,steps())
    defer delete(migrated)
    if !testing.expect(t,changed && upgrade_error==.None) {return}
    file:asset.Asset
    if !testing.expect_value(t,asset.asset_open(&file,migrated),asset.Error.None) {return}
    defer asset.asset_close(&file)
    testing.expect_value(t,file.blob.header.kind_version,u16(15))
    testing.expect_value(t,file.blob.header.id,id)
    _,found:=asset.asset_table(&file,"springs")
    testing.expect(t,!found)
    rows,row_error:=asset.asset_rows(&file,&types,"bone_dynamics","",Character_Dynamics_13)
    if !testing.expect(t,row_error==.None && len(rows)==2) {return}
    testing.expect(t,rows[0].roots==1 && rows[0].tips==1 && rows[0].excluded==0)
    settings:=rows[0].definition.settings
    testing.expect(t,rows[0].definition.enabled && rows[0].definition.weight==.7 &&
        settings.root==settings.tip && settings.root.stiffness==55 && settings.root.damping==3 &&
        settings.root.radius==.02 && settings.force=={0,0,2} && settings.teleport_distance==3 &&
        settings.dummy_bone_length==0)
    bones,bone_error:=asset.asset_rows(&file,&types,"dynamics_bones","",Character_Bone_12)
    if !testing.expect(t,bone_error==.None && len(bones)==4) {return}
    testing.expect_value(t,bones[0],old[0].root)
    testing.expect_value(t,bones[3],old[1].end)
    colliders,collider_error:=asset.asset_rows(&file,&types,"dynamics_colliders","",Character_Collider_13)
    testing.expect(t,collider_error==.None && len(colliders)==0,"a sphere of the world rides no bone")
    testing.expect_value(t,c.left,bit_set[Left]{.Spring_Collisions})
    c.left={}
    _,changed,upgrade_error=bytes(migrated,&c,steps())
    testing.expect(t,!changed && upgrade_error==.None && c.left=={})

    // Upgraded in its folder, the report says of which file they went.
    folder:=base.test_folder(t,"upgrade-springs")
    if folder=="" {return}
    if !testing.expect_value(t,os.write_entire_file(fmt.tprintf("%s/hero.character",folder),original),nil) {return}
    r:asset.Registry
    asset.registry_init(&r,folder)
    defer asset.registry_destroy(&r)
    if !testing.expect_value(t,asset.registry_scan(&r),asset.Error.None) {return}
    report:=registry(&r,steps())
    defer report_destroy(&report)
    testing.expect_value(t,len(report.failures),0)
    if testing.expect_value(t,len(report.notes),1) {
        testing.expect(t,strings.contains(report.notes[0],"hero.character") && strings.contains(report.notes[0],"spheres"),report.notes[0])
    }
}

// The poles of version 14 were points of the world: version 15 reads them as points of the rig, so
// they are kept as they were and whoever upgrades a file with IK is told; a file without is not.
@(test)
character_14_keeps_the_poles_and_says_they_are_of_the_rig_now :: proc(t:^testing.T) {
    IK_14 :: struct {pole:mm.Vec3,weight:f32}
    Case :: struct {ik:[]IK_14,effectors:int,left:bit_set[Left]}
    poles:=[2]IK_14{{{.9,.9,.6},1},{{0,1,-1},.5}}
    for c in ([]Case{{poles[:],0,{.IK_Poles}},{nil,1,{.IK_Poles}},{nil,0,{}}}) {
        types:asset.Types
        asset.types_init(&types)
        defer asset.types_destroy(&types)
        doc:asset.Document
        asset.document_init(&doc,asset.Fourcc(0x52414843),{14,15})
        defer asset.document_destroy(&doc)
        doc.kind_version=14
        effectors:=make([]IK_14,c.effectors);defer delete(effectors)
        _,put:=asset.document_put(&doc,&types,"ik",c.ik)
        _,put_effectors:=asset.document_put(&doc,&types,"multi_ik_effectors",effectors)
        original,encode:=asset.document_bytes(&doc)
        defer delete(original)
        if !testing.expect(t,put==.None && put_effectors==.None && encode==.None) {return}
        upgrading:=Context{types=&types}
        migrated,changed,error:=bytes(original,&upgrading,steps())
        defer delete(migrated)
        if !testing.expect(t,changed && error==.None) {return}
        file:asset.Asset
        if !testing.expect_value(t,asset.asset_open(&file,migrated),asset.Error.None) {return}
        defer asset.asset_close(&file)
        rows,read:=asset.asset_rows(&file,&types,"ik","",IK_14)
        testing.expect(t,file.blob.header.kind_version==15 && read==.None && len(rows)==len(c.ik))
        for row,i in rows {testing.expect_value(t,row,c.ik[i])}
        testing.expect_value(t,upgrading.left,c.left)
        for length in 0..<len(original) {
            cut,cut_changed,_:=bytes(original[:length],&upgrading,steps())
            testing.expect(t,!cut_changed && cut==nil)
        }
    }
}
