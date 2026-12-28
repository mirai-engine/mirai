package build

import "core:mem"
import "core:os"
import "core:testing"
import "mirai:cook/workspace"
import "mirai:kai"
import ka "mirai:cook/kai"
import "core:fmt"
import "mirai:kai/remote"
import "mirai:std/subprocess"
import "core:time"
import "mirai:online"
import "mirai:project"
import "mirai:std/base"
import "mirai:store"

@(private="file")
store_at :: proc(t:^testing.T,s:^store.Store,path:string) -> bool {
    e:store.Error
    s^,e=store.open(path)
    return testing.expect_value(t,e,store.Error.None)
}

// Writes the files of the folder at tree, all of which s has, as an installation does.
@(private="file")
folder_write :: proc(t:^testing.T,s:^store.Store,tree:store.Hash,entry,dest:string,loc:=#caller_location) -> bool {
    p,e:=release_plan(s,tree,entry,nil)
    if !testing.expect_value(t,e,Release_Pack_Error.None,loc) {return false}
    return testing.expect_value(t,release_rebuild(s,&p,dest),Release_Pack_Error.None,loc)
}

@(test)
release_round_trip_matches_shipped_bytes_and_fingerprint :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=base.test_folder(t,"release")
    s:store.Store
    if !store_at(t,&s,project.path(root,"store")) {return}
    defer store.close(&s)
    ship:=project.path(root,"ship")
    testing.expect(t,os.make_directory_all(project.path(ship,".mirai/cache"))==nil)
    m:=project.manifest_default("Pilot")
    testing.expect(t,project.manifest_write(project.path(ship,"project.mirai"),&m).code==.None)
    name:="Pilot"+project.EXECUTABLE_SUFFIX
    testing.expect(t,os.write_entire_file(project.path(ship,name),"game",os.perm(0o755))==nil)
    asset:=project.path(ship,".mirai/cache/data")
    bytes:=make([]u8,130001)
    bytes[130000]=42
    testing.expect(t,os.write_entire_file(asset,bytes)==nil && os.write_entire_file(project.path(ship,"empty"),"")==nil)
    info,e:=release_pack_dir(&s,ship)
    if !testing.expect_value(t,e,Release_Pack_Error.None) {return}
    testing.expect(t,info.entry_path==name && info.file_count==4 && info.bytes>130005 && info.stored>0 && info.stored<info.bytes)
    cwd,_:=os.get_working_directory(context.allocator)
    relative,rel_err:=os.get_relative_path(cwd,ship,context.allocator)
    if rel_err!=nil {relative=ship} // The system temp folder can be on a different drive.
    other,e2:=release_pack_dir(&s,relative)
    testing.expect(t,e2==.None && other==info)
    // As a commit of Kai has the same files.
    entry,te:=kai.tree_entry(&s,info.tree,".mirai/cache/data")
    address,_,pe:=kai.file_put(&s,asset)
    testing.expect(t,te==.None && pe==.None && entry.address==address)
    fingerprint,ok:=release_inputs_fingerprint(ship)
    testing.expect(t,ok && fingerprint==info.tree)
    dest:=release_install_dir(root,"pilot","v1")
    if !folder_write(t,&s,info.tree,name,dest) {return}
    installed:=project.path(dest,name)
    game,_:=os.read_entire_file(installed,context.allocator)
    testing.expect_value(t,string(game),"game")
    when ODIN_OS!=.Windows {
        stat,_:=os.lstat(installed,context.temp_allocator)
        testing.expect(t,stat.mode&os.Permissions_All==os.perm(0o755))
        manifest_stat,_:=os.lstat(project.path(dest,"project.mirai"),context.temp_allocator)
        testing.expect(t,manifest_stat.mode&{.Execute_User,.Execute_Group,.Execute_Other}=={})
    }
    installed_fp,installed_ok:=release_inputs_fingerprint(dest)
    testing.expect(t,installed_ok && installed_fp==info.tree)
    data,_:=os.read_entire_file(project.path(dest,".mirai/cache/data"),context.allocator)
    testing.expect(t,mem.compare(data,bytes)==0)
    testing.expect(t,os.write_entire_file(asset,"changed")==nil)
    changed,valid:=release_inputs_fingerprint(ship)
    testing.expect(t,valid && changed!=fingerprint)
    saved:=release_saves_dir(root,"pilot")
    next:=release_install_dir(root,"pilot","v2")
    testing.expect(t,dest!=next && saved!=dest && saved!=next && os.dir(dest)==os.dir(next))
    testing.expect(t,release_install_dir(root,"pilot","../saves")=="")
    testing.expect(t,release_saves_dir(root,"..")=="")
    when ODIN_OS!=.Windows {
        testing.expect(t,os.symlink(installed,project.path(ship,"link"))==nil)
        _,linked:=release_pack_dir(&s,ship)
        testing.expect_value(t,linked,Release_Pack_Error.Unsafe_Path)
    }
}

