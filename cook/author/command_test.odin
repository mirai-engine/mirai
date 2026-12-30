package author

import "mirai:ui"
import "mirai:host/uitree"

import "core:fmt"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:cook/build"
import "mirai:cook/workspace"
import "mirai:core"
import erender "mirai:engine/render"
import escene "mirai:engine/scene"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"

// The commands mirai ui and mirai scene on a copy of the game template, as
// the author program of the engine runs them. They need MIRAI_ROOT, which
// `mirai test` sets, to find the plugins of the template.

@(private="file")
Run_Result :: struct {code:int,out,err:string}

@(private="file")
author_run :: proc(args:..string) -> Run_Result {
    output,errors:=strings.builder_make(context.temp_allocator),strings.builder_make(context.temp_allocator)
    code:=command(args,strings.to_writer(&output),strings.to_writer(&errors),build.world_schema_generate)
    return {code,strings.to_string(output),strings.to_string(errors)}
}

// A copy of the game template in a folder of its own, and the engine it is of.
@(private="file")
template_copy :: proc(t:^testing.T,name:string) -> (root,engine:string,ok:bool) {
    found:bool
    if engine,found=os.lookup_env("MIRAI_ROOT",context.temp_allocator);!found {
        log.warn("MIRAI_ROOT is not set: the commands of mirai ui and mirai scene were not run. Use `mirai test cook/author`.")
        return
    }
    root=base.test_folder(t,fmt.tprintf("author-%s",name))
    if root=="" {return}
    if !testing.expect(t,base.copy_directory_all(root,project.path(engine,"templates/game",allocator=context.temp_allocator))==nil,"the template is copied") {return}
    return root,engine,true
}

@(private) Game_Status :: struct {health:f32,hits:i32,message:[32]u8 `mirai:"text"`}
@(private) Game_Door :: struct {exit,exit_section:core.Entity}
@(private) Hud_Readings :: struct {energy,capacity,rounds:f32,armed:bool}
@(private) Shell :: struct {page:enum u8 {Menu,Pause,Playing}}
@(private) Game_Mark :: struct {
    seen:i32 `mirai:"transient,hidden"`,
    quality:erender.Graphics_Quality `mirai:"transient"`,
}

// The world of the game of the tests: where a recipe is run.
@(private)
@(test_world)
Game_World :: struct {
    using world:Test_World,
    shell:Shell,
    hud:Hud_Readings `mirai:"game"`,
    transforms:core.Table(core.Transform),
    hidden:core.Table(erender.Hidden),
    disabled:core.Table(core.Disabled),
    meshes:core.Table(erender.Mesh_Renderer),
    tints:core.Table(erender.Material_Values),
    point_lights:core.Table(erender.Point_Light),
    statuses:core.Table(Game_Status) `mirai:"game,name=Status"`,
    marks:core.Table(Game_Mark) `mirai:"game,name=Mark"`,
    doors:core.Table(Game_Door) `mirai:"game,name=Door"`,
    references:core.Table(escene.Scene_Reference),
    unresolved:escene.Unresolved_References,
    names:core.Table(core.Name),
    ids:core.Table(core.Id),
    parents:core.Table(core.Parent),
    hierarchy:core.Hierarchy,
}

@(private="file",deferred_in_out=template_close)
template_open :: proc(t:^testing.T,p:^Project,name:string,info:^core.World_Info=nil) -> bool {
    root,engine,copied:=template_copy(t,name)
    if !copied {return false}
    if problem:=project_open(p,root,engine,false);!testing.expect(t,problem=="",problem) {return false}
    if info!=nil {
        ok:bool
        info^,ok=test_info(t,Game_World)
        if !ok {project_close(p);return false}
        p.info=info
    }
    return true
}

@(private="file")
template_close :: proc(t:^testing.T,p:^Project,name:string,info:^core.World_Info,opened:bool) {
    if !opened {return}
    project_close(p)
    if info!=nil {test_info_destroy(info)}
}

@(private="file")
file_bytes :: proc(p:^Project,path:string) -> []u8 {
    bytes,_:=os.read_entire_file(project.path(p.assets_root,path,allocator=context.temp_allocator),context.temp_allocator)
    return bytes
}

@(test)
the_document_of_each_interface_of_the_template_writes_it_back_as_it_is :: proc(t:^testing.T) {
    p:Project
    opened:=template_open(t,&p,"ui")
    if !opened {return}
    paths:=make([dynamic]string,context.temp_allocator)
    for &file in p.registry.files {
        if file.kind==asset.KIND_UI && !strings.has_prefix(file.path,"plugins/") {append(&paths,strings.clone(file.path,context.temp_allocator))}
    }
    if !testing.expect(t,len(paths)>0,"the template has interfaces") {return}
    for path in paths {
        out:serial.Writer
        serial.writer_init(&out,0,context.temp_allocator)
        if problem:=ui_read(&p,path,&out);!testing.expectf(t,problem=="","%s: %s",path,problem) {continue}
        document:=serial.json_pretty(string(serial.writer_bytes(&out)),context.temp_allocator)
        written,problem:=ui_write(&p,path,document)
        if !testing.expectf(t,problem=="","%s: %s",path,problem) {continue}
        testing.expectf(t,written.made==0 && written.removed==0,"%s: its own document makes or removes nodes",path)
        testing.expectf(t,written.same,"%s: its own document changes the bytes of its file",path)
        again,_:=ui_write(&p,path,document)
        testing.expectf(t,again.same,"%s: written twice, the second changes nothing",path)
        serial.writer_init(&out,0,context.temp_allocator)
        testing.expect_value(t,ui_read(&p,path,&out),"")
        testing.expectf(t,serial.json_pretty(string(serial.writer_bytes(&out)),context.temp_allocator)==document,"%s: read again, its document is another",path)
    }
}

@(test)
selector_paths_offer_transient_enum_choices_and_omit_hidden_fields :: proc(t:^testing.T) {
    p:Project
    info:core.World_Info
    opened:=template_open(t,&p,"enum-paths",&info)
    if !opened {return}
    id,why:=asset.registry_resolve(&p.registry,"menu/shell.ui",".ui")
    if !testing.expect(t,why=="",why) {return}
    result,problem:=ui_paths(p.assets,&info,id,"settings_quality_row","Value","Mark")
    if !testing.expect(t,problem=="",problem) || !testing.expect_value(t,len(result.entries),1) {return}
    entry:=result.entries[0]
    testing.expect_value(t,entry.path,"Mark.quality")
    testing.expect_value(t,entry.type,"Graphics_Quality")
    testing.expect(t,entry.fits && slice.equal(entry.choices,[]string{"Low","Medium","High","Ultra","Custom"}))
}

@(test)
a_path_the_game_lacks_is_refused_with_no_editor_as_ui_write_refuses_it :: proc(t:^testing.T) {
    p:Project
    info:core.World_Info
    opened:=template_open(t,&p,"paths",&info)
    if !opened {return}
    out:serial.Writer
    serial.writer_init(&out,0,context.temp_allocator)
    if problem:=ui_read(&p,"hud/hud.ui",&out);!testing.expect(t,problem=="",problem) {return}
    document:=string(serial.writer_bytes(&out))
    if !testing.expect(t,strings.contains(document,`"{Status.message}"`),"the hud binds the message of Status") {return}
    // The same document names a field the game has: written. One it lacks: refused, as ui.write says it.
    _,fine:=ui_write(&p,"hud/hud.ui",document)
    testing.expect(t,fine=="",fine)
    before:=slice.clone(file_bytes(&p,"hud/hud.ui"),context.temp_allocator)
    wrong,_:=strings.replace_all(document,`"{Status.message}"`,`"{Status.mesage}"`,context.temp_allocator)
    _,problem:=ui_write(&p,"hud/hud.ui",wrong)
    testing.expect(t,strings.contains(problem,"{Status.mesage}: Game_Status has no field 'mesage'; it has health, hits, message"),problem)
    testing.expect(t,strings.contains(problem,"Nothing changed. Use ui.paths"),problem)
    testing.expect(t,slice.equal(file_bytes(&p,"hud/hud.ui"),before),"a refused document leaves the file as it was")
}

@(test)
ui_summary_keeps_logic_and_refuses_replacement :: proc(t:^testing.T) {
    root,engine,copied:=template_copy(t,"ui-summary")
    if !copied {return}
    source :: `{"version":1,"id":"00000000000000010000000000000042",
        "use":["menu/select_row.ui"],"params":{"caption":"start.text"},"state":{"page":"Home"},
        "tokens":{"ink":"#FFFFFF"},"styles":{"primary":{"fill":"ink"}},
        "animations":{"flash":{"opacity":[0,1]}},
        "nodes":[{"kind":"Box","name":"panel","width":"grow","gap":5,"slot":true,
          "children":[{"kind":"Button","name":"start","style":"primary","text":"Go  now",
            "height":32,"set":{"$page":"Next"},"action":"start","hold":0.5,
            "flags":["Focus_First"],"events":{"clicked":"flash"},"bind_disabled":"Game.busy"},
            {"kind":"select_row","label":"Quality","options":"Low|High","bind":"Game.quality",
             "width":200,"look":{"radius":8}}]},
          {"kind":"Draw","draw":"map","float":{"to":"Safe"}}]}`
    file:=project.path(root,"assets/summary.ui",allocator=context.temp_allocator)
    if !testing.expect_value(t,os.write_entire_file(file,source),nil) {return}
    prefix :: `{"filtered":true,"use":["menu/select_row.ui"],"params":{"caption":"start.text"},"state":{"page":"Home"},"nodes":[`
    button :: `{"kind":"Button","name":"start","style":"primary","text":"Go  now","set":{"$page":"Next"},"action":"start","hold":0.5,"flags":["Focus_First"],"events":{"clicked":"flash"},"bind_disabled":"Game.busy"}`
    panel :: `{"kind":"Box","name":"panel","slot":true,"children":[`+button+
        `,{"kind":"select_row","label":"Quality","options":"Low|High","bind":"Game.quality"}]}`
    for c in ([]struct{args:[]string,nodes:string}{
        {{"--summary"},panel+`,{"kind":"Draw","draw":"map"}`},
        {{"--summary","--node","panel"},panel},
        {{"--node","#1","--summary"},button},
    }) {
        args:=make([dynamic]string,context.temp_allocator)
        append(&args,"--project",root,"--engine",engine,"ui","read","summary.ui")
        append(&args,..c.args)
        read:=author_run(..args[:])
        if !testing.expectf(t,read.code==0,"%s",read.err) {return}
        testing.expect_value(t,read.out,strings.concatenate({prefix,c.nodes,"]}\n"},context.temp_allocator))
        refused:=author_run("--project",root,"--engine",engine,"ui","write","summary.ui",read.out)
        testing.expect(t,refused.code==1 && strings.contains(refused.err,"read-only"),refused.err)
    }
    disk,err:=os.read_entire_file(file,context.temp_allocator)
    testing.expect(t,err==nil && string(disk)==source)
    for key in ui.STYLE_KEYS {
        testing.expect(t,!doc_summary_key(key.group if key.group!="" else key.name,false),key.name)
    }
    for key in ui.DOC_PARAM_FIELDS {testing.expect(t,doc_summary_key(key,false),key)}
}

