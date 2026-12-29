package sources

import "core:fmt"
import "core:log"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import cimage "mirai:cook/image"
import "mirai:cook/prefab"
import importer "mirai:cook/import"
import "mirai:project"
import "mirai:std/subprocess"
import "mirai:store"

@(test)
cli_whole_source_providers_receive_the_project_schema :: proc(t:^testing.T) {
    root,assets:=test_project(t,"cli-source-schema")
    if assets=="" {return}
    world:=prefab.import_world(t)
    if world==nil {return}
    Fixture :: struct {root:string,world:^core.World_Info,reader:Level_Importer,use_world:bool}
    fixture:=Fixture{root=project.path_absolute(root,context.temp_allocator),world=world,
        reader={version=1}}
    context.user_ptr=&fixture
    library :: proc(root:string,s:^store.Store,allocator:mem.Allocator) -> Library_Imports {
        fixture:=(^Fixture)(context.user_ptr)
        if !project.path_same(root,fixture.root) {return {problem="wrong project library"}}
        wholes:=make([]Whole_Source,1,allocator)
        wholes[0]={claims=level_claims,
            state=fixture,run=proc(state:rawptr,source,only:string,
                options:importer.Import_Options,allocator:mem.Allocator) ->
                (importer.Import_Report,importer.Error) {
            fixture:=(^Fixture)(state)
            if !fixture.use_world {return level_run(&fixture.reader,source,only,options,allocator)}
            if options.world!=fixture.world || options.world.schema==nil {
                return {},importer.error_make(.Write,"project schema missing")
            }
            types:asset.Types
            asset.types_init(&types,context.temp_allocator)
            defer asset.types_destroy(&types)
            types.defaults=&options.world.schema.schema
            for &table in options.world.tables {
                if table.name!="Collider" {continue}
                if _,ok:=asset.types_index_info(&types,table.info);ok {
                    return level_run(&fixture.reader,source,only,options,allocator)
                }
            }
            return {},importer.error_make(.Write,"plugin component missing from schema")
        }}
        return {wholes=wholes,world=fixture.world if fixture.use_world else nil}
    }
    TRIANGLE :: "v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n"
    _=write_text(assets,"triangle.obj",TRIANGLE)
    source:=write_text(assets,"level.txt","LEVEL triangle.obj")
    kept:=project.path(root,"store",allocator=context.temp_allocator)
    cases:=[][]string{
        {source}, // an import whose importer is given no project schema
        {source},
        {source,"--project",root,"--rebuild"},
    }
    for args,i in cases {
        fixture.use_world=i>0
        all:=make([dynamic]string,context.temp_allocator)
        append(&all,..args)
        append(&all,"--store",kept)
        output,errors:=strings.builder_make(context.temp_allocator),strings.builder_make(context.temp_allocator)
        code:=command(all[:],strings.to_writer(&output),strings.to_writer(&errors),library)
        if !testing.expectf(t,code==0,"%v: %s%s",args,strings.to_string(output),strings.to_string(errors)) {return}
        testing.expect_value(t,fixture.reader.runs,i+1)
    }
    os.make_directory_all(fmt.tprintf("%s/props",assets))
    _=write_text(assets,"props/first.obj","o First\n"+TRIANGLE)
    _=write_text(assets,"props/second.obj","o Second\n"+TRIANGLE)
    source=write_text(assets,"batch.pack","LEVEL props/first.obj\nprops/second.obj\nprops-other/broken.obj")
    Case :: struct {only,expected:string,mesh_count,code:int}
    for c in ([]Case{
        {"props/first.obj","First",1,0},
        {"props","Second",2,0},
        {"pr","no entry",0,1},
        {"Props","no entry",0,1},
        {"props-other","broken.obj",0,1},
        {"../props","relative path",0,2},
        {"/props","relative path",0,2},
        {"C:/props","relative path",0,2},
        {"props\\first.obj","relative path",0,2},
        {"props//first.obj","relative path",0,2},
        {"props/./first.obj","relative path",0,2},
        {"props/first.obj\x00","relative path",0,2},
        {"","relative path",0,2},
    }) {
        output,errors:=strings.builder_make(context.temp_allocator),strings.builder_make(context.temp_allocator)
        args:=[]string{source,"--only",c.only,"--store",kept}
        code:=command(args,strings.to_writer(&output),strings.to_writer(&errors),library)
        out,err:=strings.to_string(output),strings.to_string(errors)
        testing.expectf(t,code==c.code &&
                        (strings.contains(out,c.expected) || strings.contains(err,c.expected)),
                        "--only %q: %d, %s%s",c.only,code,out,err)
        testing.expect_value(t,strings.count(out," mesh "),c.mesh_count)
    }
    plain:=import_run(kept,fmt.tprintf("%s/triangle.obj",assets),"--only","props")
    testing.expect(t,plain.code==2 && strings.contains(plain.err,"import provider"),plain.err)
}

