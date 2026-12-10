package share

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:asset"
import importer "mirai:cook/import"
import "mirai:cook/import/sources"
import "mirai:exchange"
import vcs "mirai:kai"
import "mirai:project"
import "mirai:std/base"
import "mirai:store"
import wire "mirai:net"

// Peers of one simulated network, each with a store, a node, a server host
// others join and a client host it joins with, stepped together at 1 ms.
@(private="file")
Test_Peer :: struct {
    s:store.Store,
    n:Node,
    server,client:^wire.Host,
    endpoint:int, // of its server
    key:wire.Invite_Key, // of the invitation of its server
    pumped:bool,
    mute:bool,    // its hosts keep their connections, and its node reads and answers nothing
}

@(private)
Test_Net :: struct {
    sim:wire.Sim_Network,
    now:f64,
    peers:[3]Test_Peer,
    count:int,
    endpoints:int,
    folder:string,
}

@(private)
test_net :: proc(t:^testing.T,w:^Test_Net,name:string,peers:int) -> bool {
    w.folder=base.test_folder(t,name)
    if w.folder=="" {return false}
    wire.sim_network_init(&w.sim,{seed=11,endpoints=8,packets=1<<16})
    w.count=peers
    for k in 0..<peers {
        p:=&w.peers[k]
        error:store.Error
        if p.s,error=store.open(fmt.tprintf("%s/store-%d",w.folder,k));!testing.expect_value(t,error,store.Error.None) {return false}
        if !testing.expect_value(t,node_init(&p.n,&p.s),.None) {return false}
        private:wire.Key
        for &b,i in private {b=u8(31*k+i+1)}
        p.key=wire.invite_key_from(&private,u64(1000+k))
        p.server=test_host(w,.Server,p.key,&p.endpoint)
        node_host(&p.n,p.server)
        p.pumped=true
    }
    return true
}

@(private="file")
test_host :: proc(w:^Test_Net,mode:wire.Mode,key:wire.Invite_Key,endpoint:^int=nil) -> ^wire.Host {
    h:=new(wire.Host)
    at:=w.endpoints
    w.endpoints+=1
    host_init(h,mode,wire.sim_endpoint_transport(&w.sim,at),key,seed=u64(200+at))
    if endpoint!=nil {endpoint^=at}
    return h
}

// Peer k joins the server of peer from with a client host.
@(private)
test_connect :: proc(w:^Test_Net,k,from:int) {
    p:=&w.peers[k]
    p.client=test_host(w,.Client,{public=w.peers[from].key.public,secret=w.peers[from].key.secret})
    node_host(&p.n,p.client)
    wire.host_connect(p.client,wire.address_memory(w.peers[from].endpoint))
}

@(private)
test_net_destroy :: proc(w:^Test_Net) {
    for &p in w.peers[:w.count] {
        node_destroy(&p.n)
        for h in ([2]^wire.Host{p.server,p.client}) {
            if h!=nil {wire.host_destroy(h);free(h)}
        }
        store.close(&p.s)
    }
    wire.sim_network_destroy(&w.sim)
}

@(private="file")
test_step :: proc(w:^Test_Net) {
    w.now+=0.001
    wire.sim_network_advance(&w.sim,w.now)
    for &p in w.peers[:w.count] {
        if !p.pumped {continue}
        if p.mute {
            for h in ([2]^wire.Host{p.server,p.client}) {
                if h==nil {continue}
                wire.host_poll(h)
                wire.host_update(h,w.now)
            }
            continue
        }
        node_pump(&p.n,w.now)
        for h in ([2]^wire.Host{p.server,p.client}) {
            if h!=nil {wire.host_update(h,w.now)}
        }
    }
}

@(private="file")
Test_Join :: struct {
    desc:Join_Desc,
    report:Join_Report,
    error:string,
    done:bool,
    allocator:mem.Allocator,
}

// An arena of the heap that lives until the test ends: what a join gives back.
@(private="file")
test_arena :: proc(t:^testing.T) -> mem.Allocator {
    arena:=new(mem.Dynamic_Arena,runtime.heap_allocator())
    mem.dynamic_arena_init(arena,runtime.heap_allocator(),runtime.heap_allocator())
    testing.cleanup(t,proc(data:rawptr) {
        arena:=(^mem.Dynamic_Arena)(data)
        mem.dynamic_arena_destroy(arena)
        free(arena,runtime.heap_allocator())
    },arena)
    return mem.dynamic_arena_allocator(arena)
}

// Runs a join of peer k on a thread while the network steps, at most 600
// virtual seconds of its waits. stop_bytes: in the step its node has
// received that many chunk bytes, peer k leaves (its client disconnects and
// it is pumped no more) and its join is stopped, so nothing arrives after
// the stop whenever the thread of the join notices it.
@(private)
test_join :: proc(t:^testing.T,w:^Test_Net,k:int,desc:Join_Desc,stop_bytes:u64=0) -> (report:Join_Report,error:string) {
    run:=Test_Join{desc=desc}
    run.desc.node=&w.peers[k].n
    run.allocator=test_arena(t)
    run.desc.pace=1000
    th:=thread.create_and_start_with_data(&run,proc(data:rawptr) {
        r:=(^Test_Join)(data)
        r.report,r.error=join(r.desc,r.allocator)
        free_all(context.temp_allocator)
        sync.atomic_store(&r.done,true)
    },init_context=context)
    for steps:=0;!sync.atomic_load(&run.done); {
        // The clock moves only while the join waits for it: its work between
        // two waits takes no virtual time, however long it takes for real.
        if w.peers[k].pumped && !node_waiting(run.desc.node) {
            thread.yield()
            continue
        }
        test_step(w)
        steps+=1
        if steps==600_000 {
            testing.expect(t,false,"the join did not end in 600 virtual seconds")
            node_stop(run.desc.node)
        }
        if stop_bytes>0 && w.peers[k].pumped && node_totals(run.desc.node).received>=stop_bytes {
            // As a process that ends: its client says goodbye and nothing more is read.
            w.peers[k].pumped=false
            node_stop(run.desc.node)
            if c:=w.peers[k].client;c!=nil {
                wire.host_disconnect(c,0,.Closed)
                wire.host_poll(c)
                wire.host_update(c,w.now)
            }
        }
    }
    thread.join(th)
    thread.destroy(th)
    return run.report,run.error
}

@(private)
file_put :: proc(root,path:string,data:[]u8,executable:=false) {
    full:=fmt.tprintf("%s/%s",root,path)
    os.make_directory_all(os.dir(full))
    _=os.write_entire_file(full,data)
    if executable {os.change_mode(full,os.Permissions_Default_File+os.Permissions_Execute_All)}
}

// Gives the file at path a time an hour ago, as a file written long before it is read.
@(private="file")
settle :: proc(root,path:string) {
    old:=time.time_add(time.now(),-time.Hour)
    os.change_times(fmt.tprintf("%s/%s",root,path),old,old)
}

@(private="file")
read_text :: proc(root,path:string) -> string {
    data,error:=os.read_entire_file(fmt.tprintf("%s/%s",root,path),context.temp_allocator)
    return error==nil?string(data):"(none)"
}

// The address of the object of data, as a file of those bytes has.
@(private="file")
bytes_address :: proc(data:[]u8) -> store.Hash {
    w:store.Object_Writer
    store.object_writer_init(&w,{procedure=proc(data:rawptr,kind:store.Chunk_Kind,address:store.Hash,bytes:[]u8) -> store.Error {return .None}})
    defer store.object_writer_destroy(&w)
    store.object_write(&w,data)
    root,_,_:=store.object_finish(&w)
    return root
}

