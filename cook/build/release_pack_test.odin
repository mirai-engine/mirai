package build

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:cook/textures"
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
import "mirai:std/blake3"
import "mirai:std/serial"
import "mirai:store"

@(test)
release_round_trip_matches_shipped_bytes_and_fingerprint :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=base.test_folder(t,"release")
    ship:=project.path(root,"ship")
    testing.expect(t,os.make_directory_all(project.path(ship,".mirai/cache"))==nil)
    m:=project.manifest_default("Pilot")
    testing.expect(t,project.manifest_write(project.path(ship,"project.mirai"),&m).code==.None)
    name:="Pilot"+project.EXECUTABLE_SUFFIX
    exe:=project.path(ship,name)
    testing.expect(t,os.write_entire_file(exe,"game",os.perm(0o755))==nil)
    asset:=project.path(ship,".mirai/cache/data")
    bytes:=make([]u8,130001)
    bytes[130000]=42
    testing.expect(t,os.write_entire_file(asset,bytes)==nil)
    pixels:=make([]u8,online.COVER_SIDE*online.COVER_SIDE*4)
    for &c,i in pixels {c=u8(i%4==3?255:80)}
    png:[dynamic]u8
    testing.expect(t,textures.thumbnail_png(pixels,online.COVER_SIDE,&png))
    about:=strings.repeat("Fly to the moon. ",12,context.temp_allocator)
    testing.expect(t,game_catalog_write(ship,online.RELEASE_ABOUT,transmute([]u8)about))
    testing.expect(t,game_catalog_write(ship,online.RELEASE_COVER,png[:]))
    first,second:=project.path(root,"one"),project.path(root,"two")
    info,e:=release_pack_dir(ship,first)
    if !testing.expect_value(t,e,Release_Pack_Error.None) {return}
    testing.expect_value(t,info.entry_path,name)
    testing.expect_value(t,info.file_count,5)
    cwd,_:=os.get_working_directory(context.allocator)
    relative,rel_err:=os.get_relative_path(cwd,ship,context.allocator)
    if rel_err!=nil {relative=ship} // The system temp folder can be on a different drive.
    other,e2:=release_pack_dir(relative,second)
    testing.expect_value(t,e2,Release_Pack_Error.None)
    a,_:=os.read_entire_file(first,context.allocator)
    b,_:=os.read_entire_file(second,context.allocator)
    testing.expect_value(t,string(a),string(b))
    for path,i in ([2]string{online.RELEASE_ABOUT,online.RELEASE_COVER}) {
        file:=online.release_catalog_file(a,path)
        if !testing.expect(t,file.size>0 && file.offset<=i64(len(a)-file.size)) {return}
        extracted:=a[file.offset:][:file.size]
        testing.expect(t,online.catalog_file_valid(path,extracted))
        testing.expect_value(t,string(extracted),i==0?about:string(png[:]))
    }
    records:=size_of(online.Release_Header)+2*(size_of(online.Release_Record)+size_of(online.Release_Chunk))+
             len(online.RELEASE_ABOUT)+len(online.RELEASE_COVER)
    for n in 0..<records {
        if !testing.expect(t,online.release_catalog_file(a[:n],online.RELEASE_COVER)=={}) {break}
    }
    testing.expect(t,online.release_catalog_file(a[1:],online.RELEASE_COVER)=={})
    testing.expect_value(t,info.archive_bytes,i64(len(a)))
    testing.expect(t,info.digest==other.digest && info.digest==blake3.hash(a))
    fingerprint,ok:=release_inputs_fingerprint(ship)
    testing.expect(t,ok && fingerprint==info.tree)
    testing.expect(t,release_verify_archive(first,info.tree)==.None)
    dest:=release_install_dir(root,"pilot","v1")
    testing.expect(t,release_extract_safe(first,info.tree,dest,info.uncompressed_bytes,info.file_count)==.None)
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
    testing.expect(t,release_extract_safe(first,info.tree,dest,200000,info.file_count)==.Already_Installed)
    testing.expect(t,os.write_entire_file(asset,"changed")==nil)
    changed,valid:=release_inputs_fingerprint(ship)
    testing.expect(t,valid && changed!=fingerprint)
    saved:=release_saves_dir(root,"pilot")
    next:=release_install_dir(root,"pilot","v2")
    testing.expect(t,dest!=next && saved!=dest && saved!=next && os.dir(dest)==os.dir(next))
    testing.expect(t,release_install_dir(root,"pilot","../saves")=="")
    testing.expect(t,release_saves_dir(root,"..")=="")
    _,nested:=release_pack_dir(ship,project.path(ship,"leak"))
    testing.expect_value(t,nested,Release_Pack_Error.Unsafe_Path)
    when ODIN_OS!=.Windows {
        testing.expect(t,os.symlink(first,project.path(ship,"link"))==nil)
        _,linked:=release_pack_dir(ship,second)
        testing.expect_value(t,linked,Release_Pack_Error.Unsafe_Path)
    }
}