// End to end: imports the fixtures with the command of `mirai import`, as the
// import program of the engine runs it, and checks what it writes with
// `mirai asset verify` of the mirai tool built from this tree. It needs
// MIRAI_ROOT, which `mirai test` sets, and the Odin compiler it used.

@(private="file") EXE :: ".exe" when ODIN_OS==.Windows else ""

@(private="file")
Result :: struct {code:int,out,err:string}

// mirai import with args, with --store store_root when it has any: the
// store of a test is never the machine's.
@(private="file")
import_run :: proc(store_root:string,args:..string) -> Result {
    output,errors:=strings.builder_make(context.temp_allocator),strings.builder_make(context.temp_allocator)
    all:=make([dynamic]string,context.temp_allocator)
    append(&all,..args)
    if len(args)>0 {append(&all,"--store",store_root)}
    code:=command(all[:],strings.to_writer(&output),strings.to_writer(&errors),test_library)
    return {code,strings.to_string(output),strings.to_string(errors)}
}

@(test)
tiny_data_lookup_tables_keep_each_texel_on_import :: proc(t:^testing.T) {
    root,folder:=test_project(t,"data-lut")
    if root=="" {return}
    path:=fmt.tprintf("%s/lookup.png",folder)
    pixels:[16*4*4]u8
    for &value,i in pixels {value=u8((i*73+i/64*31)%256)}
    if !testing.expect_value(t,cimage.image_write(path,{pixels=pixels[:],width=16,height=4}),
                             cimage.Error.None) {return}
    result:=import_run(fmt.tprintf("%s/store",root),path,"--data")
    if !testing.expect(t,result.code==0,result.err) {return}
    output:=fmt.tprintf("%s/lookup.tex",folder)
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    file:asset.Asset
    if !testing.expect_value(t,asset.asset_load(&file,output),asset.Error.None) {return}
    defer asset.asset_close(&file)
    view,view_error:=asset.texture_view(&file,&types)
    if !testing.expect_value(t,view_error,asset.Error.None) {return}
    testing.expect_value(t,view.info.format,asset.Texture_Format.RGBA8)
    testing.expect(t,view.info.width==16 && view.info.height==4 && .Srgb not_in view.info.flags)
    testing.expect(t,slice.equal(asset.texture_mip(view,0),pixels[:]))
}

@(private="file")
run :: proc(t:^testing.T,exe:string,args:..string) -> Result {
    command:=make([dynamic]string,context.temp_allocator)
    append(&command,exe)
    append(&command,..args)
    state,stdout,stderr,error:=subprocess.exec({command=command[:]},context.temp_allocator)
    if error!=nil {
        testing.expectf(t,false,"could not run %s: %v",exe,error)
        return {code=-1}
    }
    return {state.exit_code,string(stdout),string(stderr)}
}

// The paths printed at the end of each line of a report.
@(private="file")
reported_paths :: proc(out:string) -> []string {
    paths:=make([dynamic]string,context.temp_allocator)
    for line in strings.split_lines(out,context.temp_allocator) {
        fields:=strings.fields(line,context.temp_allocator)
        if len(fields)>=4 && len(fields[0])==32 {append(&paths,strings.join(fields[3:]," ",context.temp_allocator))}
    }
    return paths[:]
}

// The lines of a report that name an asset: id, kind, bytes and path.
reported_assets :: proc(out:string) -> []string {
    lines:=make([dynamic]string,context.temp_allocator)
    for line in strings.split_lines(out,context.temp_allocator) {
        fields:=strings.fields(line,context.temp_allocator)
        if len(fields)>=4 && len(fields[0])==32 {append(&lines,line)}
    }
    return lines[:]
}

