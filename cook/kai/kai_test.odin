package kai_assets

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:asset"
import "mirai:cook/cache"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:store"
import vcs "mirai:kai"

@(private="file") Test_Transform :: struct {position:[3]f32,rotation:quaternion128,scale:[3]f32}
@(private="file") Test_Light :: struct {color:[3]f32,intensity:f32,range:f32}
@(private="file") ROOT :: base.Entity_Id(0x10)
@(private="file") LAMP :: base.Entity_Id(0x20)

// The bytes of the scene every side starts from, with what change makes to it.
@(private="file")
scene_file :: proc(t:^testing.T,types:^asset.Types,change:proc(scene:^asset.Scene)=nil,kind:=asset.KIND_SCENE) -> []u8 {
    scene:asset.Scene
    testing.expect_value(t,asset.scene_init(&scene,types,{0x61,0x62},kind=kind),asset.Error.None)
    defer asset.scene_destroy(&scene)
    asset.scene_entity_add(&scene,ROOT,0,"Root")
    asset.scene_entity_add(&scene,LAMP,ROOT,"Lamp")
    for id in ([]base.Entity_Id{ROOT,LAMP}) {
        value:=Test_Transform{rotation=1,scale={1,1,1}}
        asset.scene_set(&scene,id,"Transform",&value)
    }
    light:=Test_Light{{1,1,1},3,10}
    asset.scene_set(&scene,LAMP,"Light",&light)
    if change!=nil {change(&scene)}
    bytes,e:=asset.scene_bytes(&scene,context.temp_allocator)
    testing.expect_value(t,e,asset.Error.None)
    return bytes
}

@(private="file")
tree_with :: proc(t:^testing.T,s:^store.Store,bytes:[]u8,path:string) -> store.Hash {
    address,e:=store.put(s,bytes)
    testing.expect_value(t,e,store.Error.None)
    root,f:=vcs.tree_build(s,{vcs.File{path=path,kind=.File,address=address,size=u64(len(bytes))}})
    testing.expect_value(t,f,vcs.Error.None)
    return root
}

@(test)
a_scene_merges_by_field_through_the_driver :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"cook-kai");if folder=="" {return}
    s,e:=store.open(strings.concatenate({folder,"/store"},context.temp_allocator))
    if !testing.expect_value(t,e,store.Error.None) {return}
    defer store.close(&s)
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)

    for kind in ([]asset.Fourcc{asset.KIND_SCENE,asset.KIND_PREFAB}) {
        path:="assets/lamp.prefab" if kind==asset.KIND_PREFAB else "assets/level.scene"
        origin:=scene_file(t,&types,kind=kind)
        ours:=scene_file(t,&types,proc(scene:^asset.Scene) {
            moved:=Test_Transform{position={5,0,0},rotation=1,scale={1,1,1}}
            asset.scene_set(scene,LAMP,"Transform",&moved)
        },kind)
        theirs:=scene_file(t,&types,proc(scene:^asset.Scene) {
            brighter:=Test_Light{{1,1,1},7,10}
            asset.scene_set(scene,LAMP,"Light",&brighter)
        },kind)

        d:=Asset_Driver{types=&types}
        drivers:=[1]vcs.Driver{driver(&d)}
        testing.expect(t,vcs.drivers_merge_file(drivers[:],path,ours))
        testing.expect(t,!vcs.drivers_merge_file(drivers[:],"bad.scene",ours[:len(ours)/2]))
        m:=vcs.Merger{s=&s,drivers=drivers[:]}
        root,merge_error:=vcs.tree_merge3(&m,tree_with(t,&s,origin,path),tree_with(t,&s,ours,path),tree_with(t,&s,theirs,path))
        testing.expect_value(t,merge_error,vcs.Error.None)
        totals,_:=vcs.tree_totals(&s,root)
        testing.expect_value(t,totals.conflicts,0)

        files:=make([dynamic]vcs.File,context.temp_allocator)
        testing.expect_value(t,vcs.tree_files(&s,root,&files,context.temp_allocator),vcs.Error.None)
        if !testing.expect_value(t,len(files),1) {return}
        merged_bytes,_:=vcs.file_bytes(&s,files[0].address,context.temp_allocator)
        merged:asset.Scene
        testing.expect_value(t,asset.scene_read(&merged,&types,merged_bytes),asset.Error.None)
        defer asset.scene_destroy(&merged)
        testing.expect_value(t,merged.doc.kind,kind)
        transform,_:=asset.scene_get(&merged,LAMP,"Transform",Test_Transform)
        light,_:=asset.scene_get(&merged,LAMP,"Light",Test_Light)
        testing.expect(t,transform.position==[3]f32{5,0,0},"ours moved the lamp")
        testing.expect_value(t,light.intensity,7)

        // Both moved the lamp apart: a conflict, written with ours where they disagree.
        apart:=scene_file(t,&types,proc(scene:^asset.Scene) {
            moved:=Test_Transform{position={0,9,0},rotation=1,scale={1,1,1}}
            asset.scene_set(scene,LAMP,"Transform",&moved)
        },kind)
        conflicted,_:=vcs.tree_merge3(&m,tree_with(t,&s,origin,path),tree_with(t,&s,ours,path),tree_with(t,&s,apart,path))
        totals,_=vcs.tree_totals(&s,conflicted)
        testing.expect_value(t,totals.conflicts,1)
    }
}

