package bioforge_editor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import "mirai:editor"
import "mirai:editor/api"
import "mirai:host"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"
import anim "plugins:animation/runtime"

Fixture :: struct {
    assets:host.Assets,app:host.App,session:editor.Session,server:api.Server,
    state:Bioforge_Recipes,info:core.World_Info,out:serial.Writer,
}

invoke :: proc(t:^testing.T,f:^Fixture,name,params:string,success:=true) -> string {
    base.arena_reset(&f.server.scratch)
    serial.writer_reset(&f.out)
    m:=api.method_find(&f.server,fmt.tprintf("bioforge.%s",name))
    if !testing.expect(t,m!=nil,name) {return ""}
    e,_:=api.method_execute(&f.server,m,params,&f.out)
    testing.expectf(t,(e.code==0)==success,"%s %s: %v",name,params,e)
    return string(serial.writer_bytes(&f.out))
}

@(test)
agent_workflow :: proc(t:^testing.T) {
    f:=new(Fixture)
    defer free(f)
    root:=project.path_absolute(base.test_folder(t,"bioforge"),context.temp_allocator)
    if !testing.expect(t,host.assets_init(&f.assets,{root=root,capacity=32,error_capacity=8})) {return}
    defer host.assets_destroy(&f.assets)
    f.app.assets,f.app.allocator=&f.assets,context.allocator
    defer host.app_content_destroy(&f.app)
    f.info.storages=[]core.Storage_Info{{type=Bioforge_Recipes,place=.Editor}}
    f.session.app,f.session.assets_root=&f.app,root
    f.session.editor_world,f.session.info=&f.state,&f.info
    init:=api.server_init(&f.server,{max_connections=1,max_methods=16})
    if !testing.expect(t,init==.None) {return}
    defer api.server_destroy(&f.server)
    serial.writer_init(&f.out,1<<20)
    defer serial.writer_destroy(&f.out)
    Entry :: struct {s:^editor.Session,run:editor.Api_Handler}
    for m in methods() {
        entry:=new(Entry,context.temp_allocator)
        entry^={&f.session,m.run}
        e:=api.method_register(&f.server,{name=m.name,params=m.params,result=m.result,
            flags=m.flags,user=entry,handler=proc(c:^api.Call) {
                item:=(^Entry)(c.user)
                item.run(item.s,c)
            }})
        if !testing.expectf(t,e==.None,"%s %v %s",m.name,e,f.server.schema.error) {return}
    }
    description:=invoke(t,f,"describe","{}")
    testing.expect(t,strings.contains(description,"Cards_Swept") &&
                     !strings.contains(description,"jawOpen"))
    invoke(t,f,"create",`{"name":"../bad"}`,false)
    f.session.project_root=root

    // All 8 procedural creatures + graft system must bake & verify cleanly with zero external banks.
    invoke(t,f,"creature",`{"name":"Bad","species":"dog","detail":3}`,false)
    for name,i in ([8]string{"dog","hybrid","raptor","alien","fish","whale","crab","beetle"}) {
        graft:="" if i!=1 else `,"grafts":{"limbs":"alien"}`
        species:="dog" if i==1 else name
        params:=fmt.tprintf(`%s"name":"%s","species":"%s","detail":0,"activation":0.5%s}`,
                            "{",name,species,graft)
        reply:=invoke(t,f,"creature",params)
        for suffix in ([4]string{".skeleton",".mesh","_surface.mat",".prefab"}) {
            path:=fmt.tprintf("bioforge/%s/%s%s",name,name,suffix)
            data,ok:=editor.file_read(&f.session,fmt.tprintf("%s/%s",root,path))
            file:asset.Asset
            valid:=ok && asset.asset_open(&file,data,context.temp_allocator)==.None
            if !testing.expect(t,valid,reply) {break}
            testing.expect_value(t,asset.verify(&file,&f.assets.types,path),"")
            if suffix==".skeleton" && i<2 {
                rig,e:=asset.skeleton_view(&file,&f.assets.types)
                middle:=0
                for &bone in rig.bones {
                    if strings.has_prefix(base.text_get(bone.name[:]),"mid_leg_upper_") {middle+=1}
                }
                testing.expect(t,e==.None && middle==2*i,reply)
            }
        }
    }

    // Human MetaHuman Grounded + Fortnite Char2026 end-to-end bake & GLB tests run when local banks exist.
    has_mh:=false
    for dir in METAHUMAN_BANK_DIRS {
        p:=dir=="bin/metahuman-bank" ? "bin/metahuman-bank/metahuman_bank.bin" : "/home/tzbk/code/mirai/bin/metahuman-bank/metahuman_bank.bin"
        if os.exists(p) {has_mh=true;break}
    }
    if !has_mh {return}
    key:=`{"name":"Ada"}`
    invoke(t,f,"create",`{"name":"Ada","seed":15,"hair":"Cards_Swept","traits":[{"name":"muscle","value":0.4}]}`)
    invoke(t,f,"create",key,false)
    invoke(t,f,"edit",`{"name":"Ada","stature_mm":-1}`,false)
    invoke(t,f,"edit",`{"name":"Ada","stature_mm":2051}`,false)
    invoke(t,f,"bake",`{"name":"Ada","folder":"../escape"}`,false)
    edited:=invoke(t,f,"edit",`{"name":"Ada","skin":{"melanin":0.72},"fit":{"stature_mm":1830}}`)
    if !testing.expect(t,strings.contains(edited,"1830"),edited) {return}
    baked:=invoke(t,f,"bake",key)
    if !testing.expect(t,strings.contains(baked,"Ada.prefab"),baked) {return}
    invoke(t,f,"export_glb",`{"name":"Ada","path":"bin/../escape.glb"}`,false)
    invoke(t,f,"export_glb",`{"name":"Ada","path":"assets/Ada.glb"}`,false)
    if os.symlink(root,fmt.tprintf("%s/bin",root))==nil {
        invoke(t,f,"export_glb",`{"name":"Ada","path":"bin/escape.glb"}`,false)
        _=os.remove(fmt.tprintf("%s/bin",root))
    }
    exported:=invoke(t,f,"export_glb",`{"name":"Ada","path":"source/models/Ada.glb"}`)
    glb,read_err:=os.read_entire_file(fmt.tprintf("%s/source/models/Ada.glb",root),context.allocator)
    defer delete(glb)
    testing.expect(t,read_err==nil && len(glb)>12 && string(glb[:8])=="glTF\x02\x00\x00\x00" &&
                   strings.contains(exported,fmt.tprintf("%d",len(glb))),exported)
    f.state={}
    report:=invoke(t,f,"inspect",key)
    for token in ([]string{"1830","muscle","Backpack_BR",`"baked": true`}) {
        testing.expect(t,strings.contains(report,token),report)
    }
    skeleton:asset.Skeleton_View
    for suffix in ([]string{".skeleton",".mesh","_hair.mesh","_hair.mat",".character",".prefab"}) {
        path:=fmt.tprintf("bioforge/Ada/Ada%s",suffix)
        data,ok:=editor.file_read(&f.session,fmt.tprintf("%s/%s",root,path))
        file:=new(asset.Asset,context.temp_allocator)
        if !testing.expect(t,ok && asset.asset_open(file,data,context.temp_allocator)==.None,path) {return}
        types:=&f.assets.types
        testing.expect_value(t,asset.verify(file,types,path,&f.assets.registry),"")
        switch file.blob.header.kind {
        case asset.KIND_SKELETON:
            view,e:=asset.skeleton_view(file,types)
            testing.expect(t,e==.None && asset.skeleton_check(view) && len(view.sockets)==5)
            skeleton=view
        case asset.KIND_MESH:
            view,e:=asset.mesh_view(file,types)
            testing.expect(t,e==.None && asset.mesh_skeleton_check(view,skeleton))
        case asset.KIND_MATERIAL:
            view,e:=asset.material_view(file,types)
            testing.expect(t,e==.None && asset.material_check(view))
        case asset.KIND_PREFAB:
            view,e:=asset.scene_view(file,types)
            testing.expect(t,e==.None && asset.scene_view_check(view)==.None)
        case:
            set,e:=anim.character_view(file,types)
            testing.expect(t,e==.None && anim.character_check(set))
        }
    }
    has_fn:=false
    for p in FORTNITE_BANK_PATHS {if os.exists(p) {has_fn=true;break}}
    if !has_fn {return}
    invoke(t,f,"edit",`{"name":"Ada","hair":"Sculpted_Short","archetype":"Fortnite_Heroic"}`)
    solid:=invoke(t,f,"bake",key)
    testing.expect(t,strings.contains(solid,"Ada.prefab"),solid)
    invoke(t,f,"create",`{"name":"Bo","archetype":"Fortnite_Heroic","reuse_outfit_prefab":"bioforge/Ada/Ada.prefab"}`)
    reused:=invoke(t,f,"bake",`{"name":"Bo","folder":"actors/Bo"}`)
    testing.expect(t,strings.contains(reused,"Bo.prefab"),reused)
    f.state={}
    invoke(t,f,"inspect",`{"name":"Bo","folder":"actors/Bo"}`)
    invoke(t,f,"edit",`{"name":"Bo","folder":"actors/Bo","traits":[{"name":"muscle","value":3}]}`,false)
    invoke(t,f,"edit",`{"name":"Bo","folder":"actors/Bo","reuse_outfit_prefab":"absent.prefab"}`)
    invoke(t,f,"bake",`{"name":"Bo"}`,false)
}