@(test)
cli_scale_overrides_source_units_and_rejects_invalid_values :: proc(t:^testing.T) {
    root,assets:=test_project(t,"cli-scale")
    if assets=="" {return}
    path:=copy_in(root,FIXTURES,"hierarchy.glb")
    context.user_ptr=prefab.import_world(t)
    if context.user_ptr==nil {return}
    kept:=fmt.tprintf("%s/store",root)
    for scale in ([]string{"0","-1","nan","1e400","1e39","1e-80","1cm",""}) {
        result:=import_run(kept,path,"--scale",scale)
        testing.expectf(t,result.code==2 && strings.contains(result.err,"finite positive"),
                        "--scale %q: %s",scale,result.err)
    }
    first:=import_run(kept,path,"--scale","1")
    scaled:=import_run(kept,path,"--scale","0.01")
    again:=import_run(kept,path,"--scale","0.01")
    for result in ([3]Result{first,scaled,again}) {
        if !testing.expectf(t,result.code==0,"%s",result.err) {return}
    }
    testing.expect(t,slice.equal(reported_paths(first.out),reported_paths(scaled.out)),
                   "the override keeps the asset paths")
    testing.expect(t,!strings.contains(scaled.out,"already up to date") &&
                   strings.contains(again.out,"already up to date"),again.out)
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    for output in reported_paths(scaled.out) {
        if !strings.has_suffix(output,".mesh") {continue}
        file:asset.Asset
        if !testing.expect_value(t,asset.asset_load(&file,output),.None) {return}
        defer asset.asset_close(&file)
        view,error:=asset.mesh_view(&file,&types)
        if !testing.expect_value(t,error,.None) {return}
        testing.expect(t,view.source!=nil &&
            view.source.settings_hash==importer.mesh_build_hash({scale=.01}))
    }
}