@(test)
release_rejects_sources_and_secrets_before_packing :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=base.test_folder(t,"release-leaks")
    s:store.Store
    if !store_at(t,&s,project.path(root,"store")) {return}
    defer store.close(&s)
    ship:=project.path(root,"ship")
    secret:=transmute([]u8)string("secret")
    for name in ([]string{"code.odin",".kai/workspace",".KAI/lock",".mirai/ai/chat.db",".git/config",".env","priv.KEY","src/a"}) {
        path:=project.path(ship,name)
        testing.expect(t,os.make_directory_all(os.dir(path))==nil)
        testing.expect(t,os.write_entire_file(path,secret)==nil)
        _,err:=release_pack_dir(&s,ship)
        testing.expectf(t,err==.Source_Or_Secret && !store.chunk_here(&s,store.address_of_bytes(secret)),"%s: %v",name,err)
        testing.expect(t,os.remove_all(ship)==nil)
    }
}

// A folder its publisher signed is not one that may be written anywhere.
@(test)
release_hostile_folders_are_not_installed :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=base.test_folder(t,"release-hostile")
    s:store.Store
    if !store_at(t,&s,project.path(root,"store")) {return}
    defer store.close(&s)
    content,_:=store.put(&s,transmute([]u8)string("x"))
    File :: kai.File
    for c in ([]struct {name:string,files:[]File,want:Release_Pack_Error}{
        {"a program",{{path="a",kind=.Executable,address=content,size=1}},.None},
        {"no program",{{path="b",kind=.Executable,address=content,size=1}},.Invalid_Entry},
        {"a program that does not run",{{path="a",address=content,size=1}},.Invalid_Entry},
        {"a source",{{path="a",kind=.Executable,address=content,size=1},{path="code.odin",address=content,size=1}},.Source_Or_Secret},
        {"a conflict",{{path="a",kind=.Executable,address=content,size=1},{path="b",kind=.Conflict,address=content}},.Corrupt},
        {"a file of more than it has",{{path="a",kind=.Executable,address=content,size=2}},.Corrupt},
        {"a file of less",{{path="a",kind=.Executable,address=content,size=0},{path="b",address=content,size=1}},.Corrupt},
        {"a file that is not there",{{path="a",kind=.Executable,address={0=9},size=1}},.Corrupt},
        {"more than any game",{{path="a",kind=.Executable,address=content,size=online.RELEASE_BYTES_MAX+1}},.Limit},
    }) {
        tree,te:=kai.tree_build(&s,c.files)
        if !testing.expectf(t,te==.None,"%s: %v",c.name,te) {continue}
        _,e:=release_plan(&s,tree,"a",nil)
        testing.expectf(t,e==c.want,"%s: %v",c.name,e)
    }
    // Nor is one whose names climb out of it, which no tree of Kai is built with.
    out:=make([dynamic]u8)
    append(&out,u8(kai.Entry_Kind.Executable),4)
    append(&out,"../a")
    bad:=content
    append(&out,..bad[:])
    append(&out,..make([]u8,8+4+4+16))
    totals:=kai.Totals{files=1}
    folder,fe:=kai.object_put(&s,.Folder,out[:],mem.ptr_to_bytes(&totals))
    testing.expect_value(t,fe,kai.Error.None)
    _,e:=release_plan(&s,folder,"a",nil)
    testing.expect(t,e!=.None)
}