@(private)
noise :: proc(size:int,seed:u64) -> []u8 {
    data:=make([]u8,size,context.temp_allocator)
    h:=base.Hostile{state=seed}
    for &b in data {b=u8(base.hostile_next(&h))}
    return data
}

// The files of root that are its own (kai.structural), by path, with their bytes and executable bit.
@(private="file")
own_files :: proc(root:string) -> map[string]string {
    files:=make(map[string]string,context.temp_allocator)
    todo:=make([dynamic]string,context.temp_allocator)
    append(&todo,"")
    for next:=0;next<len(todo);next+=1 {
        listed,_:=os.read_all_directory_by_path(todo[next]==""?root:fmt.tprintf("%s/%s",root,todo[next]),context.temp_allocator)
        for info in listed {
            relative:=todo[next]==""?info.name:fmt.tprintf("%s/%s",todo[next],info.name)
            if vcs.structural(relative) {continue}
            if info.type==.Directory {append(&todo,relative);continue}
            data,_:=os.read_entire_file(fmt.tprintf("%s/%s",root,relative),context.temp_allocator)
            files[relative]=fmt.tprintf("%v%s",info.mode&os.Permissions_Execute_All!={},string(data))
        }
    }
    return files
}

@(private="file")
same_files :: proc(t:^testing.T,a,b:string,loc:=#caller_location) -> bool {
    fa,fb:=own_files(a),own_files(b)
    ok:=testing.expectf(t,len(fa)==len(fb),"%d files and %d",len(fa),len(fb),loc=loc)
    for path,content in fa {
        other,found:=fb[path]
        ok&=testing.expectf(t,found && other==content,"%s is the same in both",path,loc=loc)
    }
    return ok
}

@(private)
wav :: proc(samples:int,seed:u64) -> []u8 {
    file:=make([]u8,44+samples*2,context.temp_allocator)
    put :: proc(file:[]u8,at:int,value:u32,size:int) {for i in 0..<size {file[at+i]=u8(value>>uint(8*i))}}
    copy(file,"RIFF");put(file,4,u32(len(file)-8),4);copy(file[8:],"WAVEfmt ")
    put(file,16,16,4);put(file,20,1,2);put(file,22,1,2);put(file,24,48000,4);put(file,28,96000,4)
    put(file,32,2,2);put(file,34,16,2)
    copy(file[36:],"data");put(file,40,u32(samples*2),4)
    copy(file[44:],noise(samples*2,seed))
    return file
}

// A project at <folder>/host with files of its own, some that are not, and a
// sound imported into its assets whose source then leaves the machine; its
// snapshot offered by peer 0. sound: the imported file, relative to root.
@(private="file")
host_project :: proc(t:^testing.T,w:^Test_Net) -> (root,sound:string,ok:bool) {
    root=fmt.tprintf("%s/host",w.folder)
    file_put(root,"project.mirai",transmute([]u8)string("{}\n"))
    file_put(root,"game/game.odin",transmute([]u8)string("package game\n"))
    file_put(root,"tools/run.sh",transmute([]u8)string("#!/bin/sh\n"),executable=true)
    file_put(root,"assets/big.bin",noise(300<<10,1))
    file_put(root,"assets/empty.txt",nil)
    file_put(root,"assets/deep/a/b/c.txt",transmute([]u8)string("c"))
    file_put(root,".gitignore",transmute([]u8)string(".mirai/\n"))
    file_put(root,".mirai/cache/registry/x",transmute([]u8)string("machine"))
    file_put(root,".git/HEAD",transmute([]u8)string("ref: main"))
    sources_folder:=fmt.tprintf("%s/sources",w.folder)
    file_put(sources_folder,"beep.wav",wav(4800,2))
    report,error:=sources.project_import(root,fmt.tprintf("%s/beep.wav",sources_folder),"sounds",{store=&w.peers[0].s},allocator=context.temp_allocator)
    if !testing.expectf(t,error.code==.None,"%s",error.message) || !testing.expect_value(t,len(report.assets),1) {return}
    sound=fmt.tprintf("assets/sounds/%s",os.base(report.assets[0].path))
    // Its source is on no peer from now on.
    testing.expect(t,os.rename(sources_folder,fmt.tprintf("%s/gone",w.folder))==nil)
    return root,sound,host_offer(t,w,root)
}

@(private)
host_offer :: proc(t:^testing.T,w:^Test_Net,root:string) -> bool {
    s:=&w.peers[0].s
    folders:=make([dynamic]store.Hash,context.temp_allocator)
    snap,address,_,error:=snapshot_take(s,root,"game",&folders,allocator=context.temp_allocator)
    if !testing.expectf(t,error=="","%s",error) {return false}
    digits:[64]u8
    if !testing.expect_value(t,offer_set(s,root,offer_name(w.peers[0].key.secret,&digits),address,"game"),.None) {return false}
    node_serve(&w.peers[0].n,..folders[:])
    for e in snap.entries {node_serve(&w.peers[0].n,e.address)}
    return true
}

@(private)
join_desc :: proc(w:^Test_Net,from:int,folder:string) -> Join_Desc {
    digits:=new([64]u8,context.temp_allocator)
    return {offer=offer_name(w.peers[from].key.secret,digits),folder=folder,parent=w.folder}
}

