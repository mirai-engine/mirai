package upgrade

import "core:fmt"
import "core:math/rand"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:std/base"
import "mirai:std/geom"
import mm "mirai:std/math"
import "mirai:std/serial"
import uf "mirai:std/ui_format"

@(private="file") Shape :: enum u8 {None,Cube,Sphere,Cylinder,Cone,Capsule,Plane,Prism,Pyramid}
// Mesh_Renderer as a scene of version 5 stored it, and as one of version 6 does.
@(private="file") Renderer_5 :: struct {mesh:base.Asset_Id,shape:Shape,materials:[8]base.Asset_Id,shadows:bool}
@(private="file") Renderer_6 :: struct {mesh,material:base.Asset_Id,shape:Shape,shadows:bool}
@(private="file") Slots_6 :: struct {materials:[asset.MESH_MAX_SLOTS]base.Asset_Id}

@(private="file") A :: base.Asset_Id{0xa,1}
@(private="file") B :: base.Asset_Id{0xb,1}
@(private="file") MESH_1 :: base.Asset_Id{0x101,1}       // one slot
@(private="file") MESH_2 :: base.Asset_Id{0x102,1}       // two
@(private="file") MESH_3 :: base.Asset_Id{0x103,1}       // three
@(private="file") MESH_0 :: base.Asset_Id{0x100,1}       // none
@(private="file") MESH_UNKNOWN :: base.Asset_Id{0x1ff,1} // no asset of the project

@(private="file")
Case :: struct {
    name:string,
    mesh:base.Asset_Id,
    materials:[4]base.Asset_Id,
    material:base.Asset_Id, // what its renderer holds after the upgrade
    slots:bool,             // whether it takes a Material_Slots with its materials where they were
}

@(private="file")
CASES :: [?]Case{
    {"shape without material",{},{},{},false},
    {"shape",{},{A,{},{},{}},A,false},
    {"mesh as it came",MESH_2,{},{},false},
    {"mesh of one slot",MESH_1,{A,{},{},{}},A,false},
    {"mesh without slots",MESH_0,{A,{},{},{}},A,false},
    {"mesh of two slots, one material",MESH_2,{A,A,{},{}},A,false},
    {"mesh of two slots, two materials",MESH_2,{A,B,{},{}},{},true},
    {"mesh of two slots, the first given",MESH_2,{A,{},{},{}},{},true},
    {"mesh of two slots, the second given",MESH_2,{{},B,{},{}},{},true},
    {"mesh of three slots, two given",MESH_3,{A,A,{},{}},{},true},
    {"mesh that is not found",MESH_UNKNOWN,{A,{},{},{}},{},true},
}

// A mesh of the project with `slots` slots: what the step reads of it.
@(private="file")
mesh_write :: proc(t:^testing.T,types:^asset.Types,folder:string,id:base.Asset_Id,slots:int) -> bool {
    Slot :: struct {material:base.Asset_Id}
    doc:asset.Document;asset.document_init(&doc,asset.KIND_MESH,id);defer asset.document_destroy(&doc)
    doc.kind_version=asset.MESH_VERSION
    rows:[3]Slot
    _,put:=asset.document_put(&doc,types,"slots",rows[:slots])
    return testing.expect(t,put==.None && asset.document_save(&doc,fmt.tprintf("%s/%x.mesh",folder,id[0]))==.None)
}

// A scene of version 5 with an entity for each case, its Id the row of its case plus one.
@(private="file")
scene_5_bytes :: proc(t:^testing.T,types:^asset.Types,id:base.Asset_Id,prefab:=false,allocator:=context.allocator) -> []u8 {
    s:asset.Scene;asset.scene_init(&s,types,id);defer asset.scene_destroy(&s)
    s.doc.kind_version=5
    if prefab {s.doc.flags+={.Prefab}}
    cases:=CASES
    for &c,i in cases {
        entity:=base.Entity_Id(i+1)
        asset.scene_entity_add(&s,entity,i==0?0:1,c.name)
        old:=Renderer_5{mesh=c.mesh,shape=c.mesh=={}?.Sphere:.None,shadows=i%2==0}
        copy(old.materials[:],c.materials[:])
        testing.expect_value(t,asset.scene_set(&s,entity,"Mesh_Renderer",&old),asset.Error.None)
    }
    asset.scene_component_turn(&s,2,base.name_hash("Mesh_Renderer"),true)
    data,error:=asset.scene_bytes(&s,allocator)
    testing.expect_value(t,error,asset.Error.None)
    return data
}

@(private="file")
project_folder :: proc(t:^testing.T,types:^asset.Types,name:string) -> (folder:string,ok:bool) {
    folder=base.test_folder(t,name)
    ok=mesh_write(t,types,folder,MESH_0,0) && mesh_write(t,types,folder,MESH_1,1) && mesh_write(t,types,folder,MESH_2,2) && mesh_write(t,types,folder,MESH_3,3)
    return
}

// The steps of a kind follow one another and end at the version the build reads.
@(test)
the_steps_of_a_kind_reach_the_version_the_build_reads :: proc(t:^testing.T) {
    for info in asset.KINDS {
        first,last,known:=versions(steps(),info.kind)
        if !known {continue}
        testing.expectf(t,last==info.version,"the steps of a %s end at version %d and the build reads %d",info.name,last,info.version)
        for version in first..<last {
            count:=0
            for step in steps() {
                if step.kind==info.kind && step.from==version {count+=1}
            }
            testing.expectf(t,count==1,"%d steps read a %s of version %d",count,info.name,version)
        }
    }
    for step in steps() {
        testing.expect(t,step.kind!={} && step.run!=nil,"a step without kind or function")
    }
}

// Opening a project writes its scenes of version 5 as the build reads them:
// each renderer with its material or, where its slots differ from its mesh's,
// the Material_Slots that holds them; nothing else of the scene changes, and
// a second pass finds nothing to do.
@(test)
a_scene_of_version_5_is_written_with_its_material_and_its_slots :: proc(t:^testing.T) {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    folder,made:=project_folder(t,&types,"upgrade")
    if !made {return}
    scene_id:=base.Asset_Id{0x5ce,1}
    path:=fmt.tprintf("%s/level.scene",folder)
    old:=scene_5_bytes(t,&types,scene_id,prefab=true);defer delete(old)
    if !testing.expect(t,os.write_entire_file(path,old)==nil) {return}
    // A file no step reaches is named and stays as it was.
    older:=fmt.tprintf("%s/older.scene",folder)
    ancient:=scene_5_bytes(t,&types,{0x5cf,1});defer delete(ancient)
    ancient[10]=3
    if !testing.expect(t,os.write_entire_file(older,ancient)==nil) {return}

    other:=scene_5_bytes(t,&types,{0x5cb,1});defer delete(other)
    if !testing.expect(t,os.write_entire_file(fmt.tprintf("%s/other.scene",folder),other)==nil) {return}

    r:asset.Registry;asset.registry_init(&r,folder);defer asset.registry_destroy(&r)
    if !testing.expect_value(t,asset.registry_scan(&r),asset.Error.None) {return}
    report:=registry(&r,steps());defer report_destroy(&report)
    testing.expect_value(t,report_text(&report,context.temp_allocator),fmt.tprintf("scene: 2 upgraded to version %d",asset.SCENE_VERSION))
    if testing.expect_value(t,len(report.failures),1) {
        testing.expect(t,report.failures[0]==fmt.tprintf("%s is a scene of version 3, older than this build reads (version %d); it was not imported: make it again",older,asset.SCENE_VERSION),report.failures[0])
    }
    if at,listed:=r.by_path["level.scene"];testing.expect(t,listed) {testing.expect_value(t,r.files[at].kind_version,asset.SCENE_VERSION)}
    kept,_:=os.read_entire_file(older,context.temp_allocator)
    testing.expect(t,string(kept)==string(ancient),"a file that was not upgraded was written")

    s:asset.Scene
    if !testing.expect_value(t,asset.scene_load(&s,&types,path),asset.Error.None) {return}
    defer asset.scene_destroy(&s)
    testing.expect(t,.Prefab in s.doc.flags && s.doc.id==scene_id && asset.scene_entity_count(&s)==len(CASES))
    testing.expect(t,asset.scene_component_off(&s,2,base.name_hash("Mesh_Renderer")),"a component turned off is on")
    cases:=CASES
    for &c,i in cases {
        entity:=base.Entity_Id(i+1)
        record:=asset.scene_entity(&s,i)
        shown,has:=asset.scene_get(&s,entity,"Mesh_Renderer",Renderer_6)
        wanted:=Renderer_6{mesh=c.mesh,material=c.material,shape=c.mesh=={}?.Sphere:.None,shadows=i%2==0}
        testing.expectf(t,has && shown==wanted && record.name==c.name && record.parent==(i==0?0:1),"%s: %v",c.name,shown)
        slots,slotted:=asset.scene_get(&s,entity,"Material_Slots",Slots_6)
        given:Slots_6
        if c.slots {copy(given.materials[:],c.materials[:])}
        testing.expectf(t,slotted==c.slots && slots==given,"%s: its slots %v, %v",c.name,slotted,slots.materials[:4])
    }
    // The file stores no field of the layout it had.
    table,_:=asset.scene_component(&s,"Mesh_Renderer")
    testing.expect(t,serial.schema_field(&s.doc.schema,s.doc.tables[table].columns[1].type,base.name_hash("materials"))==nil)

    written,_:=os.read_entire_file(path,context.temp_allocator)
    again:=registry(&r,steps());defer report_destroy(&again)
    after,_:=os.read_entire_file(path,context.temp_allocator)
    testing.expect(t,len(again.upgraded)==0 && len(again.failures)==1 && string(written)==string(after),"a second pass wrote a file")
}

