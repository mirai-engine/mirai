package hub

import "core:bytes"
import "core:crypto"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

// The instrument the tests of the server's data are judged with: what they
// share (a machine, a change, the oracle server_verify as a text, the pauses
// of a server, damage to a store), then the tests of the oracle, of the
// pauses. The soak is in soak_test.odin and the kill harness in kill_test.odin.

// A machine of these tests: a store, a device key and a session with a server.
Machine :: struct {
    s:store.Store,
    identity:kai.Identity,
    l:remote.Session,
}

// Opens the machine's store under folder and its session with the server named.
machine_open :: proc(t:^testing.T,m:^Machine,server,folder,name:string,loc:=#caller_location) -> bool {
    e:store.Error
    m.s,e=store.open(strings.concatenate({folder,"/",name},context.temp_allocator))
    if !testing.expect_value(t,e,store.Error.None,loc) {return false}
    m.identity=kai.identity_make()
    return testing.expect_value(t,remote.session_open(&m.l,server,m.identity),kai.Error.None,loc)
}

machine_close :: proc(m:^Machine) {
    remote.session_close(&m.l)
    store.close(&m.s)
}

// Starts a server on loopback whose folder is <folder>/server.
rig_start :: proc(t:^testing.T,sv:^Server,folder:string,options:=Server_Options{},loc:=#caller_location) -> bool {
    o:=options
    o.root,o.host,o.port,o.open=rig_root(folder),"127.0.0.1",-1,true
    why,ok:=server_start(sv,o)
    return testing.expectf(t,ok,"the server starts: %s",why,loc=loc)
}

rig_root :: proc(folder:string) -> string {
    return strings.concatenate({folder,"/server"},context.temp_allocator)
}

rig_name :: proc(sv:^Server) -> string {
    return server_name(sv,fmt.tprintf("127.0.0.1:%d",sv.port))
}

// An org of the machine with one repository.
rig_org :: proc(t:^testing.T,m:^Machine,loc:=#caller_location) -> (org:kai.Org_Id,repo:kai.Repo_Id,ok:bool) {
    org,repo=kai.random_id(kai.Org_Id),kai.random_id(kai.Repo_Id)
    ok=testing.expect_value(t,remote.org_create(&m.l,org,"studio","ana","desk",{}),kai.Error.None,loc) &&
       testing.expect_value(t,remote.repo_set(&m.l,org,{id=repo,name="game"}),kai.Error.None,loc)
    return
}

// A change of files (path, text) on parents in s, signed by identity; zero
// when the store refused it. No test is told: a thread calls it too.
change_make :: proc(s:^store.Store,identity:^kai.Identity,files:[][2]string,parents:[]kai.Revision={}) -> kai.Revision {
    list:=make([dynamic]kai.File,context.temp_allocator)
    for f in files {
        address,e:=store.put(s,transmute([]u8)f[1])
        if e!=.None {return {}}
        append(&list,kai.File{path=f[0],kind=.File,address=address,size=u64(len(f[1]))})
    }
    slice.sort_by(list[:],proc(a,b:kai.File) -> bool {return a.path<b.path})
    tree,te:=kai.tree_build(s,list[:])
    if te!=.None {return {}}
    c:=kai.Change{id=kai.random_id(kai.Change_Id),tree=tree,author=identity.key,created=1,written=1,description="work",parents=parents}
    revision,ce:=kai.change_put(s,&c,identity)
    if ce!=.None || store.commit(s)!=.None {return {}}
    return revision
}

rig_change :: proc(t:^testing.T,s:^store.Store,identity:^kai.Identity,files:[][2]string,parents:[]kai.Revision={},loc:=#caller_location) -> kai.Revision {
    revision:=change_make(s,identity,files,parents)
    testing.expect(t,revision!={},"the change is made",loc=loc)
    return revision
}

// A text of size bytes no chunk of which repeats.
rig_noise :: proc(size:int) -> string {
    noise:=make([]u8,size,context.temp_allocator)
    crypto.rand_bytes(noise)
    return string(noise)
}

// The chunks of every object revision reaches in s, in the order a push sends them.
rig_chunks :: proc(t:^testing.T,s:^store.Store,revision:kai.Revision,loc:=#caller_location) -> []store.Hash {
    span:=kai.span_make()
    kai.span_history(s,&span,{revision})
    chunks:=make([dynamic]store.Hash,context.temp_allocator)
    listed:=make(map[store.Hash]struct{},allocator=context.temp_allocator)
    scratch:=kai.scratch_make()
    for list in ([3][]store.Hash{span.files[:],span.folders[:],span.changes[:]}) {
        for a in list {testing.expect_value(t,kai.object_chunks(s,a,scratch,&listed,&chunks),kai.Error.None,loc)}
    }
    return chunks[:]
}