@(test)
the_commands_read_write_and_check_the_document_of_an_asset :: proc(t:^testing.T) {
    root,engine,copied:=template_copy(t,"command")
    if !copied {return}
    base_args:=[]string{"--project",root,"--engine",engine}
    run :: proc(base_args:[]string,args:..string) -> Run_Result {
        all:=make([dynamic]string,context.temp_allocator)
        append(&all,..base_args)
        append(&all,..args)
        return author_run(..all[:])
    }
    misuse:=run(base_args,"ui","erase")
    testing.expect(t,misuse.code==2 && strings.contains(misuse.err,"read, write, patch and check"),misuse.err)
    // The document of an asset is read to a file anywhere: the asset stays the source.
    hud:=project.path(root,"hud.json",allocator=context.temp_allocator)
    read:=run(base_args,"ui","read","hud/hud.ui","--out",hud)
    testing.expectf(t,read.code==0 && strings.contains(read.out,"hud/hud.ui: read to "),"%d %s%s",read.code,read.out,read.err)
    text,error:=os.read_entire_file(hud,context.temp_allocator)
    if !testing.expect(t,error==nil && strings.has_prefix(string(text),"{\n"),"the document is a file of text") {return}
    testing.expect_value(t,run(base_args,"ui","read","--sources").code,2)
    // Round trips use source alone. Explicit checks still need the game library.
    testing.expect_value(t,run(base_args,"ui","write","hud/hud.ui",hud).code,0)
    before:=file_bytes_at(root,"assets/hud/hud.ui")
    scene:=project.path(root,"scene.json",allocator=context.temp_allocator)
    testing.expect(t,os.write_entire_file(scene,`{"replace":false,"entities":[{"name":"Offline"}]}`)==nil)
    wrong:=run(base_args,"scene","write","arena/main.scene",hud)
    testing.expect(t,wrong.code==1 && strings.contains(wrong.err,"document has no 'version'"),wrong.err)
    saved:=run(base_args,"scene","write","arena/main.scene",scene)
    testing.expect(t,saved.code==0,saved.err)
    exported:=run(base_args,"scene","read","arena/main.scene")
    testing.expect(t,exported.code==0 && strings.contains(exported.out,`"name":"Offline"`),exported.err)
    for args in ([][]string{{"ui","check"},{"scene","check"}}) {
        refused:=run(base_args,..args)
        testing.expectf(t,refused.code==1 && refused.out=="" && strings.contains(refused.err,"mirai build editor"),"%v: %d %s%s",args,refused.code,refused.out,refused.err)
    }
    testing.expect(t,slice.equal(file_bytes_at(root,"assets/hud/hud.ui"),before))

    // With the types of the game a document is written to the asset it names.
    info,described:=test_info(t,Game_World)
    if !described {return}
    defer test_info_destroy(&info)
    p:Project
    if problem:=project_open(&p,root,engine,false);!testing.expect(t,problem=="",problem) {return}
    defer project_close(&p)
    p.info=&info
    on :: proc(p:^Project,kind:Document_Kind,verb:string,args:..string) -> Run_Result {
        output,errors:=strings.builder_make(context.temp_allocator),strings.builder_make(context.temp_allocator)
        code:=project_run(p,kind,verb,args,strings.to_writer(&output),strings.to_writer(&errors))
        return {code,strings.to_string(output),strings.to_string(errors)}
    }
    // A file outside the assets, as git gives one to diff, reads as the asset with its id.
    {
        q:Project
        if problem:=project_open(&q,root,engine,false);!testing.expect(t,problem=="",problem) {return}
        defer project_close(&q)
        q.info=&info
        extensions:=KIND_EXTENSIONS
        for named in ([2]struct{kind:Document_Kind,path:string}{{.Ui,"hud/hud.ui"},{.Scene,"arena/main.scene"}}) {
            outside:=project.path(root,strings.concatenate({"outside",extensions[named.kind]},context.temp_allocator),allocator=context.temp_allocator)
            testing.expect(t,os.write_entire_file(outside,file_bytes_at(root,strings.concatenate({"assets/",named.path},context.temp_allocator)))==nil)
            of_asset:=on(&q,named.kind,"read",named.path)
            testing.expect_value(t,strings.count(of_asset.out,"\n"),1)
            testing.expect(t,!strings.contains(of_asset.out,`": `),named.path)
            of_file:=on(&q,named.kind,"read",outside)
            testing.expectf(t,of_asset.code==0 && of_file.code==0 && of_file.out==of_asset.out,"%s: %s%s",named.path,of_file.out,of_file.err)
            // Read and write resolve a name alike: the path of the registry, with or without
            // assets/, the id and the file under the assets name the same asset; a write refuses
            // a file outside them. The first write stores the Status of the arena as the game
            // lays it out, and says so, not that it is still stored otherwise.
            record,_:=asset.registry_find_path(&q.registry,named.path)
            id:[base.ASSET_ID_TEXT]u8
            document:=project.path(root,"document.json",allocator=context.temp_allocator)
            for form in ([]string{named.path,strings.concatenate({"assets/",named.path},context.temp_allocator),base.asset_id_format(record.id,id[:]),project.path(root,"assets",named.path,allocator=context.temp_allocator)}) {
                read:=on(&q,named.kind,"read",form,"--out",document)
                written:=on(&q,named.kind,"write",form,document)
                testing.expectf(t,read.code==0 && written.code==0 && strings.has_prefix(written.out,strings.concatenate({named.path,": "},context.temp_allocator)) && !strings.contains(written.out,": made") && !strings.contains(written.out,"stored with another layout"),"%s: %s%s%s",form,read.err,written.out,written.err)
            }
            // A file outside them, as a recipe, is written back where it is, as it was read.
            outside_read:=on(&q,named.kind,"read",outside,"--out",document)
            disk,err:=os.read_entire_file(document,context.temp_allocator)
            testing.expect(t,err==nil && strings.has_prefix(string(disk),"{\n  \""),named.path)
            testing.expect_value(t,string(disk),fmt.tprintf("%s\n",serial.json_pretty(of_file.out,context.temp_allocator)))
            outside_write:=on(&q,named.kind,"write",outside,document)
            again:=on(&q,named.kind,"read",outside)
            expected:=of_file.out
            if named.kind==.Scene {
                old,current:struct {revision:string}
                testing.expect_value(t,serial.text_decode(expected,&old,context.temp_allocator,skip_unknown=true),"")
                testing.expect_value(t,serial.text_decode(again.out,&current,context.temp_allocator,skip_unknown=true),"")
                testing.expect(t,old.revision!="" && current.revision!="" && old.revision!=current.revision)
                expected,_=strings.replace(expected,old.revision,current.revision,1,context.temp_allocator)
            }
            testing.expectf(t,outside_read.code==0 && outside_write.code==0 && again.code==0 && again.out==expected,"%s%s%s",outside_write.out,outside_write.err,again.err)

        }
        // A file under the assets that does not exist yet is made there.
        made:=on(&q,.Scene,"write",project.path(root,"assets","arena","annex.scene",allocator=context.temp_allocator),project.path(root,"document.json",allocator=context.temp_allocator))
        testing.expectf(t,made.code==0 && strings.has_prefix(made.out,"arena/annex.scene: made"),"%s%s",made.out,made.err)
        // A scene no asset of the project is, outside or where the registry looks not (.mirai), reads too.
        other:asset.Scene
        testing.expect_value(t,asset.scene_init(&other,&q.types,asset.content_id("elsewhere","scene","copy.scene"),context.temp_allocator),asset.Error.None)
        for file in ([]string{project.path(root,"copy.scene",allocator=context.temp_allocator),project.path(root,"assets",".mirai","copy.scene",allocator=context.temp_allocator)}) {
            os.make_directory_all(file[:strings.last_index_byte(file,'/')])
            testing.expect_value(t,asset.scene_save(&other,file),asset.Error.None)
            copy_read:=on(&q,.Scene,"read",file)
            testing.expectf(t,copy_read.code==0 && strings.contains(copy_read.out,`"entities"`),"%s: %s%s",file,copy_read.out,copy_read.err)
        }
    }
    written:=on(&p,.Ui,"write","hud/hud.ui",hud)
    testing.expectf(t,written.code==0 && strings.contains(written.out,"hud/hud.ui: unchanged"),"%d %s%s",written.code,written.out,written.err)
    testing.expect_value(t,on(&p,.Ui,"write",hud).code,2)
    // The shell binds what the game of this test does not declare: refused, and the exit code says so.
    shell:=project.path(root,"shell.json",allocator=context.temp_allocator)
    testing.expect_value(t,on(&p,.Ui,"read","menu/shell.ui","--out",shell).code,0)
    unbound:=on(&p,.Ui,"write","menu/shell.ui",shell)
    testing.expectf(t,unbound.code==1 && strings.contains(unbound.err,"mirai ui write: menu/shell.ui: ") && strings.contains(unbound.err,"the game has no component or storage 'Graphics_Preset'"),"%d %s",unbound.code,unbound.err)
    // A new document makes its asset, and one that does not read is refused naming where.
    fresh:=project.path(root,"score.json",allocator=context.temp_allocator)
    testing.expect(t,os.write_entire_file(fresh,`{"use":["menu/theme.ui"],"nodes":[{"name":"score","kind":"Text","style":"chip_value","text":"0"}]}`)==nil)
    made:=on(&p,.Ui,"write","hud/score.ui",fresh)
    testing.expectf(t,made.code==0 && strings.contains(made.out,"hud/score.ui: made"),"%d %s%s",made.code,made.out,made.err)
    testing.expect(t,os.is_file(project.path(root,"assets/hud/score.ui",allocator=context.temp_allocator)))
    testing.expect(t,os.write_entire_file(fresh,`{"nodes":[{"name":"score","kind":"Text","colour":"red"}]}`)==nil)
    refused:=on(&p,.Ui,"write","hud/score.ui",fresh)
    testing.expectf(t,refused.code==1 && strings.contains(refused.err,"mirai ui write: hud/score.ui: nodes[0]") && strings.contains(refused.err,"colour"),"%d %s%s",refused.code,refused.out,refused.err)
    score:=project.path(root,"assets/hud/score.ui",allocator=context.temp_allocator)
    old,now:asset.Registry_File
    testing.expect_value(t,asset.ui_source_probe(&old,file_read_all(score)),asset.Error.None)
    testing.expect(t,os.write_entire_file(fresh,`{"use":["menu/theme.ui"],"nodes":[{"name":"score","kind":"Text","style":"chip_value","text":"1"}]}`)==nil)
    remade:=on(&p,.Ui,"write","hud/score.ui",fresh)
    testing.expectf(t,remade.code==0 && strings.contains(remade.out,"hud/score.ui: written"),"%d %s%s",remade.code,remade.out,remade.err)
    testing.expect_value(t,asset.ui_source_probe(&now,file_read_all(score)),asset.Error.None)
    testing.expect_value(t,now.id,old.id)
    nobody:=on(&p,.Ui,"write","0123456789abcdef0123456789abcdef",fresh)
    testing.expectf(t,nobody.code==1 && strings.contains(nobody.err,"is not a .ui of the project"),"%d %s%s",nobody.code,nobody.out,nobody.err)
    // Style warnings follow resolved styles and leave a valid file usable.
    for c in ([]struct{kind,style,own,warning:string}{
        {"Text","","shadow","text_shadow"},
        {"Text",`"shadow":{"color":"#000000cc","y":1}`,"","text_shadow"},
        {"Text",`"shadow":{"color":"#00000000","y":1}`,"",""},
        {"Text",`"hover":{"shadow":{"color":"#000000cc","y":1}}`,"","text_shadow"},
        {"Text",`"fill":"#112233"`,"shadow",""},
        {"Text",`"fill2":"#112233"`,"shadow",""},
        {"Text",`"stroke":"#112233"`,"shadow",""},
        {"Text","","text_shadow",""},
        {"Box","","shadow",""},
        {"Button",`"selected":{"fill":"#ffffff","color":"#111111"},"focus":{"fill":"#222222"}`,"","focus overrides selected"},
        {"Button",`"selected":{"fill":"#ffffff","color":"#111111"},"hover":{"fill":"#222222"}`,"","hover overrides selected"},
        {"Button",`"selected":{"fill":"#ffffff","color":"#111111"},"focus":{"fill":"#222222","color":"#ffffff"}`,"",""},
        {"Button",`"selected":{"fill":"#ffffff"},"focus":{"fill":"#222222"}`,"",""},
    }) {
        own:=`"style":"look"`
        if c.own!="" {
            own=strings.concatenate({`"look":{"extends":"look","`,c.own,`":{"color":"#000000cc","y":1}}`},context.temp_allocator)
        }
        doc:=strings.concatenate({`{"styles":{"look":{`,c.style,`}},"nodes":[{"kind":"`,c.kind,
            `","name":"score",`,own,`}]}`},context.temp_allocator)
        put:=on(&p,.Ui,"write","hud/score.ui",doc)
        if !testing.expect(t,put.code==0,put.err) {continue}
        result:=on(&p,.Ui,"check","hud/score.ui")
        testing.expectf(t,result.code==0 && (result.err=="" if c.warning=="" else
            strings.contains(result.err,"hud/score.ui: node 'score': warning:") && strings.contains(result.err,c.warning)),
            "%s: %v",doc,result)
    }
    theme:=`{"styles":{"tab":{"selected":{"fill":"#ffffff","color":"#111111"},"focus":{"fill":"#222222"}}}}`
    put_theme:=on(&p,.Ui,"write","hud/theme.ui",theme)
    testing.expect(t,put_theme.code==0,put_theme.err)
    checked_theme:=on(&p,.Ui,"check","hud/theme.ui")
    testing.expect(t,checked_theme.code==0 && strings.contains(checked_theme.err,
        "hud/theme.ui: style 'tab': warning: focus overrides selected"),checked_theme.err)
    // A cell is of a grid: anywhere else nothing reads it.
    for direction in ([]string{"grid","row"}) {
        put:=on(&p,.Ui,"write","hud/score.ui",fmt.tprintf(
            `{{"nodes":[{{"name":"bag","kind":"Box","direction":"%s","children":[{{"name":"item","kind":"Box","col":1,"row":2}}]}}]}}`,direction))
        testing.expect(t,put.code==0,put.err)
        result:=on(&p,.Ui,"check","hud/score.ui")
        testing.expectf(t,result.code==0 && strings.contains(result.err,"node 'item': warning: col, row")==(direction=="row"),"%s: %v",direction,result)
    }
    // A check reports what the game would not load and exits non-zero.
    testing.expect(t,os.remove(project.path(root,"assets/menu/theme.ui",allocator=context.temp_allocator))==nil)
    testing.expect_value(t,asset.registry_refresh(&p.registry,{"menu/theme.ui"}),asset.Error.None)
    broken:=on(&p,.Ui,"check","hud/hud.ui")
    testing.expectf(t,broken.code==1 && strings.contains(broken.out,"does not load") && strings.contains(broken.err,"problems"),"%d %s%s",broken.code,broken.out,broken.err)
    // A check of every scene, the recipes of the engine among them, keeps what it said of each
    // by its key: a scene whose key did not move is said again from there, and one that
    // changed is checked again.
    build_folder:=project.path(root,".mirai","build",allocator=context.temp_allocator)
    testing.expect(t,os.make_directory_all(build_folder)==nil)
    keys:=project.path(build_folder,SCENE_KEYS_FILE,allocator=context.temp_allocator)
    on(&p,.Scene,"check")
    data,_:=serial.file_read(project.settings_file(.Project,p.root,"",context.temp_allocator),context.temp_allocator)
    types:=scene_types_key(&p,data)
    testing.expect(t,types!=scene_types_key(&p,[]u8{1}),"settings affect cached scene checks")
    said:=make([dynamic]Scene_Checked,context.temp_allocator)
    recipes:=0
    for shown,entry in scene_keys_read(keys,types,context.temp_allocator) {
        changed:=entry
        if shown=="arena/main.scene" {changed.text="arena/main.scene: kept\n"}
        if strings.has_suffix(shown,"/recipes/cube.prefab") {recipes+=1}
        append(&said,changed)
    }
    testing.expect(t,types!=0 && recipes==1 && len(said)>1,"every scene and recipe has its key")
    scene_keys_write(keys,types,said[:])
    testing.expect(t,strings.contains(on(&p,.Scene,"check").out,"arena/main.scene: kept"),"a scene whose key did not move is not checked again")
    more:=project.path(root,"more.json",allocator=context.temp_allocator)
    testing.expect(t,os.write_entire_file(more,`{"replace":false,"entities":[{"name":"Probe"}]}`)==nil)
    testing.expect_value(t,on(&p,.Scene,"write","arena/main.scene",more).code,0)
    testing.expect(t,!strings.contains(on(&p,.Scene,"check").out,"kept"),"a scene that changed is checked again")
}