// A file on its own knows no mesh: every material a mesh was given stays in its slot.
@(test)
a_scene_outside_a_project_keeps_the_materials_of_a_mesh_in_their_slots :: proc(t:^testing.T) {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    old:=scene_5_bytes(t,&types,{0x5ce,1});defer delete(old)
    c:=Context{types=&types}
    out,changed,error:=bytes(old,&c,steps());defer delete(out)
    if !testing.expect(t,changed && error==.None) {return}
    s:asset.Scene
    if !testing.expect_value(t,asset.scene_read(&s,&types,out),asset.Error.None) {return}
    defer asset.scene_destroy(&s)
    for k,i in CASES {
        shown,_:=asset.scene_get(&s,base.Entity_Id(i+1),"Mesh_Renderer",Renderer_6)
        _,slotted:=asset.scene_get(&s,base.Entity_Id(i+1),"Material_Slots",Slots_6)
        given:=k.materials!={}
        testing.expectf(t,slotted==(given && k.mesh!={}) && shown.material==(k.mesh=={}?k.materials[0]:base.Asset_Id{}),"%s",k.name)
    }
    // A renderer stored before it had its shadows casts them, as it read then.
    Renderer_Before :: struct {mesh:base.Asset_Id,materials:[8]base.Asset_Id}
    before:asset.Scene;asset.scene_init(&before,&types,{0x5cc,1});defer asset.scene_destroy(&before)
    before.doc.kind_version=5
    asset.scene_entity_add(&before,1,0,"before")
    asset.scene_set(&before,1,"Mesh_Renderer",&Renderer_Before{materials={0=A}})
    earlier,_:=asset.scene_bytes(&before);defer delete(earlier)
    later,_,later_error:=bytes(earlier,&c,steps());defer delete(later)
    read:asset.Scene
    if testing.expect(t,later_error==.None && asset.scene_read(&read,&types,later)==.None) {
        shown,_:=asset.scene_get(&read,1,"Mesh_Renderer",Renderer_6)
        testing.expect_value(t,shown,Renderer_6{material=A,shape=.Cube,shadows=true})
        asset.scene_destroy(&read)
    }
    // What the build reads already, what is newer and what is of no kind with steps is not touched.
    _,current,current_error:=bytes(out,&c,steps())
    testing.expect(t,!current && current_error==.None)
    newer:=make([]u8,len(out),context.temp_allocator)
    copy(newer,out)
    newer[10]=u8(asset.SCENE_VERSION+1)
    _,_,newer_error:=bytes(newer,&c,steps())
    testing.expect_value(t,newer_error,asset.Error.Version)
    newer[4],newer[5],newer[6],newer[7]='M','A','T',' '
    _,other,other_error:=bytes(newer,&c,steps())
    testing.expect(t,!other && other_error==.None)
}

// What an instance fixed of the slots of a renderer over its prefab is what
// it fixes after the upgrade: the slot of a Material_Slots of its own, or the
// material of its renderer.
@(test)
an_instance_keeps_the_materials_it_fixed_over_its_prefab :: proc(t:^testing.T) {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    renderer,slots:=base.name_hash("Mesh_Renderer"),base.name_hash("Material_Slots")
    s:asset.Scene;asset.scene_init(&s,&types,{0x1e,1});defer asset.scene_destroy(&s)
    s.doc.kind_version=5
    // Members 1 (the root, a shape), 2 (a mesh with a slot fixed) and 3 (a mesh with nothing fixed).
    for entity in base.Entity_Id(1)..=3 {
        asset.scene_entity_add(&s,entity,entity==1?0:1,"member")
        asset.scene_member_set(&s,entity,1,entity+10)
    }
    asset.scene_instance_set(&s,1,{prefab={0x9,1},stamp=7})
    asset.scene_set(&s,1,"Mesh_Renderer",&Renderer_5{shape=.Cube,materials={0=A}})
    asset.scene_set(&s,2,"Mesh_Renderer",&Renderer_5{mesh=MESH_UNKNOWN,materials={1=B}})
    asset.scene_set(&s,3,"Mesh_Renderer",&Renderer_5{mesh=MESH_UNKNOWN})
    testing.expect_value(t,asset.scene_override_add(&s,1,renderer,"materials[0]"),asset.Error.None)
    testing.expect_value(t,asset.scene_override_add(&s,1,renderer,"shadows"),asset.Error.None)
    testing.expect_value(t,asset.scene_override_add(&s,2,renderer,"materials[1]"),asset.Error.None)
    testing.expect_value(t,asset.scene_override_add(&s,2,renderer,"materials[5]"),asset.Error.None)
    old,_:=asset.scene_bytes(&s);defer delete(old)
    c:=Context{types=&types}
    out,changed,error:=bytes(old,&c,steps());defer delete(out)
    if !testing.expect(t,changed && error==.None) {return}
    new:asset.Scene
    if !testing.expect_value(t,asset.scene_read(&new,&types,out),asset.Error.None) {return}
    defer asset.scene_destroy(&new)
    Want :: struct {entity:base.Entity_Id,component:u64,kind:asset.Override_Kind,path:string}
    wanted:=[?]Want{{1,renderer,.Field,"shadows"},{1,renderer,.Field,"material"},{2,slots,.Added,""},{2,slots,.Field,"materials[1]"},{2,slots,.Field,"materials[5]"}}
    testing.expect_value(t,len(new.overrides),len(wanted))
    for w in wanted {
        found:=false
        for &o in new.overrides {found||=o.entity==w.entity && o.component==w.component && o.kind==w.kind && serial.text_field(o.path[:])==w.path}
        testing.expectf(t,found,"%v is not fixed",w)
    }
}

// Whatever a file of version 5 holds, the steps give an error or a file that opens.
@(test)
hostile_scenes_fail_or_upgrade_whole :: proc(t:^testing.T) {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    folder,made:=project_folder(t,&types,"upgrade-hostile")
    if !made {return}
    r:asset.Registry;asset.registry_init(&r,folder);defer asset.registry_destroy(&r)
    if !testing.expect_value(t,asset.registry_scan(&r),asset.Error.None) {return}
    c:=Context{types=&types,registry=&r};defer delete(c.slots)
    old:=scene_5_bytes(t,&types,{0x5ce,1});defer delete(old)
    // Whatever it writes opens as a file of the version the build reads.
    check :: proc(t:^testing.T,c:^Context,data:[]u8,what:string,at:int) {
        out,changed,error:=bytes(data,c,steps());defer delete(out)
        if error!=.None || !changed {return}
        a:asset.Asset
        opened:=asset.asset_open(&a,out,context.temp_allocator)
        testing.expectf(t,opened==.None && asset.blob_verify_hash(&a.blob) && a.blob.header.kind_version==asset.SCENE_VERSION,"%s at %d: what it wrote does not open",what,at)
    }
    for length in 0..<len(old) {check(t,&c,old[:length],"truncated",length)}
    hostile:=make([]u8,len(old));defer delete(hostile)
    for round in 0..<4000 {
        copy(hostile,old)
        for _ in 0..<1+round%4 {hostile[rand.int_max(len(hostile))]=u8(rand.uint32())}
        // Half of them hash as whole, so that the step reads what the bytes say.
        if round%2==0 {
            if header,read:=asset.header_read(hostile);read==.None {
                header.content_hash=asset.blob_hash(hostile)
                mem.copy(raw_data(hostile),&header,size_of(header))
            }
        }
        check(t,&c,hostile,"mutated",round)
    }
    // A scene that holds the slots of version 6 beside the renderers of version 5 is no scene of either.
    s:asset.Scene;asset.scene_init(&s,&types,{0x5cd,1});defer asset.scene_destroy(&s)
    s.doc.kind_version=5
    asset.scene_entity_add(&s,1,0,"both")
    asset.scene_set(&s,1,"Mesh_Renderer",&Renderer_5{materials={0=A}})
    asset.scene_set(&s,1,"Material_Slots",&Slots_6{})
    both,_:=asset.scene_bytes(&s);defer delete(both)
    _,_,error:=bytes(both,&c,steps())
    testing.expect_value(t,error,asset.Error.Invalid)
}