@(test)
the_snapshot_leaves_out_what_the_layout_says_and_round_trips :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"share-snapshot")
    if folder=="" {return}
    root:=fmt.tprintf("%s/game",folder)
    file_put(root,"project.mirai",transmute([]u8)string("{}\n"))
    file_put(root,"tools/run.sh",transmute([]u8)string("#!/bin/sh\n"),executable=true)
    file_put(root,"assets/b.txt",transmute([]u8)string("b"))
    file_put(root,"assets/empty.txt",nil)
    file_put(root,".gitignore",transmute([]u8)string(".mirai/\n"))
    file_put(root,".mirai/build/out.o",transmute([]u8)string("built"))
    file_put(root,".git/HEAD",transmute([]u8)string("ref: main"))
    for path in ([]string{"project.mirai","tools/run.sh","assets/b.txt","assets/empty.txt",".gitignore"}) {settle(root,path)}
    s,open_error:=store.open(fmt.tprintf("%s/store",folder))
    if !testing.expect_value(t,open_error,store.Error.None) {return}
    defer store.close(&s)
    snap,address,report,error:=snapshot_take(&s,root,"game",nil,allocator=context.temp_allocator)
    if !testing.expectf(t,error=="","%s",error) {return}
    paths:=make([dynamic]string,context.temp_allocator)
    for e in snap.entries {append(&paths,e.path)}
    testing.expectf(t,fmt.tprint(paths[:])==`[".gitignore", "assets/b.txt", "assets/empty.txt", "project.mirai", "tools/run.sh"]`,"the files of its own, sorted: %v",paths[:])
    run,_:=snapshot_find(&snap,"tools/run.sh")
    b,_:=snapshot_find(&snap,"assets/b.txt")
    empty,_:=snapshot_find(&snap,"assets/empty.txt")
    run_kind:=vcs.Entry_Kind.File when ODIN_OS==.Windows else vcs.Entry_Kind.Executable
    testing.expect(t,run.kind==run_kind && b.kind==.File && b.size==1 && store.chunk_has(&s,b.address) && b.address==bytes_address(transmute([]u8)string("b")))
    testing.expect(t,empty.address==vcs.empty_address() && empty.address==bytes_address(nil))
    testing.expect_value(t,report.put,5)

    // The tree reads back as the files, and the flat base a joiner keeps too.
    again,read_error:=snapshot_read(&s,address,"game",allocator=context.temp_allocator)
    testing.expect_value(t,read_error,vcs.Error.None)
    testing.expect(t,again.name=="game" && len(again.entries)==len(snap.entries))
    for e,at in again.entries {testing.expectf(t,e==snap.entries[at],"%s round-trips",e.path)}
    bytes:=snapshot_encode(snap,context.temp_allocator)
    based,decoded:=snapshot_decode(bytes,context.temp_allocator)
    testing.expect(t,decoded && based.name=="game")
    for e,at in based.entries {testing.expectf(t,e==snap.entries[at],"%s round-trips in the base",e.path)}
    for cut in 0..<len(bytes) {
        _,cut_decoded:=snapshot_decode(bytes[:cut],context.temp_allocator)
        testing.expectf(t,!cut_decoded,"a base cut at %d is refused",cut)
    }
    // The same files put again give the same tree.
    rebuilt,_:=snapshot_put(&s,&based)
    testing.expect(t,rebuilt==address,"the tree is a function of the files")

    // Taken again with nothing changed, nothing is read into the store and the tree is the same.
    _,second,second_report,_:=snapshot_take(&s,root,"game",nil,allocator=context.temp_allocator)
    testing.expect(t,second==address && second_report.put==0,"the index knows every file")

    // A file read just after it was written is not learned: a change of the same size within the same time is read.
    // A time in whole seconds, which every system keeps exactly.
    moment:=time.from_nanoseconds(time.to_unix_nanoseconds(time.now())/1e9*1e9)
    file_put(root,"assets/fresh.txt",transmute([]u8)string("one"))
    os.change_times(fmt.tprintf("%s/assets/fresh.txt",root),moment,moment)
    snapshot_take(&s,root,"game",nil,allocator=context.temp_allocator)
    file_put(root,"assets/fresh.txt",transmute([]u8)string("two"))
    os.change_times(fmt.tprintf("%s/assets/fresh.txt",root),moment,moment)
    later,_,_,_:=snapshot_take(&s,root,"game",nil,allocator=context.temp_allocator)
    fresh,_:=snapshot_find(&later,"assets/fresh.txt")
    testing.expect(t,fresh.address==bytes_address(transmute([]u8)string("two")),"the second bytes are shared")

    // A file that changed after it was listed: its entry has the size of what was put, which the joiner checks, and the index does not learn it.
    file_put(root,"assets/growing.txt",transmute([]u8)string("abc"))
    settle(root,"assets/growing.txt")
    listed,_:=os.stat(fmt.tprintf("%s/assets/growing.txt",root),context.temp_allocator)
    file_put(root,"assets/growing.txt",transmute([]u8)string("abcdef"))
    index:=make(Index,context.temp_allocator)
    e,put,put_error:=entry_take(&s,&index,root,"assets/growing.txt",listed,allocator=context.temp_allocator)
    testing.expect(t,put_error==.None && put && e.size==6 && e.address==bytes_address(transmute([]u8)string("abcdef")))
    testing.expect(t,"assets/growing.txt" not_in index,"what changed while it was read is read again next time")
}

// A tree is checked by Kai (hostile_kai_records_are_refused); a snapshot also
// refuses a file that is not the project's own, a conflict, and an offer that
// is not one.
@(test)
hostile_snapshots_and_offers_are_refused :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"share-hostile")
    if folder=="" {return}
    s,open_error:=store.open(fmt.tprintf("%s/store",folder))
    if !testing.expect_value(t,open_error,store.Error.None) {return}
    defer store.close(&s)
    x,_:=store.put(&s,transmute([]u8)string("x"))
    conflict,_:=store.put(&s,transmute([]u8)string("not a conflict"))
    Case :: struct {files:[]vcs.File,error:vcs.Error}
    cases:=[?]Case{
        {{{path=".mirai/build/out.o",kind=.File,address=x,size=1}},.Corrupt},
        {{{path=".git/HEAD",kind=.File,address=x,size=1}},.Corrupt},
        {{{path="a.txt",kind=.Conflict,address=conflict}},.Corrupt},
        {{{path="a.txt",kind=.File,address=x,size=1},{path="tools/run",kind=.Executable,address=x,size=1}},.None},
    }
    for c in cases {
        root,_:=vcs.tree_build(&s,c.files)
        _,error:=snapshot_read(&s,root,"game",allocator=context.temp_allocator)
        testing.expectf(t,error==c.error,"%v: %v, not %v",c.files,error,c.error)
    }
    _,missing:=snapshot_read(&s,store.address_of_bytes(transmute([]u8)string("?")),"game",allocator=context.temp_allocator)
    testing.expect_value(t,missing,vcs.Error.Missing)
    _,plain:=snapshot_read(&s,x,"game",allocator=context.temp_allocator)
    testing.expect_value(t,plain,vcs.Error.Corrupt)

    root,_:=vcs.tree_build(&s,{{path="a.txt",kind=.File,address=x,size=1}})
    testing.expect_value(t,offer_set(&s,folder,"offer",root,"game"),store.Error.None)
    testing.expect_value(t,offer_set(&s,folder,"offer",root,".."),store.Error.Invalid_Argument)
    object,_:=store.ref_get(&s,NAMESPACE,"offer")
    address,kind,name,read_error:=offer_read(&s,object,context.temp_allocator)
    testing.expect(t,read_error==.None && address==root && kind==.Project && name=="game")
    good:=make([]u8,2+32+1+4,context.temp_allocator)
    o,_:=store.object_open(&s,object)
    testing.expect_value(t,store.object_read(&o,0,good),store.Error.None)
    store.object_close(&o)
    // Another version, an unknown kind, no root, a name length that lies, a name that is no folder's, cut or longer.
    Edit :: struct {at:int,value:u8,size:int}
    for edit in ([?]Edit{{0,2,0},{1,2,0},{2+32,3,0},{2+32,5,0},{2+32+1,'/',0},{0,3,-1},{0,3,+1}}) {
        bad:=make([]u8,len(good)+max(edit.size,0),context.temp_allocator)
        copy(bad,good)
        bad=bad[:len(good)+edit.size]
        bad[edit.at]=edit.value
        hostile,_:=store.put(&s,bad)
        _,_,_,hostile_error:=offer_read(&s,hostile,context.temp_allocator)
        testing.expectf(t,hostile_error!=.None,"an offer edited by %v is refused",edit)
    }
    no_root:=slice.clone(good,context.temp_allocator)
    for &b in no_root[2:2+32] {b=0}
    hostile,_:=store.put(&s,no_root)
    _,_,_,no_root_error:=offer_read(&s,hostile,context.temp_allocator)
    testing.expect(t,no_root_error!=.None,"an offer of no root is refused")
}

@(test)
a_join_reproduces_the_files_and_its_imported_assets_load_without_sources :: proc(t:^testing.T) {
    w:Test_Net
    if !test_net(t,&w,"share-join",2) {return}
    defer test_net_destroy(&w)
    root,sound,ok:=host_project(t,&w)
    if !ok {return}
    test_connect(&w,1,0)
    report,error:=test_join(t,&w,1,join_desc(&w,0,""))
    if !testing.expectf(t,error=="","%s",error) {return}
    joined:=fmt.tprintf("%s/game",w.folder)
    testing.expect_value(t,report.folder,joined)
    testing.expect(t,len(report.kept)==0 && report.written==report.files)
    same_files(t,root,joined)
    testing.expect(t,!os.exists(fmt.tprintf("%s/.mirai/cache",joined)) && !os.exists(fmt.tprintf("%s/.git",joined)),"what is not the project's stays home")
    a:asset.Asset
    if testing.expectf(t,asset.asset_load(&a,fmt.tprintf("%s/%s",joined,sound),context.temp_allocator)==.None,"%s loads on the joiner",sound) {
        testing.expect_value(t,a.blob.header.kind,asset.KIND_SOUND)
        asset.asset_close(&a)
    }
}