@(test)
release_rejects_sources_and_secrets_before_packing :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=base.test_folder(t,"release-leaks")
    ship:=project.path(root,"ship")
    out:=project.path(root,"out")
    for name in ([]string{"code.odin",".kai/workspace",".KAI/lock",".mirai/ai/chat.db",".git/config",".env","priv.KEY","src/a"}) {
        path:=project.path(ship,name)
        testing.expect(t,os.make_directory_all(os.dir(path))==nil)
        testing.expect(t,os.write_entire_file(path,"secret")==nil)
        _,err:=release_pack_dir(ship,out)
        testing.expectf(t,err==.Source_Or_Secret && !os.exists(out),"%s: %v",name,err)
        testing.expect(t,os.remove_all(ship)==nil)
    }
}

// An archive of files that each hold one distinct chunk, the first one the entry.
@(private)
release_test_archive :: proc(data:^[dynamic]u8,paths,contents:[]string) -> blake3.Hash {
    clear(data)
    h:=online.Release_Header{magic=online.RELEASE_MAGIC,version=online.RELEASE_FORMAT,
                          files=u32le(len(paths)),chunks=u32le(len(paths))}
    append(data,..mem.ptr_to_bytes(&h))
    for path,i in paths {
        r:=online.Release_Record{u16le(len(path)),u16le(i==0?1:0),1,u64le(len(contents[i]))}
        c:=online.Release_Chunk{store.address_of_bytes(transmute([]u8)contents[i]),u32le(len(contents[i]))}
        append(data,..mem.ptr_to_bytes(&r))
        append(data,..transmute([]u8)path)
        append(data,..mem.ptr_to_bytes(&c))
    }
    h.tree=u64le(len(data))
    copy(data[:],mem.ptr_to_bytes(&h))
    tree:=blake3.hash(data[:])
    for content in contents {append(data,..transmute([]u8)content)}
    for content in contents {
        f:=online.Release_Frame{store.CODEC_NONE,u32le(len(content))}
        append(data,..mem.ptr_to_bytes(&f))
    }
    return tree
}

@(test)
release_hostile_archives_never_create_the_install_parent :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=base.test_folder(t,"release-hostile")
    archive:=project.path(root,"input")
    dest:=project.path(root,"new/install")
    data:=make([dynamic]u8)
    tree:blake3.Hash
    for name in ([]string{"","a","z/../escape","../escape","/abs/path","C:/drive","z\\bad",
                          "z\x00bad","z//bad","z/./bad","z:stream","z/CON.txt","z/end." ,"z"}) {
        tree=release_test_archive(&data,{"a",name},{"x","y"})
        testing.expect(t,os.write_entire_file(archive,data[:])==nil)
        if name=="z" {break}
        e:=release_extract_safe(archive,tree,dest,2,2)
        testing.expectf(t,e==.Unsafe_Path && !os.exists(os.dir(dest)),"%q: %v",name,e)
    }
    testing.expect(t,release_verify_archive(archive,tree)==.None)
    testing.expect(t,release_extract_safe(archive,tree,dest,1,2)==.Limit)
    testing.expect(t,release_extract_safe(archive,tree,dest,2,1)==.Limit)
    testing.expect(t,release_extract_safe(archive,{},dest,2,2)==.Digest_Mismatch)
    frames:=len(data)-2-2*size_of(online.Release_Frame)
    for test in ([]struct{at:int,err:Release_Pack_Error}{
        {0,.Bad_Magic},{4,.Version_Mismatch},{frames-1,.Digest_Mismatch},{frames,.Corrupt},
        {len(data)-1,.Corrupt},{len(data)-size_of(online.Release_Frame),.Corrupt},
    }) {
        data[test.at]~=1
        testing.expect(t,os.write_entire_file(archive,data[:])==nil)
        testing.expectf(t,release_extract_safe(archive,tree,dest,2,2)==test.err,"byte %d",test.at)
        data[test.at]~=1
    }
    for n in 0..<len(data) {
        testing.expect(t,os.write_entire_file(archive,data[:n])==nil)
        testing.expect(t,release_extract_safe(archive,tree,dest,2,2)!=.None)
    }
    testing.expect(t,!os.exists(os.dir(dest)) && !os.exists(project.path(root,"escape")))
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