@(test)
unreadable_and_corrupt_assets_are_reported_beside_source_files :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"upgrade-broken")
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    scene:=scene_5_bytes(t,&types,{0x5ce,1})
    defer delete(scene)
    for entry in ([]struct {name:string,data:[]u8}{
        {"corrupt.scene",scene[:4]},
        {"unreadable.mesh",{}},
        {"source.png",{1,2,3}},
        {"unreadable.particle",{}},
        {"valid.scene",scene},
    }) {
        path:=fmt.tprintf("%s/%s",folder,entry.name)
        if !testing.expect_value(t,os.write_entire_file(path,entry.data),nil) {return}
    }
    r:asset.Registry
    asset.registry_init(&r,folder)
    defer asset.registry_destroy(&r)
    if !testing.expect_value(t,asset.registry_scan(&r),asset.Error.None) {return}
    extensions:=make(map[string]bool,context.temp_allocator)
    extensions[".particle"]=true
    report:=registry(&r,steps(),plugin_extensions=extensions)
    defer report_destroy(&report)
    if !testing.expect_value(t,len(report.failures),3) {return}
    for name,i in ([3]string{"corrupt.scene","unreadable.mesh","unreadable.particle"}) {
        testing.expect(t,strings.contains(report.failures[i],name),report.failures[i])
    }
    if testing.expect_value(t,len(report.upgraded),1) {
        testing.expect_value(t,report.upgraded[0].count,1)
    }
}

@(private="file") Axis_6 :: struct {motion:u32,drive:u32,lower,upper,position,velocity,hertz,damping_ratio,max_force:f32}
// Joint as a scene of version 6 stored it, and as one of version 7 does.
@(private="file") Joint_6 :: struct {a,b:base.Entity,b_frame:bool,b_anchor:[3]f32,b_rotation:quaternion128,collide:bool,break_force,break_torque:f32,linear,angular:[3]Axis_6}
@(private="file") Joint_7 :: struct {a,b:base.Entity,a_anchor:[3]f32,a_rotation:quaternion128,b_frame:bool,b_anchor:[3]f32,b_rotation:quaternion128,collide:bool,break_force,break_torque:f32,linear,angular:[3]Axis_6}
@(private="file") Transform_6 :: struct {position:[3]f32,rotation:quaternion128,scale:[3]f32}

// A Joint of a scene of version 6 took its frame on a from the Transform of its entity and a from its
// parent: the upgrade gives it that frame in the space of a, scaled as a is, and keeps the rest.
@(test)
a_scene_of_version_6_holds_the_frame_of_each_joint_on_its_body :: proc(t:^testing.T) {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    turn:=quaternion128(quaternion(w=0.8,x=0,y=0.6,z=0))
    s:asset.Scene;asset.scene_init(&s,&types,{0x6a,1});defer asset.scene_destroy(&s)
    s.doc.kind_version=6
    // 1: a body twice as large at (1,2,0); 2: its joint under it; 3: a body with its joint on itself;
    // 4: a joint that names 1 from (3,2,0) at the root; 5: a joint that joins nothing.
    asset.scene_entity_add(&s,1,0,"body")
    asset.scene_entity_add(&s,2,1,"under")
    asset.scene_entity_add(&s,3,0,"itself")
    asset.scene_entity_add(&s,4,0,"named")
    asset.scene_entity_add(&s,5,0,"none")
    asset.scene_set(&s,1,"Transform",&Transform_6{{1,2,0},1,{2,2,2}})
    asset.scene_set(&s,2,"Transform",&Transform_6{{0.5,0,0},turn,{1,1,1}})
    asset.scene_set(&s,3,"Transform",&Transform_6{{5,0,0},1,{1,1,1}})
    asset.scene_set(&s,4,"Transform",&Transform_6{{3,2,0},1,{1,1,1}})
    held:=Joint_6{b=base.Entity(3),b_frame=true,b_anchor={0,1,0},b_rotation=1,break_force=7}
    held.angular[1]={motion=2,lower=-1,upper=1}
    for id in 2..=5 {
        joint:=held
        if id==4 {joint.a=base.Entity(1)}
        if id==3 {joint.b={}}
        testing.expect_value(t,asset.scene_set(&s,base.Entity_Id(id),"Joint",&joint),asset.Error.None)
    }
    old,_:=asset.scene_bytes(&s);defer delete(old)
    c:=Context{types=&types}
    out,changed,error:=bytes(old,&c,steps());defer delete(out)
    if !testing.expect(t,changed && error==.None) {return}
    read:asset.Scene
    if !testing.expect_value(t,asset.scene_read(&read,&types,out),asset.Error.None) {return}
    defer asset.scene_destroy(&read)
    Want :: struct {id:base.Entity_Id,a:base.Entity,anchor:[3]f32,rotation:quaternion128}
    for want in ([?]Want{{2,base.Entity(1),{0.5,0,0},turn},{3,{},{},1},{4,base.Entity(1),{1,0,0},1},{5,{},{},1}}) {
        joint,found:=asset.scene_get(&read,want.id,"Joint",Joint_7)
        testing.expectf(t,found && joint.a==want.a,"%d: a %v",want.id,joint.a)
        for axis in 0..<3 {testing.expectf(t,abs(joint.a_anchor[axis]-want.anchor[axis])<1e-5,"%d: anchor %v, not %v",want.id,joint.a_anchor,want.anchor)}
        testing.expectf(t,abs(abs(joint.a_rotation.w*want.rotation.w+joint.a_rotation.x*want.rotation.x+joint.a_rotation.y*want.rotation.y+joint.a_rotation.z*want.rotation.z)-1)<1e-5,"%d: rotation %v",want.id,joint.a_rotation)
        testing.expectf(t,joint.b_frame && joint.b_anchor=={0,1,0} && joint.break_force==7 && joint.angular[1].motion==2 && joint.angular[1].lower==-1,"%d: what else it held",want.id)
    }
    _,again,again_error:=bytes(out,&c,steps())
    testing.expect(t,!again && again_error==.None)

    // Whichever allocation has no memory, the steps say so or write the scene whole: never a
    // file without its entities, as one whose records had no room was.
    Once :: struct {backing:mem.Allocator,left:int}
    once :: proc(data:rawptr,mode:mem.Allocator_Mode,size,alignment:int,old_memory:rawptr,old_size:int,loc:=#caller_location) -> ([]u8,mem.Allocator_Error) {
        o:=(^Once)(data)
        if mode==.Alloc || mode==.Alloc_Non_Zeroed || mode==.Resize || mode==.Resize_Non_Zeroed {
            o.left-=1
            if o.left==0 {return nil,.Out_Of_Memory}
        }
        return o.backing.procedure(o.backing.data,mode,size,alignment,old_memory,old_size,loc)
    }
    refused,whole:=0,0
    for at in 1..=4096 {
        o:=Once{context.allocator,at}
        short,short_changed,short_error:=bytes(old,&c,steps(),{once,&o})
        defer delete(short)
        if o.left>0 {break}
        if short_error!=.None {
            testing.expectf(t,short_error==.Out_Of_Memory,"allocation %d: told as %v",at,short_error)
            refused+=1
            continue
        }
        partial:asset.Scene
        if !testing.expectf(t,short_changed && asset.scene_read(&partial,&types,short)==.None,"allocation %d: what it wrote is no scene",at) {continue}
        _,jointed:=asset.scene_get(&partial,2,"Joint",Joint_7)
        testing.expectf(t,asset.scene_entity_count(&partial)==5 && jointed,"allocation %d: a scene without its entities",at)
        asset.scene_destroy(&partial)
        whole+=1
    }
    testing.expect(t,refused>0,"the steps were asked for memory they did not get")
}

@(private="file") UI_Node_12 :: struct {kind:uf.Node_Kind,parent:i32,style,image:u16}
@(private="file") UI_Style_12 :: struct {fill:[4]u8,stroke:[4]u8}
@(private="file") UI_Patch_12 :: struct {fields:bit_set[enum u8 {Fill};u32],values:UI_Style_12}
@(private="file") UI_Variant_12 :: struct {style:u16,patch:UI_Patch_12}

@(private="file")
ui_12_doc_bytes :: proc(t:^testing.T,types:^asset.Types,nodes:[]UI_Node_12,styles:[]UI_Style_12,variants:[]UI_Variant_12={}) -> []u8 {
    doc:asset.Document
    asset.document_init(&doc,asset.KIND_UI,{0x01,12})
    defer asset.document_destroy(&doc)
    doc.kind_version=12
    _,e1:=asset.document_put(&doc,types,asset.UI_TABLE_NODES,nodes,{})
    testing.expect_value(t,e1,asset.Error.None)
    if len(styles)>0 {_,e2:=asset.document_put(&doc,types,asset.UI_TABLE_STYLES,styles);testing.expect_value(t,e2,asset.Error.None)}
    if len(variants)>0 {_,e3:=asset.document_put(&doc,types,asset.UI_TABLE_VARIANTS,variants);testing.expect_value(t,e3,asset.Error.None)}
    raw,err:=asset.document_bytes(&doc)
    testing.expect_value(t,err,asset.Error.None)
    return raw
}