// A check of every interface says what its layouts and the texts lack as advice, which does not
// fail it, and looks again only at what changed.
@(test)
a_check_of_the_interfaces_audits_and_looks_at_the_texts_of_what_changed :: proc(t:^testing.T) {
    info:core.World_Info
    p:=Project{info=&info,source="en"}
    info,_=test_info(t,Game_World)
    defer test_info_destroy(&info)
    p.root=base.test_folder(t,"advice")
    p.assets={&p.registry,&p.types}
    if !testing.expect(t,asset.registry_init(&p.registry,project.path(p.root,"assets",allocator=context.temp_allocator))) {return}
    defer asset.registry_destroy(&p.registry)
    asset.types_init(&p.types)
    defer asset.types_destroy(&p.types)
    testing.expect(t,os.make_directory_all(project.path(p.root,".mirai","build",allocator=context.temp_allocator))==nil)
    ID :: `{{"version":1,"id":"%s4567890abcdef1234567890abcdef","nodes":[%s]}}`
    FITS :: `{"kind":"Button","name":"start","text":"Start","width":100,"height":30}`
    WIDE :: `{"kind":"Button","name":"wide","text":"Go","width":3000,"height":32}`
    KEYED :: `{"kind":"Text","name":"title","key":"menu.title"}`
    Step :: struct {what,path,text:string,named:bool,again:int,wide,keyed:bool}
    for s in ([]Step{
        {"the first check looks at everything","a.ui",fmt.tprintf(ID,"123",FITS),false,2,false,false},
        {"another interface","b.ui",fmt.tprintf(ID,"223",WIDE),false,2,true,false},
        {"nothing changed","","",false,0,true,false},
        {"only the one that changed, and the texts","a.ui",fmt.tprintf(ID,"123",KEYED),false,2,true,true},
        {"nothing changed again","","",false,0,true,true},
        {"one named, that did not change","","",true,0,false,false},
        {"the wide one mended","b.ui",fmt.tprintf(ID,"223",FITS),false,2,false,true},
    }) {
        if s.path!="" {testing.expect_value(t,asset.registry_memory_set(&p.registry,s.path,transmute([]u8)s.text),asset.Error.None)}
        ids:[]base.Asset_Id
        if s.named {
            file,_:=asset.registry_find_path(&p.registry,"a.ui")
            ids=slice.clone([]base.Asset_Id{file.id},context.temp_allocator)
        }
        out:=strings.builder_make(context.temp_allocator)
        again:=ui_advise(&p,ids,strings.to_writer(&out))
        said:=strings.to_string(out)
        testing.expectf(t,again==s.again,"%s: %d looked at again, not %d: %s",s.what,again,s.again,said)
        testing.expectf(t,strings.contains(said,"b.ui: advice: at 1280x720 viewport_overflow")==s.wide,"%s: %s",s.what,said)
        testing.expectf(t,strings.contains(said,"advice: a.ui: title shows the key menu.title")==s.keyed,"%s: %s",s.what,said)
    }
}

// A section written without extents takes those that hold its scene; those a document gives stay,
// and the check says when the scene outgrew them.
@(test)
a_section_written_without_extents_takes_those_of_its_scene :: proc(t:^testing.T) {
    p:Project
    info:core.World_Info
    opened:=template_open(t,&p,"extents",&info)
    if !opened {return}
    box :: proc(p:^Project) -> (reference:escene.Scene_Reference) {
        scene:asset.Scene
        if asset.scene_load(&scene,&p.types,project.path(p.assets_root,"arena/world.scene",allocator=context.temp_allocator),context.temp_allocator)!=.None {return}
        reference,_=asset.scene_get(&scene,0x30,"Scene_Reference",escene.Scene_Reference)
        return
    }
    advice :: proc(p:^Project) -> string {
        said:=strings.builder_make(context.temp_allocator)
        scene_advise(p,"arena/world.scene",&said,"arena/world.scene",nil,{})
        return strings.to_string(said)
    }
    room :: `{{"entities":[{{"name":"Floor","position":[%d,0,0],"components":{{"Mesh_Renderer":{{"shape":"Cube"}}}},"children":[{{"name":"Lamp","position":[0,3,0]}}]}}]}}`
    world :: `{{"replace":%v,"entities":[{{"id":"0x0000000000000030","name":"Room","components":{{"Scene_Reference":{{"scene":"arena/room.scene","rule":"Spatial"%s}}}}}}]}}`
    Step :: struct {what:string,at:int,replace:bool,extents:string,want:[3]f32,said:string}
    for s in ([]Step{
        {"left out",4,true,"",{4.5,3,0.5},""},
        {"written again as it is",4,false,"",{4.5,3,0.5},""},
        {"given",4,false,`,"extents":[9,9,9]`,{9,9,9},""},
        {"given, and the scene outgrew it",20,false,`,"extents":[9,9,9]`,{9,9,9},"reaches out of its box"},
        {"asked for again",20,false,`,"extents":[0,0,0]`,{20.5,3,0.5},""},
    }) {
        _,room_problem:=scene_write(&p,"arena/room.scene",fmt.tprintf(room,s.at))
        testing.expectf(t,room_problem=="","%s: %s",s.what,room_problem)
        written,problem:=scene_write(&p,"arena/world.scene",fmt.tprintf(world,s.replace,s.extents))
        if !testing.expectf(t,problem=="","%s: %s",s.what,problem) {return}
        got:=box(&p).extents
        testing.expectf(t,linalg.length(got-s.want)<0.011,"%s: %v, not %v",s.what,got,s.want)
        said:=advice(&p)
        testing.expectf(t,strings.contains(said,s.said) && (s.said!="" || said==""),"%s: %s",s.what,said)
        testing.expect_value(t,scene_verify(&p,"arena/world.scene"),"")
        testing.expectf(t,(len(written.derived)>0)==(s.what=="left out" || s.what=="asked for again"),"%s: %v",s.what,written.derived)
    }
    // A scene that is not there gives none.
    _,none:=scene_extents(p.assets,{0xdead,1})
    testing.expect(t,!none)
}

@(private="file")
file_bytes_at :: proc(root,path:string) -> []u8 {
    bytes,_:=os.read_entire_file(project.path(root,path,allocator=context.temp_allocator),context.temp_allocator)
    return bytes
}

// A widget written with a parameter that goes elsewhere takes the files that
// use it along: what they gave by its name is given where it goes now.
@(test)
writing_a_widget_follows_its_parameters_in_the_files_that_use_it :: proc(t:^testing.T) {
    p:Project
    opened:=template_open(t,&p,"follow")
    if !opened {return}
    stat :: proc(node:string) -> string {
        return strings.concatenate({`{"params":{"label":"`,node,`.text"},"nodes":[{"name":"stat","kind":"Box","children":[{"name":"name","kind":"Text"},{"name":"amount","kind":"Text"}]}]}`},context.temp_allocator)
    }
    _,problem:=ui_write(&p,"kit/stat.ui",stat("name"))
    if !testing.expect(t,problem=="",problem) {return}
    _,problem=ui_write(&p,"kit/screen.ui",`{"use":["kit/stat.ui"],"nodes":[{"name":"root","kind":"Box","children":[{"name":"hits","kind":"stat","label":"Hits"}]}]}`)
    if !testing.expect(t,problem=="",problem) {return}
    before:=slice.clone(file_bytes(&p,"kit/screen.ui"),context.temp_allocator)
    moved,why:=ui_write(&p,"kit/stat.ui",stat("amount"))
    testing.expect(t,why=="" && moved.followed==0,fmt.tprintf("%s %v",why,moved))
    testing.expect(t,slice.equal(file_bytes(&p,"kit/screen.ui"),before),"named parameters follow the widget without a rewrite")
    record,_:=asset.registry_find_path(&p.registry,"kit/screen.ui")
    r,_,loaded:=uitree.read(p.assets.registry,p.assets.types,record.id)
    if !testing.expect(t,loaded) {return}
    if !testing.expect_value(t,len(r.overrides),1) {return}
    testing.expect_value(t,serial.text_field(r.overrides[0].node[:]),"amount")
    testing.expect_value(t,ui.tree_string(r.text,r.overrides[0].values.text),"Hits")
    out:serial.Writer
    serial.writer_init(&out,0,context.temp_allocator)
    testing.expect_value(t,ui_read(&p,"kit/screen.ui",&out),"")
    testing.expect(t,strings.contains(string(serial.writer_bytes(&out)),`"label": "Hits"`),string(serial.writer_bytes(&out)))
    // With a missing import the source remains readable. A partial write cannot discard it.
    testing.expect_value(t,asset.registry_memory_remove(&p.registry,"kit/stat.ui"),asset.Error.None)
    serial.writer_reset(&out)
    testing.expect_value(t,ui_read(&p,"kit/screen.ui",&out),"")
    testing.expect(t,slice.equal(serial.writer_bytes(&out),before))
    _,problem=ui_write(&p,"kit/screen.ui",`{"styles":{}}`)
    testing.expect(t,problem!="" && slice.equal(file_bytes(&p,"kit/screen.ui"),before))
}

@(test)
opening_a_project_leaves_an_outdated_scene_untouched_and_reports_both_versions_on_read :: proc(t:^testing.T) {
    root,engine,copied:=template_copy(t,"old-scene")
    if !copied {return}
    info,described:=test_info(t,Game_World)
    if !described {return}
    defer test_info_destroy(&info)
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    scene:asset.Scene
    if !testing.expect_value(t,asset.scene_init(&scene,&types,{42,7}),asset.Error.None) {return}
    defer asset.scene_destroy(&scene)
    scene.doc.kind_version=asset.SCENE_VERSION-1
    bytes,err:=asset.scene_bytes(&scene,context.temp_allocator)
    if !testing.expect_value(t,err,asset.Error.None) {return}
    path:=project.path(root,"assets/old.scene",allocator=context.temp_allocator)
    if !testing.expect(t,os.write_entire_file(path,bytes)==nil) {return}
    p:Project
    if problem:=project_open(&p,root,engine,false);!testing.expect(t,problem=="",problem) {return}
    defer project_close(&p)
    p.info=&info
    out:serial.Writer;serial.writer_init(&out,0,context.temp_allocator)
    problem:=scene_read(&p,"old.scene",&out)
    expected:=fmt.tprintf("old.scene: scene version mismatch: expected v%d, got v%d",asset.SCENE_VERSION,asset.SCENE_VERSION-1)
    testing.expect_value(t,problem,expected)
    testing.expect(t,slice.equal(file_bytes(&p,"old.scene"),bytes))
}

// An added component field with a zero default migrates by name.
@(test)
an_interactable_without_an_offset_keeps_its_pivot :: proc(t:^testing.T) {
    Before :: struct {
        reach:f32,
        mode:enum u8 {Proximity,Look},
        look_angle,hold_seconds:f32,
        priority:i16,
        sight,enabled,exclusive:bool,
    }
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    s:asset.Scene;asset.scene_init(&s,&types,{0x8a,1});defer asset.scene_destroy(&s)
    asset.scene_entity_add(&s,1,0,"Lever")
    old:=Before{4,.Look,15,0.5,3,false,true,true}
    testing.expect_value(t,asset.scene_set(&s,1,"Interactable",&old),asset.Error.None)
    data,err:=asset.scene_bytes(&s);defer delete(data)
    if !testing.expect_value(t,err,asset.Error.None) {return}
    loaded:asset.Scene
    if !testing.expect_value(t,asset.scene_read(&loaded,&types,data),asset.Error.None) {return}
    defer asset.scene_destroy(&loaded)
    start:=escene.INTERACTABLE_DEFAULT
    item,ok:=asset.scene_get(&loaded,1,"Interactable",escene.Interactable,&start)
    testing.expect(t,ok && item==escene.Interactable{
        reach=4,mode=.Look,look_angle=15,hold_seconds=0.5,priority=3,enabled=true,exclusive=true,
    })
}

// A document of many entities, each with a component, writes them all: what
// reading a component needs besides the document is the same room for each.
@(test)
a_scene_document_of_many_entities_writes_them_all :: proc(t:^testing.T) {
    p:Project
    info:core.World_Info
    opened:=template_open(t,&p,"scene",&info)
    if !opened {return}
    COUNT :: 1024
    document:=strings.builder_make(context.temp_allocator)
    strings.write_string(&document,`{"entities":[`)
    for i in 0..<COUNT {
        if i>0 {strings.write_byte(&document,',')}
        fmt.sbprintf(&document,`{{"name":"Crate %d","position":[%d,0,0],"components":{{"Status":{{"hits":%d}}}}}}`,i,i,i)
    }
    strings.write_string(&document,`]}`)
    made,problem:=scene_write(&p,"arena/crowd.scene",strings.to_string(document))
    if !testing.expect(t,problem=="" && made.made==COUNT,problem) {return}
    crowd:asset.Scene
    if !testing.expect_value(t,asset.scene_load(&crowd,&p.types,project.path(p.assets_root,"arena/crowd.scene",allocator=context.temp_allocator),context.temp_allocator),asset.Error.None) {return}
    testing.expect_value(t,asset.scene_entity_count(&crowd),COUNT)
    hits:=0
    for &name,row in asset.scene_names(&crowd) {
        status,has:=asset.scene_get(&crowd,asset.scene_ids(&crowd)[row],"Status",Game_Status)
        hits+=int(has && fmt.tprintf("Crate %d",status.hits)==base.text_get(name[:]))
    }
    testing.expect_value(t,hits,COUNT)
}