// An update rebuilds the new release from an installed one and fetches only the frames of
// chunks it lacks, merged into few reads.
@(private="file")
noise :: proc(n:int,seed:u64) -> []u8 {
    bytes:=make([]u8,n)
    x:=seed
    for &b in bytes {
        x~=x<<13;x~=x>>7;x~=x<<17
        b=u8(x>>56)
    }
    return bytes
}

// An update brings only the chunks of the new build no installed copy holds, whose
// files are not asked what they were made of, and what is rebuilt is the new build.
@(test)
release_update_fetches_only_missing_chunks :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    write_ship :: proc(ship:string,asset,extra:[]u8) -> bool {
        m:=project.manifest_default("Pilot")
        return os.make_directory_all(project.path(ship,"data"))==nil &&
            project.manifest_write(project.path(ship,"project.mirai"),&m).code==.None &&
            os.write_entire_file(project.path(ship,"Pilot"+project.EXECUTABLE_SUFFIX),"game",
                                 os.perm(0o755))==nil &&
            os.write_entire_file(project.path(ship,"data/asset"),asset)==nil &&
            (extra==nil || os.write_entire_file(project.path(ship,"data/extra"),extra)==nil)
    }
    asset:=noise(3<<20,7)
    PROGRAM :: "Pilot"+project.EXECUTABLE_SUFFIX
    for c,i in ([]struct {name:string,change,grow,extra,missing:int}{
        {name="same build",change=-1},
        {name="one byte in the middle",change=1<<20,missing=2},
        {name="a longer tail",change=-1,grow=1000,missing=2},
        {name="a new file",change=-1,extra=100<<10,missing=3},
        {name="two far edits",change=64<<10,grow=1,missing=4},
    }) {
        root:=base.test_folder(t,fmt.tprintf("release-update-%d",i))
        s,player:store.Store
        if !store_at(t,&s,project.path(root,"store")) || !store_at(t,&player,project.path(root,"player")) {return}
        defer {store.close(&s);store.close(&player)}
        old,ship,installed:=project.path(root,"old"),project.path(root,"new"),project.path(root,"installed")
        if !testing.expect(t,write_ship(old,asset,nil)) {return}
        before,pe:=release_pack_dir(&s,old)
        if !testing.expect_value(t,pe,Release_Pack_Error.None) || !folder_write(t,&s,before.tree,PROGRAM,installed) {return}
        changed:=make([]u8,len(asset)+c.grow)
        copy(changed,asset)
        copy(changed[len(asset):],noise(c.grow,9))
        if c.change>=0 {changed[c.change]~=0xff}
        if !testing.expect(t,write_ship(ship,changed,c.extra>0?noise(c.extra,11):nil)) {return}
        after,ae:=release_pack_dir(&s,ship)
        if !testing.expect_value(t,ae,Release_Pack_Error.None) {return}
        bring :: proc(t:^testing.T,from,to:^store.Store,chunks:[]store.Hash) {
            for a in chunks {
                bytes,e:=store.chunk_read(from,a,kai.scratch_make())
                testing.expect(t,e==.None && store.chunk_put(to,a,bytes)==.None)
            }
        }
        span:=kai.span_make()
        seen:=make(map[store.Hash]struct{})
        chunks,names:=make([dynamic]store.Hash),make([dynamic]store.Hash)
        testing.expect_value(t,kai.tree_chunks(&s,&span,after.tree,&seen,&chunks,&names),kai.Error.None)
        bring(t,&s,&player,names[:])
        p,e:=release_plan(&player,after.tree,PROGRAM,{installed})
        if !testing.expect_value(t,e,Release_Pack_Error.None) {return}
        testing.expectf(t,len(p.missing)<=c.missing && (len(p.missing)>0)==(c.missing>0) && p.missing_bytes<=i64(c.missing)*store.CHUNK_MAX,
                        "%s: %d missing, %d bytes",c.name,len(p.missing),p.missing_bytes)
        bring(t,&s,&player,p.missing[:])
        out:=project.path(root,"out")
        testing.expect_value(t,release_rebuild(&player,&p,out),Release_Pack_Error.None)
        rebuilt,ok:=release_inputs_fingerprint(out)
        testing.expectf(t,ok && rebuilt==after.tree && (before.tree==after.tree)==(c.missing==0),"%s: the update rebuilds the new build",c.name)
        // A copy that changed since is not taken for what it was.
        if c.missing==0 {
            testing.expect(t,os.write_entire_file(project.path(installed,"data/asset"),noise(3<<20,8))==nil)
            testing.expect_value(t,release_rebuild(&player,&p,project.path(root,"torn")),Release_Pack_Error.Corrupt)
        }
    }
}

