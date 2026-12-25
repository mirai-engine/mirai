package host

import "core:fmt"
import "core:os"
import "core:testing"
import "mirai:asset"
import "mirai:platform"
import "mirai:std/base"

// What a content tool or an import writes while the assets are open, in a folder that did not
// exist, is found by the next look at the folder (each call of an editor's API, a frame of its
// window): the registry lists it, and what named it before it existed (a scene, a material) loads
// it, its error gone, without opening the assets again.
@(test)
a_file_written_while_the_assets_are_open_is_found_and_loaded_at_the_next_look :: proc(t:^testing.T) {
    root:=base.test_folder(t,"host-watch-new")
    if root=="" {return}
    p,error:=platform.create({headless=true,fixed_dt=1.0/60,pacing=platform.Frame_Pacing{}})
    if !testing.expect_value(t,error,platform.Error.None) {return}
    defer platform.destroy(p)
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    a:Assets
    if !testing.expect(t,assets_init(&a,{root=root,capacity=8})) {return}
    defer assets_destroy(&a)
    app:App
    app.platform,app.assets,app.allocator=p,&a,context.allocator
    watch,watched:=platform.watch_create(p,{path=root,recursive=true})
    if !testing.expect_value(t,watched,platform.Watch_Error.None) {return}
    defer platform.watch_destroy(p,watch)
    app.assets_watch.watch=watch
    defer delete(app.assets_watch.written)
    app_assets_watch_now(&app)

    stone:=base.Asset_Id{12,34}
    row:=assets_material_row(&a,stone)
    assets_commit(&a)
    testing.expect(t,len(a.errors)==1 && a.errors[0].id==stone && a.errors[0].problem==.Missing,"named before it exists, it is missing")

    info:=asset.MATERIAL_DEFAULTS
    info.roughness=0.25
    os.make_directory_all(fmt.tprintf("%s/made/now",root))
    testing.expect_value(t,asset.material_save(fmt.tprintf("%s/made/now/stone.mat",root),&types,{id=stone,info=info}),asset.Error.None)
    app_assets_watch_now(&app)
    file,listed:=asset.registry_find(&a.registry,stone)
    testing.expect(t,listed && file.path=="made/now/stone.mat","the registry lists the new file")
    testing.expect_value(t,len(a.errors),0)
    testing.expect(t,row!=0 && assets_material_row(&a,stone)==row && assets_material_values(&a,row).roughness==0.25,"what named it shows it in its row")
}

@(test)
a_project_watch_supplies_both_project_and_asset_changes :: proc(t:^testing.T) {
    root:=base.test_folder(t,"host-watch-shared")
    if root=="" {return}
    folder:=fmt.tprintf("%s/assets",root)
    if !testing.expect(t,os.make_directory_all(folder)==nil) {return}
    p,error:=platform.create({headless=true,fixed_dt=1.0/60,pacing=platform.Frame_Pacing{}})
    if !testing.expect_value(t,error,platform.Error.None) {return}
    defer platform.destroy(p)
    a:Assets
    if !testing.expect(t,assets_init(&a,{root=folder,capacity=8})) {return}
    defer assets_destroy(&a)
    app:=App{platform=p,assets=&a,allocator=context.allocator}
    app.assets_watch.watch,_=platform.watch_create(p,{path=folder,recursive=true})
    defer platform.watch_destroy(p,app.assets_watch.watch)
    seen:[2]bool
    record :: proc(user:rawptr,events:[]platform.Watch_Event,overflow:bool) {
        seen:=(^[2]bool)(user)
        for event in events {
            if event.path=="game.odin" {seen[0]=true}
            if event.path=="assets/test.mat" {seen[1]=true}
        }
    }
    if !testing.expect(t,app_watch_project(&app,root,&seen,record)) {return}
    testing.expect(t,os.write_entire_file(fmt.tprintf("%s/game.odin",root),"package game")==nil)
    testing.expect_value(t,asset.material_save(fmt.tprintf("%s/test.mat",folder),&a.types,{id={7,8},info=asset.MATERIAL_DEFAULTS}),asset.Error.None)
    app_assets_watch_now(&app)
    testing.expect(t,seen==[2]bool{true,true})
    file,listed:=asset.registry_find(&a.registry,{7,8})
    testing.expect(t,listed && file.path=="test.mat" && len(a.registry.files)==1)
    testing.expect(t,os.remove(fmt.tprintf("%s/test.mat",folder))==nil)
    app_watch_project_poll(&app,max(int))
    _,listed=asset.registry_find(&a.registry,{7,8})
    testing.expect(t,!listed)
}