// Rows of one table that name rows of another by what they hold, which a
// merge of rows does not follow. Ours removed what theirs then names: the
// merge breaks the rules of the kind, and the file conflicts whole as ours had
// it. What each side changed in a table of its own goes together.
@(test)
a_merge_that_breaks_its_kind_conflicts_as_ours :: proc(t:^testing.T) {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    skeleton :: proc(t:^testing.T,types:^asset.Types,bones:[]asset.Skeleton_Bone,sockets:[]asset.Skeleton_Socket={}) -> []u8 {
        doc:asset.Document
        if !testing.expect_value(t,asset.skeleton_document(&doc,types,{id={0x5e1,1},bones=bones,sockets=sockets},context.temp_allocator),asset.Error.None) {return nil}
        bytes,e:=asset.document_bytes(&doc,context.temp_allocator)
        testing.expect_value(t,e,asset.Error.None)
        return bytes
    }
    texts :: proc(t:^testing.T,types:^asset.Types,languages:[]string,keys:[]string,entries:[]asset.String_Entry,text:string) -> []u8 {
        rows:=make([]asset.String_Language,len(languages),context.temp_allocator)
        for code,at in languages {asset.text_set(rows[at].code[:],code)}
        names:=make([]asset.String_Key,len(keys),context.temp_allocator)
        for name,at in keys {asset.text_set(names[at].name[:],name)}
        bytes,e:=asset.strings_bytes(types,{id={0x5e2,1},languages=rows,keys=names,entries=entries,text=transmute([]u8)text},context.temp_allocator)
        testing.expect_value(t,e,asset.Error.None)
        return bytes
    }
    bones:=[2]asset.Skeleton_Bone{{parent=-1,rotation=1,scale={1,1,1}},{parent=0,rotation=1,scale={1,1,1}}}
    asset.text_set(bones[0].name[:],"root");asset.text_set(bones[0].path[:],"root");bones[0].target=base.name_hash("root")
    asset.text_set(bones[1].name[:],"arm");asset.text_set(bones[1].path[:],"root/arm");bones[1].target=base.name_hash("root/arm")
    socket:=asset.Skeleton_Socket{bone=bones[1].path,offset={rotation=1,scale={1,1,1}}};asset.text_set(socket.name[:],"hand")
    raised:=bones
    raised[1].translation[1]=2
    one:=[]asset.String_Entry{{key=0,language=0,offset=0,length=1}}
    two:=[]asset.String_Entry{{key=0,language=0,offset=0,length=1},{key=1,language=0,offset=1,length=1}}

    Case :: struct {name:string,origin,breaks,theirs,own:[]u8,merged:[2][2]string}
    cases:=[]Case{
        {"skeleton",
            skeleton(t,&types,bones[:]),
            skeleton(t,&types,bones[:1]),                     // ours removed the arm
            skeleton(t,&types,bones[:],{socket}),             // theirs hung the hand from it
            skeleton(t,&types,raised[:]),                     // ours raised the arm
            {{"bones[1].translation[1]","2"},{"sockets[0].name",`"hand"`}}},
        {"strings",
            texts(t,&types,{"en"},{"a","b"},one,"A"),
            texts(t,&types,{"en"},{"a"},one,"A"),             // ours removed the key b
            texts(t,&types,{"en"},{"a","b"},two,"AB"),        // theirs gave it a text
            texts(t,&types,{"en-US"},{"a","b"},one,"A"),      // ours renamed the language
            {{"languages[0].code",`"en-US"`},{"entries[1].key","1"}}},
    }
    d:=Asset_Driver{types=&types}
    drivers:=[1]vcs.Driver{driver(&d)}
    out:=make([dynamic]u8,context.temp_allocator)
    for c in cases {
        input:=vcs.Driver_Input{path="assets/a",base=c.origin,ours=c.breaks,theirs=c.theirs,has_base=true}
        result:=vcs.drivers_merge(drivers[:],&input,&out)
        testing.expectf(t,result==.Conflicted && string(out[:])==string(c.breaks),"%s: a merge that breaks it conflicts as ours: %v",c.name,result)

        input.ours=c.own
        result=vcs.drivers_merge(drivers[:],&input,&out)
        if !testing.expectf(t,result==.Resolved,"%s: tables of its own merge: %v",c.name,result) {continue}
        doc:asset.Document
        if !testing.expectf(t,asset.document_read(&doc,out[:],context.temp_allocator)==.None,"%s: the merge reads",c.name) {continue}
        for pair in c.merged {
            got:=value_text(&doc,pair[0],context.temp_allocator)
            testing.expectf(t,got==pair[1],"%s: %s is %s, not %q",c.name,pair[0],pair[1],got)
        }
    }
}