@(test)
release_transfer_stops_before_commit_or_finishes_once :: proc(t:^testing.T) {
    for cancel_first in ([2]bool{true,false}) {
        transfer:Release_Transfer
        cancelled:=false
        if cancel_first {release_cancel(&transfer,&cancelled)}
        session:=remote.Session{cancel=&cancelled}
        testing.expect(t,release_finish_transfer(&session,&transfer)!=cancel_first)
        release_cancel(&transfer,&cancelled)
        testing.expect(t,cancelled==cancel_first)
        testing.expect(t,!release_finish_transfer(&session,&transfer))
    }
}

@(test)
release_player_waits_for_input :: proc(t:^testing.T) {
    if _,ok:=os.lookup_env("MIRAI_TEST_RELEASE_CHILD",context.temp_allocator);!ok {return}
    b:[1]u8
    n,e:=os.read(os.stdin,b[:])
    testing.expect(t,e==nil && n==1)
}

@(test)
installed_game_keeps_its_lock_across_launch_until_exit :: proc(t:^testing.T) {
    root:=base.test_folder(t,"release-run")
    id:="0123456789abcdef0123456789abcdef"
    lock,why:=release_game_lock(root,id)
    if !testing.expect_value(t,why,"") {return}
    defer workspace.lock_release(&lock)
    input,output,err:=os.pipe()
    if !testing.expect(t,err==nil) {return}
    defer os.close(input)
    defer os.close(output)
    env,_:=subprocess.inherited_environment()
    append(&env,"MIRAI_TEST_RELEASE_CHILD=1")
    child,problem:=release_start(&lock,{command={os.args[0],"-tests:release_player_waits_for_input"},
                                        env=env[:],stdin=input})
    if !testing.expect_value(t,problem,"") {return}
    defer subprocess.release(&child)
    testing.expect(t,!lock.held)
    second,busy:=release_game_lock(root,id)
    workspace.lock_release(&second)
    testing.expect(t,busy!="")
    _,_=os.write_string(output,"x")
    state,e:=subprocess.wait(&child,10*time.Second)
    testing.expect(t,e==nil && state.exited && state.exit_code==0)
    again,problem2:=release_game_lock(root,id)
    defer workspace.lock_release(&again)
    testing.expect(t,problem2=="" && again.held)
}

@(test)
release_entry_names :: proc(t:^testing.T) {
    for c in ([]struct{entry,name:string}{
        {"Pilot","Pilot"},{"bin/Pilot.exe","Pilot"},{"PILOT.EXE","PILOT"},
        {"apps/Pilot.app/Contents/MacOS/launcher","Pilot"},{"Pilot.APP","Pilot"},
        {"tools.exe/bin/game.v2","game.v2"},
    }) {
        testing.expect_value(t,release_entry_name(c.entry),c.name)
    }
}