@(test)
ui_12_upgrades_zero_fill_images_to_white :: proc(t:^testing.T) {
    WHITE :: [4]u8{255,255,255,255}
    TINT :: [4]u8{40,80,120,255}
    ZERO :: [4]u8{0,0,0,0}
    UI_Case :: struct {
        name:string,
        nodes:[]UI_Node_12,
        styles:[]UI_Style_12,
        variants:[]UI_Variant_12,
        want_fills:[]struct{node:int,fill:[4]u8},
        want_variant_fill:[4]u8,
    }
    cases:=[]UI_Case{
        {
            name="image-only zero-fill style becomes white in place",
            nodes={{.Box,-1,0,0},{.Image,0,1,0}},
            styles={{},{fill=ZERO,stroke=TINT}},
            want_fills={{0,ZERO},{1,WHITE}},
        },
        {
            name="style 0 on Image/View/Particles clones white while Box keeps transparent",
            nodes={{.Box,-1,0,0},{.Image,0,0,0},{.View,0,0,0},{.Particles,0,0,0}},
            styles={{}},
            want_fills={{0,ZERO},{1,WHITE},{2,WHITE},{3,WHITE}},
        },
        {
            name="shared non-zero style between Box and Image clones white for Image only",
            nodes={{.Box,-1,1,0},{.Image,0,1,0}},
            styles={{},{fill=ZERO,stroke=TINT}},
            want_fills={{0,ZERO},{1,WHITE}},
        },
        {
            name="already tinted image stays unchanged",
            nodes={{.Box,-1,0,0},{.Image,0,1,0}},
            styles={{},{fill=TINT}},
            want_fills={{0,ZERO},{1,TINT}},
        },
        {
            name="image-bearing Box converts zero fill to white",
            nodes={{.Box,-1,0,1}},
            styles={{}},
            want_fills={{0,WHITE}},
        },
        {
            name="variant with zero fill patch on image style becomes white",
            nodes={{.Box,-1,0,0},{.Image,0,1,0}},
            styles={{},{fill=ZERO}},
            variants={{style=1,patch={fields={.Fill},values={fill=ZERO}}}},
            want_fills={{0,ZERO},{1,WHITE}},
            want_variant_fill=WHITE,
        },
        {
            name="missing styles table creates white style for Image",
            nodes={{.Box,-1,0,0},{.Image,0,0,0}},
            styles={},
            want_fills={{0,ZERO},{1,WHITE}},
        },
    }
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    c:=Context{types=&types};defer delete(c.slots)
    for tc in cases {
        old:=ui_12_doc_bytes(t,&types,tc.nodes,tc.styles,tc.variants);defer delete(old)
        out,changed,err:=bytes(old,&c,steps());defer delete(out)
        if !testing.expectf(t,err==.None && changed,"%s: err=%v changed=%v",tc.name,err,changed) {continue}
        // Idempotent second pass.
        again,changed2,err2:=bytes(out,&c,steps());defer delete(again)
        testing.expectf(t,err2==.None && !changed2,"%s: second pass err=%v changed=%v",tc.name,err2,changed2)
        a:asset.Asset
        if !testing.expect_value(t,asset.asset_open(&a,out,context.temp_allocator),asset.Error.None) {continue}
        testing.expect_value(t,a.blob.header.kind_version,asset.UI_VERSION)
        nodes,ne:=asset.asset_rows(&a,&types,asset.UI_TABLE_NODES,"",UI_Node_12)
        styles,se:=asset.asset_rows(&a,&types,asset.UI_TABLE_STYLES,"",UI_Style_12)
        if !testing.expectf(t,ne==.None && se==.None,"%s: ne=%v se=%v",tc.name,ne,se) {continue}
        for wf in tc.want_fills {
            s:=int(nodes[wf.node].style)
            testing.expectf(t,s<len(styles) && styles[s].fill==wf.fill,"%s: node %d style %d fill=%v want=%v",tc.name,wf.node,s,styles[s].fill if s<len(styles) else ZERO,wf.fill)
        }
        if len(tc.variants)>0 {
            variants,ve:=asset.asset_rows(&a,&types,asset.UI_TABLE_VARIANTS,"",UI_Variant_12)
            testing.expectf(t,ve==.None && len(variants)==1 && variants[0].patch.values.fill==tc.want_variant_fill,"%s: variant fill=%v",tc.name,variants[0].patch.values.fill if len(variants)>0 else ZERO)
        }
    }
    // Hostile truncated and mutated v12 .ui inputs never panic and any accepted output opens cleanly at UI_VERSION.
    sample:=ui_12_doc_bytes(t,&types,{{.Box,-1,1,0},{.Image,0,1,0}},{{},{fill=ZERO}})
    defer delete(sample)
    check :: proc(t:^testing.T,c:^Context,data:[]u8,what:string,at:int) {
        out,changed,error:=bytes(data,c,steps());defer delete(out)
        if error!=.None || !changed {return}
        a:asset.Asset
        opened:=asset.asset_open(&a,out,context.temp_allocator)
        testing.expectf(t,opened==.None && asset.blob_verify_hash(&a.blob) && a.blob.header.kind_version==asset.UI_VERSION,"%s at %d: invalid output",what,at)
    }
    for length in 0..<len(sample) {check(t,&c,sample[:length],"truncated",length)}
    hostile:=make([]u8,len(sample));defer delete(hostile)
    for round in 0..<1000 {
        copy(hostile,sample)
        for _ in 0..<1+round%4 {hostile[rand.int_max(len(hostile))]=u8(rand.uint32())}
        if round%2==0 {
            if header,read:=asset.header_read(hostile);read==.None {
                header.content_hash=asset.blob_hash(hostile)
                mem.copy(raw_data(hostile),&header,size_of(header))
            }
        }
        check(t,&c,hostile,"mutated",round)
    }
}

@(private="file") UI_Gradient_13 :: enum u8 {Down,Right}
@(private="file") UI_Style_13 :: struct {fill,fill2:[4]u8,gradient:UI_Gradient_13,stroke_width:f32}
@(private="file") UI_Gradient_14 :: enum u8 {Linear,Radial}
@(private="file") UI_Style_14 :: struct {fill,fill2:[4]u8,gradient:UI_Gradient_14,gradient_angle,stroke_width:f32}

@(private="file")
ui_13_doc_bytes :: proc(t:^testing.T,types:^asset.Types,styles:[]UI_Style_13) -> []u8 {
    doc:asset.Document
    asset.document_init(&doc,asset.KIND_UI,{0x01,13})
    defer asset.document_destroy(&doc)
    doc.kind_version=13
    nodes:=[1]UI_Node_12{{.Box,-1,0,0}}
    _,e1:=asset.document_put(&doc,types,asset.UI_TABLE_NODES,nodes[:])
    testing.expect_value(t,e1,asset.Error.None)
    if len(styles)>0 {_,e2:=asset.document_put(&doc,types,asset.UI_TABLE_STYLES,styles);testing.expect_value(t,e2,asset.Error.None)}
    raw,err:=asset.document_bytes(&doc)
    testing.expect_value(t,err,asset.Error.None)
    return raw
}

// A .ui of version 13 goes by an angle: a style that went Down is Linear at 0,
// one that went Right Linear at a quarter turn, and the rest of each style
// stays; a second pass does nothing, and hostile files never get through
// broken.
@(test)
ui_13_gradients_go_by_an_angle :: proc(t:^testing.T) {
    RED,BLUE :: [4]u8{255,0,0,255},[4]u8{0,0,255,255}
    QUARTER :: f32(1.5707964)
    cases:=[]struct{name:string,styles:[]UI_Style_13,want:[]UI_Style_14}{
        {"down stays at angle 0",{{RED,BLUE,.Down,2}},{{RED,BLUE,.Linear,0,2}}},
        {"right is a quarter turn",{{RED,BLUE,.Right,1}},{{RED,BLUE,.Linear,QUARTER,1}}},
        {"each style keeps its own",{{},{RED,BLUE,.Right,0},{RED,{},.Down,3}},{{},{RED,BLUE,.Linear,QUARTER,0},{RED,{},.Linear,0,3}}},
        {"no styles",{},{}},
    }
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    c:=Context{types=&types};defer delete(c.slots)
    for tc in cases {
        old:=ui_13_doc_bytes(t,&types,tc.styles);defer delete(old)
        out,changed,err:=bytes(old,&c,steps());defer delete(out)
        if !testing.expectf(t,err==.None && changed,"%s: err=%v changed=%v",tc.name,err,changed) {continue}
        again,changed2,err2:=bytes(out,&c,steps());defer delete(again)
        testing.expectf(t,err2==.None && !changed2,"%s: second pass err=%v changed=%v",tc.name,err2,changed2)
        a:asset.Asset
        if !testing.expect_value(t,asset.asset_open(&a,out,context.temp_allocator),asset.Error.None) {continue}
        testing.expect_value(t,a.blob.header.kind_version,asset.UI_VERSION)
        if len(tc.want)==0 {continue}
        styles,se:=asset.asset_rows(&a,&types,asset.UI_TABLE_STYLES,"",UI_Style_14)
        if !testing.expectf(t,se==.None && len(styles)==len(tc.want),"%s: %v, %d styles",tc.name,se,len(styles)) {continue}
        for want,i in tc.want {testing.expectf(t,styles[i]==want,"%s: style %d is %v, not %v",tc.name,i,styles[i],want)}
    }
    sample:=ui_13_doc_bytes(t,&types,{{},{RED,BLUE,.Right,1}})
    defer delete(sample)
    check :: proc(t:^testing.T,c:^Context,data:[]u8,what:string,at:int) {
        out,changed,error:=bytes(data,c,steps());defer delete(out)
        if error!=.None || !changed {return}
        a:asset.Asset
        opened:=asset.asset_open(&a,out,context.temp_allocator)
        testing.expectf(t,opened==.None && asset.blob_verify_hash(&a.blob) && a.blob.header.kind_version==asset.UI_VERSION,"%s at %d: invalid output",what,at)
    }
    for length in 0..<len(sample) {check(t,&c,sample[:length],"truncated",length)}
    hostile:=make([]u8,len(sample));defer delete(hostile)
    for round in 0..<1000 {
        copy(hostile,sample)
        for _ in 0..<1+round%4 {hostile[rand.int_max(len(hostile))]=u8(rand.uint32())}
        if round%2==0 {
            if header,read:=asset.header_read(hostile);read==.None {
                header.content_hash=asset.blob_hash(hostile)
                mem.copy(raw_data(hostile),&header,size_of(header))
            }
        }
        check(t,&c,hostile,"mutated",round)
    }
}