@(test)
mirai_import_writes_assets_that_mirai_asset_verifies :: proc(t:^testing.T) {
    root,has_root:=os.lookup_env("MIRAI_ROOT",context.temp_allocator)
    if !has_root {
        log.warn("MIRAI_ROOT is not set: the mirai import command was not run. Use `mirai test cook/import`.")
        return
    }
    compiler,has_compiler:=os.lookup_env("MIRAI_ODIN",context.temp_allocator)
    if !has_compiler || compiler=="" {compiler="odin"}
    root_folder,folder:=test_project(t,"cli")
    if folder=="" {return}
    context.user_ptr=prefab.import_world(t)
    exe:=fmt.tprintf("%s/bin/tests/mirai-import-cli%s",root,EXE)
    os.make_directory_all(fmt.tprintf("%s/bin/tests",root))
    {
        state,stdout,stderr,error:=subprocess.exec({command={compiler,"build",fmt.tprintf("%s/tools/mirai",root),fmt.tprintf("-collection:mirai=%s",root),fmt.tprintf("-collection:kai=%s",root),"-ignore-unknown-attributes","-o:minimal",fmt.tprintf("-out:%s",exe)}},context.temp_allocator)
        if !testing.expectf(t,error==nil && state.exit_code==0,"the tool does not build: %v\n%s%s",error,string(stdout),string(stderr)) {return}
    }

    kept:=fmt.tprintf("%s/store",root_folder)
    // A model with a texture in the assets of a project: its mesh, three materials, the texture of
    // the image of the leaves and its prefab, in the folder of the model beside the source.
    plant:=copy_in(root_folder,DEMO,"gallery/plant.gltf","gallery/leaves_color.png")
    first:=import_run(kept,plant,"--uncompressed")
    testing.expectf(t,first.code==0 && first.err=="","import fails: %d\n%s%s",first.code,first.out,first.err)
    paths:=reported_paths(first.out)
    testing.expect_value(t,len(paths),6)
    testing.expect(t,strings.contains(first.out,"6 assets\n") && !strings.contains(first.out,"warning"),first.out)
    for kind in ([]string{"mesh ","material ","texture ","prefab "}) {testing.expectf(t,strings.contains(first.out,kind),"the report names a %s",kind)}
    for path in paths {testing.expectf(t,strings.contains(path,"/assets/gallery/plant/"),"%s is in the folder of the model",path)}
    // The scene is checked against the game of a project, which this folder is not.
    verify:=make([dynamic]string,context.temp_allocator)
    append(&verify,"asset","verify")
    for path in paths {if !strings.has_suffix(path,".prefab") {append(&verify,path)}}
    checked:=run(t,exe,..verify[:])
    testing.expectf(t,checked.code==0,"asset verify fails: %s%s",checked.out,checked.err)

    // Importing again keeps every id, and the mesh and the texture are not built again.
    again:=import_run(kept,plant,"--uncompressed")
    testing.expect(t,again.code==0 && strings.contains(again.out,"6 assets, 2 were already up to date") && slice.equal(reported_paths(again.out),paths),again.out)
    rebuilt:=import_run(kept,plant,"--uncompressed","--rebuild")
    testing.expect(t,rebuilt.code==0 && slice.equal(reported_assets(rebuilt.out),reported_assets(first.out)),"--rebuild builds everything again, to the same bytes")

    // An image on its own, imported again with the use its name says: the same texture, kept.
    bricks:=copy_in(root_folder,DEMO,"surfaces/bricks/bricks_color.png")
    texture:=import_run(kept,bricks,"--srgb")
    testing.expectf(t,texture.code==0 && strings.contains(texture.out,"texture") && strings.has_suffix(reported_paths(texture.out)[0],"/assets/surfaces/bricks/bricks_color.tex"),"%d: %s%s",texture.code,texture.out,texture.err)
    current:=import_run(kept,bricks)
    testing.expectf(t,current.code==0 && strings.contains(current.out,"1 assets, 1 were already up to date"),"a current texture is kept: %s%s",current.out,current.err)

    // The options are the settings of each import: the same files, made as they say.
    copy:=copy_in(root_folder,DEMO,"gallery/vase.obj","gallery/vase.mtl","gallery/vase_color.png")
    turned:=import_run(kept,copy,"--front","x","--rebuild")
    testing.expectf(t,turned.code==0 && strings.contains(turned.out," triangles") && !strings.contains(turned.out,"hull"),"%d: %s%s",turned.code,turned.out,turned.err)
    ids :: proc(out:string) -> []string {
        found:=make([dynamic]string,context.temp_allocator)
        for line in reported_assets(out) {append(&found,line[:32])}
        return found[:]
    }
    repeated:=import_run(kept,copy,"--rebuild")
    testing.expect(t,repeated.code==0 && slice.equal(reported_paths(repeated.out),reported_paths(turned.out)),"importing again without options writes the same files")
    bare:=import_run(kept,copy,"--front","negative_z","--lods","none")
    testing.expect(t,bare.code==0 && slice.equal(ids(bare.out),ids(turned.out)) && strings.contains(bare.out,"  3232 triangles"),bare.out)

    // A source outside any project imports into the one named, under the folder given.
    outside:=fmt.tprintf("%s/outside",root_folder)
    os.make_directory_all(outside)
    data,_:=os.read_entire_file(DEMO+"surfaces/bricks/bricks_color.png",context.temp_allocator)
    loose:=fmt.tprintf("%s/loose.png",outside)
    _=os.write_entire_file(loose,data)
    alone:=import_run(kept,loose)
    testing.expectf(t,alone.code==2 && strings.contains(alone.err,"--project"),"%d: %s%s",alone.code,alone.out,alone.err)
    named:=import_run(kept,loose,"--project",root_folder,"--folder","loose")
    testing.expectf(t,named.code==0 && os.exists(fmt.tprintf("%s/loose/loose.tex",folder)),"%d: %s%s",named.code,named.out,named.err)
    escaping:=import_run(kept,loose,"--project",root_folder,"--folder","../loose")
    testing.expectf(t,escaping.code==1 && strings.contains(escaping.err,"never leaves them"),"%d: %s%s",escaping.code,escaping.out,escaping.err)

    // Several files in one command: each has its report, the options are of all, and one that
    // fails is said and does not stop the others.
    second:=fmt.tprintf("%s/second.png",folder)
    _=os.write_entire_file(second,data)
    many:=import_run(kept,bricks,fmt.tprintf("%s/missing.png",folder),second,"--rebuild")
    testing.expectf(t,many.code==1 && len(reported_assets(many.out))==2 && strings.contains(many.out,"2 of 3 files imported"),"%d: %s%s",many.code,many.out,many.err)
    testing.expect(t,strings.contains(many.err,"missing.png") && !strings.contains(many.err,"second.png") && !strings.contains(many.err,"bricks_color.png"),many.err)
    // An option that is not of every file refuses the one it is not of, by its name.
    mixed:=import_run(kept,bricks,copy,"--srgb")
    testing.expect(t,mixed.code==2 && strings.contains(mixed.err,"vase.obj") && strings.contains(mixed.out,"1 of 2 files imported"),mixed.err)

    // Misuse and failures.
    testing.expect_value(t,import_run(kept,copy,"--lods","some").code,2)
    testing.expect_value(t,import_run(kept,copy,"--front","up").code,2)
    testing.expect_value(t,import_run(kept,bricks,"--front","x").code,2)
    testing.expect_value(t,import_run(kept).code,2)
    testing.expect_value(t,import_run(kept,copy,"--srgb").code,2)
    testing.expect_value(t,import_run(kept,copy,"--alpha-coverage","0.5").code,2)
    testing.expect_value(t,import_run(kept,bricks,"--alpha-coverage","1.5").code,2)
    testing.expect_value(t,import_run(kept,bricks,"--rdo-lambda","101").code,2)
    testing.expect_value(t,import_run(kept,bricks,"--rdo-lambda","-1").code,2)
    testing.expect_value(t,import_run(kept,copy,"--nope").code,2)
    testing.expect_value(t,import_run(kept,copy,"--out",folder).code,2)
    testing.expect_value(t,import_run(kept,loose,"--folder","loose").code,2)
    missing:=import_run(kept,fmt.tprintf("%s/missing.obj",folder))
    testing.expect(t,missing.code==1 && strings.contains(missing.err,"mirai import:") && strings.contains(missing.err,"missing.obj"),missing.err)
    write_text(folder,"broken.obj","v 0 0 0\nf 1 2 3\n")
    broken:=import_run(kept,fmt.tprintf("%s/broken.obj",folder))
    testing.expect(t,broken.code==1 && strings.contains(broken.err,"outside"),broken.err)
}