@(test)
release_install_binds_signed_package_to_selected_version :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=base.test_folder(t,"release-version")
    s:store.Store
    if !store_at(t,&s,project.path(root,"store")) {return}
    defer store.close(&s)
    publisher:=kai.identity_make()
    m:=online.Release_Manifest{game_id={0=1},release_id={0=9},publisher={0=3},created_at=1,
                            engine_version={0='1'},net_version=1,artifact_count=1}
    game,id:=ka.hex(m.game_id[:]),ka.hex(m.release_id[:])
    endpoint:=fmt.tprintf("localhost:7351#%s",ka.hex(publisher.key[:]))
    for name,target in online.RELEASE_TARGETS {
        ship:=project.path(root,name)
        dest:=project.path(root,fmt.tprintf("%s-installed",name))
        windows:=target==.Windows_X86_64
        entry:=windows?"Pilot.exe":"Pilot"
        if !testing.expect(t,os.make_directory_all(ship)==nil &&
            os.write_entire_file(project.path(ship,entry),"game",os.perm(0o755))==nil) {return}
        previous:=target==.Linux_X86_64?"01000000000000000000000000000000":""
        source:=fmt.tprintf("%s\n%s\n%s\n",game,previous,endpoint)
        info,pe:=release_pack_dir(&s,ship,entry,play=source,windows=windows)
        if !testing.expect_value(t,pe,Release_Pack_Error.None) {return}
        x:=&m.artifacts[0]
        x^={target=target,size=i64le(info.stored),tree=info.tree,revision=info.tree}
        base.text_set(x.entry[:],entry)
        if !testing.expect_value(t,online.release_manifest_sign(&m,&publisher),kai.Error.None) {return}
        if !folder_write(t,&s,info.tree,entry,dest) {return}
        testing.expect(t,!release_installed(dest,&m,x,false))
        if !testing.expect(t,release_installed(dest,&m,x,true)) {return}
        play:=project.path(dest,"mirai.play")
        data,e:=os.read_entire_file(play,context.allocator)
        expected:=fmt.tprintf("%s\n%s\n%s\n",game,id,endpoint)
        testing.expect(t,e==nil && string(data)==expected && release_installed(dest,&m,x,false))
        testing.expect(t,os.write_entire_file(play,source)==nil)
        testing.expect(t,!release_installed(dest,&m,x,false))
        testing.expect(t,os.write_entire_file(play,expected)==nil)
        // Nothing changed, more or less.
        stray:=project.path(dest,"stray")
        testing.expect(t,os.write_entire_file(stray,"x")==nil && !release_installed(dest,&m,x,false) && os.remove(stray)==nil)
        program:=project.path(dest,entry)
        testing.expect(t,os.write_entire_file(program,"gone")==nil && !release_installed(dest,&m,x,false))
        testing.expect(t,os.write_entire_file(program,"game")==nil && release_installed(dest,&m,x,false))
        testing.expect(t,os.write_entire_file(project.path(dest,PLAY_SOURCE),expected)==nil &&
                       !release_installed(dest,&m,x,false))
    }
}