// A .pcg of version 2 moves authored points off Scatter layers onto first-class
// Authored layers: density-0 Scatter converts in place, density>0 splits to a
// new Authored layer, and a second pass does nothing. A point of a layer the
// file does not have, or of one that takes none by hand, goes and is told: its
// cell holds those that stay, and the rest of the file is upgraded.
@(test)
a_pcg_of_version_2_upgrades_authored_points_to_authored_layers :: proc(t:^testing.T) {
    Pcg_Tier :: enum u8 {Macro,Meso,Micro}
    Pcg_Layer_Kind_2 :: enum u8 {Scatter,Cascade,Grammar}
    Pcg_Layer_Kind_3 :: enum u8 {Scatter,Cascade,Grammar,Authored}
    Pcg_Info :: struct {seed:u32,cell_size:f32,next_layer,next_point,ecotopes,revision:u32}
    Pcg_Ground_Rule :: struct {enabled:bool,slope,height:[2]f32,layers:[4]base.Asset_Id,weight:f32,whole:bool}
    Params_2 :: struct {id:u32,tier:Pcg_Tier,kind:Pcg_Layer_Kind_2,parent_layer,channel:u32,asset:base.Asset_Id,density,radius:f32,scale,height:[2]f32,yaw,tilt,align:f32,offset:[2]f32,cull_distance,fade_distance,impostor_distance:f32,filler,collides:bool,dither_group:u16,ground_rule:Pcg_Ground_Rule}
    Params_3 :: struct {id:u32,tier:Pcg_Tier,kind:Pcg_Layer_Kind_3,parent_layer,channel:u32,asset:base.Asset_Id,density,radius:f32,scale,height:[2]f32,yaw,tilt,align:f32,offset:[2]f32,cull_distance,fade_distance,impostor_distance:f32,filler,collides:bool,dither_group:u16,ground_rule:Pcg_Ground_Rule}
    Row_2 :: struct {params:Params_2,field_first,field_count,grammar_first,grammar_count,symbol_first,symbol_count:u32}
    Row_3 :: struct {params:Params_3,field_first,field_count,grammar_first,grammar_count,symbol_first,symbol_count:u32}
    Cell_Row :: struct {coord:[2]i32,density_first,density_count,ecotope_first,ecotope_count,point_first,point_count:u32}
    Pcg_Point :: struct {position:[3]f32,rotation:quaternion128,scale:[3]f32,layer,point:u32}

    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    doc:asset.Document;asset.document_init(&doc,PCG_KIND,{0x9c,2});defer asset.document_destroy(&doc)
    doc.kind_version=2
    info:=Pcg_Info{seed=7,cell_size=32,next_layer=7,next_point=8,revision=1}
    rows:=[4]Row_2{
        {params={id=1,tier=.Macro,kind=.Scatter,asset=A,density=0,scale={1,1},height={1,1}}},
        {params={id=2,tier=.Meso,kind=.Scatter,asset=B,density=0.2,scale={1,1},height={1,1}}},
        {params={id=5,tier=.Meso,kind=.Cascade,parent_layer=2,asset=A,density=0.1,scale={1,1},height={1,1}}},
        {params={id=6,tier=.Micro,kind=.Scatter,asset=A,density=0.1,scale={1,1},height={1,1}}},
    }
    cells:=[3]Cell_Row{{coord={0,0},point_first=0,point_count=3},{coord={1,0},point_first=3,point_count=1},{coord={2,0},point_first=4,point_count=2}}
    // Between those of layers 1 and 2: of no layer, of a cascade and of a micro one.
    pts:=[6]Pcg_Point{
        {position={9,0,9},rotation=1,scale={1,1,1},layer=77,point=4},
        {position={2,0,2},rotation=1,scale={1,1,1},layer=1,point=1},
        {position={8,0,8},rotation=1,scale={1,1,1},layer=5,point=5},
        {position={7,0,7},rotation=1,scale={1,1,1},layer=77,point=6},
        {position={4,0,4},rotation=1,scale={1,1,1},layer=2,point=2},
        {position={6,0,6},rotation=1,scale={1,1,1},layer=6,point=7},
    }
    _,e0:=asset.document_put_row(&doc,&types,"pcg",&info);testing.expect_value(t,e0,asset.Error.None)
    _,e1:=asset.document_put(&doc,&types,"layers",rows[:]);testing.expect_value(t,e1,asset.Error.None)
    _,e2:=asset.document_put(&doc,&types,"cells",cells[:]);testing.expect_value(t,e2,asset.Error.None)
    _,e3:=asset.document_put(&doc,&types,"points",pts[:],{.Bulk});testing.expect_value(t,e3,asset.Error.None)
    old,err:=asset.document_bytes(&doc);defer delete(old)
    if !testing.expect_value(t,err,asset.Error.None) {return}

    c:=Context{types=&types}
    out,changed,up_err:=bytes(old,&c,steps());defer delete(out)
    if !testing.expect(t,changed && up_err==.None) {return}
    opened:asset.Asset
    if !testing.expect_value(t,asset.asset_open(&opened,out),asset.Error.None) {return}
    defer asset.asset_close(&opened)
    testing.expect_value(t,opened.blob.header.kind_version,u16(3))
    out_info,ri:=asset.asset_row(&opened,&types,"pcg",Pcg_Info)
    out_layers,rl:=asset.asset_rows(&opened,&types,"layers","",Row_3)
    out_pts,rp:=asset.asset_rows(&opened,&types,"points","",Pcg_Point)
    if !testing.expect(t,ri==.None && rl==.None && rp==.None) {return}
    testing.expect_value(t,out_info.next_layer,u32(8))
    testing.expect_value(t,len(out_layers),5)
    testing.expect(t,out_layers[0].params.id==1 && out_layers[0].params.kind==.Authored && out_layers[0].params.density==0,"density-0 Scatter flipped in place")
    testing.expect(t,out_layers[1].params.id==2 && out_layers[1].params.kind==.Scatter && out_layers[1].params.density==0.2,"density>0 Scatter stays")
    testing.expect(t,out_layers[2].params.kind==.Cascade && out_layers[3].params.kind==.Scatter && out_layers[3].params.tier==.Micro,"the layers that take no point by hand stay as they were")
    testing.expect(t,out_layers[4].params.id==7 && out_layers[4].params.kind==.Authored && out_layers[4].params.density==0 && out_layers[4].params.asset==B,"authored points split to new Authored layer")
    testing.expect(t,len(out_pts)==2 && out_pts[0].layer==1 && out_pts[0].point==1 && out_pts[1].layer==7 && out_pts[1].point==2,"the points of no layer are gone, the others in their order")
    out_cells,rc:=asset.asset_rows(&opened,&types,"cells","",Cell_Row)
    if testing.expect(t,rc==.None && len(out_cells)==3) {
        testing.expect(t,out_cells[0].point_first==0 && out_cells[0].point_count==1 && out_cells[1].point_first==1 && out_cells[1].point_count==0 && out_cells[2].point_first==1 && out_cells[2].point_count==1,"each cell holds the points of its own that stay")
        testing.expect(t,out_cells[0].coord=={0,0} && out_cells[1].coord=={1,0} && out_cells[2].coord=={2,0})
    }
    testing.expect_value(t,c.left,bit_set[Left]{.Pcg_Points})
    c.left={}
    _,again,again_err:=bytes(out,&c,steps())
    testing.expect(t,!again && again_err==.None && c.left=={})

    // With points of no layer alone, none is left and the file has no table of them; with
    // cells that do not hold its points one after another it is no file to take points from.
    for whole in ([2]bool{true,false}) {
        for name in ([2]string{"points","cells"}) {
            if table,found:=asset.document_table(&doc,name);found {asset.document_table_remove(&doc,table)}
        }
        sole:=[1]Cell_Row{{coord={0,0},point_first=0 if whole else 1,point_count=1}}
        _,e4:=asset.document_put(&doc,&types,"points",pts[:1],{.Bulk});testing.expect_value(t,e4,asset.Error.None)
        _,e5:=asset.document_put(&doc,&types,"cells",sole[:]);testing.expect_value(t,e5,asset.Error.None)
        orphans,orphans_error:=asset.document_bytes(&doc);defer delete(orphans)
        if !testing.expect_value(t,orphans_error,asset.Error.None) {return}
        c.left={}
        alone,alone_changed,alone_error:=bytes(orphans,&c,steps());defer delete(alone)
        if !whole {
            testing.expect_value(t,alone_error,asset.Error.Invalid)
            continue
        }
        if !testing.expect(t,alone_changed && alone_error==.None && .Pcg_Points in c.left) {return}
        emptied:asset.Asset
        if !testing.expect_value(t,asset.asset_open(&emptied,alone),asset.Error.None) {return}
        defer asset.asset_close(&emptied)
        _,held:=asset.asset_table(&emptied,"points")
        left_cells,_:=asset.asset_rows(&emptied,&types,"cells","",Cell_Row)
        testing.expect(t,!held && emptied.blob.header.kind_version==3 && len(left_cells)==1 && left_cells[0].point_count==0)
    }
}