// Images of one name in two folders, imported in one command: each is a
// texture of its own in its folder, though their bytes are the same. Imported
// again they are current.
@(test)
mirai_import_of_images_of_one_name_in_two_folders_writes_both :: proc(t:^testing.T) {
    root_folder,folder:=test_project(t,"cli-same-name")
    if folder=="" {return}
    context.user_ptr=prefab.import_world(t)
    kept:=fmt.tprintf("%s/store",root_folder)
    data,_:=os.read_entire_file(DEMO+"surfaces/bricks/bricks_color.png",context.temp_allocator)
    sparks:[2]string
    for &spark,at in sparks {
        os.make_directory_all(fmt.tprintf("%s/fx_%c",folder,'a'+at))
        spark=fmt.tprintf("%s/fx_%c/spark.png",folder,'a'+at)
        testing.expect(t,os.write_entire_file(spark,data)==nil)
    }
    first:=import_run(kept,sparks[0],sparks[1])
    if !testing.expectf(t,first.code==0,"%d: %s%s",first.code,first.out,first.err) {return}
    textures:=make([dynamic]string,context.temp_allocator)
    for line in reported_assets(first.out) {
        if strings.contains(line," texture ") {append(&textures,line[:32])}
    }
    testing.expectf(t,len(textures)==2 && textures[0]!=textures[1],"a texture each: %s",first.out)
    types:asset.Types
    asset.types_init(&types,context.temp_allocator)
    for name in ([]string{"fx_a","fx_b"}) {
        a:asset.Asset
        if !testing.expectf(t,asset.asset_load(&a,fmt.tprintf("%s/%s/spark.tex",folder,name),context.temp_allocator)==.None,"%s/spark.tex opens",name) {continue}
        _,view_error:=asset.texture_view(&a,&types)
        testing.expect_value(t,view_error,asset.Error.None)
        asset.asset_close(&a)
    }
    manifest:=fmt.tprintf("%s/images.json",root_folder)
    batch:=fmt.tprintf(`[{{"path":%q}},{{"path":%q}}]`,sparks[0],sparks[1])
    if !testing.expect(t,os.write_entire_file(manifest,transmute([]u8)batch)==nil) {return}
    again:=import_run(kept,"--manifest",manifest)
    testing.expectf(t,again.code==0 && strings.count(again.out,"1 assets, 1 were already up to date")==2,"%d: %s%s",again.code,again.out,again.err)
}

@(test)
manifest_options_are_local_to_each_source :: proc(t:^testing.T) {
    data:=`[{"path":"a.png","folder":"maps","linear":true},{"path":"b.obj","scale":0.25,"front":"x","blend":"keep","lods":"none"}]`
    entries,problem:=manifest_entries(transmute([]u8)data,{})
    if !testing.expectf(t,len(entries)==2,"%s",problem) {return}
    testing.expect(t,entries[0].given.image==.Data && entries[0].folder=="maps")
    testing.expect(t,entries[1].folder==nil && .Image not_in entries[1].changed)
    testing.expect(t,entries[1].given.blend==.Keep && entries[1].given.lods==.None)
    for bad in ([]string{`[]`,`{}`,`[{}]`,`[{"path":"x","unknown":false}]`,
        `[{"path":"x","normal":"true"}]`,`[{"path":"x","linear":true,"srgb":true}]`,
        `[{"path":"x","front":"sideways"}]`,`[{"path":"x","scale":-1}]`}) {
        _,why:=manifest_entries(transmute([]u8)bad,{})
        testing.expect(t,why!="",bad)
    }
}