@(test)
a_join_writes_identical_folders_at_each_path :: proc(t:^testing.T) {
    w:Test_Net
    if !test_net(t,&w,"share-identical-folders",2) {return}
    defer test_net_destroy(&w)
    root:=fmt.tprintf("%s/host",w.folder)
    file_put(root,"project.mirai",transmute([]u8)string("{}\n"))
    file_put(root,"assets/a/item.txt",transmute([]u8)string("same file"))
    file_put(root,"assets/b/item.txt",transmute([]u8)string("same file"))
    if !host_offer(t,&w,root) {return}
    test_connect(&w,1,0)
    report,error:=test_join(t,&w,1,join_desc(&w,0,""))
    if !testing.expectf(t,error=="","%s",error) {return}
    same_files(t,root,report.folder)
}

@(test)
a_second_join_updates_the_folder_by_three_ways :: proc(t:^testing.T) {
    w:Test_Net
    if !test_net(t,&w,"share-update",2) {return}
    defer test_net_destroy(&w)
    root:=fmt.tprintf("%s/host",w.folder)
    for name in ([?]string{"host_changes","host_removes","both_change","host_removes_joiner_changes","joiner_removes_host_changes","joiner_changes","same","Case_only","Case_changed"}) {
        file_put(root,fmt.tprintf("files/%s.txt",name),transmute([]u8)fmt.tprintf("%s 1",name))
    }
    file_put(root,"Folder/inside.txt",transmute([]u8)string("inside 1"))
    file_put(root,"files/both_merge.txt",transmute([]u8)string("a\nb\nc\n"))
    if !host_offer(t,&w,root) {return}
    test_connect(&w,1,0)
    joined:=fmt.tprintf("%s/joined",w.folder)
    if _,error:=test_join(t,&w,1,join_desc(&w,0,joined));!testing.expectf(t,error=="","%s",error) {return}

    file_put(root,"files/host_changes.txt",transmute([]u8)string("host 2"))
    os.remove(fmt.tprintf("%s/files/host_removes.txt",root))
    file_put(root,"files/added/new.txt",transmute([]u8)string("new"))
    file_put(root,"files/both_change.txt",transmute([]u8)string("host 2"))
    os.remove(fmt.tprintf("%s/files/host_removes_joiner_changes.txt",root))
    file_put(root,"files/joiner_removes_host_changes.txt",transmute([]u8)string("host 2"))
    file_put(joined,"files/both_change.txt",transmute([]u8)string("joiner 2"))
    file_put(joined,"files/host_removes_joiner_changes.txt",transmute([]u8)string("joiner 2"))
    os.remove(fmt.tprintf("%s/files/joiner_removes_host_changes.txt",joined))
    file_put(joined,"files/joiner_changes.txt",transmute([]u8)string("joiner 2"))
    // Both changed other lines: the text merges.
    file_put(root,"files/both_merge.txt",transmute([]u8)string("A\nb\nc\n"))
    file_put(joined,"files/both_merge.txt",transmute([]u8)string("a\nb\nC\n"))
    // Renames that change only the case: of a file, of a file with its bytes, of a folder.
    os.rename(fmt.tprintf("%s/files/Case_only.txt",root),fmt.tprintf("%s/files/case_only.txt",root))
    os.rename(fmt.tprintf("%s/files/Case_changed.txt",root),fmt.tprintf("%s/files/case_changed.txt",root))
    file_put(root,"files/case_changed.txt",transmute([]u8)string("changed 2"))
    os.rename(fmt.tprintf("%s/Folder",root),fmt.tprintf("%s/folder",root))
    if !host_offer(t,&w,root) {return}
    report,error:=test_join(t,&w,1,join_desc(&w,0,joined))
    if !testing.expectf(t,error=="","%s",error) {return}
    read :: proc(root,name:string) -> string {
        data,error:=os.read_entire_file(fmt.tprintf("%s/files/%s",root,name),context.temp_allocator)
        return error==nil?string(data):"(none)"
    }
    testing.expect_value(t,read(joined,"host_changes.txt"),"host 2")
    testing.expect_value(t,read(joined,"host_removes.txt"),"(none)")
    testing.expect_value(t,read(joined,"added/new.txt"),"new")
    testing.expect_value(t,read(joined,"both_change.txt"),"joiner 2")
    testing.expect_value(t,read(joined,"host_removes_joiner_changes.txt"),"joiner 2")
    testing.expect_value(t,read(joined,"joiner_removes_host_changes.txt"),"(none)")
    testing.expect_value(t,read(joined,"joiner_changes.txt"),"joiner 2")
    testing.expect_value(t,read(joined,"same.txt"),"same 1")
    testing.expect_value(t,read(joined,"both_merge.txt"),"A\nb\nC\n")
    testing.expect_value(t,report.merged,1)
    // Where case folds, a rename by case is one file renamed in place; elsewhere one removed and one written.
    folds:=folds_case(joined)
    testing.expectf(t,report.written==(folds?4:6) && report.removed==(folds?1:4),"the host's changes and its new file are written, its removals applied: %d, %d",report.written,report.removed)
    names :: proc(folder:string) -> string {
        listed,_:=os.read_all_directory_by_path(folder,context.temp_allocator)
        list:=make([dynamic]string,context.temp_allocator)
        for info in listed {append(&list,info.name)}
        return strings.join(list[:]," ",context.temp_allocator)
    }
    renamed :: proc(t:^testing.T,joined:string) {
        testing.expect_value(t,read_text(joined,"files/case_only.txt"),"Case_only 1")
        testing.expect_value(t,read_text(joined,"files/case_changed.txt"),"changed 2")
        testing.expect_value(t,read_text(joined,"folder/inside.txt"),"inside 1")
        listed:=fmt.tprintf("%s %s",names(fmt.tprintf("%s/files",joined)),names(joined))
        testing.expectf(t,strings.contains(listed,"case_only.txt") && strings.contains(listed,"case_changed.txt") && strings.contains(listed,"folder") && !strings.contains(listed,"Case_") && !strings.contains(listed,"Folder"),"the names are the host's: %s",listed)
    }
    renamed(t,joined)
    kept:=strings.join(report.kept[:],"\n",context.temp_allocator)
    testing.expectf(t,len(report.kept)==3 && strings.contains(kept,"both_change") && strings.contains(kept,"host_removes_joiner_changes") && strings.contains(kept,"joiner_removes_host_changes"),"what both changed is reported: %s",kept)

    // Once more with nothing changed on either side: nothing is written, and what was kept stays kept.
    again,again_error:=test_join(t,&w,1,join_desc(&w,0,joined))
    testing.expect(t,again_error=="" && again.written==0 && again.removed==0)
    renamed(t,joined)
}