@(test)
character_13_preserves_actions_and_defaults_suppression_under_mutation :: proc(t:^testing.T) {
    Action_13 :: struct {
        name,clip:[64]u8 `mirai:"text"`,
        weight:f32 `mirai:"optional,min=0,max=1"`,
        wrap:enum u8 {Once,Loop,Hold} `mirai:"optional"`,
    }
    kind:=asset.Fourcc(0x52414843)
    ID :: base.Asset_Id{0x63686172,1}
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    doc:asset.Document
    asset.document_init(&doc,kind,ID)
    defer asset.document_destroy(&doc)
    doc.kind_version=13
    actions:=[2]Action_13{{weight=.75,wrap=.Hold},{weight=1,wrap=.Loop}}
    base.text_set(actions[0].name[:],"reload")
    base.text_set(actions[0].clip[:],"rifle_reload")
    base.text_set(actions[1].name[:],"ready")
    base.text_set(actions[1].clip[:],"rifle_ready")
    _,put:=asset.document_put(&doc,&types,"actions",actions[:])
    if !testing.expect_value(t,put,asset.Error.None) {return}
    old,written:=asset.document_bytes(&doc)
    defer delete(old)
    if !testing.expect_value(t,written,asset.Error.None) {return}
    c:=Context{types=&types}
    verify :: proc(t:^testing.T,c:^Context,old:[]u8,want:[]Action_13=nil) {
        out,changed,error:=bytes(old,c,steps())
        defer delete(out)
        if want!=nil && !testing.expect(t,changed && error==.None) {return}
        if !changed || error!=.None {testing.expect(t,out==nil);return}
        a:asset.Asset
        if !testing.expect_value(t,asset.asset_open(&a,out),asset.Error.None) {return}
        defer asset.asset_close(&a)
        testing.expect(t,a.blob.header.kind_version==15 && asset.blob_verify_hash(&a.blob))
        rows,read:=asset.asset_rows(&a,c.types,"actions","",Character_Action_14)
        if want!=nil {
            testing.expect_value(t,a.blob.header.id,ID)
            if testing.expect(t,read==.None && len(rows)==len(want)) {
                for &row,i in rows {
                    testing.expect(t,row.name==want[i].name && row.clip==want[i].clip &&
                        row.weight==want[i].weight && u8(row.wrap)==u8(want[i].wrap))
                }
            }
            second,rewritten,read_err:=bytes(out,c,steps())
            defer delete(second)
            testing.expect(t,!rewritten && read_err==.None && second==nil)
        }
        for &row in rows {testing.expect_value(t,row.suppress_layers,{})}
    }
    verify(t,&c,old,actions[:])
    for length in 0..<len(old) {verify(t,&c,old[:length])}
    hostile:=make([]u8,len(old))
    defer delete(hostile)
    for i in 0..<256 {
        copy(hostile,old)
        for _ in 0..<1+i%4 {hostile[rand.int_max(len(hostile))]~=u8(1<<uint(rand.int_max(8)))}
        if header,read:=asset.header_read(hostile);read==.None && i%2==0 {
            header.content_hash=asset.blob_hash(hostile)
            mem.copy(raw_data(hostile),&header,size_of(header))
        }
        verify(t,&c,hostile)
    }
}

@(test)
particle_14_upgrades_to_15_with_medium_any_and_handles_hostile_bytes :: proc(t:^testing.T) {
    Particle_Info_14 :: struct {
        duration:f32 `mirai:"section=Spawn,min=0,unit=s"`,
        prewarm:bool,
        max_instances:u16,
        max_particles:u32,
        cull_distance:f32 `mirai:"min=0,unit=m"`,
        rate:f32 `mirai:"min=0,unit=1/s"`,
        rate_over_distance:f32 `mirai:"min=0,unit=1/m"`,
        bursts:[4]Particle_Burst_15,
        shape:Particle_Shape_15 `mirai:"section=Shape"`,
        shape_size:[3]f32 `mirai:"min=0,unit=m"`,
        shape_angle:f32 `mirai:"angle,min=0"`,
        shell:f32 `mirai:"min=0,max=1"`,
        lifetime:[2]f32 `mirai:"section=Motion,min=0,unit=s"`,
        speed:[2]f32 `mirai:"unit=m/s"`,
        velocity:[2][3]f32 `mirai:"unit=m/s"`,
        size:[2]f32 `mirai:"section=Look,min=0,unit=m"`,
        rotation:[2]f32 `mirai:"angle"`,
        spin:[2]f32 `mirai:"angle"`,
        colors:[2][4]f32 `mirai:"color"`,
        intensity:f32 `mirai:"min=0"`,
        emission_mode:asset.Emission_Mode,
        inherit_velocity:f32 `mirai:"section=Motion"`,
        local_space:bool,
        gravity:f32,
        acceleration:[3]f32 `mirai:"unit=m/s²"`,
        drag:f32 `mirai:"min=0,unit=1/s"`,
        noise:f32 `mirai:"unit=m/s²"`,
        noise_frequency:f32 `mirai:"min=0,unit=1/m"`,
        noise_speed:f32 `mirai:"unit=1/s"`,
        attractor:[3]f32 `mirai:"unit=m"`,
        attractor_strength:f32 `mirai:"unit=m/s²"`,
        collision:Particle_Collision_15 `mirai:"section=Collision"`,
        bounce:f32 `mirai:"min=0,max=1"`,
        friction:f32 `mirai:"min=0,max=1"`,
        collision_life:f32 `mirai:"min=0,max=1"`,
        render:Particle_Render_15 `mirai:"section=Look"`,
        blend:Particle_Blend_15,
        distortion:f32 `mirai:"min=0,unit=m"`,
        lit:bool,
        sort:bool,
        material:base.Asset_Id,
        meshes:[4]base.Asset_Id,
        mesh_weights:[4]f32 `mirai:"min=0"`,
        facing:Particle_Facing_15,
        scale:[3]f32 `mirai:"min=0"`,
        ribbon_axis:Particle_Ribbon_Axis_15,
        ribbon_tile:f32 `mirai:"min=0,unit=m"`,
        stretch:f32 `mirai:"min=0,unit=s"`,
        soft:f32 `mirai:"min=0,unit=m"`,
        flipbook:[2]u32,
        flipbook_speed:f32 `mirai:"min=0"`,
        flipbook_motion:base.Asset_Id `mirai:"kind=.tex"`,
        flipbook_motion_scale:f32 `mirai:"min=0"`,
        size_over_life:Particle_Curve_15,
        color_over_life:Particle_Gradient_15,
        trigger:Particle_Event_15 `mirai:"section=Collision"`,
        sub_particle:base.Asset_Id,
        sub_count:u32,
        beam_end:[3]f32 `mirai:"section=Look,unit=m"`,
        beam_arc:f32 `mirai:"unit=m"`,
        cutout:[8][2]f32 `mirai:"section=Look,min=0,max=1"`,
        cutout_count:u32 `mirai:"min=0,max=8"`,
        light:Particle_Light_15 `mirai:"section=Light"`,
        program:[64]u8 `mirai:"section=Program,text"`,
    }
    ID :: base.Asset_Id{0x70617274,14}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    doc:asset.Document;asset.document_init(&doc,PARTICLE_KIND,ID);defer asset.document_destroy(&doc)
    doc.kind_version=14
    layers:=[2]Particle_Info_14{
        {duration=2.5,rate=40,lifetime={1,2},render=.Billboard,blend=.Alpha,material=A,collision=.World,bounce=0.5,scale={1,1,1}},
        {duration=1.0,rate=10,lifetime={0.5,1},render=.Mesh,blend=.Distort,distortion=0.2,scale={1,2,1}},
    }
    base.text_set(layers[0].program[:],"Orbit")
    _,put:=asset.document_put(&doc,&types,"particle",layers[:])
    if !testing.expect_value(t,put,asset.Error.None) {return}
    old,written:=asset.document_bytes(&doc)
    defer delete(old)
    if !testing.expect_value(t,written,asset.Error.None) {return}
    c:=Context{types=&types}
    verify :: proc(t:^testing.T,c:^Context,data:[]u8,want:[]Particle_Info_14=nil) {
        out,changed,err:=bytes(data,c,steps())
        defer delete(out)
        if want!=nil && !testing.expect(t,changed && err==.None) {return}
        if !changed || err!=.None {testing.expect(t,out==nil);return}
        a:asset.Asset
        if !testing.expect_value(t,asset.asset_open(&a,out),asset.Error.None) {return}
        defer asset.asset_close(&a)
        testing.expect(t,a.blob.header.kind_version==15 && asset.blob_verify_hash(&a.blob))
        rows,read:=asset.asset_rows(&a,c.types,"particle","",Particle_Info_15,whole=true)
        if want!=nil {
            testing.expect_value(t,a.blob.header.id,ID)
            if testing.expect(t,read==.None && len(rows)==len(want)) {
                testing.expect(t,rows[0].duration==2.5 && rows[0].rate==40 && rows[0].material==A && rows[0].collision==.World && rows[0].bounce==0.5 && rows[0].program==want[0].program)
                testing.expect(t,rows[1].render==.Mesh && rows[1].blend==.Distort && rows[1].distortion==0.2 && rows[1].scale=={1,2,1})
            }
            second,rewritten,read_err:=bytes(out,c,steps())
            defer delete(second)
            testing.expect(t,!rewritten && read_err==.None && second==nil)
        }
        for &row in rows {testing.expect_value(t,row.medium,Particle_Medium_15.Any)}
    }
    verify(t,&c,old,layers[:])
    for length in 0..<min(len(old),128) {verify(t,&c,old[:length])}
    hostile:=make([]u8,len(old))
    defer delete(hostile)
    for i in 0..<256 {
        copy(hostile,old)
        for _ in 0..<1+i%4 {hostile[rand.int_max(len(hostile))]~=u8(1<<uint(rand.int_max(8)))}
        if header,read:=asset.header_read(hostile);read==.None && i%2==0 {
            header.content_hash=asset.blob_hash(hostile)
            mem.copy(raw_data(hostile),&header,size_of(header))
        }
        verify(t,&c,hostile)
    }
}