@(test)
game_receipt_binds_sources_platform_mode_and_bytes :: proc(t:^testing.T) {
    a:=context.temp_allocator
    root:=base.test_folder(t,"receipt")
    dir:=project.path(root,"ship",allocator=a)
    if !testing.expect(t,os.make_directory_all(dir)==nil) {return}
    s:store.Store
    if !store_at(t,&s,project.path(root,"store",allocator=a)) {return}
    defer store.close(&s)
    check :: proc(s:^store.Store,dir,id,inputs:string,target:online.Release_Target,mode:^bool=nil) -> string {
        info,e:=release_pack_dir(s,dir,allocator=context.temp_allocator,windows=false,
                                 play=fmt.tprintf("%s\n\nendpoint\n",id))
        if e!=.None {return "Could not pack test game"}
        return game_tree_check(s,info.tree,info.entry_path,id,inputs,target,mode)
    }
    m:=project.manifest_default("Pilot")
    m.game_id=project.game_id_new()
    id:=base.text_get(m.game_id[:])
    path:=project.path(dir,project.PROJECT_FILE,allocator=a)
    exe:=project.path(dir,"Pilot",allocator=a)
    if !testing.expect(t,project.manifest_write(path,&m).code==.None &&
       os.write_entire_file(exe,"first",os.perm(0o755))==nil) {return}
    testing.expect(t,check(&s,dir,id,"rev",.Linux_X86_64)!="")
    if !testing.expect(t,game_receipt_write(dir,"rev",.Linux_X86_64,false)) {return}
    optimized:=true
    testing.expect(t,check(&s,dir,id,"rev",.Linux_X86_64,&optimized)=="" && !optimized)
    if !testing.expect(t,game_receipt_write(dir,"rev",.Linux_X86_64,true)) {return}
    testing.expect(t,check(&s,dir,id,"rev",.Linux_X86_64,&optimized)=="" && optimized)
    testing.expect(t,check(&s,dir,id,"other",.Linux_X86_64)!="")
    testing.expect(t,check(&s,dir,id,"rev",.Darwin_Arm64)!="")
    testing.expect(t,game_receipt_write(dir,"",.Linux_X86_64,false))
    testing.expect(t,!os.exists(project.path(dir,GAME_RECEIPT,allocator=a)))
    testing.expect(t,check(&s,dir,id,"rev",.Linux_X86_64)!="")
    testing.expect(t,game_receipt_write(dir,"rev",.Linux_X86_64,false))
    testing.expect(t,os.write_entire_file(exe,"other",os.perm(0o755))==nil)
    testing.expect(t,check(&s,dir,id,"rev",.Linux_X86_64)!="")
}

@(test)
release_revision_includes_untracked_engine_sources :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=base.test_folder(t,"engine-revision")
    for command in ([][]string{
        {"git","init","-q"},
        {"git","-c","user.name=Mirai","-c","user.email=mirai@test","-c","commit.gpgsign=false",
         "commit","--allow-empty","-q","-m","base"},
    }) {
        state,_,_,e:=subprocess.exec({working_dir=root,command=command},context.allocator)
        if !testing.expect(t,e==nil && state.exit_code==0) {return}
    }
    clean:=engine_revision(root,require_clean=true)
    testing.expect_value(t,len(clean),40)
    file:=project.path(root,"new source.odin")
    testing.expect(t,os.write_entire_file(file,"one")==nil)
    testing.expect_value(t,engine_revision(root,require_clean=true),"")
    first:=engine_revision(root)
    testing.expect(t,len(first)==40 && first!=clean)
    testing.expect(t,os.write_entire_file(file,"two")==nil)
    second:=engine_revision(root)
    testing.expect(t,len(second)==40 && second!=first && second!=clean)
    testing.expect(t,os.remove(file)==nil)
    testing.expect_value(t,engine_revision(root),clean)
}

@(test)
release_sources_only_allows_a_missing_engine_head_for_local_builds :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=base.test_folder(t,"unversioned-engine")
    state,_,_,e:=subprocess.exec({working_dir=root,command={"git","init","-q"}},context.allocator)
    if !testing.expect(t,e==nil && state.exit_code==0) {return}
    owner:=project.path(root,"project")
    testing.expect(t,os.make_directory_all(owner)==nil)
    unversioned:bool
    testing.expect_value(t,release_sources(owner,root,unversioned=&unversioned),"")
    testing.expect(t,unversioned)
    testing.expect(t,os.remove_all(owner)==nil)
    testing.expect_value(t,release_sources(owner,root,unversioned=&unversioned),"")
    testing.expect(t,!unversioned)
}