@(test)
release_update_fetches_only_missing_chunks :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    Case :: struct {name:string,change:int,grow:int,extra:int,missing:int,reads:int}
    cases:=[]Case{
        {name="same build",change=-1},
        {name="one byte in the middle",change=1<<20,missing=2,reads=1},
        {name="a longer tail",change=-1,grow=1000,missing=2,reads=1},
        {name="a new file",change=-1,extra=100<<10,missing=3,reads=1},
        {name="two far edits",change=64<<10,grow=1,missing=4,reads=2},
    }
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
    for c,i in cases {
        root:=base.test_folder(t,fmt.tprintf("release-update-%d",i))
        old,ship:=project.path(root,"old"),project.path(root,"new")
        installed:=project.path(root,"installed")
        if !testing.expect(t,write_ship(old,asset,nil)) {return}
        before,pe:=release_pack_dir(old,project.path(root,"old.mrel"))
        if !testing.expect_value(t,pe,Release_Pack_Error.None) {return}
        if !testing.expect_value(t,release_extract_safe(project.path(root,"old.mrel"),before.tree,
            installed,max(i64),max(int)),Release_Pack_Error.None) {return}
        changed:=make([]u8,len(asset)+c.grow)
        copy(changed,asset)
        copy(changed[len(asset):],noise(c.grow,9))
        if c.change>=0 {changed[c.change]~=0xff}
        extra:=c.extra>0?noise(c.extra,11):nil
        if !testing.expect(t,write_ship(ship,changed,extra)) {return}
        archive:=project.path(root,"new.mrel")
        after,ae:=release_pack_dir(ship,archive)
        if !testing.expect_value(t,ae,Release_Pack_Error.None) {return}
        file,oe:=os.open(archive)
        if !testing.expect(t,oe==nil) {return}
        defer os.close(file)
        src:=Release_Source{file,release_file_read,after.archive_bytes}
        p,plan_error:=release_plan(src,after.tree,max(i64),max(int))
        if !testing.expect_value(t,plan_error,Release_Pack_Error.None) {return}
        defer release_plan_destroy(&p)
        local:=make(map[store.Hash]Release_Local)
        for frame in p.frames {local[frame.address]={}}
        tree_keep(t,project.path(root,"old.mrel"),installed)
        release_local_index({installed},&local)
        spans:=make([dynamic][2]i64)
        for frame in p.frames {
            if local[frame.address].path=="" {append(&spans,[2]i64{frame.offset,i64(frame.stored)})}
        }
        reads:=make([dynamic]kai.Span_Read)
        testing.expect_value(t,kai.reads_merge(spans[:],RELEASE_FETCH_SLACK,max(i64),&reads),kai.Error.None)
        testing.expectf(t,len(spans)<=c.missing && len(reads)<=max(c.reads,len(spans)),
                        "%s: %d missing frames in %d reads",c.name,len(spans),len(reads))
        fetched_file,fe:=os.open(project.path(root,"fetched"),{.Read,.Write,.Create,.Excl},
                                 {.Read_User,.Write_User})
        if !testing.expect(t,fe==nil) {return}
        defer os.close(fetched_file)
        fetched:=Release_Fetched{file=fetched_file}
        bytes:i64
        for r in reads {
            piece:=make([]u8,r.size)
            testing.expect(t,release_file_read(file,r.offset,piece))
            _,_=os.write(fetched_file,piece)
            append(&fetched.ranges,[3]i64{r.offset,r.size,bytes})
            bytes+=r.size
        }
        testing.expectf(t,bytes<=i64(c.missing)*store.CHUNK_MAX,"%s: fetched %d of %d bytes",
                        c.name,bytes,after.archive_bytes)
        out:=project.path(root,"out")
        testing.expect_value(t,release_unpack(&p,{&fetched,release_fetched_read,after.archive_bytes},
                                              &local,out),Release_Pack_Error.None)
        rebuilt,ok:=release_inputs_fingerprint(out)
        testing.expectf(t,ok && rebuilt==after.tree,"%s: the update rebuilds the new tree",c.name)
        if c.missing==0 {
            testing.expect(t,before.tree==after.tree && before.digest==after.digest)
        }
    }
}