// A rotation a document gives whole (rotation, the quaternion) is kept to
// the last bit, where its angles in degrees round it; one that is no
// rotation is brought to one, and a document that gives both ways, or a
// quaternion of zero, is refused.
@(test)
a_scene_document_keeps_a_rotation_given_whole :: proc(t:^testing.T) {
    p:Project
    info:core.World_Info
    opened:=template_open(t,&p,"scene",&info)
    if !opened {return}
    q:=linalg.normalize([4]f32{0.123456789,-0.567891234,0.345678912,0.741852963})
    list :: proc(values:[]f32) -> string {
        out:serial.Writer
        serial.writer_init(&out,0,context.temp_allocator)
        serial.json_list(&out,values)
        return string(serial.writer_bytes(&out))
    }
    twice:=q*2
    document:=fmt.tprintf(`{{"entities":[{{"id":"0x0000000000000051","name":"Turned","rotation":%s}},{{"id":"0x0000000000000052","name":"Long","rotation":%s}}]}}`,list(q[:]),list(twice[:]))
    made,problem:=scene_write(&p,"arena/turned.scene",document)
    if !testing.expect(t,problem=="" && made.made==2,problem) {return}
    turned:asset.Scene
    file:=project.path(p.assets_root,"arena/turned.scene",allocator=context.temp_allocator)
    if !testing.expect_value(t,asset.scene_load(&turned,&p.types,file,context.temp_allocator),asset.Error.None) {return}
    place,_:=asset.scene_get(&turned,0x51,"Transform",core.Transform)
    testing.expect_value(t,[4]f32{place.rotation.x,place.rotation.y,place.rotation.z,place.rotation.w},q)
    long,_:=asset.scene_get(&turned,0x52,"Transform",core.Transform)
    testing.expect(t,abs(linalg.length([4]f32{long.rotation.x,long.rotation.y,long.rotation.z,long.rotation.w})-1)<1e-6 && abs(long.rotation.w-q[3])<1e-6,"a quaternion twice as long is the same rotation")
    again,again_why:=scene_write(&p,"arena/turned.scene",document)
    testing.expect(t,again_why=="" && again.same,again_why)
    // Its angles in degrees say another quaternion: the document of the scene shows them, and writes nothing back.
    out:serial.Writer
    serial.writer_init(&out,0,context.temp_allocator)
    testing.expect_value(t,scene_read(&p,"arena/turned.scene",&out),"")
    shown,shown_why:=scene_write(&p,"arena/turned.scene",string(serial.writer_bytes(&out)))
    testing.expect(t,shown_why=="" && shown.same && strings.contains(string(serial.writer_bytes(&out)),`"rotation_deg"`),shown_why)
    for c in ([]struct{document,message:string}{
        {`{"entities":[{"name":"x","rotation":[0,0,0,1],"rotation_deg":[0,90,0]}]}`,"rotation_deg and rotation both say how it is turned"},
        {`{"entities":[{"name":"x","rotation":[0,0,0,0]}]}`,"entities[0].rotation must be a quaternion [x, y, z, w] that is not zero"},
        {`{"entities":[{"name":"x","rotation":[0,90,0]}]}`,"entities[0].rotation must be an array of 4 numbers"},
    }) {
        _,refused:=scene_write(&p,"arena/turned.scene",c.document)
        testing.expectf(t,strings.contains(refused,c.message),"%s gave '%s'",c.document,refused)
    }
}

// A value of a component out of its range names the bound; that of an angle
// in radians and degrees, as a field of view given in degrees is refused.
@(test)
a_value_out_of_range_says_its_bound_and_an_angle_its_units :: proc(t:^testing.T) {
    cases:=[]struct{problem:serial.Value_Problem,says:string}{
        {{fault=.Above_Max,path="fov",number=68,limit=3.0543262,angle=true},"Camera.fov is 68, above its max 3.0543262 radians (175°): give angles in radians (degrees times pi/180)"},
        {{fault=.Below_Min,path="fov",number=-1,limit=0,angle=true},"Camera.fov is -1, below its min 0 radians (0°): give angles in radians (degrees times pi/180)"},
        {{fault=.Below_Min,path="near",number=-1,limit=0},"Camera.near is -1, below its min 0: give a number inside the range of the field"},
        {{fault=.Not_Finite,path="fov"},"Camera.fov: Not_Finite; give a finite number, or a member of its enum"},
    }
    for c in cases {testing.expect_value(t,value_problem_text(c.problem,"Camera"),c.says)}
}

@(test)
the_document_of_a_scene_writes_it_back_and_declares_what_its_file_has :: proc(t:^testing.T) {
    p:Project
    info:core.World_Info
    opened:=template_open(t,&p,"scene",&info)
    if !opened {return}
    // Its own document writes a file as the game reads it (the Status of the template is stored
    // with another layout) and as every writer of the assets compresses it; written again, it
    // writes nothing.
    arena:=slice.clone(file_bytes(&p,"arena/main.scene"),context.temp_allocator)
    for path in ([]string{"arena/main.scene","player/Player.prefab"}) {
        out:serial.Writer
        serial.writer_init(&out,0,context.temp_allocator)
        if problem:=scene_read(&p,path,&out);!testing.expectf(t,problem=="","%s: %s",path,problem) {continue}
        written,problem:=scene_write(&p,path,string(serial.writer_bytes(&out)))
        relaid:=len(written.stored)>0
        testing.expectf(t,problem=="" && relaid==(path=="arena/main.scene"),"%s: %s %v",path,problem,written.stored)
        before:=slice.clone(file_bytes(&p,path),context.temp_allocator)
        serial.writer_init(&out,0,context.temp_allocator)
        if problem=scene_read(&p,path,&out);!testing.expectf(t,problem=="","%s: %s",path,problem) {continue}
        again,again_problem:=scene_write(&p,path,string(serial.writer_bytes(&out)))
        testing.expectf(t,again_problem=="" && again.same && slice.equal(file_bytes(&p,path),before),"%s: its own document changes its bytes",path)
        for entry in scene_stored(&p,path) {testing.expectf(t,entry.unknown,"%s: %s is still stored with another layout",path,entry.component)}
        testing.expectf(t,scene_verify(&p,path)=="","%s: %s",path,scene_verify(&p,path))
    }
    // The first write keeps a value of a field the layout of the file lacks.
    {
        testing.expect(t,os.write_entire_file(project.path(p.assets_root,"arena/main.scene",allocator=context.temp_allocator),arena)==nil)
        out:serial.Writer
        serial.writer_init(&out,0,context.temp_allocator)
        if problem:=scene_read(&p,"arena/main.scene",&out);!testing.expect(t,problem=="",problem) {return}
        document,replaced:=strings.replace(string(serial.writer_bytes(&out)),`"Status":{`,`"Status":{"health":5,`,1,context.temp_allocator)
        if !testing.expect(t,replaced,"the arena has a Status") {return}
        _,problem:=scene_write(&p,"arena/main.scene",document)
        serial.writer_init(&out,0,context.temp_allocator)
        testing.expect(t,problem=="" && scene_read(&p,"arena/main.scene",&out)=="" && strings.contains(string(serial.writer_bytes(&out)),`"health": 5`),problem)
    }
    // The floor grows, a lamp with a bulb is made, and what the document leaves out goes;
    // the components this game does not know stay with the entities it kept.
    kept:asset.Scene
    file:=project.path(p.assets_root,"arena/main.scene",allocator=context.temp_allocator)
    if !testing.expect_value(t,asset.scene_load(&kept,&p.types,file,context.temp_allocator),asset.Error.None) {return}
    floor:=asset.scene_ids(&kept)[2]
    count:=asset.scene_entity_count(&kept)
    document:=fmt.tprintf(`{{"entities":[{{"id":"0x%016x","name":"Ground","scale":[30,0.1,30],"components":{{"Mesh_Renderer":{{}},"Material_Values":{{"color":[1,0,0,1]}}}}}},{{"name":"Lamp","position":[2,3,0],"components":{{"Point_Light":{{"intensity":7}},"Mark":{{}}}},"off":["Point_Light"],"children":[{{"name":"Bulb","visible":false}}]}}]}}`,u64(floor))
    written,problem:=scene_write(&p,"arena/main.scene",document)
    if !testing.expect(t,problem=="",problem) {return}
    testing.expect(t,written.made==2 && written.removed==count-1 && !written.same,fmt.tprintf("%v",written))
    after:asset.Scene
    if !testing.expect_value(t,asset.scene_load(&after,&p.types,file,context.temp_allocator),asset.Error.None) {return}
    testing.expect_value(t,asset.scene_entity_count(&after),3)
    row,found:=asset.scene_entity_find(&after,floor)
    testing.expect(t,found && asset.scene_entity(&after,row).name=="Ground")
    place,_:=asset.scene_get(&after,floor,"Transform",core.Transform)
    testing.expect_value(t,place.scale,[3]f32{30,0.1,30})
    collider,has_table:=asset.scene_component(&after,"Collider")
    _,has_collider:=asset.scene_component_get(&after,collider,floor)
    testing.expect(t,has_table && has_collider,"a component the game of this build does not know stays")
    taken,taken_why:=scene_write(&p,"arena/main.scene",fmt.tprintf(`{{"replace":false,"entities":[{{"id":"0x%016x","components":{{"Collider":null}}}}]}}`,u64(floor)))
    testing.expect(t,taken_why=="" && !taken.same,taken_why)
    stripped:asset.Scene
    if !testing.expect_value(t,asset.scene_load(&stripped,&p.types,file,context.temp_allocator),asset.Error.None) {return}
    _,still:=asset.scene_component(&stripped,"Collider")
    testing.expect(t,!still,"forgetting the last Collider removes its unknown table too")
    out:serial.Writer
    serial.writer_init(&out,0,context.temp_allocator)
    testing.expect_value(t,scene_read(&p,"arena/main.scene",&out),"")
    text:=string(serial.writer_bytes(&out))
    for part in ([]string{`"name":"Ground"`,`"Point_Light":{"intensity": 7}`,`"Mark":{}`,`"off":["Point_Light"]`,`"name":"Bulb","visible":false`}) {
        testing.expectf(t,strings.contains(text,part),"the document has %s: %s",part,text)
    }
    // A component with no field to show is {} in the document: written back whole or merged, it
    // stays, and only null in a document that keeps the rest takes it away.
    for c in ([]struct{document:string,kept:bool}{
        {text,true},
        {`{"replace":false,"entities":[{"name":"Lamp","position":[2,4,0]}]}`,true},
        {`{"replace":false,"entities":[{"name":"Lamp","components":{"Mark":null}}]}`,false},
    }) {
        _,problem=scene_write(&p,"arena/main.scene",c.document)
        serial.writer_init(&out,0,context.temp_allocator)
        testing.expect(t,problem=="" && scene_read(&p,"arena/main.scene",&out)=="",problem)
        testing.expectf(t,strings.contains(string(serial.writer_bytes(&out)),`"Mark":{}`)==c.kept,"%s: %s",c.document,serial.writer_bytes(&out))
    }
    // What a document cannot declare says where and what does.
    scene_file,_:=asset.registry_find_path(&p.registry,"arena/main.scene")
    scene_id:[base.ASSET_ID_TEXT]u8
    cases:=[]struct{document,message:string}{
        {fmt.tprintf(`{{"entities":[{{"name":"x","prefab":"%s"}}]}}`,base.asset_id_format(scene_file.id,scene_id[:])),"expected .prefab"},
        {`{"entities":[{"name":"x","components":{"Nope":{}}}]}`,`entities[0].components.Nope: "Nope" is not a component`},
        {`{"entities":[{"name":"x","preset":"cubes"}]}`,"entities[0].preset: "},
        {`{"entities":[{"name":"x","prefab":"player/Nobody.prefab"}]}`,"entities[0].prefab: "},
        {`{"entities":[{"name":"x","prefab":"arena/main.scene"}]}`,`entities[0].prefab: "arena/main.scene" is no .prefab asset`},
        {`{"entities":[{"name":"x","prefab":{"asset":"player/Player.prefab","size":2}}]}`,"entities[0].prefab has no 'size'"},
        {`{"entities":[{"id":"0x00000000000000ff"}]}`,"entities[0].id: 0x00000000000000ff is no entity of the scene"},
        {`{"entities":[{"name":"x","components":{"Material_Values":{"colour":[1,1,1,1]}}}]}`,"entities[0].components.Material_Values"},
        {`{"entities":[{"name":"x","sizes":3}]}`,"entities[0] has no 'sizes'; an entity has id, name"},
        {`{"entities":[{"name":"x","components":{"Prefab_Instance":{}}}]}`,"entities[0].components.Prefab_Instance: Prefab_Instance is what links an entity to its prefab"},
    }
    held:=slice.clone(file_bytes(&p,"arena/main.scene"),context.temp_allocator)
    for c in cases {
        _,refused:=scene_write(&p,"arena/main.scene",c.document)
        testing.expectf(t,strings.contains(refused,c.message),"%s gave '%s'",c.document,refused)
    }
    testing.expect(t,slice.equal(file_bytes(&p,"arena/main.scene"),held),"a refused document leaves the file as it was")
    // A file that does not exist is made, with the ids its document gives.
    made,fresh:=scene_write(&p,"arena/annex.scene",`{"entities":[{"id":"0x0000000000000042","name":"Root","children":[{"name":"Leaf"}]}]}`)
    testing.expect(t,fresh=="" && made.fresh && made.made==2,fresh)
    annex:asset.Scene
    if !testing.expect_value(t,asset.scene_load(&annex,&p.types,project.path(p.assets_root,"arena/annex.scene",allocator=context.temp_allocator),context.temp_allocator),asset.Error.None) {return}
    _,has_root:=asset.scene_entity_find(&annex,0x42)
    testing.expect(t,has_root && asset.scene_entity_count(&annex)==2)
}