@(test)
release_sources_reuses_only_settled_unchanged_files :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=base.test_folder(t,"game-inputs")
    owner:=project.path(root,"game")
    assets:=project.path(owner,"assets")
    if !testing.expect(t,os.make_directory_all(assets)==nil) {return}
    testing.expect(t,os.write_entire_file(project.path(root,project.ENGINE_FILE),`{"commit":"test"}`)==nil)
    old:=time.time_add(time.now(),-time.Hour)
    manifest:=project.path(owner,project.PROJECT_FILE)
    tile:=project.path(assets,"tile.mat")
    for path in ([]string{manifest,tile}) {
        testing.expect(t,os.write_entire_file(path,"one")==nil)
        testing.expect(t,os.change_times(path,old,old)==nil)
    }
    read:int
    first:=release_sources(owner,root,&read)
    if !testing.expect(t,first!="" && read==2) {return}
    testing.expect_value(t,release_sources(owner,root,&read),first)
    testing.expect_value(t,read,0)
    index:=project.cache_path(owner,GAME_INDEX)
    data,e:=os.read_entire_file(index,context.temp_allocator)
    if !testing.expect(t,e==nil && len(data)>32) {return}
    data[0]~=1
    testing.expect(t,os.write_entire_file(index,data)==nil)
    testing.expect_value(t,release_sources(owner,root,&read),first)
    testing.expect_value(t,read,2)

    testing.expect(t,os.write_entire_file(tile,"two")==nil)
    recent:=time.time_add(time.now(),time.Minute)
    testing.expect(t,os.change_times(tile,recent,recent)==nil)
    second:=release_sources(owner,root,&read)
    testing.expect(t,second!="" && second!=first && read==1)
    testing.expect(t,os.write_entire_file(tile,"one")==nil)
    testing.expect(t,os.change_times(tile,recent,recent)==nil)
    testing.expect_value(t,release_sources(owner,root,&read),first)
    testing.expect_value(t,read,1)
    testing.expect(t,os.change_times(tile,old,old)==nil)
    testing.expect_value(t,release_sources(owner,root,&read),first)
    testing.expect_value(t,read,1)
    // A release hashes real bytes before building, so a stale row cannot fail the final check.
    testing.expect(t,os.write_entire_file(tile,"two")==nil)
    testing.expect(t,os.change_times(tile,old,old)==nil)
    testing.expect_value(t,release_sources(owner,root,&read),first)
    testing.expect_value(t,read,0)
    checked:kai.Stat_Index
    initial:=release_sources(owner,root,&read,verified=&checked)
    testing.expect_value(t,initial,second)
    testing.expect_value(t,read,2)
    testing.expect_value(t,release_sources(owner,root,&read),initial)
    testing.expect_value(t,read,0)
    testing.expect_value(t,release_sources(owner,root,&read,verified=&checked),initial)
    renamed:=project.path(assets,"renamed.mat")
    testing.expect(t,os.rename(tile,renamed)==nil)
    moved:=release_sources(owner,root,&read)
    testing.expect(t,moved!="" && moved!=first && read==1)
    testing.expect(t,os.remove(renamed)==nil)
    removed:=release_sources(owner,root,&read)
    testing.expect(t,removed!="" && removed!=moved && read==0)
}