// Two imports of one source differ in the ids they are given alone, and share
// every chunk of their bulk, wherever it begins and whatever its size.
@(test)
two_imports_of_a_source_share_their_bulk :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=base.test_folder(t,"release-bulk")
    for c in ([]struct {head,bulk:int}{{100,20_000},{100,900_000},{70_001,400_000},{1_300_000,300_000},{100,0}}) {
        seen:[2]map[store.Hash]int
        head,bulk:=noise(c.head,3),noise(c.bulk,5)
        for &found,i in seen {
            id:=base.Asset_Id{0=u64(i+1)}
            w:serial.Writer
            serial.writer_init(&w)
            scratch:[dynamic]u8
            chunks:=[]asset.Build_Chunk{
                {tag=asset.TAG_DEPS,alignment=1,data=mem.ptr_to_bytes(&id)},
                {tag=asset.TAG_RECS,alignment=1,data=head},
                {tag=asset.TAG_BULK,alignment=16,data=bulk},
            }
            testing.expect_value(t,asset.blob_build(&w,asset.fourcc("TEST"),1,id,{},{},chunks[:c.bulk>0?3:2],&scratch),asset.Error.None)
            path:=project.path(root,"asset")
            testing.expect(t,os.write_entire_file(path,serial.writer_bytes(&w))==nil)
            file,fe:=os.open(path)
            size,_:=os.file_size(file)
            if !testing.expect(t,fe==nil) {return}
            defer os.close(file)
            cutter:Release_Cutter
            defer cutter_destroy(&cutter)
            testing.expect(t,cutter_init(&cutter))
            cutter_start(&cutter,file,size,nil)
            whole:=make([dynamic]u8)
            for {
                chunk,ok,failed:=cutter_next(&cutter)
                testing.expect(t,!failed)
                if !ok {break}
                append(&whole,..chunk)
                found[store.address_of_bytes(chunk)]=len(chunk)
            }
            testing.expectf(t,string(whole[:])==string(serial.writer_bytes(&w)),"%v: the chunks are the file",c)
        }
        shared:=0
        for address,size in seen[0] {if address in seen[1] {shared+=size}}
        testing.expectf(t,shared>=c.bulk,"%v: %d bytes shared",c,shared)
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

// Puts the tree of an archive beside its files, as an installation does.
@(private="file")
tree_keep :: proc(t:^testing.T,archive,dir:string) {
    bytes,e:=os.read_entire_file(archive,context.temp_allocator)
    tree,_,le:=online.release_layout(bytes,i64(len(bytes)))
    testing.expect(t,e==nil && le==.None && os.write_entire_file(project.path(dir,INSTALL_TREE,allocator=context.temp_allocator),bytes[:tree])==nil)
}

@(test)
release_install_binds_signed_package_to_selected_version :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=base.test_folder(t,"release-version")
    publisher:=kai.identity_make()
    m:=online.Release_Manifest{game_id={0=1},release_id={0=9},publisher={0=3},created_at=1,
                            engine_version={0='1'},net_version=1,artifact_count=1}
    game,id:=ka.hex(m.game_id[:]),ka.hex(m.release_id[:])
    endpoint:=fmt.tprintf("localhost:7351#%s",ka.hex(publisher.key[:]))
    for name,target in online.RELEASE_TARGETS {
        ship:=project.path(root,name)
        dest:=project.path(root,fmt.tprintf("%s-installed",name))
        archive:=project.path(root,fmt.tprintf("%s.mrel",name))
        windows:=target==.Windows_X86_64
        entry:=windows?"Pilot.exe":"Pilot"
        if !testing.expect(t,os.make_directory_all(ship)==nil &&
            os.write_entire_file(project.path(ship,entry),"game",os.perm(0o755))==nil) {return}
        previous:=target==.Linux_X86_64?"01000000000000000000000000000000":""
        source:=fmt.tprintf("%s\n%s\n%s\n",game,previous,endpoint)
        info,pe:=release_pack_dir(ship,archive,entry,play=source,windows=windows)
        if !testing.expect_value(t,pe,Release_Pack_Error.None) {return}
        x:=&m.artifacts[0]
        x^={target=target,size=i64le(info.archive_bytes),digest=online.Release_Digest(info.digest),
            tree=online.Release_Digest(info.tree)}
        x.revision=x.digest
        base.text_set(x.entry[:],entry)
        if !testing.expect_value(t,online.release_manifest_sign(&m,&publisher),kai.Error.None) {return}
        if !testing.expect_value(t,release_extract_safe(archive,info.tree,dest,1024,2),
                                 Release_Pack_Error.None) {return}
        testing.expect(t,!release_installed(dest,&m,x,false))
        tree_keep(t,archive,dest)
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
    check :: proc(dir,id,inputs:string,target:online.Release_Target,mode:^bool=nil) -> string {
        a:=context.temp_allocator
        archive:=project.path(os.dir(dir),"test.mrel",allocator=a)
        info,e:=release_pack_dir(dir,archive,allocator=a,windows=false,
                                 play=fmt.tprintf("%s\n\nendpoint\n",id))
        if e!=.None {return "Could not pack test game"}
        return game_archive_check(archive,info.tree,info.entry_path,id,inputs,target,mode)
    }
    m:=project.manifest_default("Pilot")
    m.game_id=project.game_id_new()
    id:=base.text_get(m.game_id[:])
    path:=project.path(dir,project.PROJECT_FILE,allocator=a)
    exe:=project.path(dir,"Pilot",allocator=a)
    if !testing.expect(t,project.manifest_write(path,&m).code==.None &&
       os.write_entire_file(exe,"first",os.perm(0o755))==nil) {return}
    testing.expect(t,check(dir,id,"rev",.Linux_X86_64)!="")
    if !testing.expect(t,game_receipt_write(dir,"rev",.Linux_X86_64,false)) {return}
    optimized:=true
    testing.expect(t,check(dir,id,"rev",.Linux_X86_64,&optimized)=="" && !optimized)
    if !testing.expect(t,game_receipt_write(dir,"rev",.Linux_X86_64,true)) {return}
    testing.expect(t,check(dir,id,"rev",.Linux_X86_64,&optimized)=="" && optimized)
    testing.expect(t,check(dir,id,"other",.Linux_X86_64)!="")
    testing.expect(t,check(dir,id,"rev",.Darwin_Arm64)!="")
    testing.expect(t,game_receipt_write(dir,"",.Linux_X86_64,false))
    testing.expect(t,!os.exists(project.path(dir,GAME_RECEIPT,allocator=a)))
    testing.expect(t,check(dir,id,"rev",.Linux_X86_64)!="")
    testing.expect(t,game_receipt_write(dir,"rev",.Linux_X86_64,false))
    testing.expect(t,os.write_entire_file(exe,"other",os.perm(0o755))==nil)
    testing.expect(t,check(dir,id,"rev",.Linux_X86_64)!="")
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