// What server_verify counts and says of the server's folder under folder.
verify_text :: proc(folder:string) -> (problems:int,text:string) {
    b:=strings.builder_make(context.temp_allocator)
    problems=server_verify(rig_root(folder),strings.to_writer(&b))
    return problems,strings.to_string(b)
}

// The oracle of a test: the server that kept its state under folder, which
// does not run now, lost nothing a ref of it reaches.
verify_clean :: proc(t:^testing.T,folder:string,loc:=#caller_location) -> bool {
    problems,text:=verify_text(folder)
    return testing.expectf(t,problems==0,"the server's folder verifies clean: %d problems\n%s",problems,text,loc=loc)
}

// Whoever of the server reaches point from now on waits there.
pause_arm :: proc(p:^Pauses,point:Pause_Point) {
    sync.mutex_lock(&p.lock)
    p.armed+={point}
    sync.mutex_unlock(&p.lock)
}

// Waits until a thread of the server waits at point; false after five seconds.
pause_reached :: proc(p:^Pauses,point:Pause_Point) -> bool {
    sync.mutex_lock(&p.lock)
    defer sync.mutex_unlock(&p.lock)
    started:=time.tick_now()
    for p.waiting[point]==0 {
        left:=5*time.Second-time.tick_since(started)
        if left<=0 {return false}
        sync.cond_wait_with_timeout(&p.changed,&p.lock,left)
    }
    return true
}

// Lets go on whoever waits at point, and whoever reaches it later.
pause_release :: proc(p:^Pauses,point:Pause_Point) {
    sync.mutex_lock(&p.lock)
    p.armed-={point}
    sync.cond_broadcast(&p.changed)
    sync.mutex_unlock(&p.lock)
}

// Zeroes, in its pack, the bytes the store at root keeps of the chunk at
// address, as a disk that lost them leaves it. No process has the store open.
chunk_damage :: proc(t:^testing.T,root:string,address:store.Hash,loc:=#caller_location) -> bool {
    s,e:=store.open(root)
    if !testing.expect_value(t,e,store.Error.None,loc) {return false}
    stored,_,_,re:=store.chunk_read_frame(&s,address,kai.scratch_make())
    kept:=slice.clone(stored,context.temp_allocator)
    store.close(&s)
    if !testing.expect_value(t,re,store.Error.None,loc) {return false}
    packs:=strings.concatenate({root,"/packs"},context.temp_allocator)
    entries,_:=os.read_all_directory_by_path(packs,context.temp_allocator)
    for x in entries {
        path:=strings.concatenate({packs,"/",x.name},context.temp_allocator)
        data,_:=os.read_entire_file(path,context.temp_allocator)
        at:=bytes.index(data,kept)
        if at<0 {continue}
        slice.zero(data[at:at+len(kept)])
        return testing.expect(t,os.write_entire_file(path,data)==nil,"the damaged pack is written",loc=loc)
    }
    return testing.expect(t,false,"a pack of the store holds the chunk",loc=loc)
}

// A count a long run of a test takes from the environment, with the short
// one a focal run uses.
env_count :: proc(name:string,short:int) -> int {
    text,found:=os.lookup_env(name,context.temp_allocator)
    if count,ok:=strconv.parse_int(text);found && ok && count>0 {return count}
    return short
}