// A preset stands for the components of the recipe it names, one of the
// engine or another, and a new entity with prefab is a linked instance of
// that prefab.
@(test)
a_scene_document_makes_entities_from_recipes_and_prefabs :: proc(t:^testing.T) {
    p:Project
    info:core.World_Info
    opened:=template_open(t,&p,"recipes",&info)
    if !opened {return}
    // A recipe besides those of the engine, as a plugin has them.
    _,recipe_why:=scene_write(&p,"recipes/scoreboard.prefab",`{"kind":"Prefab","entities":[{"name":"Scoreboard","scale":[2,2,2],"components":{"Status":{"hits":3}}}]}`)
    if !testing.expect(t,recipe_why=="",recipe_why) {return}
    own:=recipes_read({project.path(p.assets_root,"recipes",allocator=context.temp_allocator)})
    all:=make([]Recipe,len(p.recipes)+len(own))
    copy(all,p.recipes)
    copy(all[len(p.recipes):],own)
    delete(p.recipes)
    delete(own)
    p.recipes=all
    written,problem:=scene_write(&p,"arena/yard.scene",`{"entities":[
        {"name":"Lamp","preset":"point_light","position":[0,3,0],"components":{"Point_Light":{"intensity":7}}},
        {"name":"Box","preset":"cube","scale":[1,2,1]},
        {"name":"Board","preset":"scoreboard"},
        {"name":"Hero","prefab":"player/Player.prefab","position":[1,2,3]}]}`)
    if !testing.expect(t,problem=="",problem) {return}
    yard:asset.Scene
    file:=project.path(p.assets_root,"arena/yard.scene",allocator=context.temp_allocator)
    if !testing.expect_value(t,asset.scene_load(&yard,&p.types,file,context.temp_allocator),asset.Error.None) {return}
    named :: proc(scene:^asset.Scene,name:string) -> base.Entity_Id {
        for id,row in asset.scene_ids(scene) {if asset.scene_entity(scene,row).name==name {return id}}
        return 0
    }
    lamp,box,board,hero:=named(&yard,"Lamp"),named(&yard,"Box"),named(&yard,"Board"),named(&yard,"Hero")
    if !testing.expect(t,lamp!=0 && box!=0 && board!=0 && hero!=0,"the four entities are in the file") {return}
    light,has_light:=asset.scene_get(&yard,lamp,"Point_Light",erender.Point_Light)
    testing.expect(t,has_light && light.intensity==7 && light.range==erender.POINT_LIGHT_DEFAULT.range,"the light is the one of the preset with what the document gives")
    mesh,has_mesh:=asset.scene_get(&yard,box,"Mesh_Renderer",erender.Mesh_Renderer)
    testing.expect(t,has_mesh && mesh.shape==.Cube)
    status,has_status:=asset.scene_get(&yard,board,"Status",Game_Status)
    placed,_:=asset.scene_get(&yard,board,"Transform",core.Transform)
    testing.expect(t,has_status && status.hits==3 && placed.scale==[3]f32{2,2,2},"a recipe gives its components and its scale")
    // The instance: its root where the document says, linked to its prefab, with the members the prefab has.
    prefab:asset.Scene
    if !testing.expect_value(t,asset.scene_load(&prefab,&p.types,project.path(p.assets_root,"player/Player.prefab",allocator=context.temp_allocator),context.temp_allocator),asset.Error.None) {return}
    testing.expect_value(t,written.made,3+asset.scene_entity_count(&prefab))
    roots:=asset.scene_instance_roots(&yard)
    if !testing.expect_value(t,len(roots),1) {return}
    linked,_:=asset.scene_instance(&yard,hero)
    members,_:=asset.scene_instance_members(&yard,hero)
    testing.expect(t,roots[0]==hero && linked.prefab==prefab.doc.id)
    testing.expect_value(t,len(members),asset.scene_entity_count(&prefab))
    where_,_:=asset.scene_get(&yard,hero,"Transform",core.Transform)
    testing.expect_value(t,where_.position,[3]f32{1,2,3})
    // The document that placed it, written again, changes nothing: what it leaves out of the instance is what its prefab gives.
    same,same_why:=scene_write(&p,"arena/yard.scene",`{"entities":[
        {"name":"Lamp","preset":"point_light","position":[0,3,0],"components":{"Point_Light":{"intensity":7}}},
        {"name":"Box","preset":"cube","scale":[1,2,1]},
        {"name":"Board","preset":"scoreboard"},
        {"name":"Hero","prefab":"player/Player.prefab","position":[1,2,3]}]}`)
    testing.expect(t,same_why=="" && same.same,fmt.tprintf("%s %v",same_why,same))
    // Its document reads it back and writes it as it is; moving the instance by its id keeps its link.
    testing.expect_value(t,scene_verify(&p,"arena/yard.scene"),"")
    out:serial.Writer
    serial.writer_init(&out,0,context.temp_allocator)
    testing.expect_value(t,scene_read(&p,"arena/yard.scene",&out),"")
    text:=string(serial.writer_bytes(&out))
    testing.expect(t,strings.contains(text,`"root":true`),text)
    testing.expect(t,!strings.contains(text,asset.COMPONENT_INSTANCE) && !strings.contains(text,asset.COMPONENT_MEMBER),"a document names the prefab of an instance, not the components that hold it")
    moved,_:=strings.replace_all(text,`"position":[1,2,3]`,`"position":[4,2,3]`,context.temp_allocator)
    again,why:=scene_write(&p,"arena/yard.scene",moved)
    testing.expect(t,why=="" && again.made==0 && again.removed==0 && !again.same,fmt.tprintf("%s %v",why,again))
    after:asset.Scene
    if !testing.expect_value(t,asset.scene_load(&after,&p.types,file,context.temp_allocator),asset.Error.None) {return}
    after_members,_:=asset.scene_instance_members(&after,hero)
    testing.expect(t,len(asset.scene_instance_roots(&after))==1 && len(after_members)==len(members))

    // What the document says of a member, however deep, by its name, the instance holds on its own.
    _,gate_why:=scene_write(&p,"arena/Gate.prefab",`{"kind":"Prefab","entities":[{"name":"Gate","children":[{"name":"Frame","children":[{"name":"Lamp","preset":"point_light"}]}]}]}`)
    if !testing.expect(t,gate_why=="",gate_why) {return}
    court:=`{"entities":[{"name":"North","prefab":"arena/Gate.prefab","children":[{"name":"Frame","children":[{"name":"Lamp","position":[0,2,0],"components":{"Point_Light":{"intensity":9}}}]}]}]}`
    north,north_why:=scene_write(&p,"arena/court.scene",court)
    if !testing.expect(t,north_why=="" && north.made==3,fmt.tprintf("%s %v",north_why,north)) {return}
    held:asset.Scene
    if !testing.expect_value(t,asset.scene_load(&held,&p.types,project.path(p.assets_root,"arena/court.scene",allocator=context.temp_allocator),context.temp_allocator),asset.Error.None) {return}
    lit:=named(&held,"Lamp")
    bulb,_:=asset.scene_get(&held,lit,"Point_Light",erender.Point_Light)
    testing.expect(t,asset.scene_entity_instance(&held,lit)!=0 && bulb.intensity==9,"the lamp is the member of the instance, with what the document says of it")
    testing.expect(t,asset.scene_overridden(&held,lit,base.name_hash("Point_Light"),"intensity"))
    again,why=scene_write(&p,"arena/court.scene",court)
    testing.expect(t,why=="" && again.same,fmt.tprintf("%s %v",why,again))

    // The prefab changes later: the scene that places it reads and writes with what it gives now, and
    // the instance keeps what it holds on its own.
    _,gate_why=scene_write(&p,"arena/Gate.prefab",`{"replace":false,"root":"Gate/Frame/Lamp","entities":[{"components":{"Point_Light":{"range":21,"intensity":3}}}]}`)
    testing.expect(t,gate_why=="",gate_why)
    shown:serial.Writer
    serial.writer_init(&shown,0,context.temp_allocator)
    testing.expect_value(t,scene_read(&p,"arena/court.scene",&shown),"")
    said:=string(serial.writer_bytes(&shown))
    testing.expect(t,strings.contains(said,`"range": 21`) && strings.contains(said,`"intensity": 9`),said)
    _,follow_why:=scene_write(&p,"arena/court.scene",`{"replace":false,"entities":[{"name":"North","position":[5,0,0]}]}`)
    testing.expect(t,follow_why=="",follow_why)
    if !testing.expect_value(t,asset.scene_load(&held,&p.types,project.path(p.assets_root,"arena/court.scene",allocator=context.temp_allocator),context.temp_allocator),asset.Error.None) {return}
    bulb,_=asset.scene_get(&held,lit,"Point_Light",erender.Point_Light)
    testing.expectf(t,bulb.range==21 && bulb.intensity==9,"%v",bulb)
    testing.expect(t,!asset.scene_overridden(&held,lit,base.name_hash("Point_Light"),"range"),"what the prefab gives is no override of the instance")

    // A prefab is not placed in a file it holds, itself or through the prefabs it places.
    _,wall_why:=scene_write(&p,"arena/Wall.prefab",`{"kind":"Prefab","entities":[{"name":"Wall","children":[{"name":"Door","prefab":"arena/Gate.prefab"}]}]}`)
    testing.expect(t,wall_why=="",wall_why)
    gate:=slice.clone(file_bytes(&p,"arena/Gate.prefab"),context.temp_allocator)
    for inner in ([]string{"arena/Gate.prefab","arena/Wall.prefab"}) {
        _,refused:=scene_write(&p,"arena/Gate.prefab",fmt.tprintf(`{{"entities":[{{"name":"Gate","children":[{{"name":"In","prefab":%q}}]}}]}}`,inner))
        testing.expectf(t,strings.contains(refused,"entities[0].children[0].prefab: ") && strings.contains(refused,"holds the scene it would be placed in"),"%s gave '%s'",inner,refused)
    }
    testing.expect(t,slice.equal(file_bytes(&p,"arena/Gate.prefab"),gate),"a refused document leaves the file as it was")

    // A prefab has exactly one root: a scene with several is not made one, and a prefab keeps one.
    _,many:=scene_write(&p,"arena/yard.scene",`{"replace":false,"kind":"Prefab","entities":[]}`)
    testing.expectf(t,strings.contains(many,"extension fixes the kind"),"gave '%s'",many)
    _,second:=scene_write(&p,"arena/Gate.prefab",`{"replace":false,"entities":[{"name":"Second"}]}`)
    testing.expectf(t,strings.contains(second,"exactly one root"),"gave '%s'",second)
}

// An Entity field names an entity of another scene of the project by the Id it
// has in the world, and the file keeps it; one of no scene, and the Id of the
// document of a scene that loads as a section, are refused.
@(test)
a_scene_document_names_entities_of_other_scenes_of_the_project :: proc(t:^testing.T) {
    p:Project
    info:core.World_Info
    opened:=template_open(t,&p,"across",&info)
    if !opened {return}
    door :: proc(p:^Project,path:string,id:base.Entity_Id) -> (door:Game_Door) {
        scene:asset.Scene
        if asset.scene_load(&scene,&p.types,project.path(p.assets_root,path,allocator=context.temp_allocator),context.temp_allocator)!=.None {return}
        door,_=asset.scene_get(&scene,id,"Door",Game_Door)
        return
    }
    write :: proc(t:^testing.T,p:^Project,path,document,refused:string,loc:=#caller_location) {
        _,problem:=scene_write(p,path,document)
        testing.expectf(t,problem=="" if refused=="" else strings.contains(problem,refused),"%s: '%s', not '%s'",path,problem,refused,loc=loc)
    }
    write(t,&p,"arena/world.scene",`{"entities":[{"id":"0x0000000000000010","name":"Plaza"},{"id":"0x0000000000000020","name":"Way in"},{"id":"0x0000000000000030","name":"Room"}]}`,"")
    // A section names what is around it, before anything references it and after.
    write(t,&p,"arena/room.scene",`{"entities":[{"id":"0x0000000000000022","name":"Way out","components":{"Door":{"exit":"0x0000000000000010"}}}]}`,"")
    testing.expect_value(t,door(&p,"arena/room.scene",0x22).exit,core.Entity(0x10))
    // The root names what is in a section its own document adds, whatever their order.
    inside:=escene.id_in(0x30,0x22)
    world :: `{{"entities":[{{"id":"0x0000000000000010","name":"Plaza"}},{{"id":"0x0000000000000020","name":"Way in","components":{{"Door":{{"exit":"0x%016x","exit_section":"0x0000000000000030"}}}}}},{{"id":"0x0000000000000030","name":"Room","components":{{"Scene_Reference":{{"scene":"arena/room.scene"}}}}}}]}}`
    write(t,&p,"arena/world.scene",fmt.tprintf(world,u64(inside)),"")
    testing.expect_value(t,door(&p,"arena/world.scene",0x20),Game_Door{core.Entity(inside),core.Entity(0x30)})
    for path in ([]string{"arena/world.scene","arena/room.scene"}) {
        outside:bool
        testing.expect_value(t,scene_verify(&p,path,&outside),"")
        testing.expect(t,outside)
    }
    // Two sections, one naming the other: by its Id in the world, not by that of its document.
    write(t,&p,"arena/annex.scene",`{"entities":[{"id":"0x0000000000000021","name":"Side","components":{"Door":{"exit":"0x0000000000000022"}}}]}`,fmt.tprintf("of arena/room.scene, which loads as a section: in the world that entity is 0x%016x",u64(inside)))
    write(t,&p,"arena/annex.scene",fmt.tprintf(`{{"entities":[{{"id":"0x0000000000000021","name":"Side","components":{{"Door":{{"exit":"0x%016x"}}}}}}]}}`,u64(inside)),"")
    kept:=slice.clone(file_bytes(&p,"arena/room.scene"),context.temp_allocator)
    write(t,&p,"arena/room.scene",`{"entities":[{"id":"0x0000000000000022","name":"Way out","components":{"Door":{"exit":"0x00000000deadbeef"}}}]}`,"names 0x00000000deadbeef, which is not an entity of the file nor of another scene")
    testing.expect(t,slice.equal(file_bytes(&p,"arena/room.scene"),kept),"a refused document leaves the file as it was")
    write(t,&p,"arena/Gate.prefab",`{"kind":"Prefab","entities":[{"name":"Gate","components":{"Door":{"exit":"0x0000000000000010"}}}]}`,"a prefab names only its own")
    // What it named goes: the check says so.
    write(t,&p,"arena/world.scene",`{"entities":[{"id":"0x0000000000000030","name":"Room"}]}`,"")
    testing.expect(t,strings.contains(scene_verify(&p,"arena/room.scene"),"names 0x0000000000000010, which is not an entity"))
}

// The bytes the document mirai ui read gives of the .ui path, written back as
// mirai ui write writes it, and the .strings that write would touch. The
// bindings are not checked: the test world is not the game of the project.
@(private="file")
ui_round_trip :: proc(p:^Project,path:string,id:base.Asset_Id) -> (bytes:[]u8,texts:[]Texts_Written,why:string) {
    info:=p.info
    p.info=nil
    defer p.info=info
    out:serial.Writer
    serial.writer_init(&out,0,context.temp_allocator)
    if why=ui_read(p,path,&out);why!="" {return}
    keys:=texts_read(p.assets,p.source)
    written:Written
    if bytes,_,why=ui_apply(p.assets,nil,id,"",string(serial.writer_bytes(&out)),&keys,&written,false,false);why!="" {return}
    texts,why=texts_written(&keys,&p.types,{})
    return
}