// A file two commits edited apart is a conflict the working copy holds: the
// status lists it and a resolve its fields, and it resolves by one side
// whole, field by field, or as it was edited by hand. Each leaves no
// conflict, and an undo opens it again.
@(test)
a_conflict_shows_in_the_status_and_resolves_by_side_field_or_edit :: proc(t:^testing.T) {
    FILE :: "assets/level.scene"
    folder:=base.test_folder(t,"cook-kai-resolve");if folder=="" {return}
    s,e:=store.open(strings.concatenate({folder,"/store"},context.temp_allocator))
    if !testing.expect_value(t,e,store.Error.None) {return}
    defer store.close(&s)
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    root:=strings.concatenate({folder,"/game"},context.temp_allocator)
    put :: proc(t:^testing.T,root:string,bytes:[]u8) {
        full:=strings.concatenate({root,"/",FILE},context.temp_allocator)
        os.make_directory_all(strings.concatenate({root,"/assets"},context.temp_allocator))
        testing.expect(t,os.write_entire_file(full,bytes)==nil)
        old:=time.time_add(time.now(),-time.Hour)
        os.change_times(full,old,old)
    }
    lamp :: proc(t:^testing.T,types:^asset.Types,root:string) -> (position:[3]f32,intensity:f32) {
        bytes,_:=os.read_entire_file(strings.concatenate({root,"/",FILE},context.temp_allocator),context.temp_allocator)
        scene:asset.Scene
        if !testing.expect_value(t,asset.scene_read(&scene,types,bytes),asset.Error.None) {return}
        defer asset.scene_destroy(&scene)
        transform,_:=asset.scene_get(&scene,LAMP,"Transform",Test_Transform)
        light,_:=asset.scene_get(&scene,LAMP,"Light",Test_Light)
        return transform.position,light.intensity
    }
    put(t,root,scene_file(t,&types))
    p:Project
    if !testing.expect_value(t,project_create(&p,root,&s,&types),vcs.Error.None) {return}
    defer project_close(&p)
    w:=&p.workspace
    origin,_:=working_new(w,nil,"origin",nil)
    // Ours moves the lamp; theirs moves it elsewhere and brightens it.
    edits:=[2]proc(scene:^asset.Scene){
        proc(scene:^asset.Scene) {
            moved:=Test_Transform{position={5,0,0},rotation=1,scale={1,1,1}}
            asset.scene_set(scene,LAMP,"Transform",&moved)
        },
        proc(scene:^asset.Scene) {
            moved:=Test_Transform{position={0,9,0},rotation=1,scale={1,1,1}}
            asset.scene_set(scene,LAMP,"Transform",&moved)
            brighter:=Test_Light{{1,1,1},7,10}
            asset.scene_set(scene,LAMP,"Light",&brighter)
        },
    }
    sides:[2]vcs.Revision
    for edit,k in edits {
        working_new(w,{origin},"",nil)
        put(t,root,scene_file(t,&types,edit))
        working_new(w,nil,"",nil,closing="a side")
        sides[k],_=revision_find(w,"@-")
    }
    _,me:=working_new(w,sides[:],"",nil)
    testing.expect_value(t,me,vcs.Error.None)

    Case :: struct {name:string,whole:Resolve_Whole,theirs,edited:bool,position:[3]f32,intensity:f32}
    cases:=[]Case{
        {"ours whole",.Ours,false,false,{5,0,0},3},
        {"theirs whole",.Theirs,false,false,{0,9,0},7},
        {"the field takes theirs",.Fields,true,false,{0,9,0},7},
        {"the field keeps ours",.Fields,false,false,{5,0,0},7},
        {"as edited by hand",.Fields,false,true,{0,0,0},3},
    }
    in_conflict :: proc(w:^vcs.Workspace) -> bool {
        rows:=make([dynamic]Changed,context.temp_allocator)
        if changes(w,vcs.repo_working(&w.repo),&rows)!=.None {return false}
        for x in rows {
            if x.path==FILE && x.mark=='C' {return true}
        }
        return false
    }
    for c in cases {
        list:=make([dynamic]Conflict_View,context.temp_allocator)
        testing.expect_value(t,conflicts(w,&types,&list),vcs.Error.None)
        if !testing.expectf(t,in_conflict(w) && len(list)==1 && list[0].path==FILE && list[0].asset && len(list[0].fields)==1 && list[0].fields[0].kind==.Value && strings.contains(list[0].fields[0].path,"Transform"),"%s: the status lists the file in conflict, and a resolve the field: %v",c.name,list[:]) {return}
        picked:=[1]string{list[0].fields[0].path}
        ask:=Resolve{file=FILE,whole=c.whole,mark=c.edited,fields=c.whole==.Fields && !c.edited}
        if c.theirs {ask.theirs=picked[:]}
        if c.edited {put(t,root,scene_file(t,&types))}
        left:=make([dynamic]Conflict_View,context.temp_allocator)
        why:string
        resolved,re:=resolve(w,&types,ask,&left,&why)
        position,intensity:=lamp(t,&types,root)
        totals,_:=vcs.tree_totals(w.repo.s,w.state.tree)
        testing.expectf(t,re==.None && resolved==1 && len(left)==0 && position==c.position && intensity==c.intensity,"%s: %v %q, the lamp at %v with %v",c.name,re,why,position,intensity)
        testing.expectf(t,len(w.state.conflicts)==0 && totals.conflicts==0 && !in_conflict(w),"%s: no conflict is left",c.name)
        _,ue:=undo(w,nil,1,"",nil)
        testing.expectf(t,ue==.None && len(w.state.conflicts)==1,"%s: an undo opens the conflict again: %v",c.name,ue)
    }

    // What a resolve is asked wrong changes nothing and says what to give: the
    // fields in conflict for one that is none of them. A file alone, or
    // nothing, lists and changes nothing either.
    listed:=make([dynamic]Conflict_View,context.temp_allocator)
    testing.expect_value(t,conflicts(w,&types,&listed),vcs.Error.None)
    field:=listed[0].fields[0].path
    Refusal :: struct {name:string,ask:Resolve,says:string}
    refusals:=[]Refusal{
        {"a field that is no conflict of the file",{file=FILE,theirs={"entities[0].nope"}},field},
        {"a file that is not in conflict",{file="assets/nowhere.scene",whole=.Ours},"not in conflict"},
        {"a side and mark",{file=FILE,whole=.Ours,mark=true},"one way"},
        {"a side and fields",{file=FILE,whole=.Theirs,theirs={field}},"one way"},
        {"a side with no file",{whole=.Theirs},"one way"},
        {"all with no side",{all=true},"one way"},
        {"all with a file",{file=FILE,whole=.Ours,all=true},"one way"},
        {"a file alone",{file=FILE},""},
        {"nothing",{},""},
    }
    for x in refusals {
        op:=w.repo.op
        before,_:=os.read_entire_file(strings.concatenate({root,"/",FILE},context.temp_allocator),context.temp_allocator)
        left:=make([dynamic]Conflict_View,context.temp_allocator)
        why:string
        resolved,re:=resolve(w,&types,x.ask,&left,&why)
        after,_:=os.read_entire_file(strings.concatenate({root,"/",FILE},context.temp_allocator),context.temp_allocator)
        if x.says=="" {
            testing.expectf(t,re==.None && len(left)==1 && left[0].path==FILE && len(left[0].fields)==1,"%s lists the file and its fields: %v %q %v",x.name,re,why,left[:])
        } else {
            testing.expectf(t,re==.Invalid_Argument && strings.contains(why,x.says),"%s is refused, saying %q: %v %q",x.name,x.says,re,why)
        }
        testing.expectf(t,resolved==0 && w.repo.op==op && len(w.state.conflicts)==1 && string(before)==string(after),"%s changes nothing",x.name)
    }
    left:=make([dynamic]Conflict_View,context.temp_allocator)
    why:string
    resolved,ae:=resolve(w,&types,{whole=.Theirs,all=true},&left,&why)
    testing.expect(t,ae==.None && resolved==1 && len(left)==0 && len(w.state.conflicts)==0,"every file in conflict takes one side")
}