// The oracle says nothing of a server that holds all its refs reach, and
// names the org, the repository, the ref and the object of what it lost: a
// chunk that is not its address, a chunk that is gone. An org whose document
// does not decode, or is gone, is named and hides nothing of what is kept of
// it. A folder that holds nothing of a server is one problem.
@(test)
a_verify_names_what_a_server_lost_and_nothing_of_a_whole_one :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-verify")
    sv:Server
    if !rig_start(t,&sv,folder) {return}
    a:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"a") {
        server_stop(&sv)
        return
    }
    org,repo,_:=rig_org(t,&a)
    first:=rig_change(t,&a.s,&a.identity,{{"art/big.bin",rig_noise(1<<20)},{"readme.txt","one"}})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,repo,first,nil),kai.Error.None)
    m,me:=remote.bookmark_move(&a.l,org,repo,"main",{},first)
    testing.expect(t,me==.None && m.held==first,"main is published")
    // A head past main, and an output of the cache.
    second:=rig_change(t,&a.s,&a.identity,{{"readme.txt","two"}},{first})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,repo,second,{first}),kai.Error.None)
    output,_:=store.put(&a.s,transmute([]u8)rig_noise(300<<10))
    store.commit(&a.s)
    chunks:=make([dynamic]store.Hash,context.temp_allocator)
    kai.object_chunks(&a.s,output,kai.scratch_make(),nil,&chunks)
    testing.expect_value(t,remote.put(&a.l,&a.s,org,kai.CACHE,chunks[:]),kai.Error.None)
    _,_,pe:=remote.cache_put(&a.l,org,store.address_of_bytes({1}),output)
    testing.expect_value(t,pe,kai.Error.None)
    big:=rig_file(&a.s,first,1<<20)
    repo_root:=strings.clone(org_store_root(&sv,org,repo),context.temp_allocator)
    cache_root:=strings.clone(org_store_root(&sv,org,kai.CACHE),context.temp_allocator)
    machine_close(&a)
    server_stop(&sv)

    problems,text:=verify_text(folder)
    testing.expectf(t,problems==0 && text=="","a whole server verifies clean: %d\n%s",problems,text)
    // A leaf of the big file is not its address any more: main names the file.
    leaves:=make([dynamic]store.Hash,context.temp_allocator)
    s,_:=store.open(strings.concatenate({folder,"/a"},context.temp_allocator))
    kai.object_chunks(&s,big,kai.scratch_make(),nil,&leaves)
    store.close(&s)
    if !chunk_damage(t,repo_root,leaves[0]) {return}
    problems,text=verify_text(folder)
    gone:=fmt.tprintf("org %s repository %s ref main: object %s does not read",id_text(org),id_text(repo),id_text(big))
    testing.expectf(t,problems>=1 && strings.contains(text,gone),"a damaged chunk is named by its ref and its object: want %q in\n%s",gone,text)
    // It only read: the folder is as it was, and says the same again.
    again,same:=verify_text(folder)
    testing.expectf(t,again==problems && same==text,"a verify changes nothing of what it reads: first\n%s\nthen\n%s",text,same)
    // An output of the cache that does not read is named by its key.
    if !chunk_damage(t,cache_root,chunks[0]) {return}
    problems,text=verify_text(folder)
    key:=fmt.tprintf("org %s cache key %s: object %s",id_text(org),id_text(store.address_of_bytes({1})),id_text(output))
    testing.expectf(t,problems>=2 && strings.contains(text,key),"a damaged output is named by its key: want %q in\n%s",key,text)
    damaged:=problems
    // The org's document does not decode, then is gone: the org is named, and
    // its repository and its cache are checked as before.
    state:=strings.concatenate({rig_root(folder),"/state/org/",id_text(org)},context.temp_allocator)
    line:=fmt.tprintf("org %s: its document does not read",id_text(org))
    for step in ([2]string{"does not decode","is gone"}) {
        if step=="is gone" {
            testing.expect(t,os.remove(state)==nil)
        } else {
            testing.expect(t,os.write_entire_file(state,transmute([]u8)string("not a document"))==nil)
        }
        problems,text=verify_text(folder)
        testing.expectf(t,problems==damaged+1 && strings.contains(text,line) && strings.contains(text,gone) && strings.contains(text,key),"an org whose document %s is named and hides nothing: %d problems\n%s",step,problems,text)
    }
    // The machine's own store, and a folder that is not there.
    for other in ([2]string{"/a","/nothing"}) {
        b:=strings.builder_make(context.temp_allocator)
        testing.expect_value(t,server_verify(strings.concatenate({folder,other},context.temp_allocator),strings.to_writer(&b)),1)
    }
}

// The file of size bytes revision reaches in s.
rig_file :: proc(s:^store.Store,revision:kai.Revision,size:u64) -> (file:store.Hash) {
    span:=kai.span_make()
    kai.span_history(s,&span,{revision})
    for x in span.files {
        if o,e:=store.object_open(s,x);e==.None {
            if store.object_size(&o)==size {file=x}
            store.object_close(&o)
        }
    }
    return
}