// A folder of more files than the watch has room for at first, and a burst of them later, are told
// file by file: the registry is never scanned whole for them, and rests when nothing changes.
@(test)
a_large_asset_folder_is_watched_without_scanning_it_again :: proc(t:^testing.T) {
    root:=base.test_folder(t,"host-watch-large")
    if root=="" {return}
    write :: proc(t:^testing.T,root:string,from,to:int) {
        for i in from..<to {
            folder:=fmt.tprintf("%s/pack%d",root,i/100)
            if i%100==0 {os.make_directory_all(folder)}
            if !testing.expect(t,os.write_entire_file(fmt.tprintf("%s/%d.txt",folder,i),"")==nil) {return}
        }
    }
    write(t,root,0,5000)
    p,error:=platform.create({headless=true,fixed_dt=1.0/60,pacing=platform.Frame_Pacing{}})
    if !testing.expect_value(t,error,platform.Error.None) {return}
    defer platform.destroy(p)
    app:=App{platform=p,allocator=context.allocator}
    failed,why:=app_assets_create(&app,{assets_root=root})
    if !testing.expectf(t,failed==.None,"%s",why) {return}
    defer app_assets_destroy(&app)
    revision:=app.assets.registry.revision
    for _ in 0..<3 {app_assets_watch_now(&app)}
    testing.expect_value(t,app.assets.registry.revision,revision)
    listed:=len(app.assets.registry.files)
    write(t,root,5000,5600)
    app_assets_watch_now(&app)
    testing.expect_value(t,len(app.assets.registry.files),listed+600)
    testing.expect_value(t,app.assets_watch.missed,u64(0))
    revision=app.assets.registry.revision
    app_assets_watch_now(&app)
    testing.expect_value(t,app.assets.registry.revision,revision)
}

// A folder with more files than its watch remembers is scanned whole once a
// pass, not at every part of the walk that sees one more of them; the watch
// the application makes has room for what the registry lists.
@(test)
a_folder_larger_than_its_watch_is_scanned_once_a_pass :: proc(t:^testing.T) {
    FILES :: 300
    root:=base.test_folder(t,"host-watch-overflow")
    if root=="" {return}
    for i in 0..<FILES {testing.expect(t,os.write_entire_file(fmt.tprintf("%s/%d.txt",root,i),"x")==nil)}
    p,error:=platform.create({headless=true,fixed_dt=1.0/60,pacing=platform.Frame_Pacing{}})
    if !testing.expect_value(t,error,platform.Error.None) {return}
    defer platform.destroy(p)
    a:Assets
    if !testing.expect(t,assets_init(&a,{root=root,capacity=8})) {return}
    defer assets_destroy(&a)
    testing.expect_value(t,len(a.registry.files),FILES)
    testing.expect(t,assets_watch_capacity(&a)>=2*FILES)
    for capacity in ([2]int{FILES/4,2*FILES}) {
        app:=App{platform=p,assets=&a,allocator=context.allocator}
        app.assets_watch.watch,_=platform.watch_create(p,{path=root,file_capacity=capacity})
        defer platform.watch_destroy(p,app.assets_watch.watch)
        scans:=a.registry.revision
        slices:=0
        for ;slices<200 && platform.watch_stats(p,app.assets_watch.watch).passes<2;slices+=1 {app_assets_watch(&app,1)}
        testing.expectf(t,slices>8,"a pass of %d files took %d slices",FILES,slices)
        testing.expect_value(t,a.registry.revision-scans,2 if capacity<FILES else 0)
    }
}