// Every interface, scene and prefab the engine tracks, in the game template
// and in the demo: writing its document preserves the decoded file byte for byte.
@(test)
the_documents_of_the_tracked_assets_write_back_the_files_they_were_read_from :: proc(t:^testing.T) {
    engine,found:=os.lookup_env("MIRAI_ROOT",context.temp_allocator)
    if !found {
        log.warn("MIRAI_ROOT is not set: the tracked assets were not read. Use `mirai test cook/author`.")
        return
    }
    info,described:=test_info(t,Game_World)
    if !described {return}
    defer test_info_destroy(&info)
    for folder in ([]string{"templates/game","demo"}) {
        p:Project
        if problem:=project_open(&p,project.path(engine,folder,allocator=context.temp_allocator),engine,false);!testing.expectf(t,problem=="","%s: %s",folder,problem) {continue}
        defer project_close(&p)
        p.info=&info
        files:=0
        for &file in p.registry.files {
            if file.state!=.Asset || strings.has_prefix(file.path,"plugins/") || strings.has_prefix(file.path,".") {continue}
            path:=strings.clone(file.path,context.temp_allocator)
            switch file.kind {
            case asset.KIND_UI:
                files+=1
                written,texts,why:=ui_round_trip(&p,path,file.id)
                if !testing.expectf(t,why=="","%s/%s: %s",folder,path,why) {continue}
                testing.expectf(t,slice.equal(file_bytes(&p,path),written),
                    "%s/%s: its document writes other bytes",folder,path)
                for touched in texts {
                    testing.expectf(t,slice.equal(file_bytes(&p,touched.path),touched.bytes),
                        "%s/%s: its document writes other texts in %s",folder,path,touched.path)
                }
            case asset.KIND_SCENE,asset.KIND_PREFAB:
                files+=1
                problem:=scene_verify(&p,path)
                testing.expectf(t,problem=="","%s/%s: %s",folder,path,problem)
            }
        }
        testing.expectf(t,files>0,"%s has interfaces and scenes",folder)
    }
}

// A .ui outside the assets of the project (the theme of the editor) is
// written back to its own file, as formatted JSON, and nothing is
// made under the assets; written again, it writes nothing.
@(test)
a_ui_outside_the_assets_is_written_back_to_its_file :: proc(t:^testing.T) {
    root,engine,copied:=template_copy(t,"outside-ui")
    if !copied {return}
    info,described:=test_info(t,Game_World)
    if !described {return}
    defer test_info_destroy(&info)
    elsewhere:=base.test_folder(t,"author-outside-ui-file")
    if elsewhere=="" {return}
    outside:=project.path(elsewhere,"button.ui",allocator=context.temp_allocator)
    original:=file_read_all(project.path(root,"assets/menu/button.ui",allocator=context.temp_allocator))
    raw:=transmute([]u8)strings.trim_space(string(original))
    testing.expect(t,os.write_entire_file(outside,raw)==nil)
    p:Project
    if problem:=project_open(&p,root,engine,false);!testing.expect(t,problem=="",problem) {return}
    defer project_close(&p)
    out:serial.Writer
    serial.writer_init(&out,0,context.temp_allocator)
    read_path,read_problem:=asset_named(&p,outside,.Ui,false)
    if !testing.expect(t,read_problem=="",read_problem) || !testing.expect_value(t,ui_read(&p,read_path,&out),"") {return}
    document:=strings.clone(string(serial.writer_bytes(&out)),context.temp_allocator)
    p.info=&info
    for pass in 0..<2 {
        path,problem:=asset_named(&p,outside,.Ui,true)
        if !testing.expect(t,problem=="",problem) {return}
        written,write_problem:=ui_write(&p,path,document,outside)
        testing.expectf(t,write_problem=="" && written.path==outside && written.same==(pass==1),"pass %d: %s %v",pass,write_problem,written)
    }
    now:=file_read_all(outside)
    testing.expect(t,slice.equal(now,original),"the file is formatted JSON")
    testing.expect(t,slice.equal(file_read_all(project.path(root,"assets/menu/button.ui",allocator=context.temp_allocator)),original),"the asset of the project stays as it was")
    testing.expect(t,!os.exists(project.path(root,"assets",elsewhere[1:],allocator=context.temp_allocator)),"nothing is made under the assets")
}

@(private="file")
file_read_all :: proc(path:string) -> []u8 {
    data,_:=os.read_entire_file(path,context.temp_allocator)
    return data
}

@(test)
a_patch_adds_a_local_page_and_updates_its_links_atomically :: proc(t:^testing.T) {
    p:Project
    opened:=template_open(t,&p,"pages")
    if !opened {return}
    shell :: "menu/shell.ui"
    button,why_button:=ui_describe("button",p.assets)
    testing.expect(t,why_button=="" && button.root=="Button" && button.source=="menu/button.ui",why_button)
    _,ambiguous:=ui_write(&p,"menu/option.ui",`{"params":{"caption":"text"},"nodes":[{"kind":"Box","children":[{"kind":"Text","name":"text"}]}]}`)
    testing.expect(t,strings.contains(ambiguous,"ambiguous") && strings.contains(ambiguous,"text.text"),ambiguous)
    _,why_row:=ui_write(&p,"menu/option.ui",`{"params":{"label":"caption","bind":"control"},"nodes":[{"kind":"Box","children":[{"kind":"Text","name":"caption"},{"kind":"Selector","name":"control"}]}]}`)
    if !testing.expect(t,why_row=="",why_row) {return}
    option,why_option:=ui_describe("option",p.assets)
    testing.expect(t,why_option=="" && len(option.params)==2 && option.params[0].target=="caption.text" && option.params[1].target=="control.bind_value",why_option)
    _,nested:=ui_write(&p,"menu/nested.ui",`{"use":["menu/option.ui"],"params":{"input":"inner.bind"},"nodes":[{"kind":"option","name":"inner"}]}`)
    if !testing.expect(t,nested=="",nested) {return}
    desc,why_desc:=ui_describe("nested",p.assets)
    testing.expectf(t,why_desc=="" && desc.root=="Box" && len(desc.params)==1 && desc.params[0].type==BIND_KIND_TAKES[.Shown],"%v %s",desc.params,why_desc)
    list,_:=ui_describe("",p.assets)
    testing.expect(t,slice.contains(list.widgets,"menu/nested.ui") && !slice.contains(list.widgets,shell))
    added,problem:=ui_write(&p,shell,`[
        {"node":"Pause","insert":{"kind":"Box","name":"Keys","tracks":[120,"grow"],"row_tracks":[32,"grow"],"children":[
            {"name":"return","kind":"Button","back":true,"row_span":2}]}},
        {"node":"pause","insert":{"name":"shortcut_button","kind":"button","set":{"$page":"Keys"},"text":"Keys"}},
        {"node":"shortcut_button","move":"pause","before":"pause_quit"},
        {"node":"shortcut_button","set":{"text":"Shortcuts"}},
        {"node":"Keys","set":{"padding":8}},
        {"node":"Keys","rename":"Shortcuts"}
    ]`,patch=true)
    if !testing.expect(t,problem=="",problem) {return}
    testing.expect_value(t,added.made,3)
    out:serial.Writer
    serial.writer_init(&out,0,context.temp_allocator)
    testing.expect_value(t,ui_read(&p,shell,&out,"shortcut_button"),"")
    doc:=string(serial.writer_bytes(&out))
    testing.expect(t,strings.contains(doc,`"text":"Shortcuts"`),doc)
    testing.expectf(t,strings.contains(doc,`"$page":"Shortcuts"`) && !strings.contains(doc,"pause_quit"),"%s",doc)
    serial.writer_reset(&out)
    testing.expect_value(t,ui_read(&p,shell,&out,"Shortcuts"),"")
    testing.expect(t,strings.contains(string(serial.writer_bytes(&out)),`"tracks":[120,"grow"]`))
    for part in ([?]string{`"row_tracks":[32,"grow"]`,`"row_span":2`,`"name":"return"`}) {
        testing.expectf(t,strings.contains(string(serial.writer_bytes(&out)),part),"%s",string(serial.writer_bytes(&out)))
    }
    matches,why:=asset_search(p.assets,"Shortcuts","ui","$page")
    testing.expect(t,why=="",why)
    testing.expect(t,len(matches.matches)==1 && matches.matches[0].node=="shortcut_button" && !matches.truncated)
    skipped,skip_error:=asset_search(p.assets,"Shortcuts","ui","$page",1)
    testing.expect(t,skip_error=="" && len(skipped.matches)==0 && skipped.next_offset==0)
    before:=slice.clone(file_bytes(&p,shell),context.temp_allocator)
    for patch in ([?]string{
        `[{"node":"shortcut_button","set":{"text":"changed"}},{"node":"Shortcuts","remove":true}]`,
        `{"node":"Shortcuts","move":"return"}`,
        `{"node":"Shortcuts","rename":"PauseHome"}`,
        `{"node":"shortcut_button","set":{"children":[]}}`,
        `{"node":"shortcut_button","set":{"back":true}}`,
        `{"node":"shortcut_button","set":{"nonexistent":"hidden"}}`,
    }) {
        _,bad:=ui_write(&p,shell,patch,patch=true)
        testing.expectf(t,bad!="" && slice.equal(before,file_bytes(&p,shell)),"refuse %s, got %s",patch,bad)
    }
    removed,why2:=ui_write(&p,shell,`[{"node":"shortcut_button","remove":true},{"node":"Shortcuts","remove":true}]`,patch=true)
    testing.expect(t,why2=="",why2)
    testing.expect_value(t,removed.removed,3)
}

@(test)
offline_character_defaults_survive_scene_and_prefab_writes :: proc(t:^testing.T) {
    root,engine,copied:=template_copy(t,"character")
    if !copied {return}
    context.allocator=context.temp_allocator
    input:=project.path(root,"character.json")
    for kind in ([]string{"Scene","Prefab"}) {
        path:=fmt.tprintf("arena/Walker.%s",strings.to_lower(kind))
        data:=fmt.tprintf(`{{"kind":%q,"entities":[{{"name":"Walker",`+
            `"components":{{"Character":{{"push_force":321}}}}}}]}}`,kind)
        if !testing.expect(t,os.write_entire_file(input,data)==nil) {return}
        written:=author_run("--project",root,"--engine",engine,"scene","write",path,input)
        if !testing.expect(t,written.code==0,written.err) {continue}
        types:asset.Types
        asset.types_init(&types)
        defer asset.types_destroy(&types)
        saved:asset.Scene
        disk:=project.path(root,"assets",path)
        if !testing.expect_value(t,asset.scene_load(&saved,&types,disk),asset.Error.None) {continue}
        defer asset.scene_destroy(&saved)
        Character :: struct {mass,push_force,gravity_scale,density,max_slope,up_speed:f32}
        ids:=asset.scene_ids(&saved)
        if !testing.expect_value(t,len(ids),1) {continue}
        v,found:=asset.scene_get(&saved,ids[0],"Character",Character)
        testing.expectf(t,found && v==Character{80,321,1,985,0.25*math.PI,math.PI},
                        "%s: %v",path,v)
    }
}