// One comparison of bytes in memory for Kai and live proposals: the kind each
// pair is, and a text's rows bounded by the limits each caller gives.
@(test)
detail_bytes_tells_the_kind_and_bounds_a_text :: proc(t:^testing.T) {
    long:=strings.repeat("é",DETAIL_LINE,context.temp_allocator)
    big:=make([]u8,DETAIL_BYTES+1,context.temp_allocator)
    Case :: struct {old,new:string,big:bool,text:Detail_Text,error:vcs.Error,kind:Detail_Kind,rows:int,cut:int,first:string}
    cases:=[]Case{
        {old="a\nb\n",new="a\nc\n",text=DETAIL_TEXT,kind=.Text,rows=3,first="a"},
        {new="x\x00y",text=DETAIL_TEXT,kind=.Binary},
        {old="\xff\xfe",new="text",text=DETAIL_TEXT,kind=.Binary},
        {big=true,text=DETAIL_TEXT,kind=.Oversized},
        {new=long,text=DETAIL_TEXT,kind=.Text,rows=1,first=long[:DETAIL_LINE]},
        {new=long,text={rows=8,line=3,lines=8},kind=.Text,rows=1,first="é"},
        {new="1\n2\n3\n",text={rows=2,line=8,lines=8},kind=.Text,rows=2,cut=1,first="1"},
        {new="1\n2\n3\n",text={rows=8,line=8,lines=2},error=.Too_Large},
        {new="x",text={rows=-1},error=.Invalid_Argument},
        {new="x",text={rows=1,line=-1},error=.Invalid_Argument},
    }
    for c,i in cases {
        out:File_Detail
        sides:=[2][]u8{transmute([]u8)c.old,c.big?big:transmute([]u8)c.new}
        if c.old=="" {sides[0]=nil}
        testing.expectf(t,detail_bytes(sides,c.text,&out)==c.error,"case %d",i)
        if c.error!=.None {continue}
        testing.expectf(t,out.kind==c.kind && len(out.rows)==c.rows && out.cut==c.cut,"case %d: %v %d rows, %d cut",i,out.kind,len(out.rows),out.cut)
        if c.rows>0 {testing.expectf(t,out.rows[0].text==c.first,"case %d: %q",i,out.rows[0].text)}
    }
}