@(test)
game_sources_reuse_the_snapshot_without_requiring_it :: proc(t:^testing.T) {
    a:=context.temp_allocator
    root:=base.test_folder(t,"game-snapshot")
    owner:=project.path(root,"project",allocator=a)
    assets:=project.path(owner,"assets",allocator=a)
    if !testing.expect(t,os.make_directory_all(assets)==nil) {return}
    testing.expect(t,os.write_entire_file(project.path(root,project.ENGINE_FILE,allocator=a),`{"commit":"test"}`)==nil)
    manifest:=project.path(owner,project.PROJECT_FILE,allocator=a)
    tile:=project.path(assets,"tile.bin",allocator=a)
    note:=project.path(owner,"notes.txt",allocator=a)
    old:=time.time_add(time.now(),-time.Hour)
    bytes:=make([]u8,store.CHUNK_MAX*3+77,a)
    bytes[len(bytes)-1]=42
    testing.expect(t,os.write_entire_file(manifest,"one")==nil)
    testing.expect(t,os.write_entire_file(tile,bytes)==nil)
    testing.expect(t,os.write_entire_file(note,"not shipped")==nil)
    for path in ([]string{manifest,tile,note}) {testing.expect(t,os.change_times(path,old,old)==nil)}
    read:int
    local:=release_sources(owner,root,&read)
    if !testing.expect(t,local!="" && read==2) {return}
    index:=project.cache_path(owner,GAME_INDEX,allocator=a)
    testing.expect(t,os.remove(index)==nil)
    s,e:=store.open(project.path(root,"store",allocator=a))
    if !testing.expect_value(t,e,store.Error.None) {return}
    defer store.close(&s)
    w:kai.Workspace
    err:=kai.workspace_create(&w,owner,&s,kai.identity_make())
    if !testing.expect_value(t,err,kai.Error.None) {return}
    defer kai.workspace_close(&w)
    op:=w.repo.op
    snapshot:=kai.workspace_index_of(&s,owner)
    if !testing.expect(t,snapshot.tree==w.state.tree && snapshot.tree!={}) {return}
    testing.expect_value(t,release_sources(owner,root,&read,snapshot),local)
    testing.expect_value(t,read,0)
    context.allocator=a
    projected:=game_index_read(index)
    testing.expect(t,projected.selection!={} && len(projected.local.rows)==0)
    testing.expect_value(t,release_sources(owner,root,&read,snapshot),local)
    testing.expect_value(t,read,0)

    // A verified mismatch must survive the next build even with an unchanged Kai index.
    testing.expect(t,os.write_entire_file(manifest,"two")==nil)
    testing.expect(t,os.change_times(manifest,old,old)==nil)
    checked:kai.Stat_Index
    verified:=release_sources(owner,root,&read,snapshot,verified=&checked)
    testing.expect(t,verified!="" && verified!=local && read==2)
    testing.expect_value(t,release_sources(owner,root,&read,snapshot),verified)
    testing.expect_value(t,read,0)
    testing.expect(t,os.write_entire_file(manifest,"one")==nil)
    testing.expect(t,os.change_times(manifest,old,old)==nil)
    testing.expect_value(t,release_sources(owner,root,&read,snapshot,verified=&checked),local)
    testing.expect_value(t,len(game_index_read(index).local.rows),0)

    // An external edit can race the editor's next snapshot.
    testing.expect(t,os.write_entire_file(manifest,"two")==nil)
    edited:=release_sources(owner,root,&read,snapshot)
    testing.expect(t,edited!="" && edited!=local && read==1)
    testing.expect(t,os.write_entire_file(manifest,"one")==nil)
    testing.expect(t,os.change_times(manifest,old,old)==nil)
    testing.expect_value(t,release_sources(owner,root,&read,snapshot),local)
    testing.expect(t,os.remove(tile)==nil)
    removed:=release_sources(owner,root,&read,snapshot)
    testing.expect(t,removed!="" && removed!=local && read==0)
    testing.expect_value(t,release_sources(owner,root),removed)
    extra:=project.path(assets,"extra.bin")
    testing.expect(t,os.write_entire_file(extra,bytes)==nil)
    testing.expect(t,os.change_times(extra,old,old)==nil)
    changed:=release_sources(owner,root,&read,snapshot)
    testing.expect(t,changed!="" && changed!=removed && changed!=local && read==1)
    testing.expect_value(t,len(game_index_read(index).local.rows),1)
    testing.expect_value(t,release_sources(owner,root),changed)
    testing.expect(t,w.repo.op==op && kai.workspace_index_of(&s,owner).tree==snapshot.tree)
}