// A join does not overwrite what the joiner changes after its plan: a file
// made where the host adds one, a file changed that the host changed too.
@(test)
a_join_keeps_what_the_joiner_changes_while_it_runs :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"share-meanwhile")
    if folder=="" {return}
    s,open_error:=store.open(fmt.tprintf("%s/store",folder))
    if !testing.expect_value(t,open_error,store.Error.None) {return}
    defer store.close(&s)
    n:Node
    n.s=&s
    d:=Join_Desc{node=&n}
    joined:=fmt.tprintf("%s/joined",folder)
    bytes :: proc(text:string) -> []u8 {return transmute([]u8)text}
    entries:=make([]vcs.File,3,context.temp_allocator)
    for name,k in ([3]string{"a","b","c"}) {
        address,_:=store.put(&s,bytes(fmt.tprintf("host %s",name)))
        entries[k]={path=fmt.tprintf("%s.txt",name),address=address,size=6}
    }
    store.commit(&s)
    snap:=Snapshot{name="game",entries=entries}
    file_put(joined,"b.txt",bytes("base b"))
    file_put(joined,"c.txt",bytes("base c"))
    plan:Plan
    plan.write=make([dynamic]Write,context.temp_allocator)
    append(&plan.write,Write{at=0},Write{at=1,present=true,base=bytes_address(bytes("base b"))},Write{at=2,present=true,base=bytes_address(bytes("base c"))})
    // After the plan, before the objects arrive.
    file_put(joined,"a.txt",bytes("mine a"))
    file_put(joined,"b.txt",bytes("mine b"))
    index:=make(Index,context.temp_allocator)
    report:=Join_Report{kept=make([dynamic]string,context.temp_allocator),failed=make([dynamic]string,context.temp_allocator)}
    join_write(&d,&snap,&plan,{0,1,2},&index,joined,&report)
    testing.expect_value(t,read_text(joined,"a.txt"),"mine a")
    testing.expect_value(t,read_text(joined,"b.txt"),"mine b")
    testing.expect_value(t,read_text(joined,"c.txt"),"host c")
    testing.expectf(t,report.written==1 && len(report.kept)==2 && len(report.failed)==0,"%v",report)
    for w in plan.write {testing.expect(t,w.done,"what is kept on purpose is done")}

    // Edited while its replacement is copied, after the check before the copy.
    file_put(joined,"c.txt",bytes("base c"))
    clear(&plan.write)
    append(&plan.write,Write{at=2,present=true,base=bytes_address(bytes("base c"))})
    Edit :: struct {joined:string}
    edit:=Edit{joined}
    hooks:=Join_Hooks{data=&edit,saved=proc(data:rawptr,path:string) {
        file_put((^Edit)(data).joined,path,transmute([]u8)string("mine c"))
    }}
    n.hooks=&hooks
    late:=Join_Report{kept=make([dynamic]string,context.temp_allocator),failed=make([dynamic]string,context.temp_allocator)}
    join_write(&d,&snap,&plan,{0},&index,joined,&late)
    n.hooks=nil
    testing.expect_value(t,read_text(joined,"c.txt"),"mine c")
    testing.expectf(t,late.written==0 && len(late.kept)==1 && plan.write[0].done,"%v",late)
}

// A join never writes or removes through a link inside its folder: a file of
// the host's under a linked folder, a linked file it replaces and a file it
// removed under a linked folder are refused and reported by path, and what
// the links lead to stays as it was.
@(test)
a_join_never_follows_a_link_inside_its_folder :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"share-links")
    if folder=="" {return}
    s,open_error:=store.open(fmt.tprintf("%s/store",folder))
    if !testing.expect_value(t,open_error,store.Error.None) {return}
    defer store.close(&s)
    n:Node
    n.s=&s
    d:=Join_Desc{node=&n}
    joined:=fmt.tprintf("%s/joined",folder)
    outside:=fmt.tprintf("%s/outside",folder)
    bytes :: proc(text:string) -> []u8 {return transmute([]u8)text}
    file_put(outside,"old.txt",bytes("old"))
    file_put(outside,"target.txt",bytes("target"))
    file_put(joined,"plain.txt",bytes("plain 1"))
    if os.symlink(outside,fmt.tprintf("%s/linked",joined))!=nil {
        when ODIN_OS==.Windows {return}
        testing.expect(t,false,"a link can be made here")
        return
    }
    os.symlink(fmt.tprintf("%s/target.txt",outside),fmt.tprintf("%s/file.txt",joined))
    entry :: proc(s:^store.Store,path,text:string) -> vcs.File {
        address,_:=store.put(s,transmute([]u8)text)
        return {path=path,address=address,size=u64(len(text))}
    }
    last_entries:=[]vcs.File{entry(&s,"file.txt","target"),entry(&s,"linked/old.txt","old"),entry(&s,"plain.txt","plain 1")}
    snap_entries:=[]vcs.File{entry(&s,"file.txt","host"),entry(&s,"linked/deep/new.txt","host"),entry(&s,"plain.txt","plain 2")}
    store.commit(&s)
    last:=Snapshot{name="game",entries=last_entries}
    snap:=Snapshot{name="game",entries=snap_entries}
    index:=make(Index,context.temp_allocator)
    report:=Join_Report{kept=make([dynamic]string,context.temp_allocator),failed=make([dynamic]string,context.temp_allocator)}
    plan:=join_plan(&snap,&last,&index,joined,&report,context.temp_allocator)
    list:=make([dynamic]int,context.temp_allocator)
    for _,k in plan.write {append(&list,k)}
    join_write(&d,&snap,&plan,list[:],&index,joined,&report)
    join_remove(&last,&plan,&index,joined,&report)
    testing.expect_value(t,read_text(outside,"old.txt"),"old")
    testing.expect_value(t,read_text(outside,"target.txt"),"target")
    testing.expect_value(t,read_text(outside,"deep/new.txt"),"(none)")
    testing.expect_value(t,read_text(joined,"plain.txt"),"plain 2")
    listed:=strings.join(report.failed[:],"\n",context.temp_allocator)
    testing.expectf(t,len(report.failed)==3 && strings.contains(listed,"file.txt:") && strings.contains(listed,"linked/deep/new.txt:") && strings.contains(listed,"linked/old.txt:") && strings.contains(listed,"is a link"),"each refused by path: %s",listed)
    testing.expect_value(t,report.written,1)
    testing.expect_value(t,report.removed,0)
}

// A file that cannot be written does not stop the join: a read-only file, a
// read-only file the host removed and a file in a read-only folder are listed
// with how to fix them, the rest is written, and once fixed the same join
// completes them.
@(test)
a_join_writes_what_it_can_and_running_it_again_completes_it :: proc(t:^testing.T) {
    w:Test_Net
    if !test_net(t,&w,"share-incomplete",2) {return}
    defer test_net_destroy(&w)
    root:=fmt.tprintf("%s/host",w.folder)
    for name in ([?]string{"files/a.txt","files/locked.txt","files/gone.txt","shut/x.txt"}) {file_put(root,name,transmute([]u8)fmt.tprintf("%s 1",name))}
    if !host_offer(t,&w,root) {return}
    test_connect(&w,1,0)
    joined:=fmt.tprintf("%s/joined",w.folder)
    if _,error:=test_join(t,&w,1,join_desc(&w,0,joined));!testing.expectf(t,error=="","%s",error) {return}

    file_put(root,"files/a.txt",transmute([]u8)string("a 2"))
    file_put(root,"files/locked.txt",transmute([]u8)string("locked 2"))
    os.remove(fmt.tprintf("%s/files/gone.txt",root))
    file_put(root,"shut/new.txt",transmute([]u8)string("new"))
    if !host_offer(t,&w,root) {return}
    writable_set(fmt.tprintf("%s/files/locked.txt",joined),false)
    writable_set(fmt.tprintf("%s/files/gone.txt",joined),false)
    when ODIN_OS!=.Windows {writable_set(fmt.tprintf("%s/shut",joined),false)}
    fix :: proc(joined:string) {
        writable_set(fmt.tprintf("%s/files/locked.txt",joined),true)
        writable_set(fmt.tprintf("%s/files/gone.txt",joined),true)
        when ODIN_OS!=.Windows {writable_set(fmt.tprintf("%s/shut",joined),true)}
    }
    defer fix(joined)
    report,error:=test_join(t,&w,1,join_desc(&w,0,joined))
    if !testing.expectf(t,error=="","%s",error) {return}
    testing.expect_value(t,read_text(joined,"files/a.txt"),"a 2")
    testing.expect_value(t,read_text(joined,"files/locked.txt"),"files/locked.txt 1")
    testing.expect_value(t,read_text(joined,"files/gone.txt"),"files/gone.txt 1")
    listed:=strings.join(report.failed[:],"\n",context.temp_allocator)
    when ODIN_OS==.Windows {
        testing.expectf(t,len(report.failed)==2 && strings.contains(listed,"locked.txt is read-only") && strings.contains(listed,"gone.txt is read-only"),"each failure by path, with how to fix it: %s",listed)
        testing.expect(t,report.written==2 && report.removed==0)
    } else {
        testing.expect_value(t,read_text(joined,"shut/new.txt"),"(none)")
        testing.expectf(t,len(report.failed)==3 && strings.contains(listed,"locked.txt is read-only") && strings.contains(listed,"gone.txt is read-only") && strings.contains(listed,"shut is read-only"),"each failure by path, with how to fix it: %s",listed)
        testing.expect(t,report.written==1 && report.removed==0)
    }

    fix(joined)
    again,again_error:=test_join(t,&w,1,join_desc(&w,0,joined))
    if !testing.expectf(t,again_error=="","%s",again_error) {return}
    want_written:=1 when ODIN_OS==.Windows else 2
    testing.expectf(t,len(again.failed)==0 && len(again.kept)==0 && again.written==want_written && again.removed==1,"%v",again)
    same_files(t,root,joined)
}