@(test)
ddc_requires_matching_toolchain_namespace_and_asset_id :: proc(t:^testing.T) {
    scope:=toolchain_hash()
    testing.expect_value(t,toolchain_hash(),scope)
    testing.expect(t,scope!={} && cache_key(scope,"cache-textures","x")!=
                     cache_key({},"cache-textures","x"))
    s,e:=store.open(base.test_folder(t,"ddc-asset"))
    if !testing.expect_value(t,e,store.Error.None) {return}
    defer store.close(&s)
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    doc:asset.Document
    pixels:[64]u8
    mips:=[1][]u8{pixels[:]}
    if !testing.expect_value(t,asset.texture_document(&doc,&types,
        {id=cache.id(123,4),width=4,height=4,format=.RGBA8,mips=mips[:]}),asset.Error.None) {return}
    defer asset.document_destroy(&doc)
    bytes,_:=asset.document_bytes(&doc,context.temp_allocator)
    a,ae:=asset.object_put(&s,bytes)
    testing.expect_value(t,ae,asset.Error.None)
    store.commit(&s)
    name:=fmt.tprintf("%016x-%016x",123,base.hash_combine(4,cache.RESULTS_VERSION))
    for ns in ([]string{"cache-textures","cache-meshes","cache-code","cache-shader-binary",
                        "cache-executables","cache-scripts","cache-textures-code"}) {
        refs:=Peer_Refs{ns,{name,"stale"}}
        testing.expect_value(t,peer_accept(&refs,0,&s,a),ns=="cache-textures")
        testing.expect(t,!peer_accept(&refs,1,&s,a))
    }
}