// Mesh_Info as a mesh of version 14 stored it.
@(private="file")
Mesh_Info_14 :: struct {
    vertex_count,triangle_count,cluster_count:u32,
    bounds_min,bounds_max:[3]f32,
    flags:bit_set[Mesh_Flag_14;u32],
    skeleton:base.Asset_Id,
    position_step,uv_step,uv1_step:f32,
    ray_errors:[asset.MESH_RAY_LEVELS-1]f32,
    root_page:u32,
    morph_step:f32,
}

@(private="file") MESH_14_ID :: base.Asset_Id{0x3e54,14}
@(private="file") MESH_14_OWNER :: base.Asset_Id{0x3e54,1}
@(private="file") MESH_14_SKELETON :: base.Asset_Id{0x5ce1,1}
// The quads a side of the grid a mesh of version 14 is made of here, a vertex each eighth of a meter.
@(private="file") MESH_14_SIDE :: 16
@(private="file") MESH_14_MOVED :: [3]f32{0,0.25,0}

// The vertex of the grid at a place a mesh decoded.
@(private="file")
mesh_14_vertex :: proc(position:[3]f32) -> int {
    return int(position.z*8+0.5)*(MESH_14_SIDE+1)+int(position.x*8+0.5)
}

// The skin of a vertex of the grid: more of the second joint the further along x.
@(private="file")
mesh_14_skin :: proc(vertex:int) -> asset.Skin_Vertex {
    second:=u8(vertex%(MESH_14_SIDE+1)*255/MESH_14_SIDE)
    return {joints={0=0,1=1},weights={0=255-second,1=second}}
}

// A mesh as the engine of version 14 wrote it. levels: skinned, with a target that moves its
// first row and whole levels (Levels): the grid, and every other quad of it. Else a static
// box, closed and with colors, of level 0 alone.
@(private="file")
mesh_14_bytes :: proc(t:^testing.T,types:^asset.Types,levels:bool,allocator:=context.allocator) -> (file:[]u8,level0_triangles:u32,ok:bool) {
    scratch:=context.temp_allocator
    g:asset.Mesh_Geometry
    slots:=[1]asset.Material_Slot{{id=7,material=A}}
    base.text_set(slots[0].label[:],"skin")
    joints:[]asset.Rig_Joint
    doc:asset.Document;asset.document_init(&doc,asset.KIND_MESH,MESH_14_ID);defer asset.document_destroy(&doc)
    doc.kind_version,doc.owner=14,MESH_14_OWNER
    if levels {
        vertices:=make([dynamic]asset.Vertex,scratch)
        skin:=make([dynamic]asset.Skin_Vertex,scratch)
        indices:=make([dynamic]u32,scratch)
        deltas:=make([dynamic]asset.Morph_Delta,scratch)
        for z in 0..=MESH_14_SIDE {for x in 0..=MESH_14_SIDE {
            uv:=[2]f32{f32(x),f32(z)}/MESH_14_SIDE
            if z==0 {append(&deltas,asset.Morph_Delta{vertex=u32(len(vertices)),position=MESH_14_MOVED})}
            append(&skin,mesh_14_skin(len(vertices)))
            append(&vertices,asset.Vertex{position={f32(x)/8,0,f32(z)/8},normal=mm.normal_pack({0,1,0}),uv=uv,uv1=uv,color=0xffffffff,tangent=mm.tangent_pack({1,0,0},1)})
        }}
        for z in 0..<u32(MESH_14_SIDE) {for x in 0..<u32(MESH_14_SIDE) {
            a:=z*(MESH_14_SIDE+1)+x
            append(&indices,a,a+MESH_14_SIDE+1,a+1,a+1,a+MESH_14_SIDE+1,a+MESH_14_SIDE+2)
        }}
        level0_triangles=u32(len(indices)/3)
        for quad:=0;quad<int(level0_triangles)/2;quad+=2 {append(&indices,..indices[quad*6:][:6])}
        // Whole levels: clusters of one sphere, none made of those of the level before.
        clusters:=make([dynamic]asset.Cluster_Source,scratch)
        sphere:=[4]f32{1,0,1,2}
        ranges:=[2][2]u32{{0,level0_triangles*3},{level0_triangles*3,u32(len(indices))-level0_triangles*3}}
        for range,level in ranges {
            for first:=u32(0);first<range[1];first+=96 {
                append(&clusters,asset.Cluster_Source{
                    first_index=range[0]+first,index_count=min(96,range[1]-first),level=u32(level),group=u32(len(clusters)),generator=geom.NONE,
                    lod=sphere,parent=sphere,error=level==0?0:0.1,parent_error=level==0?0.1:asset.CLUSTER_ROOT,
                })
            }
        }
        target:=[1]asset.Morph_Target{{count=u32(len(deltas))}}
        base.text_set(target[0].name[:],"lift")
        source:=asset.Mesh_Source{vertices=vertices[:],skin=skin[:],morphs=target[:],morph_deltas=deltas[:]}
        if !testing.expect(t,asset.mesh_encode(source,clusters[:],indices[:],&g,scratch,true)) {return}
        joints=make([]asset.Rig_Joint,2,scratch)
        joints[0]={node=0,inverse_bind=1}
        joints[1]={node=3,inverse_bind=1}
        joints[1].inverse_bind[0,3]=-2
    } else {
        vertices:[8]asset.Vertex
        for &v,i in vertices {
            corner:=[3]f32{f32(i&1),f32(i>>1&1),f32(i>>2&1)}
            v={position=corner,normal=mm.normal_pack(corner*2-1),color=0xff0000ff if i==0 else 0xffffffff,tangent=mm.tangent_pack({1,0,0},1)}
        }
        indices:=[36]u32{0,2,1,1,2,3,4,5,6,5,7,6,0,1,4,1,5,4,2,6,3,3,6,7,0,4,2,2,4,6,1,3,5,3,7,5}
        level0_triangles=12
        if !testing.expect(t,asset.mesh_build({vertices=vertices[:],flags={.Has_Colors}},indices[:],&g,scratch)) {return}
        if !testing.expect(t,.Closed in g.flags,"the box is closed") {return}
    }
    if !testing.expect(t,asset.mesh_pages_pack(&g,scratch)) {return}
    info:=Mesh_Info_14{
        vertex_count=u32(len(g.vertices)),cluster_count=u32(len(g.clusters)),bounds_min=g.bounds_min,bounds_max=g.bounds_max,
        position_step=g.position_step,uv_step=g.uv_step,uv1_step=g.uv1_step,morph_step=g.morph_step,
    }
    for c in g.clusters {info.triangle_count+=asset.cluster_triangle_count(c)}
    if levels {info.flags,info.skeleton={.Skinned,.Levels},MESH_14_SKELETON}
    else {info.flags={.Has_Colors,.Closed}}
    colliders:=[1]asset.Collider{{kind=.Box,center={1,0,1},rotation=1,size={1,0.5,1}}}
    error:asset.Error
    put :: proc(doc:^asset.Document,types:^asset.Types,error:^asset.Error,name:string,values:[]$T,flags:=asset.Table_Flags{}) {
        if error^!=.None {return}
        _,error^=asset.document_put(doc,types,name,values,flags,.Bulk in flags?asset.MESH_BULK_ALIGNMENT:0)
    }
    put(&doc,types,&error,"mesh",([]Mesh_Info_14{info}),{.Single})
    put(&doc,types,&error,"clusters",g.clusters,{.Bulk})
    put(&doc,types,&error,"levels",g.levels)
    put(&doc,types,&error,"slots",slots[:])
    if levels {
        put(&doc,types,&error,"joints",joints)
        put(&doc,types,&error,"morphs",g.morphs)
        put(&doc,types,&error,"morph_deltas",g.morph_deltas,{.Bulk})
    }
    put(&doc,types,&error,"colliders",colliders[:])
    if levels && error==.None {
        table:int
        table,error=asset.document_table_add(&doc,"vertices",{.Bulk})
        if error==.None {error=asset.document_resize(&doc,table,len(g.skin))}
        if error==.None {_,error=asset.document_column_put(&doc,types,table,"skin",g.skin,{},asset.MESH_BULK_ALIGNMENT)}
    }
    put(&doc,types,&error,"pages",g.pages,{.Bulk})
    put(&doc,types,&error,"page_data",g.page_data,{.Bulk})
    if !testing.expect_value(t,error,asset.Error.None) {return}
    file,error=asset.document_bytes(&doc,allocator)
    return file,level0_triangles,testing.expect_value(t,error,asset.Error.None)
}

