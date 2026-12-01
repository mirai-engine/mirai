package share

import "core:fmt"
import "core:os"
import "core:testing"
import "mirai:asset"
import "mirai:cook/import/sources"
import "mirai:rhi/shared_device"
import "mirai:store"

// A host that only opened its project in the editor holds Fast builds alone:
// a join takes them from it as an editor would and imports nothing, though
// the source is in the folder it wrote.
@(test)
a_join_from_a_host_with_only_fast_builds_fetches_them_and_imports_nothing :: proc(t:^testing.T) {
    if shared_device.take_or_skip(t)==nil {return}
    w:Test_Net
    if !test_net(t,&w,"share-fast",2) {return}
    defer test_net_destroy(&w)
    root:=fmt.tprintf("%s/host",w.folder)
    file_put(root,"project.mirai",transmute([]u8)string("{}\n"))
    // An uncompressed TGA, top to bottom, of noise.
    SIDE :: 16
    image:=make([]u8,18+SIDE*SIDE*4,context.temp_allocator)
    image[2],image[12],image[14],image[16],image[17]=2,SIDE,SIDE,32,0x28
    copy(image[18:],noise(SIDE*SIDE*4,3))
    file_put(root,"assets/poster.tga",image)
    options:=sources.Library_Options{store=&w.peers[0].s,root=root,fast_textures=true}
    imported,import_error:=sources.ingest(fmt.tprintf("%s/assets/poster.tga",root),options,allocator=context.temp_allocator)
    if !testing.expectf(t,import_error.code==.None,"%s",import_error.message) {return}
    testing.expect(t,!imported.final,"the host's build is Fast")
    added:=sources.project_add(root,imported.manifest,"",nil,options,context.temp_allocator)
    if !testing.expectf(t,len(added.failures)==0 && len(added.missing)==0,"%v",added) {return}
    if !host_offer(t,&w,root) {return}
    test_connect(&w,1,0)
    joined:=fmt.tprintf("%s/joined",w.folder)
    report,error:=test_join(t,&w,1,join_desc(&w,0,joined))
    if !testing.expectf(t,error=="","%s",error) {return}
    testing.expect(t,!os.exists(fmt.tprintf("%s/assets/poster.tga",joined)),"the source of a built package stays with the host")
    testing.expectf(t,report.packages.fetched==1 && report.packages.ingested==0 && len(report.packages.missing)==0 && len(report.packages.failures)==0,"%v",report.packages)
    digits:[64]u8
    key:=store.hex(imported.key,&digits)
    fast,fast_error:=store.ref_get(&w.peers[1].s,asset.REF_IMPORTS_FAST,key)
    _,final_error:=store.ref_get(&w.peers[1].s,asset.REF_IMPORTS,key)
    testing.expect(t,fast_error==.None && fast==imported.build && final_error==.Missing,"the joiner names the Fast build as Fast")
}

// The source of a package the host built, and every input its import read,
// stay with the host: a joiner takes the build. A source whose build the host
// does not have travels, so a joiner can import it.
@(test)
the_sources_of_built_packages_stay_with_the_host :: proc(t:^testing.T) {
    if shared_device.take_or_skip(t)==nil {return}
    w:Test_Net
    if !test_net(t,&w,"share-sources",2) {return}
    defer test_net_destroy(&w)
    root:=fmt.tprintf("%s/host",w.folder)
    file_put(root,"project.mirai",transmute([]u8)string("{}\n"))
    DEMO :: #directory+"/../../demo/assets/gallery/"
    for name in ([3]string{"vase.obj","vase.mtl","vase_color.png"}) {
        data,_:=os.read_entire_file(fmt.tprintf("%s%s",DEMO,name),context.temp_allocator)
        file_put(root,fmt.tprintf("assets/models/%s",name),data)
    }
    file_put(root,"assets/sounds/beep.wav",wav(4800,2))
    file_put(root,"assets/sounds/unbuilt.wav",wav(4800,3))
    options:=sources.Library_Options{store=&w.peers[0].s,root=root}
    manifests:[3]store.Hash
    for name,k in ([3]string{"models/vase.obj","sounds/beep.wav","sounds/unbuilt.wav"}) {
        imported,error:=sources.ingest(fmt.tprintf("%s/assets/%s",root,name),options,allocator=context.temp_allocator)
        if !testing.expectf(t,error.code==.None,"%s",error.message) {return}
        added:=sources.project_add(root,imported.manifest,"",nil,options,context.temp_allocator)
        if !testing.expectf(t,len(added.failures)==0 && len(added.missing)==0,"%v",added) {return}
        manifests[k]=imported.manifest
    }
    p,_:=asset.package_get(&w.peers[0].s,manifests[0],context.temp_allocator)
    testing.expectf(t,len(p.inputs)==2,"the model read its material and texture: %v",p.inputs)
    // The host no longer has a build of one: its source is what a joiner needs.
    unbuilt,_:=asset.package_get(&w.peers[0].s,manifests[2],context.temp_allocator)
    digits:[64]u8
    testing.expect_value(t,store.ref_remove(&w.peers[0].s,asset.REF_BUILDS,store.hex(asset.build_select(manifests[2],&unbuilt),&digits)),store.Error.None)
    if !host_offer(t,&w,root) {return}
    test_connect(&w,1,0)
    joined:=fmt.tprintf("%s/joined",w.folder)
    report,error:=test_join(t,&w,1,join_desc(&w,0,joined))
    if !testing.expectf(t,error=="","%s",error) {return}
    for name in ([3]string{"vase.obj","vase.mtl","vase_color.png"}) {
        testing.expectf(t,!os.exists(fmt.tprintf("%s/assets/models/%s",joined,name)),"%s stays with the host",name)
    }
    testing.expect(t,!os.exists(fmt.tprintf("%s/assets/sounds/beep.wav",joined)),"a built sound stays with the host")
    testing.expect(t,os.exists(fmt.tprintf("%s/assets/sounds/unbuilt.wav",joined)),"a source the host has no build of travels")
    testing.expectf(t,len(report.packages.failures)==0 && len(report.packages.missing)==0,"%v",report.packages)
    listed,listed_error:=asset.root_packages(joined,w.peers[1].s.root,context.temp_allocator)
    testing.expect_value(t,listed_error,asset.Error.None)
    testing.expectf(t,len(listed.problems)==0 && len(listed.listed)>0,"the joiner reads every package: %v",listed.problems)
}