// The checkout of a plugin from git the manifest names is git's, as the
// project's .gitignore says, and .mirai is the engine's: a workspace over the
// project tracks the project's own plugins and never what each machine makes,
// whatever its list says. The list of a new project says .mirai too, for who
// opens it with a kai that is not Mirai's.
@(test)
a_workspace_leaves_out_the_checkouts_of_plugins_from_git :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-git-plugins")
    if folder=="" {return}
    s,oe:=store.open(strings.concatenate({folder,"/store"},context.temp_allocator))
    if !testing.expect_value(t,oe,store.Error.None) {return}
    defer store.close(&s)
    root:=strings.concatenate({folder,"/game"},context.temp_allocator)
    m:=project.manifest_default("Game")
    base.text_set(m.sources[0].name[:],"unreal")
    base.text_set(m.sources[0].url[:],"https://example.com/unreal.git")
    base.text_set(m.sources[0].commit[:],"e0509415e4a0e0509415e4a0e0509415e4a0e050")
    for file in ([?][2]string{
        {project.PROJECT_FILE,project.manifest_text(&m,context.temp_allocator)},
        {"assets/readme.txt","the game\n"},
        {vcs.IGNORE_FILE,"# nothing more\n"},
        {".mirai/cache/made","by the engine\n"},
        {"plugins/unreal/plugin.mirai","{\"name\": \"unreal\"}\n"},
        {"plugins/unreal/runtime/unreal.odin","package unreal\n"},
        {"plugins/unreal_tools/plugin.mirai","{\"name\": \"unreal_tools\"}\n"},
        {"plugins/mine/plugin.mirai","{\"name\": \"mine\"}\n"},
    }) {
        path:=strings.concatenate({root,"/",file[0]},context.temp_allocator)
        _=os.make_directory_all(path[:strings.last_index_byte(path,'/')])
        testing.expect(t,os.write_entire_file(path,file[1])==nil,file[0])
    }
    p:Project
    if !testing.expect_value(t,project_create(&p,root,&s),vcs.Error.None) {return}
    defer project_close(&p)
    w:=&p.workspace
    c,ce:=vcs.commit_get(w.repo.s,vcs.repo_working(&w.repo),context.temp_allocator)
    if !testing.expect_value(t,ce,vcs.Error.None) {return}
    files:=make([dynamic]vcs.File,context.temp_allocator)
    testing.expect_value(t,vcs.tree_files(w.repo.s,c.tree,&files,context.temp_allocator),vcs.Error.None)
    paths:=make([dynamic]string,context.temp_allocator)
    for f in files {append(&paths,f.path)}
    testing.expectf(t,slice.equal(paths[:],[]string{".kaiignore","assets/readme.txt","plugins/mine/plugin.mirai","plugins/unreal_tools/plugin.mirai","project.mirai"}),"what each machine makes is left out: %v",paths)
    testing.expect_value(t,project_title(root),"Game")

    fresh:=strings.concatenate({folder,"/fresh"},context.temp_allocator)
    testing.expect(t,os.make_directory(fresh)==nil)
    other:Project
    if !testing.expect_value(t,project_create(&other,fresh,&s),vcs.Error.None) {return}
    defer project_close(&other)
    list,_:=os.read_entire_file(strings.concatenate({fresh,"/",vcs.IGNORE_FILE},context.temp_allocator),context.temp_allocator)
    testing.expect(t,strings.has_suffix(string(list),"\n/.mirai/\n"),string(list))
}