@(test)
a_stopped_join_resumes_without_fetching_again_what_it_has :: proc(t:^testing.T) {
    w:Test_Net
    if !test_net(t,&w,"share-resume",2) {return}
    defer test_net_destroy(&w)
    root:=fmt.tprintf("%s/host",w.folder)
    for k in 0..<8 {file_put(root,fmt.tprintf("data/%d.bin",k),noise(512<<10,u64(10+k)))}
    if !host_offer(t,&w,root) {return}
    test_connect(&w,1,0)
    joined:=fmt.tprintf("%s/joined",w.folder)
    TOTAL :: 8*(512<<10)
    _,stopped:=test_join(t,&w,1,join_desc(&w,0,joined),TOTAL/2)
    testing.expect(t,strings.contains(stopped,"stopped"),"the join was stopped")
    first:=node_totals(&w.peers[1].n).received
    testing.expectf(t,first>=TOTAL/2 && first<TOTAL,"it stopped in the middle: %d bytes",first)

    // Run again: a new node over the same store.
    node_destroy(&w.peers[1].n)
    if !testing.expect_value(t,node_init(&w.peers[1].n,&w.peers[1].s),.None) {return}
    node_host(&w.peers[1].n,w.peers[1].server)
    w.peers[1].pumped=true
    wire.host_destroy(w.peers[1].client)
    free(w.peers[1].client)
    w.peers[1].client=nil
    test_connect(&w,1,0)
    report,error:=test_join(t,&w,1,join_desc(&w,0,joined))
    if !testing.expectf(t,error=="","%s",error) {return}
    again:=node_totals(&w.peers[1].n).received
    // What arrived before the stop is in the store, whole objects and chunks of others: it is not asked again.
    testing.expectf(t,first+again<=TOTAL+store.CHUNK_MAX+exchange.ROOT_BUDGET,"%d bytes received again after %d",again,first)
    testing.expect(t,report.fetched>0,"the resume fetched the rest")
    same_files(t,root,joined)
}

@(test)
a_third_peer_joins_from_the_second :: proc(t:^testing.T) {
    w:Test_Net
    if !test_net(t,&w,"share-third",3) {return}
    defer test_net_destroy(&w)
    root,_,ok:=host_project(t,&w)
    if !ok {return}
    test_connect(&w,1,0)
    second:=fmt.tprintf("%s/second",w.folder)
    desc:=join_desc(&w,0,second)
    digits:[64]u8
    desc.own_offer=offer_name(w.peers[1].key.secret,&digits)
    if _,error:=test_join(t,&w,1,desc);!testing.expectf(t,error=="","%s",error) {return}
    // The host is gone: all comes from the second.
    w.peers[0].pumped=false
    test_connect(&w,2,1)
    third:=fmt.tprintf("%s/third",w.folder)
    report,error:=test_join(t,&w,2,join_desc(&w,1,third))
    if !testing.expectf(t,error=="","%s",error) {return}
    testing.expect(t,len(report.failed)==0 && len(report.kept)==0)
    same_files(t,root,third)
}

// A peer that joined from the joiner and names another snapshot under the
// host's invitation, answering before the host does, is not asked: the
// snapshot of an invitation comes only from the host it connects to.
@(test)
a_downstream_peer_cannot_substitute_the_snapshot :: proc(t:^testing.T) {
    w:Test_Net
    if !test_net(t,&w,"share-substitute",3) {return}
    defer test_net_destroy(&w)
    root:=fmt.tprintf("%s/host",w.folder)
    file_put(root,"project.mirai",transmute([]u8)string("{}\n"))
    file_put(root,"assets/real.txt",transmute([]u8)string("real"))
    if !host_offer(t,&w,root) {return}
    fake:=fmt.tprintf("%s/fake",w.folder)
    file_put(fake,"project.mirai",transmute([]u8)string("{}\n"))
    file_put(fake,"assets/fake.txt",transmute([]u8)string("fake"))
    folders:=make([dynamic]store.Hash,context.temp_allocator)
    snap,address,_,error:=snapshot_take(&w.peers[2].s,fake,"game",&folders,allocator=context.temp_allocator)
    if !testing.expectf(t,error=="","%s",error) {return}
    digits:[64]u8
    if !testing.expect_value(t,offer_set(&w.peers[2].s,fake,offer_name(w.peers[0].key.secret,&digits),address,"game"),.None) {return}
    node_serve(&w.peers[2].n,..folders[:])
    for e in snap.entries {node_serve(&w.peers[2].n,e.address)}
    // The downstream peer is connected to the joiner first, and the host answers late.
    test_connect(&w,2,1)
    wire.sim_endpoint_conditions(&w.sim,w.peers[0].endpoint,{latency=0.2})
    test_connect(&w,1,0)
    joined:=fmt.tprintf("%s/joined",w.folder)
    if _,join_error:=test_join(t,&w,1,join_desc(&w,0,joined));!testing.expectf(t,join_error=="","%s",join_error) {return}
    same_files(t,root,joined)
}

// A host that stays connected and answers nothing, and one whose snapshot names
// a file it does not have, end the join within a bounded time: the first with
// why, the second with the file reported by path.
@(test)
a_host_that_withholds_ends_the_join_in_bounded_time :: proc(t:^testing.T) {
    w:Test_Net
    if !test_net(t,&w,"share-withholds",2) {return}
    defer test_net_destroy(&w)
    s:=&w.peers[0].s
    here,_:=store.put(s,transmute([]u8)string("here"))
    gone:=bytes_address(noise(1000,9))
    withheld:=Snapshot{name="game",entries={{path="assets/gone.bin",address=gone,size=1000},{path="here.txt",address=here,size=4}}}
    snapshot,_:=snapshot_put(s,&withheld)
    digits:[64]u8
    if !testing.expect_value(t,offer_set(s,w.folder,offer_name(w.peers[0].key.secret,&digits),snapshot,"game"),.None) {return}
    test_connect(&w,1,0)
    started:=w.now
    report,error:=test_join(t,&w,1,join_desc(&w,0,fmt.tprintf("%s/joined",w.folder)))
    testing.expectf(t,error=="" && len(report.failed)==1 && strings.contains(report.failed[0],"assets/gone.bin") && report.written==1,"%s %v",error,report.failed)
    testing.expectf(t,w.now-started<60,"the file is reported in bounded time: %.1f s",w.now-started)

    w.peers[0].mute=true
    started=w.now
    _,silent:=test_join(t,&w,1,join_desc(&w,0,fmt.tprintf("%s/other",w.folder)))
    testing.expectf(t,silent!="" && w.now-started<60,"a silent host ends the join in bounded time: %.1f s, %s",w.now-started,silent)
}