// Puts in s a node of level over entries, a root's meta with it when asked:
// the entry a parent names it by.
@(private="file")
forged_node :: proc(t:^testing.T,s:^store.Store,level:int,entries:[]store.Entry,meta:[]u8={}) -> (entry:store.Entry) {
    buffer:[512]u8
    bytes,e:=store.node_encode(buffer[:],level,entries,{},meta)
    testing.expect_value(t,e,store.Error.None)
    entry.address=store.address_of_bytes(bytes)
    for x in entries {entry.size+=x.size}
    testing.expect_value(t,store.chunk_put(s,entry.address,bytes),store.Error.None)
    return
}

// An object is what the store's reader reads, not chunks that each hold the
// bytes their address says: a tree whose entry declares bytes its leaf does
// not hold, whose inner node carries what only a root does, or whose child
// says the level of its parent, does not read though every chunk of it is
// whole; and a tree of the highest level a node takes does.
@(test)
a_verify_reads_an_object_as_the_store_does :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-verify-forged")
    sv:Server
    if !rig_start(t,&sv,folder) {return}
    a:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"a") {
        server_stop(&sv)
        return
    }
    org,_,_:=rig_org(t,&a)
    noise:=transmute([]u8)rig_noise(500)
    leaf:=store.Entry{store.address_of_bytes(noise),u64(len(noise))}
    testing.expect_value(t,store.chunk_put(&a.s,leaf.address,noise),store.Error.None)
    plain:=forged_node(t,&a.s,0,{leaf})
    highest:=plain
    for level in 1..=store.NODE_LEVEL_MAX {highest=forged_node(t,&a.s,level,{highest})}
    cases:=[]struct{name:string,root:store.Entry,reads:bool,repo:kai.Repo_Id}{
        {name="an entry that declares bytes its leaf does not hold",root=forged_node(t,&a.s,0,{{leaf.address,1000}})},
        {name="an inner node with the meta of a root",root=forged_node(t,&a.s,1,{forged_node(t,&a.s,0,{leaf},{1})})},
        {name="a child of its parent's level",root=forged_node(t,&a.s,1,{forged_node(t,&a.s,1,{plain})})},
        {name="a tree of the highest level",root=highest,reads=true},
    }
    for &c,i in cases {
        c.repo=kai.random_id(kai.Repo_Id)
        testing.expect_value(t,remote.repo_set(&a.l,org,{id=c.repo,name=fmt.tprintf("game%d",i)}),kai.Error.None)
        tree,te:=kai.tree_build(&a.s,{{path="file.bin",kind=.File,address=c.root.address,size=c.root.size}})
        testing.expect_value(t,te,kai.Error.None)
        change:=kai.Change{id=kai.random_id(kai.Change_Id),tree=tree,author=a.identity.key,created=1,written=1,description="work"}
        revision,ce:=kai.change_put(&a.s,&change,&a.identity)
        testing.expect(t,ce==.None && store.commit(&a.s)==.None,"the change is made")
        // The server takes it: it asks that every chunk is here.
        testing.expectf(t,remote.push_head(&a.l,&a.s,org,c.repo,revision,nil)==.None,"%s is pushed",c.name)
        m,me:=remote.bookmark_move(&a.l,org,c.repo,"main",{},revision)
        testing.expectf(t,me==.None && m.held==revision,"%s is published",c.name)
    }
    machine_close(&a)
    server_stop(&sv)
    problems,text:=verify_text(folder)
    testing.expectf(t,problems==3,"each object that does not read is one problem: %d\n%s",problems,text)
    for c in cases {
        line:=fmt.tprintf("org %s repository %s ref main: object %s does not read\n",id_text(org),id_text(c.repo),id_text(c.root.address))
        testing.expectf(t,strings.contains(text,line)==!c.reads,"%s: reads %v, and the oracle says\n%s",c.name,c.reads,text)
    }
}