@(test)
a_generated_project_with_broken_code_and_no_library_can_patch_in_one_batch :: proc(t:^testing.T) {
    root,engine,copied:=template_copy(t,"portable")
    if !copied {return}
    context.allocator=context.temp_allocator
    _ = os.remove_all(project.path(root,".mirai"))
    game:=project.path(root,"game/score.odin")
    broken:=project.path(root,"game/broken.odin")
    testing.expect(t,os.write_entire_file(broken,`package game
broken :: proc() {missing()}
@(component) Unresolved :: struct {number:i32}
unresolved_default :: proc() -> Unresolved {return {42}}
`)==nil)
    testing.expect(t,os.write_entire_file(project.path(root,"game/unrelated.odin"),"package game\ninvalid :: proc( {")==nil)
    testing.expect(t,os.write_entire_file(game,"package game\n@(component) Score :: struct {points:i32}")==nil)
    cache:=project.path(root,".mirai/gen/world_schema.bin")
    testing.expect(t,!os.exists(cache))
    one,two:=project.path(root,"one.json"),project.path(root,"two.json")
    testing.expect(t,os.write_entire_file(one,`{"entities":[{"name":"Proof","components":{"Status":{"hits":17},"Interactable":{},"Camera":{},"View_Volume":{}}}]}`)==nil)
    testing.expect(t,os.write_entire_file(two,`{"entities":[{"name":"Proof","position":[2,4,8]}]}`)==nil)
    scene:="arena/main.scene"
    {
        lock,taken,_,_:=workspace.lock_take(workspace.writer_path(root),"other writer")
        if !testing.expect(t,taken) {return}
        defer workspace.lock_release(&lock)
        refused:=author_run("--project",root,"--engine",engine,"scene","patch",scene,one)
        testing.expect(t,refused.code!=0 && strings.contains(refused.err,"other writer"),refused.err)
    }
    multi:=author_run("--project",root,"--engine",engine,"scene","patch",scene,one,scene,two,"--dry-run")
    testing.expect(t,multi.code==2 && multi.out=="" && strings.contains(multi.err,"exactly one"),multi.err)
    changed:=author_run("--project",root,"--engine",engine,"scene","patch",scene,one,scene,two)
    if !testing.expect(t,changed.code==0,changed.err) {return}
    first:=file_bytes_at(root,".mirai/gen/world_schema.bin")
    if !testing.expect(t,len(first)>0) {return}
    opened,error:=project.open(root,engine,context.allocator)
    if !testing.expect(t,error.code==.None) {return}
    unused:Project
    warm:=scene_types(&unused,&opened,proc(_: ^project.Project) -> ([]u8,string) {
        return nil,"a warm read ran the generator"
    })
    testing.expect(t,warm=="",warm)
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    saved:asset.Scene
    disk:=project.path(root,"assets",scene)
    if !testing.expect_value(t,asset.scene_load(&saved,&types,disk),asset.Error.None) {return}
    defer asset.scene_destroy(&saved)
    found:=false
    for id,i in asset.scene_ids(&saved) {
        if asset.scene_entity(&saved,i).name!="Proof" {continue}
        v,has:=asset.scene_get(&saved,id,"Interactable",escene.Interactable)
        found=has && v==escene.INTERACTABLE_DEFAULT && v.enabled
        camera,view:=asset.scene_get(&saved,id,"Camera",erender.Camera)
        look,seen:=asset.scene_get(&saved,id,"View_Volume",erender.View_Volume)
        testing.expect(t,view && camera==erender.CAMERA_DEFAULT)
        testing.expect(t,seen && look==erender.VIEW_VOLUME_DEFAULT)
    }
    testing.expect(t,found,"the saved Interactable has the runtime default")
    testing.expect(t,os.write_entire_file(two,`{"entities":[{"name":"Proof","components":{"Unresolved":{}}}]}`)==nil)
    rejected:=author_run("--project",root,"--engine",engine,"scene","patch",scene,two)
    testing.expect(t,rejected.code!=0 && strings.contains(rejected.err,"Unresolved default offline"),rejected.err)
    got:=author_run("--project",root,"--engine",engine,"scene","read",scene,scene)
    testing.expect(t,got.code==0 && strings.count(got.out,"\n")==2 && strings.count(got.out,`"hits":17`)==2 && strings.count(got.out,`"Proof"`)==2,got.err)
    snapshot:=author_run("--project",root,"--engine",engine,"scene","read",scene)
    guard:struct {revision:string}
    if !testing.expect(t,snapshot.code==0 && serial.text_decode(snapshot.out,&guard,context.allocator,skip_unknown=true)=="" && guard.revision!="",snapshot.err) {return}
    dry:=author_run("--project",root,"--engine",engine,"scene","patch",scene,one,"--dry-run")
    preview:Apply_Result
    testing.expect(t,dry.code==0 && serial.text_decode(dry.out,&preview,context.temp_allocator)=="" &&
        len(preview.updated)==0 && len(preview.created)==0 && len(preview.deleted)==0,dry.out)
    testing.expect(t,os.write_entire_file(two,`{"entities":[{"name":"Proof","position":[3,4,8],"components":{"Status":{"hits":21}}}]}`)==nil)
    dry=author_run("--project",root,"--engine",engine,"scene","patch",scene,two,"--dry-run")
    testing.expect(t,dry.code==0 && serial.text_decode(dry.out,&preview,context.temp_allocator)=="" &&
        len(preview.updated)==1 && slice.equal(preview.components_changed,[]string{"Status","Transform"}),dry.out)
    current:=author_run("--project",root,"--engine",engine,"scene","patch",scene,two,"--revision",guard.revision)
    testing.expect(t,current.code==0,current.err)
    before,read:=os.read_entire_file(disk,context.allocator)
    for verb in ([]string{"patch","write"}) {
        conflict:=author_run("--project",root,"--engine",engine,"scene",verb,"--revision",guard.revision,scene,one)
        testing.expect(t,conflict.code!=0 && strings.contains(conflict.err,"revision changed"),conflict.err)
    }
    after,again:=os.read_entire_file(disk,context.allocator)
    testing.expect(t,read==nil && again==nil && slice.equal(before,after))
    prefab:=author_run("--project",root,"--engine",engine,"scene","read","player/Player.prefab")
    testing.expect(t,prefab.code==0 && strings.contains(prefab.out,`"kind":"Prefab"`),prefab.err)
    testing.expect(t,os.is_file(project.path(root,".mirai/registry.idx")) && !os.is_file(project.project_library(root,"editor")))
    extra:=project.path(root,"assets/extra.ui")
    for i in 0..<4 {
        switch i {
        case 1: testing.expect(t,os.write_entire_file(extra,`{"nodes":[]}`)==nil)
        case 2: testing.expect(t,os.write_entire_file(extra,`{"nodes": []}`)==nil)
        case 3: testing.expect(t,os.remove(extra)==nil)
        }
        p:Project
        if why:=project_open(&p,root,engine,false,true);!testing.expect(t,why=="",why) {return}
        defer project_close(&p)
        _,found:=asset.registry_find_path(&p.registry,"extra.ui")
        testing.expect_value(t,found,i==1 || i==2)
        testing.expect(t,p.registry.stats.reused>0 && p.registry.stats.opened==int(found))
    }
    testing.expect(t,os.write_entire_file(game,"package game\n@(component) Score :: struct {points:i32,rank:i32}")==nil)
    testing.expect(t,os.write_entire_file(one,`{"entities":[{"name":"Proof","components":{"Score":{"rank":42}}}]}`)==nil)
    refreshed:=author_run("--project",root,"--engine",engine,"scene","patch",scene,one)
    if !testing.expect(t,refreshed.code==0,refreshed.err) {return}
    schema:=file_bytes_at(root,".mirai/gen/world_schema.bin")
    testing.expect(t,!slice.equal(schema,first))
    testing.expect(t,os.write_entire_file(game,"package game\n@(component) Score :: struct {rank: }")==nil)
    saved_before_error:=file_bytes_at(root,"assets/arena/main.scene")
    invalid:=author_run("--project",root,"--engine",engine,"scene","patch",scene,two)
    testing.expect(t,invalid.code!=0 && strings.contains(invalid.err,"score.odin") &&
                   strings.contains(invalid.err,"syntax error") && strings.contains(invalid.err,"component"),invalid.err)
    testing.expect(t,slice.equal(saved_before_error,file_bytes_at(root,"assets/arena/main.scene")))
    failed,written:=build.generated_write(&opened,.Editor)
    testing.expect(t,!written && len(failed.errors)>0 && strings.contains(failed.errors[0],"score.odin"))
    testing.expect(t,slice.equal(schema,file_bytes_at(root,".mirai/gen/world_schema.bin")))
    testing.expect(t,os.write_entire_file(game,"package game\n@(component) Score :: struct {points:i32,rank:i32}")==nil)
    for cut in ([]int{0,len(schema)/2,len(schema)-1}) {
        p:Project
        _,problem:=scene_tables(&p,schema[:cut])
        testing.expect_value(t,problem,serial.Schema_Error.Truncated)
    }
    decoded:serial.Schema
    entries,_,problem:=core.world_schema_read(schema,&decoded)
    if !testing.expect_value(t,problem,serial.Schema_Error.None) {return}
    defaults:=0
    for e in entries {
        if e.library=="render" && (e.name=="Camera" || e.name=="View_Volume") ||
           e.library=="scene" && e.name=="Interactable" {
            testing.expectf(t,!e.default_unavailable && len(decoded.types[e.type].default)>0,"%s",e.name)
            defaults+=1
        }
    }
    testing.expect_value(t,defaults,3)
    old:serial.Writer
    serial.writer_init(&old)
    serial.schema_write(&old,&decoded)
    serial.write_varint(&old,1)
    testing.expect(t,os.write_entire_file(cache,serial.writer_bytes(&old))==nil)
    mismatch:=author_run("--project",root,"--engine",engine,"scene","read",scene)
    testing.expect(t,mismatch.code==0 && strings.contains(mismatch.out,`"rank":42`),mismatch.err)
    testing.expect(t,!os.is_file(project.project_library(root,"editor")))
}

// A component whose default needs compiled code, stored with an older layout, does not migrate
// offline: it is read as the file keeps it, and an edit of anything else leaves it there.
@(test)
a_component_that_cannot_migrate_offline_stops_only_its_own_edits :: proc(t:^testing.T) {
    root,engine,copied:=template_copy(t,"portable-stored")
    if !copied {return}
    context.allocator=context.temp_allocator
    game:=project.path(root,"game/score.odin")
    scene:="arena/main.scene"
    patch :: proc(root,engine,scene,document:string) -> Run_Result {
        file:=project.path(root,"patch.json")
        _=os.write_entire_file(file,document)
        return author_run("--project",root,"--engine",engine,"scene","patch",scene,file)
    }
    testing.expect(t,os.write_entire_file(game,"package game\n@(component) Unresolved :: struct {number:i32}")==nil)
    made:=patch(root,engine,scene,`{"entities":[{"name":"Proof","components":{"Unresolved":{"number":7}}},{"name":"Other"}]}`)
    if !testing.expect(t,made.code==0,made.err) {return}
    testing.expect(t,os.write_entire_file(game,`package game
@(component) Unresolved :: struct {number:i32,more:i32}
unresolved_default :: proc() -> Unresolved {return {42,compiled()}}
compiled :: proc() -> i32 {return 3}
`)==nil)
    edited:=patch(root,engine,scene,`{"entities":[{"name":"Other","position":[2,4,8]},{"name":"Proof","components":{"Status":{"hits":17}}}]}`)
    testing.expect(t,edited.code==0,edited.err)
    before:=file_bytes_at(root,"assets/arena/main.scene")
    refused:=patch(root,engine,scene,`{"entities":[{"name":"Proof","components":{"Unresolved":{"number":8}}}]}`)
    testing.expect(t,refused.code!=0 && strings.contains(refused.err,"Unresolved default offline"),refused.err)
    testing.expect(t,slice.equal(before,file_bytes_at(root,"assets/arena/main.scene")))
    got:=author_run("--project",root,"--engine",engine,"scene","read",scene)
    testing.expect(t,got.code==0 && strings.contains(got.out,`"Unresolved":{"number":7}`) && strings.contains(got.out,`"hits":17`),got.err)
}

// The defaults the engine declares are evaluated from its sources: a component stored with an older layout takes
// from them, offline, the fields it did not have, as the game gives them, and stops no edit of its scene.
@(test)
a_sky_of_an_older_layout_takes_its_new_fields_from_the_default_offline :: proc(t:^testing.T) {
    root,engine,copied:=template_copy(t,"portable-sky")
    if !copied {return}
    context.allocator=context.temp_allocator
    Sky :: struct {luminance,background:[3]f32,use_background:bool} // without tint, atmosphere, air nor from
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    scene,disk:="arena/old_sky.scene",project.path(root,"assets/arena/old_sky.scene")
    {
        old:asset.Scene
        if !testing.expect_value(t,asset.scene_init(&old,&types,base.Asset_Id{1,1}),asset.Error.None) {return}
        defer asset.scene_destroy(&old)
        for name,i in ([]string{"Sky","Sun"}) {
            _,error:=asset.scene_entity_add(&old,base.Entity_Id(i+1),0,name)
            testing.expect_value(t,error,asset.Error.None)
        }
        sky:=Sky{{1,2,3},{4,5,6},true}
        testing.expect_value(t,asset.scene_set(&old,1,"Sky",&sky),asset.Error.None)
        if !testing.expect_value(t,asset.scene_save(&old,disk),asset.Error.None) {return}
    }
    read:=author_run("--project",root,"--engine",engine,"scene","read",scene,"--entity","Sun")
    testing.expect(t,read.code==0 && strings.contains(read.out,`"Sun"`),read.err)
    // What the document shows of the sky is what it says over the default: none of the fields it lacks.
    whole:=author_run("--project",root,"--engine",engine,"scene","read",scene)
    testing.expect(t,whole.code==0 && strings.contains(whole.out,`"luminance":[1,2,3]`) &&
                   !strings.contains(whole.out,`"tint"`) && !strings.contains(whole.out,`"air"`),whole.out)
    file:=project.path(root,"patch.json")
    for document in ([]string{`{"entities":[{"name":"Sun","position":[2,4,8]}]}`,`{"entities":[{"name":"Sky","components":{"Sky":{"luminance":[7,8,9]}}}]}`}) {
        testing.expect(t,os.write_entire_file(file,document)==nil)
        patched:=author_run("--project",root,"--engine",engine,"scene","patch",scene,file)
        testing.expect(t,patched.code==0,patched.err)
    }
    saved:asset.Scene
    if !testing.expect_value(t,asset.scene_load(&saved,&types,disk),asset.Error.None) {return}
    defer asset.scene_destroy(&saved)
    want:=erender.SKY_DEFAULT
    want.luminance,want.background={7,8,9},{4,5,6}
    got,found:=asset.scene_get(&saved,1,"Sky",erender.Sky)
    testing.expectf(t,found && got==want,"%v",got)
}

@(test)
portable_engine_types_match_both_the_library_and_the_name :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    schema:serial.Schema
    serial.schema_init(&schema)
    entries:=make([dynamic]core.World_Schema_Entry)
    names:=[]string{"Camera","Material_Values","Hidden"}
    ids:=[]typeid{erender.Camera,erender.Material_Values,erender.Hidden}
    for id,i in ids {
        index,ok:=serial.schema_add_type_info(&schema,type_info_of(id))
        if !testing.expect(t,ok) {return}
        name:=names[i]
        for library in ([]string{"game","render"}) {
            append(&entries,core.World_Schema_Entry{library=library,name=name,type=index})
        }
    }
    w:serial.Writer
    serial.writer_init(&w)
    core.world_schema_write(&w,&schema,entries[:],123)
    p:Project
    stamp,error:=scene_tables(&p,serial.writer_bytes(&w))
    if !testing.expect(t,error==.None && stamp==123 && len(p.info.tables)==len(entries)) {return}
    for id,i in ids {
        testing.expect(t,p.info.tables[2*i].type==nil && component_listed(&p.info.tables[2*i]))
        testing.expect(t,p.info.tables[2*i+1].type==id)
    }
}