// A host whose snapshot lies about the size of a file, and one whose root is
// larger than a folder can be, are refused without writing anything.
@(test)
a_lying_size_and_an_oversized_folder_are_refused :: proc(t:^testing.T) {
    w:Test_Net
    if !test_net(t,&w,"share-lies",2) {return}
    defer test_net_destroy(&w)
    s:=&w.peers[0].s
    address,_:=store.put(s,noise(200<<10,5))
    lying:=Snapshot{name="game",entries={{path="a.bin",address=address,size=100}}}
    snapshot,_:=snapshot_put(s,&lying)
    digits:[64]u8
    if !testing.expect_value(t,offer_set(s,w.folder,offer_name(w.peers[0].key.secret,&digits),snapshot,"game"),.None) {return}
    test_connect(&w,1,0)
    joined:=fmt.tprintf("%s/joined",w.folder)
    lied,error:=test_join(t,&w,1,join_desc(&w,0,joined))
    testing.expectf(t,error=="" && len(lied.failed)==1 && strings.contains(lied.failed[0],"not honest"),"%s %v",error,lied.failed)
    testing.expect(t,!os.exists(fmt.tprintf("%s/a.bin",joined)))

    huge:=make([]u8,vcs.FOLDER_BYTES_MAX+1,context.temp_allocator)
    large,_:=store.put(s,huge)
    store.commit(s)
    if !testing.expect_value(t,offer_set(s,w.folder,offer_name(w.peers[0].key.secret,&digits),large,"game"),.None) {return}
    _,refused:=test_join(t,&w,1,join_desc(&w,0,fmt.tprintf("%s/other",w.folder)))
    testing.expectf(t,strings.contains(refused,"more than"),"%s",refused)
    testing.expectf(t,node_totals(&w.peers[1].n).received<4<<20,"the folder was refused before it came: %d bytes",node_totals(&w.peers[1].n).received)
}

// Invariant: a join after one file changed at a depth of d folders receives
// at most d+2 objects (the folders on its path, the root and the file), each
// as its root with at most exchange.ROOT_BUDGET of what follows it and the
// chunks its change rewrote (two at most) and one node per level: a bound of
// the depth alone, whatever the number of files of the project.
@(test)
a_rejoin_after_one_file_changed_receives_what_does_not_grow_with_the_project :: proc(t:^testing.T) {
    DEPTH :: 3 // assets/<a>/<b>
    BOUND :: (DEPTH+2)*(exchange.ROOT_BUDGET+2*store.CHUNK_MAX)
    for files in ([2]int{96,1536}) {
        w:Test_Net
        if !test_net(t,&w,fmt.tprintf("share-rejoin-%d",files),2) {return}
        defer test_net_destroy(&w)
        root:=fmt.tprintf("%s/host",w.folder)
        file_put(root,"project.mirai",transmute([]u8)string("{}\n"))
        for i in 0..<files {file_put(root,fmt.tprintf("assets/%d/%d/f%04d.txt",i%8,i/8%6,i),transmute([]u8)fmt.tprintf("file %d of the project",i))}
        if !host_offer(t,&w,root) {return}
        test_connect(&w,1,0)
        joined:=fmt.tprintf("%s/joined",w.folder)
        if _,error:=test_join(t,&w,1,join_desc(&w,0,joined));!testing.expectf(t,error=="","%s",error) {return}
        file_put(root,"assets/3/2/f0019.txt",transmute([]u8)string("changed"))
        if !host_offer(t,&w,root) {return}
        before:=node_totals(&w.peers[1].n).received
        report,error:=test_join(t,&w,1,join_desc(&w,0,joined))
        if !testing.expectf(t,error=="","%s",error) {return}
        received:=node_totals(&w.peers[1].n).received-before
        testing.expectf(t,report.written==1 && report.files==files+1,"one file written of %d: %v",report.files,report.written)
        fmt.printfln("re-join of %d files after one changed: %d bytes received, bound %d",files,received,BOUND)
        testing.expectf(t,received<=BOUND,"%d files: %d bytes received, at most %d",files,received,BOUND)
        testing.expect_value(t,read_text(joined,"assets/3/2/f0019.txt"),"changed")
        free_all(context.temp_allocator)
    }
}

// A byte inserted in a large file moves its new chunks and the nodes above
// them, also when the joiner's store lost the old version: its file is cut
// as the host's and gives the chunks they share.
@(test)
a_byte_inserted_in_a_large_file_moves_little_also_from_a_new_store :: proc(t:^testing.T) {
    SIZE :: 64<<20
    TARGET :: 512<<10 // of an insert in 200 MB on the wire
    w:Test_Net
    if !test_net(t,&w,"share-insert",2) {return}
    defer test_net_destroy(&w)
    root:=fmt.tprintf("%s/host",w.folder)
    file_put(root,"project.mirai",transmute([]u8)string("{}\n"))
    data:=noise(SIZE,7)
    file_put(root,"assets/big.bin",data)
    if !host_offer(t,&w,root) {return}
    test_connect(&w,1,0)
    joined:=fmt.tprintf("%s/joined",w.folder)
    if _,error:=test_join(t,&w,1,join_desc(&w,0,joined));!testing.expectf(t,error=="","%s",error) {return}
    for round in 0..<2 {
        at:=SIZE/3+round*SIZE/4
        changed:=make([]u8,len(data)+1,context.temp_allocator)
        copy(changed,data[:at])
        changed[at]=u8(round+1)
        copy(changed[at+1:],data[at:])
        data=changed
        file_put(root,"assets/big.bin",data)
        if !host_offer(t,&w,root) {return}
        if round==1 {
            // The joiner's store is gone: a new one, a new node over it.
            p:=&w.peers[1]
            node_destroy(&p.n)
            store.close(&p.s)
            open_error:store.Error
            if p.s,open_error=store.open(fmt.tprintf("%s/store-new",w.folder));!testing.expect_value(t,open_error,store.Error.None) {return}
            if !testing.expect_value(t,node_init(&p.n,&p.s),.None) {return}
            node_host(&p.n,p.server)
            wire.host_destroy(p.client)
            free(p.client)
            p.client=nil
            test_connect(&w,1,0)
        }
        before:=node_totals(&w.peers[1].n).received
        report,error:=test_join(t,&w,1,join_desc(&w,0,joined))
        if !testing.expectf(t,error=="","%s",error) {return}
        received:=node_totals(&w.peers[1].n).received-before
        testing.expectf(t,report.written==1,"%v",report)
        fmt.printfln("one byte inserted in %d bytes, %s: %d bytes received",SIZE,round==0?"same store":"new store",received)
        testing.expectf(t,received<=TARGET,"round %d: %d bytes received for one byte inserted in %d",round,received,SIZE)
        got,_:=os.read_entire_file(fmt.tprintf("%s/assets/big.bin",joined),context.temp_allocator)
        testing.expect(t,len(got)==len(data) && string(got)==string(data),"the file is the host's")
    }
}