// The oracle looks at all a server keeps, whether a document lists it or
// not: a server no org was made on is clean; the uploads of a repository
// decode; a repository its org took out keeps documents that decode and may
// have lost its store; and a ref says how many objects it alone reaches are
// not whole, past the first it names.
@(test)
a_verify_checks_all_a_server_keeps :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-verify-kept")
    sv:Server
    if !rig_start(t,&sv,folder) {return}
    server_stop(&sv)
    problems,text:=verify_text(folder)
    testing.expectf(t,problems==0 && text=="","a server no org was made on is clean: %d\n%s",problems,text)

    if !rig_start(t,&sv,folder) {return}
    a:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"a") {
        server_stop(&sv)
        return
    }
    org,repo,_:=rig_org(t,&a)
    out:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=out,name="old"}),kai.Error.None)
    first:=rig_change(t,&a.s,&a.identity,{{"one.bin",rig_noise(70000)},{"two.bin",rig_noise(90000)}})
    for r in ([2]kai.Repo_Id{repo,out}) {
        testing.expect_value(t,remote.push_head(&a.l,&a.s,org,r,first,nil),kai.Error.None)
        m,me:=remote.bookmark_move(&a.l,org,r,"main",{},first)
        testing.expect(t,me==.None && m.held==first,"main is published")
    }
    files:=[2]store.Hash{rig_file(&a.s,first,70000),rig_file(&a.s,first,90000)}
    roots:=[2]string{strings.clone(org_store_root(&sv,org,repo),context.temp_allocator),strings.clone(org_store_root(&sv,org,out),context.temp_allocator)}
    actor:=a.identity.key
    machine_close(&a)
    server_stop(&sv)
    state:=strings.concatenate({rig_root(folder),"/state"},context.temp_allocator)
    doc :: proc(state,kind:string,org:kai.Org_Id,repo:kai.Repo_Id) -> string {
        return strings.concatenate({state,"/",kind,"/",id_text(org),"/",id_text(repo)},context.temp_allocator)
    }
    garbage:=transmute([]u8)string("not a document")

    // The uploads of a repository: a document that decodes, then one that does not.
    uploads:=authority.Uploads{uploads=make([dynamic]authority.Upload,context.temp_allocator)}
    append(&uploads.uploads,authority.Upload{key=actor,since=1,renewed=2})
    bytes,_:=authority.uploads_bytes(&uploads)
    path:=doc(state,"uploads",org,repo)
    os.make_directory_all(path[:strings.last_index_byte(path,'/')])
    testing.expect(t,os.write_entire_file(path,bytes)==nil)
    verify_clean(t,folder)
    testing.expect(t,os.write_entire_file(path,garbage)==nil)
    problems,text=verify_text(folder)
    line:=fmt.tprintf("org %s repository %s: its uploads do not read",id_text(org),id_text(repo))
    testing.expectf(t,problems==1 && strings.contains(text,line),"uploads that do not decode are named: want %q in\n%s",line,text)
    testing.expect(t,os.remove(path)==nil)

    // The org takes a repository out and the server dies before it removed it
    // all: its store is gone, its refs stay and still name what it held.
    f:Folder
    testing.expect(t,folder_init(&f,state,context.allocator))
    testing.expect_value(t,authority.repo_remove(folder_backing(&f),org,actor,out,time.time_to_unix_nano(time.now())),authority.Error.None)
    folder_destroy(&f)
    testing.expect(t,os.remove_all(roots[1])==nil)
    verify_clean(t,folder)
    testing.expect(t,os.write_entire_file(doc(state,"refs",org,out),garbage)==nil)
    problems,text=verify_text(folder)
    line=fmt.tprintf("org %s repository %s: its refs do not read",id_text(org),id_text(out))
    testing.expectf(t,problems==1 && strings.contains(text,line),"refs that do not decode are named, though the org took the repository out: want %q in\n%s",line,text)
    testing.expect(t,os.remove(doc(state,"refs",org,out))==nil)

    // Two files main alone reaches are damaged: its line counts the second.
    for file in files {
        if !chunk_damage(t,roots[0],file) {return}
    }
    problems,text=verify_text(folder)
    line=fmt.tprintf("org %s repository %s ref main: object ",id_text(org),id_text(repo))
    testing.expectf(t,strings.contains(text,line) && strings.contains(text,"does not read, and 1 more it reaches are not whole\n"),"a ref says how many objects past the first are not whole: want %q in\n%s",line,text)
}

// --verify reads the root alone: an argument only a running server reads is
// refused with the usage, not taken and ignored.
@(test)
a_verify_takes_the_root_alone :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-verify-flags")
    sv:Server
    if !rig_start(t,&sv,folder) {return}
    server_stop(&sv)
    root:=rig_root(folder)
    testing.expect_value(t,serve_command("mirai",{"--verify","--root",root}),0)
    for served in ([][]string{{"--open"},{"--port","4000"},{"--http","127.0.0.1:4001"},{"--quota","1000"}}) {
        args:=make([dynamic]string,context.temp_allocator)
        append(&args,"--root",root,"--verify")
        append(&args,..served)
        testing.expectf(t,serve_command("mirai",args[:])==2,"--verify with %s is refused with the usage",served[0])
    }
}

