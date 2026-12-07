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