// A mesh of version 14 is one of the version the build reads: its flags by their names, and one
// of whole levels with the level 0 it had, its skin and its targets on the same vertices, under
// the levels of a DAG made of it. What is not of its levels stays, and a second pass writes nothing.
@(test)
a_mesh_of_version_14_keeps_its_level_0_and_takes_a_dag :: proc(t:^testing.T) {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    c:=Context{types=&types}
    for levels in ([2]bool{false,true}) {
        old,level0_triangles,made:=mesh_14_bytes(t,&types,levels);defer delete(old)
        if !made {continue}
        out,changed,error:=bytes(old,&c,steps());defer delete(out)
        if !testing.expectf(t,changed && error==.None,"levels %v: %v",levels,error) {continue}
        _,again,again_error:=bytes(out,&c,steps())
        testing.expect(t,!again && again_error==.None,"a second pass wrote it")
        a:asset.Asset
        if !testing.expect_value(t,asset.asset_open(&a,out,context.temp_allocator),asset.Error.None) {continue}
        defer asset.asset_close(&a)
        testing.expect(t,asset.blob_verify_hash(&a.blob) && a.blob.header.id==MESH_14_ID && a.blob.header.owner==MESH_14_OWNER)
        view,read:=asset.mesh_view(&a,&types)
        if !testing.expectf(t,read==.None && asset.mesh_check_indices(view),"levels %v: %v",levels,read) {continue}
        testing.expect(t,len(view.slots)==1 && view.slots[0].id==7 && view.slots[0].material==A && base.text_get(view.slots[0].label[:])=="skin")
        testing.expect(t,len(view.colliders)==1 && view.colliders[0].kind==.Box && view.colliders[0].size==[3]f32{1,0.5,1})
        testing.expect_value(t,view.levels[0].triangle_count,level0_triangles)
        if !levels {
            testing.expect_value(t,view.info.flags,asset.Mesh_Flags{.Has_Colors,.Closed})
            // Nothing but its flags changed.
            before,after:asset.Document
            if !testing.expect(t,asset.document_read(&before,old)==.None && asset.document_read(&after,out)==.None) {continue}
            defer {asset.document_destroy(&before);asset.document_destroy(&after)}
            testing.expect_value(t,len(after.tables),len(before.tables))
            for &table in before.tables {
                if table.name=="mesh" {continue}
                at,found:=asset.document_table(&after,table.name)
                testing.expectf(t,found && string(after.tables[at].columns[0].data)==string(table.columns[0].data),"%s holds something else",table.name)
            }
            continue
        }
        testing.expect_value(t,view.info.flags,asset.Mesh_Flags{.Skinned})
        testing.expect(t,view.info.skeleton==MESH_14_SKELETON && len(view.joints)==2 && view.joints[1].node==3 && view.joints[1].inverse_bind[0,3]==-2)
        testing.expect(t,len(view.levels)>=2 && view.levels[1].triangle_count<level0_triangles,"the levels after the first are those of a DAG")
        replaced:=0
        for cluster in view.clusters[:view.levels[0].cluster_count] {
            if cluster.parent_error!=asset.CLUSTER_ROOT {replaced+=1}
        }
        testing.expect(t,replaced>0,"no cluster of level 0 gives way to one of the DAG")
        // Level 0 is the grid, each vertex with the skin it had and moved by its target as it was.
        vertices:=make([dynamic]asset.Vertex,context.temp_allocator)
        indices:=make([dynamic]u32,context.temp_allocator)
        if !testing.expect(t,asset.mesh_level_decode(view.geometry,0,&vertices,&indices)) {continue}
        seen:[(MESH_14_SIDE+1)*(MESH_14_SIDE+1)]bool
        for vertex,at in vertices {
            origin:=mesh_14_vertex(vertex.position)
            if !testing.expect(t,origin<len(seen) && vertex.position.y==0,"a vertex out of the grid") {break}
            seen[origin]=true
            testing.expectf(t,view.skin[at]==mesh_14_skin(origin),"vertex %d has the skin of another",origin)
        }
        for was in seen {testing.expect(t,was,"a vertex of the grid is in no cluster of level 0")}
        if !testing.expect(t,len(view.morphs)==1 && base.text_get(view.morphs[0].name[:])=="lift") {continue}
        moved:[MESH_14_SIDE+1]bool
        for delta in view.morph_deltas {
            if int(delta.vertex)>=len(vertices) {continue}
            origin:=mesh_14_vertex(vertices[delta.vertex].position)
            if !testing.expectf(t,origin<=MESH_14_SIDE,"the target moves vertex %d, which it did not",origin) {break}
            moved[origin]=true
            testing.expect_value(t,asset.morph_decode(delta,view.morph_step).position,MESH_14_MOVED)
        }
        for was in moved {testing.expect(t,was,"a vertex the target moved stays")}
    }
}

// Whatever a mesh of version 14 holds, the step gives an error or a file of the build, whose
// reader takes it or refuses it.
@(test)
hostile_meshes_of_version_14_fail_or_upgrade_whole :: proc(t:^testing.T) {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    c:=Context{types=&types}
    check :: proc(t:^testing.T,c:^Context,data:[]u8,what:string,at:int) {
        out,changed,error:=bytes(data,c,steps());defer delete(out)
        if error!=.None || !changed {return}
        a:asset.Asset
        if !testing.expectf(t,asset.asset_open(&a,out,context.temp_allocator)==.None,"%s at %d: what it wrote does not open",what,at) {return}
        defer asset.asset_close(&a)
        testing.expectf(t,asset.blob_verify_hash(&a.blob) && a.blob.header.kind_version==asset.MESH_VERSION,"%s at %d: what it wrote is no file of the build",what,at)
        // What a step did not look at is as hostile as it was: the build reads it or refuses it.
        if view,read:=asset.mesh_view(&a,c.types);read==.None {asset.mesh_check_indices(view)}
    }
    for levels in ([2]bool{false,true}) {
        old,_,made:=mesh_14_bytes(t,&types,levels);defer delete(old)
        if !made {continue}
        for length:=0;length<len(old);length+=7 {check(t,&c,old[:length],"truncated",length)}
        hostile:=make([]u8,len(old));defer delete(hostile)
        for round in 0..<1500 {
            copy(hostile,old)
            for _ in 0..<1+round%4 {hostile[rand.int_max(len(hostile))]=u8(rand.uint32())}
            // Most of them hash as whole, so that the step reads what the bytes say.
            if round%4!=0 {
                if header,read:=asset.header_read(hostile);read==.None {
                    header.content_hash=asset.blob_hash(hostile)
                    mem.copy(raw_data(hostile),&header,size_of(header))
                }
            }
            check(t,&c,hostile,"mutated",round)
        }
    }
}