// A test stops a server at a point it armed and lets it go on: a ref the
// server checked is not written while it waits there, and a point nobody
// armed stops nothing.
@(test)
a_pause_holds_a_server_at_its_point_until_released :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-pause")
    pauses:Pauses
    sv:Server
    if !rig_start(t,&sv,folder,{pauses=&pauses}) {return}
    defer server_stop(&sv)
    a,b:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"a") || !machine_open(t,&b,rig_name(&sv),folder,"b") {return}
    defer machine_close(&a)
    defer machine_close(&b)
    org,repo,_:=rig_org(t,&a)
    secret,_:=remote.invite_make(&a.l,org,.Reader,"bo",3600)
    _,re_join:=remote.invite_redeem(&b.l,org,secret,"bo","laptop")
    testing.expect_value(t,re_join,kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=repo,name="game",access=.Public}),kai.Error.None)
    first:=rig_change(t,&a.s,&a.identity,{{"a.txt","one"}})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,repo,first,nil),kai.Error.None)
    second:=rig_change(t,&a.s,&a.identity,{{"a.txt","two"}},{first})
    testing.expect_value(t,remote.push(&a.l,&a.s,org,repo,second,{first}),kai.Error.None)

    pause_arm(&pauses,.Ref_Write)
    move:=Head_Move{m=&a,org=org,repo=repo,target=second}
    mover:=thread.create_and_start_with_poly_data(&move,head_move_run)
    defer thread.destroy(mover)
    if !testing.expect(t,pause_reached(&pauses,.Ref_Write),"the server waits before it writes the head") {
        pause_release(&pauses,.Ref_Write)
        thread.join(mover)
        return
    }
    refs,_,re:=remote.refs_read(&b.l,org,repo)
    testing.expect(t,re==.None && len(refs.heads)==1 && refs.heads[0].target==first,"the head stays where it was while the server waits")
    pause_release(&pauses,.Ref_Write)
    thread.join(mover)
    testing.expect(t,move.error==.None && move.moved.held==second,"the head moves once the server goes on")
    refs,_,re=remote.refs_read(&b.l,org,repo)
    testing.expect(t,re==.None && len(refs.heads)==1 && refs.heads[0].target==second,"the head is where it was moved")
    sync.mutex_lock(&pauses.lock)
    testing.expect_value(t,pauses.waiting,[Pause_Point]int{})
    sync.mutex_unlock(&pauses.lock)
}

// A machine's head set on a thread of its own, which a pause holds.
@(private="file")
Head_Move :: struct {m:^Machine,org:kai.Org_Id,repo:kai.Repo_Id,target:kai.Revision,moved:remote.Moved,error:kai.Error}

@(private="file")
head_move_run :: proc(x:^Head_Move) {
    x.moved,x.error=remote.head_set(&x.m.l,x.org,x.repo,x.target)
    kai.thread_end()
}

// A server stops though a thread of it waits at a point nobody released, as
// after a test that failed before it did.
@(test)
a_server_stops_though_a_thread_waits_at_a_point :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-pause-stop")
    pauses:Pauses
    sv:Server
    if !rig_start(t,&sv,folder,{pauses=&pauses}) {return}
    a:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"a") {
        server_stop(&sv)
        return
    }
    defer machine_close(&a)
    org,repo,_:=rig_org(t,&a)
    first:=rig_change(t,&a.s,&a.identity,{{"a.txt","one"}})
    testing.expect_value(t,remote.push(&a.l,&a.s,org,repo,first,nil),kai.Error.None)
    pause_arm(&pauses,.Ref_Write)
    move:=Head_Move{m=&a,org=org,repo=repo,target=first}
    mover:=thread.create_and_start_with_poly_data(&move,head_move_run)
    defer thread.destroy(mover)
    testing.expect(t,pause_reached(&pauses,.Ref_Write),"the server waits before it writes the head")
    Stop :: struct {sv:^Server,stopped:bool} // stopped: atomic
    stop:=Stop{sv=&sv}
    stopper:=thread.create_and_start_with_poly_data(&stop,proc(x:^Stop) {
        server_stop(x.sv)
        sync.atomic_store(&x.stopped,true)
    })
    defer thread.destroy(stopper)
    started:=time.tick_now()
    for !sync.atomic_load(&stop.stopped) && time.tick_since(started)<10*time.Second {time.sleep(time.Millisecond)}
    testing.expect(t,sync.atomic_load(&stop.stopped),"the server stops with the point still armed")
    // A server that still waits is let go, so the test ends either way.
    pause_release(&pauses,.Ref_Write)
    thread.join(stopper)
    thread.join(mover)
}
