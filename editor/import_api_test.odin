package editor

import "base:intrinsics"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:thread"
import "mirai:asset"
import img "mirai:cook/image"
import importer "mirai:cook/import"
import "mirai:core"
import "mirai:editor/api"
import "mirai:host"
import "mirai:project"
import "mirai:std/base"
import "mirai:store"

// asset.import takes by name what an image holds and where a model stands
// facing, and by its id the skeleton the clips of a model go on, and says
// what it takes when given another.
@(test)
asset_import_takes_the_settings_of_a_source_and_says_what_each_takes :: proc(t:^testing.T) {
    Setting :: enum {Image,Skeleton,Front}
    Case :: struct {setting:Setting,path,wrong,says,known:string}
    cases:=[?]Case{
        {.Image,"T_Katana_MR.png","metallic","data","Data"},
        {.Skeleton,"walk.glb","crusader",".skeleton","0123456789abcdef0123456789abcdef"},
        {.Front,"walk.glb","up","negative_x","Negative_X"},
    }
    imports:Importer
    assets:=host.Assets{indexed=true}
    s:=Session{app=&host.App{assets=&assets},importer=&imports}
    run :: proc(s:^Session,c:Case,value:string) -> api.Call {
        params:Import_Params
        base.text_set(params.path[:],c.path)
        switch c.setting {
        case .Image:    base.text_set(params.image[:],value)
        case .Skeleton: base.text_set(params.skeleton[:],value)
        case .Front:    base.text_set(params.front[:],value)
        }
        method:=api.Method{params_id=Import_Params}
        call:=api.Call{method=&method,params=&params,allocator=context.temp_allocator}
        api_asset_import(s,&call)
        call.method,call.params=nil,nil
        return call
    }
    for c in cases {
        wrong:=run(&s,c,c.wrong)
        testing.expectf(t,wrong.failed && wrong.error.code==api.INVALID_PARAMS && strings.contains(wrong.error.message,c.says),"%v: %s",c.setting,wrong.error.message)
        // A value it knows passes on to the import, which here has no asset folder to write into.
        known:=run(&s,c,c.known)
        testing.expectf(t,known.failed && known.error.code==api.SERVER_ERROR && strings.contains(known.error.message,"asset folder"),"%v: %s",c.setting,known.error.message)
    }
}

@(test)
asset_import_reads_a_relative_source_from_the_project :: proc(t:^testing.T) {
    ROOT :: "C:/game" when ODIN_OS==.Windows else "/game"
    SOURCE :: "C:/elsewhere/walk.glb" when ODIN_OS==.Windows else "/elsewhere/walk.glb"
    s:=Session{project_root=ROOT}
    testing.expect_value(t,asset_import_source(&s,"assets/hero/walk.glb"),ROOT+"/assets/hero/walk.glb")
    testing.expect_value(t,asset_import_source(&s,SOURCE),SOURCE)
}

// A project of the editor over a store of its own, as a session has them.
@(private)
Import_Test :: struct {
    using files:Files_Test,
    assets:host.Assets,
    app:host.App,
    importer:Importer,
}

@(private)
import_test_open :: proc(t:^testing.T,l:^Import_Test,name,store_folder:string) -> bool {
    files_test_open(t,&l.files,name) or_return
    if !testing.expect(t,host.assets_init(&l.assets,{root=project.path(l.root,"assets",allocator=context.temp_allocator),capacity=16})) {return false}
    l.app=host.App{assets=&l.assets}
    l.s.app,l.s.importer=&l.app,&l.importer
    opened,error:=store.open(store_folder)
    l.s.store=opened
    return testing.expect_value(t,error,store.Error.None)
}

@(private)
import_test_close :: proc(l:^Import_Test) {
    import_end(&l.s)
    store.close(&l.s.store)
    host.assets_destroy(&l.assets)
    files_test_close(&l.files)
}

// Waits for the import that runs and takes what it wrote, as the frames do.
@(private)
import_test_end :: proc(t:^testing.T,l:^Import_Test,loc:=#caller_location) -> bool {
    job:=l.s.importer.running
    if !testing.expect(t,job!=nil,"an import runs",loc=loc) {return false}
    for !intrinsics.atomic_load(&job.done) {thread.yield()}
    import_poll(&l.s)
    status:=&l.s.importer.status
    return testing.expectf(t,status.ok,"%s",base.text_get(status.message[:]),loc=loc)
}