// A large generated file is shared and joined with memory that does not grow
// with it. Its blocks repeat, each cut where the store cuts, so the stores
// hold only distinct chunks while the files are whole. Opt-in, alone:
// mirai test cook/share a_large_file_joins_within_bounded_memory -define:SHARE_LARGE=true -define:ODIN_TEST_THREADS=1
@(test)
a_large_file_joins_within_bounded_memory :: proc(t:^testing.T) {
    when #config(SHARE_LARGE,false) {
        SIZE :: i64(5_000_000_000)
        POOL :: 512
        // Blocks that end where the store cuts, whatever follows them.
        pool:=make([][]u8,POOL)
        defer {
            for b in pool {delete(b)}
            delete(pool)
        }
        for &b,k in pool {
            random:=noise(store.CHUNK_MAX,u64(100+k))
            b=make([]u8,store.chunk_cut(random))
            copy(b,random)
            free_all(context.temp_allocator)
        }
        w:Test_Net
        if !test_net(t,&w,"share-large",2) {return}
        defer test_net_destroy(&w)
        root:=fmt.tprintf("%s/host",w.folder)
        file_put(root,"project.mirai",transmute([]u8)string("{}\n"))
        os.make_directory_all(fmt.tprintf("%s/assets",root))
        path:=fmt.tprintf("%s/assets/large.bin",root)
        file,_:=os.open(path,{.Write,.Create,.Trunc},os.Permissions_Default_File)
        written:i64
        for k:=u64(0);written<SIZE;k+=1 {
            h:=k*0x9e3779b97f4a7c15
            h~=h>>29
            b:=pool[h%POOL]
            b=b[:min(i64(len(b)),SIZE-written)]
            os.write(file,b)
            written+=i64(len(b))
        }
        os.close(file)
        defer os.remove(path)
        Sampler :: struct {base,peak:i64,stop:bool}
        sample :: proc(data:rawptr) {
            s:=(^Sampler)(data)
            for !sync.atomic_load(&s.stop) {
                sync.atomic_store(&s.peak,max(sync.atomic_load(&s.peak),i64(base.process_memory().private)))
                time.sleep(5*time.Millisecond)
            }
        }
        measured :: proc(t:^testing.T,what:string,run:proc(data:rawptr),data:rawptr) -> i64 {
            s:=Sampler{base=i64(base.process_memory().private)}
            s.peak=s.base
            th:=thread.create_and_start_with_data(&s,sample)
            started:=time.tick_now()
            run(data)
            sync.atomic_store(&s.stop,true)
            thread.join(th)
            thread.destroy(th)
            fmt.printfln("%s: %.1f s, peak growth %d bytes",what,time.duration_seconds(time.tick_since(started)),s.peak-s.base)
            return s.peak-s.base
        }
        Offer :: struct {t:^testing.T,w:^Test_Net,root:string}
        offer:=Offer{t,&w,root}
        shared:=measured(t,"share of 5 GB",proc(data:rawptr) {
            o:=(^Offer)(data)
            host_offer(o.t,o.w,o.root)
        },&offer)
        test_connect(&w,1,0)
        joined:=fmt.tprintf("%s/joined",w.folder)
        defer os.remove(fmt.tprintf("%s/assets/large.bin",joined))
        Run :: struct {t:^testing.T,w:^Test_Net,joined:string,report:Join_Report,error:string}
        run:=Run{t=t,w=&w,joined=joined}
        both:=measured(t,"join of 5 GB, both peers",proc(data:rawptr) {
            r:=(^Run)(data)
            r.report,r.error=test_join(r.t,r.w,1,join_desc(r.w,0,r.joined))
        },&run)
        testing.expectf(t,run.error=="" && run.report.written==2,"%s %v",run.error,run.report)
        info,_:=os.stat(fmt.tprintf("%s/assets/large.bin",joined),context.temp_allocator)
        testing.expect_value(t,info.size,SIZE)
        when #config(ODIN_TEST_THREADS,0)==1 {
            testing.expectf(t,shared<=64<<20,"the share grew %d bytes",shared)
            testing.expectf(t,both<=2*(64<<20),"the join grew %d bytes on both peers together",both)
        }
    }
}

// Runs work on a thread while the network steps, as test_join does; stop_bytes:
// in the step peer k has received that many chunk bytes, peer from leaves
// (its server says goodbye and is pumped no more).
@(private="file")
test_run :: proc(t:^testing.T,w:^Test_Net,k:int,work:proc(data:rawptr),data:rawptr,stop_bytes:u64=0,from:=0) {
    Run :: struct {work:proc(data:rawptr),data:rawptr,done:bool}
    run:=Run{work,data,false}
    th:=thread.create_and_start_with_data(&run,proc(data:rawptr) {
        r:=(^Run)(data)
        r.work(r.data)
        free_all(context.temp_allocator)
        sync.atomic_store(&r.done,true)
    },init_context=context)
    n:=&w.peers[k].n
    // The clock moves while the work waits on the node, or, as a blocking fetch waits on the
    // exchange, after it yielded a while.
    for steps,yields:=0,0;!sync.atomic_load(&run.done); {
        if !node_waiting(n) && yields<200 {
            yields+=1
            thread.yield()
            continue
        }
        yields=0
        test_step(w)
        steps+=1
        if steps==600_000 {
            testing.expect(t,false,"the work did not end in 600 virtual seconds")
            node_stop(n)
        }
        if stop_bytes>0 && w.peers[from].pumped && node_totals(n).received>=stop_bytes {
            w.peers[from].pumped=false
            h:=w.peers[from].server
            wire.host_disconnect(h,0,.Closed)
            wire.host_poll(h)
            wire.host_update(h,w.now)
        }
    }
    thread.join(th)
    thread.destroy(th)
}

// An owner with channels of its own takes the commands of its node's hosts
// that are not the exchange's in the order they came, however many steps the
// node was pumped between two takes: the connection first, then every
// message of the channel whole and in order, a large one in its pieces, with
// the exchange's own traffic between them kept by the node.
@(test)
the_owners_commands_wait_in_order_between_its_takes :: proc(t:^testing.T) {
    w:Test_Net
    if !test_net(t,&w,"share-kept",2) {test_net_destroy(&w);return}
    defer test_net_destroy(&w)
    w.peers[0].n.keep_others=true
    test_connect(&w,1,0)
    COUNT :: 40
    LARGE :: 20 // the message of 600 KiB, which streams in pieces
    message :: proc(i:int) -> []u8 {
        m:=make([]u8,i==LARGE?600<<10:16+i,context.temp_allocator)
        for &b,k in m {b=u8(i*7+k)}
        m[0]=u8(i)
        return m
    }
    next,sent,asked:=0,0,0
    got:[dynamic]u8
    defer delete(got)
    order:[dynamic]int
    defer delete(order)
    connected,first:=false,true
    for steps:=0;steps<20_000 && len(order)<COUNT;steps+=1 {
        if h,connection,ok:=node_host_peer(&w.peers[1].n);ok {
            for next<COUNT {
                m:=message(next)
                if wire.message_send(h,connection,CONTROL_CHANNEL,m,&sent)!=.None || sent<len(m) {break}
                next,sent=next+1,0
                if next%8==0 && asked<8 {
                    // The exchange's own messages between those of the owner.
                    exchange.ref_ask(&w.peers[1].n.x,NAMESPACE,fmt.tprintf("none-%d",asked),h,connection)
                    asked+=1
                }
            }
        }
        test_step(&w)
        // The owner's frames come every 37 steps of the node.
        if steps%37!=0 {continue}
        commands,complete:=node_take(&w.peers[0].n)
        testing.expect(t,complete)
        for command in commands {
            #partial switch command.kind {
            case .Connected:
                testing.expect(t,first,"the connection comes before its messages")
                connected=true
            case .Message:
                testing.expect_value(t,int(command.channel),CONTROL_CHANNEL)
                append(&got,..command.data)
                if command.more {continue}
                i:=int(got[0])
                testing.expectf(t,slice.equal(got[:],message(i)),"message %d arrives whole",i)
                append(&order,i)
                clear(&got)
            }
            first=false
        }
        free_all(context.temp_allocator)
    }
    testing.expect(t,connected)
    testing.expect(t,asked>0,"the exchange spoke between the messages")
    testing.expect_value(t,len(order),COUNT)
    for i,k in order {testing.expect_value(t,i,k)}
}