@(test)
scene_read_filters_and_round_trips_subtrees :: proc(t:^testing.T) {
    p:Project
    info:core.World_Info
    opened:=template_open(t,&p,"scene-filters",&info)
    if !opened {return}
    _,why:=scene_write(&p,"arena/filter.scene",`{"entities":[
        {"id":"0x0000000000000100","name":"Yard","position":[10,0,0],"children":[
            {"id":"0x0000000000000101","name":"Lamp_North","components":{"Point_Light":{"intensity":7},"Status":{"hits":2}},"children":[
                {"id":"0x0000000000000102","name":"Bulb_Top","visible":false}
            ]},
            {"id":"0x0000000000000103","name":"Crate_South","components":{"Status":{"hits":5}}}
        ]},
        {"id":"0x0000000000000200","name":"Tower","components":{"Mesh_Renderer":{"shape":"Sphere"}},"children":[
            {"id":"0x0000000000000201","name":"lamp_west","components":{"Point_Light":{"intensity":3}}}
        ]}
    ]}`)
    if !testing.expect(t,why=="",why) {return}
    on :: proc(p:^Project,args:..string) -> Run_Result {
        output,errors:=strings.builder_make(context.temp_allocator),strings.builder_make(context.temp_allocator)
        code:=project_run(p,.Scene,"read",args,strings.to_writer(&output),strings.to_writer(&errors))
        return {code,strings.to_string(output),strings.to_string(errors)}
    }
    cases:=[]struct{
        label:string,
        args:[]string,
        code:int,
        has:[]string,
        lacks:[]string,
    }{
        {"root by path",{"arena/filter.scene","--root","Yard"},0,
            {`"root":"Yard"`,`"revision":`,`"name":"Yard"`,`"name":"Lamp_North"`,`"name":"Bulb_Top"`,`"name":"Crate_South"`},
            {`"Tower"`,`"lamp_west"`}},
        {"root by id",{"arena/filter.scene","--root","0x0000000000000100"},0,
            {`"root":"0x0000000000000100"`,`"name":"Yard"`,`"name":"Lamp_North"`},
            {`"Tower"`}},
        {"entity by path",{"arena/filter.scene","--entity","Yard/Lamp_North"},0,
            {`"name":"Lamp_North"`,`"intensity":7`,`"hits":2`},
            {`"Bulb_Top"`,`"children"`,`"Crate_South"`,`"Tower"`,`"root":`}},
        {"entity by id",{"arena/filter.scene","--entity","0x0000000000000201"},0,
            {`"name":"lamp_west"`,`"intensity":3`},
            {`"Tower"`,`"Lamp_North"`}},
        {"name case-insensitive glob",{"arena/filter.scene","--name","*LAMP*"},0,
            {`"name":"Lamp_North"`,`"name":"lamp_west"`},
            {`"Yard"`,`"Bulb_Top"`,`"Crate_South"`,`"Tower"`}},
        {"name path glob",{"arena/filter.scene","--name","yard/*"},0,
            {`"name":"Lamp_North"`,`"name":"Bulb_Top"`,`"name":"Crate_South"`},
            {`"Tower"`,`"lamp_west"`}},
        {"component filter",{"arena/filter.scene","--component","Point_Light"},0,
            {`"name":"Lamp_North"`,`"name":"lamp_west"`},
            {`"Yard"`,`"Bulb_Top"`,`"Crate_South"`,`"Tower"`}},
        {"component hidden",{"arena/filter.scene","--component","Hidden"},0,
            {`"name":"Bulb_Top"`},
            {`"Lamp_North"`,`"Tower"`}},
        {"root plus component",{"arena/filter.scene","--root","Yard","--component","Point_Light"},0,
            {`"name":"Lamp_North"`},
            {`"lamp_west"`,`"Crate_South"`,`"Tower"`}},
        {"summary full",{"arena/filter.scene","--summary"},0,
            {`"path":"Yard"`,`"parent":null`,`"path":"Yard/Lamp_North"`,`"parent":"0x0000000000000100"`,`"Point_Light"`,`"Status"`,`"path":"Tower/lamp_west"`},
            {`"intensity"`,`"hits"`,`"position"`}},
        {"summary scoped to root",{"arena/filter.scene","--root","Yard","--summary"},0,
            {`"root":"Yard"`,`"path":"Yard/Lamp_North"`},
            {`"Tower"`,`"lamp_west"`,`"intensity"`}},
        {"conflict root and entity",{"arena/filter.scene","--root","Yard","--entity","Tower"},1,nil,nil},
        {"unknown root",{"arena/filter.scene","--root","Nobody"},1,nil,nil},
        {"unknown component",{"arena/filter.scene","--component","Nope"},1,nil,nil},
        {"missing flag value",{"arena/filter.scene","--root"},2,nil,nil},
    }
    for c in cases {
        res:=on(&p,..c.args)
        testing.expectf(t,res.code==c.code,"%s: expected code %d, got %d (err: %s)",c.label,c.code,res.code,res.err)
        if c.code!=0 {continue}
        for want in c.has {
            testing.expectf(t,strings.contains(res.out,want),"%s: missing %q in:\n%s",c.label,want,res.out)
        }
        for nope in c.lacks {
            testing.expectf(t,!strings.contains(res.out,nope),"%s: unexpected %q in:\n%s",c.label,nope,res.out)
        }
    }
    for filter in ([][]string{{"--name","*lamp*"},{"--component","Point_Light"},{"--entity","Yard/Lamp_North"}}) {
        flat:=on(&p,"arena/filter.scene",filter[0],filter[1])
        testing.expect(t,flat.code==0 && strings.contains(flat.out,`"filtered":true`),flat.err)
        _,refusal:=scene_write(&p,"arena/filter.scene",flat.out)
        testing.expect_value(t,refusal,"filtered scene read cannot be passed to scene write (use scene patch, or read a subtree with --root)")
        _,accepted:=scene_write(&p,"arena/filter.scene",flat.out,true)
        testing.expect_value(t,accepted,"")
        testing.expect(t,strings.contains(on(&p,"arena/filter.scene").out,"Bulb_Top"))
    }
    _,unsafe:=scene_write(&p,"arena/filter.scene",`{"filtered":true,"replace":true,"entities":[]}`,true)
    testing.expect(t,strings.contains(unsafe,"filtered scene read"))
    // Round-trip --root output directly into scene patch and scene write without disturbing siblings.
    subtree:=on(&p,"arena/filter.scene","--root","Yard")
    if !testing.expect(t,subtree.code==0,subtree.err) {return}
    edited,replaced:=strings.replace(subtree.out,`"intensity":7`,`"intensity":11`,1,context.temp_allocator)
    if !testing.expect(t,replaced) {return}
    _,patch_err:=scene_write(&p,"arena/filter.scene",edited,patch=true)
    testing.expect(t,patch_err=="",patch_err)
    after_patch:=on(&p,"arena/filter.scene","--entity","Yard/Lamp_North")
    testing.expectf(t,after_patch.code==0 && strings.contains(after_patch.out,`"intensity":11`),"%s %s",after_patch.out,after_patch.err)
    tower_kept:=on(&p,"arena/filter.scene","--entity","Tower/lamp_west")
    testing.expectf(t,tower_kept.code==0 && strings.contains(tower_kept.out,`"intensity":3`),"%s %s",tower_kept.out,tower_kept.err)
    edited2,replaced2:=strings.replace(edited,`"intensity":11`,`"intensity":15`,1,context.temp_allocator)
    if !testing.expect(t,replaced2) {return}
    _,write_err:=scene_write(&p,"arena/filter.scene",edited2,patch=false)
    testing.expect(t,write_err=="",write_err)
    after_write:=on(&p,"arena/filter.scene","--entity","Yard/Lamp_North")
    testing.expectf(t,after_write.code==0 && strings.contains(after_write.out,`"intensity":15`),"%s %s",after_write.out,after_write.err)
    tower_still:=on(&p,"arena/filter.scene","--entity","Tower/lamp_west")
    testing.expectf(t,tower_still.code==0 && strings.contains(tower_still.out,`"intensity":3`),"%s %s",tower_still.out,tower_still.err)
}

@(test)
author_writes_and_patches_accept_stdin_files_and_inline_json :: proc(t:^testing.T) {
    root,engine,copied:=template_copy(t,"stdin-dash")
    if !copied {return}
    run_stdin :: proc(stdin_text:string,args:..string) -> Run_Result {
        r:strings.Reader
        strings.reader_init(&r,stdin_text)
        output,errors:=strings.builder_make(context.temp_allocator),strings.builder_make(context.temp_allocator)
        code:=command(args,strings.to_writer(&output),strings.to_writer(&errors),build.world_schema_generate,strings.reader_to_stream(&r))
        return {code,strings.to_string(output),strings.to_string(errors)}
    }
    base_args:=[]string{"--project",root,"--engine",engine}
    call :: proc(base_args:[]string,stdin_text:string,args:..string) -> Run_Result {
        all:=make([dynamic]string,context.temp_allocator)
        append(&all,..base_args)
        append(&all,..args)
        return run_stdin(stdin_text,..all[:])
    }
    // scene write - creates a new scene from stdin.
    made:=call(base_args,`{"entities":[{"name":"FromStdin","position":[1,2,3]},{"name":"Gone","children":[{"name":"Child"}]}]}`,
        "scene","write","arena/from_stdin.scene","-")
    if !testing.expectf(t,made.code==0 && strings.contains(made.out,"made"),"%d %s %s",made.code,made.out,made.err) {return}
    // scene read + scene patch - --revision updates it via stdin.
    snap:=call(base_args,"","scene","read","arena/from_stdin.scene")
    guard:struct {revision:string}
    if !testing.expect(t,snap.code==0 && serial.text_decode(snap.out,&guard,context.temp_allocator,skip_unknown=true)=="" && guard.revision!="",snap.err) {return}
    dry:=call(base_args,`{"entities":[{"name":"FromStdin","position":[4,5,6]},
        {"name":"Gone","delete":true},{"name":"New"}]}`,
        "scene","patch","--dry-run","arena/from_stdin.scene","-","--revision",guard.revision)
    preview:Apply_Result
    if !testing.expect(t,dry.code==0 && serial.text_decode(dry.out,&preview,context.temp_allocator)=="",fmt.tprintf("%s %s",dry.err,dry.out)) {return}
    testing.expect(t,preview.dry_run && preview.revision==guard.revision)
    testing.expect(t,len(preview.created)==1 && preview.created[0].path=="New" && preview.created[0].id!="")
    testing.expect(t,len(preview.updated)==1 && preview.updated[0].path=="FromStdin" && slice.contains(preview.components_changed,"Transform"))
    testing.expect(t,len(preview.deleted)==2 && preview.deleted[1].path=="Gone/Child")
    invalid:=call(base_args,`{"entities":[{"name":"New"},{"name":"FromStdin","components":{"Bogus":{}}}]}`,
        "scene","patch","arena/from_stdin.scene","-","--dry-run")
    testing.expect(t,invalid.code==1 && strings.contains(invalid.err,"Bogus"),invalid.err)
    testing.expect_value(t,call(base_args,"","scene","read","arena/from_stdin.scene").out,snap.out)
    patched:=call(base_args,`{"entities":[{"name":"FromStdin","position":[4,5,6]}]}`,
        "scene","patch","arena/from_stdin.scene","-","--revision",guard.revision)
    if !testing.expectf(t,patched.code==0,"%d %s %s",patched.code,patched.out,patched.err) {return}
    check:=call(base_args,"","scene","read","arena/from_stdin.scene","--entity","FromStdin")
    decoded:struct {entities:[]struct{name:string,position:[3]f32}}
    testing.expectf(t,check.code==0 && serial.text_decode(check.out,&decoded,context.temp_allocator,skip_unknown=true)=="" && len(decoded.entities)==1 && decoded.entities[0].position==[3]f32{4,5,6},"%s %s",check.out,check.err)
    // ui write - creates a new .ui and ui patch - patches it via stdin.
    ui_made:=call(base_args,`{"nodes":[{"name":"panel","kind":"Box","children":[{"name":"title","kind":"Text","text":"Before"}]}]}`,
        "ui","write","hud/stdin.ui","-")
    if !testing.expectf(t,ui_made.code==0 && strings.contains(ui_made.out,"made"),"%d %s %s",ui_made.code,ui_made.out,ui_made.err) {return}
    ui_patched:=call(base_args,`[{"node":"title","set":{"text":"After"}}]`,
        "ui","patch","hud/stdin.ui","-")
    if !testing.expectf(t,ui_patched.code==0,"%d %s %s",ui_patched.code,ui_patched.out,ui_patched.err) {return}
    ui_read_res:=call(base_args,"","ui","read","hud/stdin.ui")
    testing.expectf(t,ui_read_res.code==0 && strings.contains(ui_read_res.out,`"text":"After"`),"%s %s",ui_read_res.out,ui_read_res.err)
    file:=project.path(root,"document.json",allocator=context.temp_allocator)
    for c in ([]struct{verb,doc:string}{
        {"write",`{"nodes":[{"name":"title","kind":"Text","text":"First"}]}`},
        {"patch",`[{"node":"title","set":{"text":"Last"}}]`},
    }) {
        testing.expect(t,os.write_entire_file(file,transmute([]u8)c.doc)==nil)
        result:=call(base_args,"","ui",c.verb,"hud/file.ui","--file",file)
        testing.expect(t,result.code==0,result.err)
    }
    testing.expect(t,strings.contains(call(base_args,"","ui","read","hud/file.ui").out,`"text":"Last"`))
    scene_file:="arena/file.scene"
    testing.expect(t,os.write_entire_file(file,`{"entities":[{"name":"Before"}]}`)==nil)
    scene_made:=call(base_args,"","scene","write",scene_file,"--file",file)
    testing.expect(t,scene_made.code==0,scene_made.err)
    added:=call(base_args,"","scene","patch",scene_file,`{"entities":[{"name":"Added"}]}`)
    testing.expect(t,added.code==0,added.err)
    scene_text:=call(base_args,"","scene","read",scene_file)
    testing.expect(t,strings.contains(scene_text.out,"Added") && strings.contains(scene_text.out,"Before"),scene_text.err)

    table:="data/fruit.records"
    testing.expect(t,os.write_entire_file(file,`{"columns":[{"name":"cost","kind":"int"}]}`)==nil)
    inline:=call(base_args,"","records","create","data/inline.records",`{"type":"Inline"}`)
    testing.expectf(t,inline.code==0,"%s",inline.err)
    created:=call(base_args,"","records","create",table,file)
    if !testing.expect(t,created.code==0,created.err) {return}
    rows:=call(base_args,"","records","write",table,`{"rows":[{"name":"Pear","values":{"cost":4}}]}`)
    testing.expect(t,rows.code==0,rows.err)
    testing.expect(t,os.write_entire_file(file,`{"rows":[{"name":"Pear","values":{"cost":7}}]}`)==nil)
    changed:=call(base_args,"","records","patch",table,"--file",file)
    testing.expect(t,changed.code==0,changed.err)
    read:=call(base_args,"","records","read",table)
    fruit:struct {rows:[]struct {values:struct {cost:int}}}
    testing.expect(t,read.code==0 && serial.text_decode(read.out,&fruit,context.temp_allocator,skip_unknown=true)=="" &&
        len(fruit.rows)==1 && fruit.rows[0].values.cost==7,read.out)
    from_pipe:=call(base_args,`{"rows":[]}`,"records","write",table,"-")
    testing.expect(t,from_pipe.code==0,from_pipe.err)

    // Duplicate '-' in one batch is refused cleanly.
    dup:=call(base_args,`{"entities":[]}`,"scene","patch","arena/from_stdin.scene","-","arena/from_stdin.scene","-")
    testing.expectf(t,dup.code==2 && strings.contains(dup.err,"stdin '-' can only be used once"),"%d %s",dup.code,dup.err)
}