// A PNG outside the project, as a download is.
@(private)
import_test_source :: proc(t:^testing.T,folder:string) -> string {
    pixels:=make([]u8,8*8*4,context.temp_allocator)
    for &p,at in pixels {p=u8(at*7)}
    path:=fmt.tprintf("%s/downloads/sign.png",folder)
    os.make_directory_all(filepath.dir(path))
    testing.expect_value(t,img.image_write(path,{pixels=pixels,width=8,height=8}),img.Error.None)
    return path
}

@(test)
asset_import_uses_the_whole_sources_documents_folder_and_reports_its_root_scene :: proc(t:^testing.T) {
    top:=base.test_folder(t,"editor-map")
    l:=new(Import_Test,context.temp_allocator)
    if top=="" || !import_test_open(t,l,"editor-map-game",fmt.tprintf("%s/store",top)) {return}
    defer import_test_close(l)
    Provider :: struct {provider:Import_Source_Provider}
    claims :: proc(path:string,head:[]u8) -> bool {return string(head)=="a cave map"}
    run :: proc(state:rawptr,source,only:string,options:importer.Import_Options,allocator:mem.Allocator) -> (
        report:importer.Import_Report,error:importer.Error,
    ) {
        if only!="" {return {},importer.error_make(.Unsupported,"the cave has no selectable entries")}
        outputs:importer.Outputs
        bytes,_:=os.read_entire_file(source,context.temp_allocator)
        error=importer.outputs_begin(&outputs,source,"Cave",u64(len(bytes)),base.hash64(bytes),
            importer.import_version(1),options,allocator)
        if error.code!=.None {return}
        cave,cave_path:=importer.output_root(&outputs,asset.KIND_SCENE,"Cave",".scene")
        lamp,lamp_path:=importer.output_part(&outputs,asset.KIND_SCENE,"Lamp",0,".scene")
        defer if error.code!=.None && outputs.source!="" {importer.outputs_end(&outputs,true)}
        types:asset.Types
        asset.types_init(&types,context.temp_allocator)
        for item in ([2]struct{id:base.Asset_Id,name,path:string}{
            {lamp,"Lamp",lamp_path},{cave,"Cave",cave_path},
        }) {
            doc:asset.Scene
            if asset.scene_init(&doc,&types,item.id,context.temp_allocator)!=.None ||
               asset.scene_save(&doc,item.path)!=.None {
                return {},importer.error_make(.Write,"could not write %s",item.name)
            }
            if error=importer.output_written(&outputs,item.id,item.name);error.code!=.None {return}
        }
        report,error=importer.outputs_end(&outputs,false,allocator)
        return
    }
    storage:=core.Storage_Info{place=.Editor,info=type_info_of(Provider),default=proc(dst:rawptr) {
        (^Provider)(dst).provider={source={name="Test map",version=1,claims=claims,run=run}}
    }}
    info:=core.World_Info{storages={storage}}
    l.s.info=&info
    Case :: struct {source,folder,scene:string}
    for c in ([]Case{
        {"assets/maps/inside/Cave.map","","maps/inside/Cave/Cave.scene"},
        {"assets/maps/relative/Cave.map","maps/selected","maps/selected/Cave/Cave.scene"},
        {"assets/maps/root/Cave.map","/","Cave/Cave.scene"},
    }) {
        source:=project.path(l.root,c.source,allocator=context.temp_allocator)
        if !testing.expect_value(t,os.make_directory_all(filepath.dir(source)),nil) ||
           !testing.expect_value(t,os.write_entire_file(source,"a cave map"),nil) {return}
        params:Import_Params
        base.text_set(params.path[:],c.source)
        base.text_set(params.folder[:],c.folder)
        method:=api.Method{params_id=Import_Params,result_id=Import_Status_Result}
        result:Import_Status_Result
        call:=api.Call{method=&method,params=&params,result=&result,allocator=context.temp_allocator}
        api_asset_import(&l.s,&call)
        if !testing.expectf(t,!call.failed,"%s",call.error.message) || !import_test_end(t,l) {return}
        api_asset_import_status(&l.s,&call)
        testing.expect_value(t,result.scene,c.scene)
        testing.expect(t,os.is_file(project.path(l.root,"assets",c.scene,allocator=context.temp_allocator)))
    }
}
