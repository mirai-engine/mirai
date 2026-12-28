package service

import "core:bytes"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:time"
import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/hub"
import "mirai:kai/remote"
import "mirai:online"
import "mirai:std/base"
import "mirai:store"

@(test)
release_pilot :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-release")
    sv:Rig
    owner:=kai.identity_make()
    data:=transmute([]u8)hub.rig_noise(kai.FRAME_FILL+27)
    size:=i64(len(data))
    digest:=store.address_of_bytes(data)
    // Room for a release of size, the one of 6 bytes after it and their nodes.
    opts:=Options{release_account_quota=size+1000,release_quota=2*size}
    if !rig_start(t,&sv,folder,opts) {return}
    p,g:remote.Session
    running:=true
    defer {
        remote.session_close(&g)
        remote.session_close(&p)
        if running {rig_stop(&sv)}
    }
    if !testing.expect_value(t,remote.session_open(&p,rig_name(&sv),owner),kai.Error.None) {return}
    if !testing.expect_value(t,remote.session_open_guest(&g,rig_name(&sv)),kai.Error.None) {return}
    _,_,alone:=online.release_upload_begin(&p,digest,size)
    testing.expect(t,alone==.Unauthorized && strings.contains(p.why,"account"),"a device with no account publishes nothing")
    user:=rig_join(t,&sv,&p,"alice")
    _,_,denied:=online.release_upload_begin(&g,digest,size)
    testing.expect_value(t,denied,kai.Error.Unauthorized)
    _,_,large:=online.release_upload_begin(&p,digest,size+1001)
    testing.expect_value(t,large,kai.Error.No_Space)
    at,done,e:=online.release_upload_begin(&p,digest,size)
    if !testing.expectf(t,e==.None && at==0 && !done,"start %v %s",e,p.why) {return}
    testing.expect_value(t,online.release_upload_chunk(&p,1,data[:5]),kai.Error.Stale)
    testing.expect_value(t,online.release_upload_chunk(&p,0,data[:13]),kai.Error.None)
    remote.session_close(&p)
    if !testing.expect_value(t,remote.session_open(&p,rig_name(&sv),owner),kai.Error.None) {return}
    at,done,e=online.release_upload_begin(&p,digest,size)
    testing.expectf(t,e==.None && at==13 && !done,"resume %v %d",e,at)
    m:=online.Release_Manifest{game_id={0=1},release_id={0=1},publisher=user,created_at=1,
                            net_version=1,visibility=.Public,artifact_count=1}
    base.text_set(m.engine_version[:],"0.2.0")
    a:=&m.artifacts[0]
    a.size,a.digest,a.revision,a.tree=i64le(size),digest,digest,digest
    base.text_set(a.entry[:],"bin/play")
    if !testing.expect_value(t,online.release_manifest_sign(&m,&owner),kai.Error.None) {return}
    testing.expect_value(t,online.release_commit(&p,&m),kai.Error.Missing)
    _,absent:=online.release_get(&g,m.game_id)
    testing.expect_value(t,absent,kai.Error.Missing)
    if err:=online.release_publish(&p,&m,{data});!testing.expectf(t,err==.None,
        "publish %v %s",err,p.why) {return}
    testing.expect_value(t,online.release_publish(&p,&m,{nil}),kai.Error.None)
    published,ge:=online.release_get(&g,m.game_id)
    if !testing.expect_value(t,ge,kai.Error.None) {return}
    out,de:=online.release_download(&g,&published,.Linux_X86_64,size)
    defer delete(out)
    testing.expect_value(t,de,kai.Error.None)
    testing.expect(t,bytes.equal(data,out))
    dest:=fmt.tprintf("%s/package.mrel",folder)
    testing.expect_value(t,online.release_download_to_file(&g,&published,.Linux_X86_64,dest,size),
                         kai.Error.None)
    file,fe:=os.read_entire_file(dest,context.temp_allocator)
    testing.expect(t,fe==nil && bytes.equal(data,file))
    // The server's own quota holds whatever room the account has.
    sv.config.release_quota=size
    _,_,full:=online.release_upload_begin(&p,{0=1},11)
    testing.expect(t,full==.No_Space && strings.contains(p.why,"server"),p.why)
    sv.config.release_quota=2*size
    _,_,bad:=online.release_upload_begin(&p,{0=1},4)
    testing.expect_value(t,bad,kai.Error.None)
    testing.expect_value(t,online.release_upload_chunk(&p,0,data[:5]),kai.Error.Invalid_Argument)
    testing.expect_value(t,online.release_upload_chunk(&p,0,data[:4]),kai.Error.None)
    testing.expect_value(t,online.release_upload_finish(&p),kai.Error.Invalid_Argument)
    first:=m.release_id
    m.release_id,m.visibility={0=2},.Private
    next:=transmute([]u8)string("update")
    a.size=i64le(len(next))
    a.digest=store.address_of_bytes(next)
    a.revision=a.digest
    testing.expect_value(t,online.release_manifest_sign(&m,&owner),kai.Error.None)
    testing.expect_value(t,online.release_publish(&p,&m,{next}),kai.Error.None)
    _,private:=online.release_get(&g,m.game_id)
    testing.expect_value(t,private,kai.Error.Unauthorized)
    _,_,private_list:=online.release_list(&g,m.game_id)
    testing.expect_value(t,private_list,kai.Error.Unauthorized)
    _,blocked:=online.release_download(&g,&published,.Linux_X86_64,size)
    testing.expect_value(t,blocked,kai.Error.Unauthorized)
    head,ids,le:=online.release_list(&p,m.game_id)
    testing.expect(t,le==.None && head==m.release_id && len(ids)==2)
    testing.expect_value(t,online.release_rollback(&p,m.game_id,first),kai.Error.None)
    testing.expect_value(t,online.release_rollback(&p,m.game_id,m.release_id),kai.Error.None)
    forward,fo:=online.release_get(&p,m.game_id)
    testing.expect(t,fo==.None && forward.release_id==m.release_id)
    testing.expect_value(t,online.release_rollback(&p,m.game_id,first),kai.Error.None)
    testing.expect_value(t,online.release_commit(&p,&m),kai.Error.None)
    previous,pe:=online.release_get(&p,m.game_id)
    testing.expect(t,pe==.None && previous.release_id==first)
    testing.expect_value(t,release_set_visibility(sv.backing,m.game_id,owner.key,.Public),
                         authority.Error.None)
    _,hidden:=online.release_get(&g,m.game_id,m.release_id)
    testing.expect_value(t,hidden,kai.Error.Unauthorized)
    sealed:=Object_Key{user,a.digest}
    testing.expect_value(t,online.release_rollback(&g,m.game_id,first),kai.Error.Unauthorized)
    remote.session_close(&g)
    remote.session_close(&p)
    rig_stop(&sv)
    running=false
    rig_verify_clean(t,folder)
    if !rig_start(t,&sv,folder,opts) {return}
    running=true
    if !testing.expect_value(t,remote.session_open(&p,rig_name(&sv),owner),kai.Error.None) {return}
    current,ce:=online.release_get(&p,m.game_id)
    testing.expect(t,ce==.None && current.release_id==first)
    remote.session_close(&p)
    object_swap(t,&sv,sealed,transmute([]u8)string("broken"))
    rig_stop(&sv)
    running=false
    n,_:=rig_verify_text(folder)
    testing.expect_value(t,n,1)
    if !rig_start(t,&sv,folder,opts) {return}
    testing.expect_value(t,hub.blob_delete(&sv.blobs,object_name(sealed)),kai.Error.None)
    rig_stop(&sv)
    n,_=rig_verify_text(folder)
    testing.expect_value(t,n,1)
}

@(test)
release_stage_limits_and_sweep :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-staging")
    sv:Rig
    p:remote.Session
    owner:=kai.identity_make()
    if !rig_start(t,&sv,folder) {return}
    if testing.expect_value(t,remote.session_open(&p,rig_name(&sv),owner),kai.Error.None) {
        _,_,denied:=online.release_upload_begin(&p,{0=1},1)
        testing.expect_value(t,denied,kai.Error.Unauthorized)
    }
    remote.session_close(&p)
    rig_stop(&sv)
    if !rig_start(t,&sv,folder,{release_account_quota=4}) {return}
    defer rig_stop(&sv)
    if !testing.expect_value(t,remote.session_open(&p,rig_name(&sv),owner),kai.Error.None) {return}
    defer remote.session_close(&p)
    account:=rig_join(t,&sv,&p,"alice")
    _,_,started:=online.release_upload_begin(&p,{0=1},2)
    testing.expect_value(t,started,kai.Error.None)
    testing.expect_value(t,online.release_upload_chunk(&p,0,{1}),kai.Error.None)
    _,_,over:=online.release_upload_begin(&p,{0=2},5)
    testing.expect(t,over==.No_Space && strings.contains(p.why,"account"),p.why)
    key:=Object_Key{account,{0=1}}
    path:=staging_path(&sv,key)
    service_sweep(&sv,sv.server,time.to_unix_seconds(time.now()))
    testing.expect(t,os.exists(path))
    later:=time.to_unix_seconds(time.now())+3601
    sv.sealing[key]=true
    service_sweep(&sv,sv.server,later)
    testing.expect(t,os.exists(path))
    delete_key(&sv.sealing,key)
    service_sweep(&sv,sv.server,later)
    testing.expect(t,!os.exists(path))
    // Room for a package of each system: what was sealed before and published by
    // nothing gives way, the oldest first.
    for i in 1..=u8(5) {
        bytes:=[4]u8{i,0,0,0}
        _,_,e:=online.release_upload_begin(&p,store.address_of_bytes(bytes[:]),4)
        testing.expect_value(t,e,kai.Error.None)
        testing.expect_value(t,online.release_upload_chunk(&p,0,bytes[:]),kai.Error.None)
        testing.expect_value(t,online.release_upload_finish(&p),kai.Error.None)
        waiting,_:=hub.blob_list(&sv.blobs,OBJECTS)
        testing.expect_value(t,len(waiting),min(int(i),3))
    }
    // What is still on its way does not, whichever device sends it.
    for i in 1..=u8(4) {
        _,_,e:=online.release_upload_begin(&p,{0=i},4)
        testing.expect_value(t,e,i<4?kai.Error.None:.No_Space)
        if i<4 {testing.expect_value(t,online.release_upload_chunk(&p,0,{1,2,3,4}),kai.Error.None)}
    }
}

// The second device sends only the Windows package: the Linux one is of the account.
@(private)
release_add_windows :: proc(t:^testing.T,sv:^Rig,owner:^remote.Session,
                            m:^online.Release_Manifest) -> bool {
    other:remote.Session
    if !testing.expect_value(t,remote.session_open_guest(&other,rig_name(sv)),kai.Error.None) {
        return false
    }
    defer remote.session_close(&other)
    if !rig_pair(t,owner,&other,"Windows") {return false}
    first:=m^
    windows:=transmute([]u8)string("windows")
    digest:=store.address_of_bytes(windows)
    m.release_id,m.artifact_count={0=9},2
    m.artifacts[1]={target=.Windows_X86_64,entry={0='b'},size=i64le(len(windows)),
                    digest=digest,revision=m.artifacts[0].revision,tree=digest}
    testing.expect_value(t,online.release_manifest_sign(m,&other.identity),kai.Error.None)
    if !testing.expect_value(t,online.release_publish(&other,m,{nil,windows}),kai.Error.None) {
        return false
    }
    service_sweep(sv,sv.server,time.to_unix_seconds(time.now())+3601)
    for x in ([2]^online.Release_Manifest{&first,m}) {
        for &item in x.artifacts[:x.artifact_count] {
            data,err:=online.release_download(owner,x,item.target,100,context.temp_allocator)
            testing.expect(t,err==.None && store.address_of_bytes(data)==item.digest)
            names:=online.RELEASE_TARGETS
            path:=fmt.tprintf("/api/v1/games/%s/releases/%s/artifacts/%s",
                              hub.id_text(x.game_id),hub.id_text(x.release_id),names[item.target])
            testing.expect_value(t,play_request(t,sv,path),string(data))
        }
        testing.expect_value(t,online.release_rollback(owner,x.game_id,x.release_id),kai.Error.None)
    }
    return true
}

// What a device of an account sealed, any game of the account publishes. Another
// account sends it, and is not told that it was there.
@(test)
a_package_is_of_the_account_that_sent_it :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-reuse")
    sv:Rig
    if !rig_start(t,&sv,folder) {return}
    defer rig_stop(&sv)
    p,g:remote.Session
    defer {remote.session_close(&p);remote.session_close(&g)}
    for l in ([2]^remote.Session{&p,&g}) {
        if !testing.expect_value(t,remote.session_open_guest(l,rig_name(&sv)),kai.Error.None) {return}
    }
    bytes:=[]u8{1,2,3}
    digest:=store.address_of_bytes(bytes)
    alice,bob:=rig_join(t,&sv,&p,"alice"),rig_join(t,&sv,&g,"bob")
    m:=online.Release_Manifest{game_id={0=1},release_id={0=2},publisher=alice,created_at=1,
                            engine_version={0='1'},net_version=1,artifact_count=1}
    m.artifacts[0]={entry={0='a'},digest=digest,revision=digest,tree=digest,size=3}
    testing.expect_value(t,online.release_manifest_sign(&m,&p.identity),kai.Error.None)
    if !testing.expect_value(t,online.release_publish(&p,&m,{bytes}),kai.Error.None) {return}
    at,sealed,begin:=online.release_upload_begin(&p,digest,3)
    testing.expect(t,begin==.None && sealed && at==3)
    at,sealed,begin=online.release_upload_begin(&g,digest,3)
    testing.expect(t,begin==.None && !sealed && at==0)
    theirs:=m
    theirs.game_id,theirs.publisher={0=5},bob
    testing.expect_value(t,online.release_manifest_sign(&theirs,&g.identity),kai.Error.None)
    testing.expect_value(t,online.release_commit(&g,&theirs),kai.Error.Missing)
    testing.expect_value(t,online.release_upload_chunk(&g,0,{1,2,4}),kai.Error.None)
    testing.expect_value(t,online.release_upload_finish(&g),kai.Error.Invalid_Argument)
    held:=Object_Key{alice,digest}
    for field in ([]string{"digest","size","publisher","missing"}) {
        next:=m
        next.release_id={0=3}
        item:=&next.artifacts[0]
        switch field {
        case "digest": item.digest,item.revision={0=1},{0=1}
        case "size": item.size+=1
        case "publisher": next.publisher=bob
        case "missing": testing.expect_value(t,hub.blob_delete(&sv.blobs,object_name(held)),kai.Error.None)
        }
        testing.expect_value(t,online.release_manifest_sign(&next,&p.identity),kai.Error.None)
        err:=online.release_commit(&p,&next)
        testing.expectf(t,err!=.None,"%s accepted",field)
        current,ce:=online.release_get(&p,m.game_id)
        testing.expect(t,ce==.None && current==m)
    }
}

// A game goes with its releases and frees their room. Its id stays its
// publisher's, and nobody's once the operator took it out.
@(test)
a_game_is_taken_out :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"release-remove")
    sv:Rig
    if !rig_start(t,&sv,folder,{release_account_quota=600_000}) {return}
    running:=true
    defer if running {rig_stop(&sv)}
    p,g:remote.Session
    defer {remote.session_close(&p);remote.session_close(&g)}
    for l in ([2]^remote.Session{&p,&g}) {
        if !testing.expect_value(t,remote.session_open_guest(l,rig_name(&sv)),kai.Error.None) {return}
    }
    alice,bob:=rig_join(t,&sv,&p,"alice"),rig_join(t,&sv,&g,"bob")
    content:=[][]string{{hub.rig_noise(400_000)}}
    other:=[][]string{{hub.rig_noise(400_000)}}
    testing.expect_value(t,publish_parts(t,&p,alice,1,1,content),kai.Error.None)
    testing.expect_value(t,publish_parts(t,&p,alice,2,1,other),kai.Error.No_Space)
    testing.expect_value(t,online.release_remove(&g,{0=1}),kai.Error.Unauthorized)
    testing.expect_value(t,online.release_remove(&g,{0=1},{0=1}),kai.Error.Unauthorized)
    testing.expect_value(t,online.release_remove(&p,{0=1}),kai.Error.None)
    _,gone:=online.release_get(&p,{0=1})
    testing.expect_value(t,gone,kai.Error.Missing)
    testing.expect_value(t,online.release_remove(&p,{0=1}),kai.Error.Missing)
    testing.expect_value(t,publish_parts(t,&p,alice,2,1,other),kai.Error.None)
    testing.expect_value(t,publish_parts(t,&g,bob,1,1,content),kai.Error.Unauthorized)
    testing.expect_value(t,online.release_remove(&p,{0=2}),kai.Error.None)
    testing.expect_value(t,publish_parts(t,&p,alice,1,2,content),kai.Error.None)
    secret:=sv.own.operator
    testing.expect_value(t,online.release_remove(&g,{0=1},secret),kai.Error.None)
    testing.expect_value(t,publish_parts(t,&p,alice,1,3,content),kai.Error.Unauthorized)
    testing.expect_value(t,online.release_remove(&p,{0=1}),kai.Error.Missing)
    testing.expect_value(t,online.release_remove(&g,{0=1},secret,allow=true),kai.Error.None)
    testing.expect_value(t,publish_parts(t,&p,alice,1,3,content),kai.Error.None)
    remote.session_close(&p)
    remote.session_close(&g)
    rig_stop(&sv)
    running=false
    rig_verify_clean(t,folder)
}

// An archive of one file whose chunks are parts, each a frame as it is.
@(private)
release_archive :: proc(parts:[]string) -> (bytes:[]u8,tree:store.Hash) {
    a:=context.temp_allocator
    out:=make([dynamic]u8,a)
    total:=0
    for p in parts {total+=len(p)}
    size:=size_of(online.Release_Header)+size_of(online.Release_Record)+1+len(parts)*size_of(online.Release_Chunk)
    h:=online.Release_Header{online.RELEASE_MAGIC,online.RELEASE_FORMAT,1,0,u32le(len(parts)),u64le(size)}
    append(&out,..mem.ptr_to_bytes(&h))
    r:=online.Release_Record{1,1,u32le(len(parts)),u64le(total)}
    append(&out,..mem.ptr_to_bytes(&r))
    append(&out,'a')
    for p in parts {
        c:=online.Release_Chunk{store.address_of_bytes(transmute([]u8)p),u32le(len(p))}
        append(&out,..mem.ptr_to_bytes(&c))
    }
    tree=store.address_of_bytes(out[:])
    for p in parts {append(&out,p)}
    for p in parts {
        f:=online.Release_Frame{store.CODEC_NONE,u32le(len(p))}
        append(&out,..mem.ptr_to_bytes(&f))
    }
    return out[:],tree
}

// An update sends what the release before it does not hold, whichever way it is laid out.
@(test)
an_update_sends_only_what_changed :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-update")
    sv:Rig
    if !rig_start(t,&sv,folder) {return}
    defer rig_stop(&sv)
    p,g:remote.Session
    if !testing.expect_value(t,remote.session_open_guest(&p,rig_name(&sv)),kai.Error.None) {return}
    defer remote.session_close(&p)
    if !testing.expect_value(t,remote.session_open_guest(&g,rig_name(&sv)),kai.Error.None) {return}
    defer remote.session_close(&g)
    part:[6]string
    for &x,i in part {x=hub.rig_noise(200_000+i*1000)}
    rig_join(t,&sv,&g,"bob")
    m:=online.Release_Manifest{game_id={0=1},publisher=rig_join(t,&sv,&p,"alice"),created_at=1,engine_version={0='1'},net_version=1,
                            visibility=.Public,artifact_count=1}
    Case :: struct {name:string,parts:[]string,cut:int,fresh:i64} // cut: bytes there from a try before
    whole:=i64(0)
    for x in part[:4] {whole+=i64(len(x))}
    for c,i in ([]Case{
        {"first",part[:4],0,whole},
        {"one more",{part[0],part[1],part[2],part[3],part[4]},0,i64(len(part[4]))},
        {"moved and one out",{part[4],part[2],part[3],part[0]},0,0},
        {"resumed within a held run",{part[4],part[2],part[3],part[5]},300_000,i64(len(part[5]))},
    }) {
        bytes,tree:=release_archive(c.parts)
        path:=fmt.tprintf("%s/%d.mrel",folder,i)
        testing.expect(t,os.write_entire_file(path,bytes)==nil)
        digest:=store.address_of_bytes(bytes)
        m.release_id={0=u8(i+1)}
        m.artifacts[0]={entry={0='a'},size=i64le(len(bytes)),digest=digest,revision=digest,tree=tree}
        testing.expect_value(t,online.release_manifest_sign(&m,&p.identity),kai.Error.None)
        if c.cut>0 {
            _,_,e:=online.release_upload_begin(&p,digest,i64(len(bytes)))
            testing.expect_value(t,e,kai.Error.None)
            for at:=0;at<c.cut; {
                n:=min(c.cut-at,online.RELEASE_CHUNK)
                testing.expect_value(t,online.release_upload_chunk(&p,i64(at),bytes[at:][:n]),kai.Error.None)
                at+=n
            }
        }
        sent:i64
        e:=online.release_publish_file(&p,&m,{path},&sent)
        if !testing.expectf(t,e==.None,"%s: %v %s",c.name,e,p.why) {return}
        // The tree and the table are new each time.
        testing.expectf(t,sent>=c.fresh && sent<c.fresh+1000,"%s: sent %d, new %d",c.name,sent,c.fresh)
        out,de:=online.release_download(&g,&m,.Linux_X86_64,i64(len(bytes)),context.temp_allocator)
        testing.expectf(t,de==.None && string(out)==string(bytes),"%s: the archive",c.name)
    }
    // Another account copies nothing of it, and does not learn that it is there.
    for l in ([2]^remote.Session{&g,&p}) {
        _,_,be:=online.release_upload_begin(l,{0=1},5)
        testing.expect_value(t,be,kai.Error.None)
        for first in ([2]u8{'M','x'}) {
            copied,ce:=online.release_upload_copy(l,m.artifacts[0].digest,0,0,{first})
            testing.expect(t,ce==.None && copied==(l==&p && first=='M'))
            if copied {break}
        }
    }
    // A changed file is refused before anything is sent.
    path:=fmt.tprintf("%s/0.mrel",folder)
    sent:i64
    testing.expect_value(t,online.release_publish_file(&p,&m,{path},&sent),kai.Error.Corrupt)
    testing.expect(t,sent==0)
}

// Under its reserve the disk takes no release, and does once there is room.
@(test)
a_disk_at_its_reserve_takes_no_release :: proc(t:^testing.T) {
    sv:Rig
    if !rig_start(t,&sv,base.test_folder(t,"release-disk")) {return}
    defer rig_stop(&sv)
    p:remote.Session
    if !testing.expect_value(t,remote.session_open_guest(&p,rig_name(&sv)),kai.Error.None) {return}
    defer remote.session_close(&p)
    refused :: proc(t:^testing.T,l:^remote.Session,e:kai.Error,loc:=#caller_location) {
        testing.expectf(t,e==.No_Space && l.refusal==.Full && strings.contains(l.why,"disk"),
                        "%v %v %s",e,l.refusal,l.why,loc=loc)
    }
    rig_join(t,&sv,&p,"alice")
    _,_,e:=online.release_upload_begin(&p,{0=9},5)
    testing.expect_value(t,e,kai.Error.None)
    sv.own.options.disk_reserve=max(i64)
    refused(t,&p,online.release_upload_chunk(&p,0,{1,2,3,4,5}))
    _,_,e=online.release_upload_begin(&p,{0=8},5)
    refused(t,&p,e)
    sv.own.options.disk_reserve=1
    _,_,e=online.release_upload_begin(&p,{0=9},5)
    testing.expect_value(t,e,kai.Error.None)
    testing.expect_value(t,online.release_upload_chunk(&p,0,{1,2,3,4,5}),kai.Error.None)
}

// Publishes a game with a package of each parts, for as many systems. claimed:
// other bytes, whose address the packages give for their own.
@(private)
publish_parts :: proc(t:^testing.T,l:^remote.Session,publisher:kai.Principal_Id,game,release:u8,packages:[][]string,claimed:="") -> kai.Error {
    m:=online.Release_Manifest{game_id={0=game},release_id={0=release},publisher=publisher,created_at=i64le(release),
                               engine_version={0='1'},net_version=1,artifact_count=u8(len(packages))}
    bytes:=make([][]u8,len(packages),context.temp_allocator)
    for parts,i in packages {
        tree:store.Hash
        bytes[i],tree=release_archive(parts)
        if claimed!="" { // its first chunk goes by the address of another
            from,to:=store.address_of_bytes(transmute([]u8)parts[0]),store.address_of_bytes(transmute([]u8)claimed)
            at:=strings.index(string(bytes[i]),string(from[:]))
            copy(bytes[i][at:],to[:])
        }
        m.artifacts[i]={target=online.Release_Target(i),entry={0='a'},size=i64le(len(bytes[i])),
                        digest=store.address_of_bytes(bytes[i]),revision={0=1},tree=tree}
    }
    testing.expect_value(t,online.release_manifest_sign(&m,&l.identity),kai.Error.None)
    return online.release_publish(l,&m,bytes)
}

// Anyone with an account publishes, up to its quota: the current releases have
// to fit, and the earlier ones give way, oldest first.
@(test)
an_account_publishes_within_its_quota :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"release-quota")
    sv:Rig
    if !rig_start(t,&sv,folder,{release_account_quota=1_000_000}) {return}
    running:=true
    defer if running {rig_stop(&sv)}
    p,g:remote.Session
    defer {remote.session_close(&p);remote.session_close(&g)}
    for l in ([2]^remote.Session{&p,&g}) {
        if !testing.expect_value(t,remote.session_open_guest(l,rig_name(&sv)),kai.Error.None) {return}
    }
    testing.expect_value(t,online.release_room(&p,{0=1},1),kai.Error.Unauthorized)
    alice,bob:=rig_join(t,&sv,&p,"alice"),rig_join(t,&sv,&g,"bob")
    releases :: proc(t:^testing.T,l:^remote.Session,game:u8) -> string {
        _,ids,e:=online.release_list(l,{0=game})
        testing.expect_value(t,e,kai.Error.None)
        out:=make([]u8,len(ids),context.temp_allocator)
        for id,i in ids {out[i]='0'+id[0]}
        return string(out)
    }
    testing.expect_value(t,publish_parts(t,&p,alice,1,1,{{hub.rig_noise(400_000)}}),kai.Error.None)
    testing.expect_value(t,publish_parts(t,&p,alice,1,2,{{hub.rig_noise(400_000)}}),kai.Error.None)
    testing.expect_value(t,releases(t,&p,1),"12")
    // A match is on the first, so the second goes though it is newer.
    now:=time.now()._nsec
    testing.expect_value(t,release_pin(sv.backing,{0=1},p.identity.key,{0=1},now+i64(time.Hour)),authority.Error.None)
    testing.expect_value(t,publish_parts(t,&p,alice,1,3,{{hub.rig_noise(400_000)}}),kai.Error.None)
    testing.expect_value(t,releases(t,&p,1),"13")
    objects :: proc(t:^testing.T,sv:^Rig) -> int {
        blobs,e:=hub.blob_list(&sv.blobs,OBJECTS)
        testing.expect_value(t,e,kai.Error.None)
        return len(blobs)
    }
    testing.expect_value(t,objects(t,&sv),2)
    testing.expect_value(t,online.release_rollback(&p,{0=1},{0=1}),kai.Error.None)
    testing.expect_value(t,online.release_rollback(&p,{0=1},{0=3}),kai.Error.None)
    // Before it is sent, what cannot fit is refused. Then what does not fit beside the other game.
    testing.expect_value(t,online.release_room(&p,{0=2},1_000_000),kai.Error.None)
    testing.expect_value(t,online.release_room(&p,{0=2},1_000_001),kai.Error.No_Space)
    over:=publish_parts(t,&p,alice,2,4,{{hub.rig_noise(700_000)}})
    testing.expectf(t,over==.No_Space && strings.contains(p.why,"the others"),"%v %s",over,p.why)
    first:=hub.rig_noise(900_000)
    testing.expect_value(t,publish_parts(t,&g,bob,3,5,{{first}}),kai.Error.None)
    // Bytes weigh by what they are, not by the addresses their package gives them.
    testing.expect_value(t,publish_parts(t,&g,bob,4,5,{{hub.rig_noise(900_000)}},first),kai.Error.No_Space)
    testing.expect_value(t,publish_parts(t,&p,alice,2,6,{{hub.rig_noise(500_000)}}),kai.Error.None)
    testing.expect_value(t,releases(t,&p,1),"13")
    testing.expect_value(t,objects(t,&sv),6)
    // Going back to a larger release has to fit too, though a match kept it.
    {
        c:remote.Session
        if !testing.expect_value(t,remote.session_open_guest(&c,rig_name(&sv)),kai.Error.None) {return}
        defer remote.session_close(&c)
        carol:=rig_join(t,&sv,&c,"carol")
        testing.expect_value(t,publish_parts(t,&c,carol,5,1,{{hub.rig_noise(700_000)}}),kai.Error.None)
        testing.expect_value(t,release_pin(sv.backing,{0=5},c.identity.key,{0=1},now+i64(time.Hour)),authority.Error.None)
        testing.expect_value(t,publish_parts(t,&c,carol,5,2,{{hub.rig_noise(10_000)}}),kai.Error.None)
        testing.expect_value(t,publish_parts(t,&c,carol,6,1,{{hub.rig_noise(700_000)}}),kai.Error.None)
        testing.expect_value(t,online.release_rollback(&c,{0=5},{0=1}),kai.Error.No_Space)
        testing.expect_value(t,online.release_room(&c,{0=3},1),kai.Error.Unauthorized)
    }
    // The sweep ends what the match held, and what was sent and not published after a day.
    hub.server_sweep(sv.server,time.time_add(time.now(),2*time.Hour))
    testing.expect_value(t,releases(t,&p,1),"3")
    testing.expect_value(t,objects(t,&sv),7)
    hub.server_sweep(sv.server,time.time_add(time.now(),25*time.Hour))
    testing.expect_value(t,objects(t,&sv),5)
    testing.expect(t,releases(t,&p,2)=="6" && releases(t,&g,3)=="5")
    remote.session_close(&p)
    remote.session_close(&g)
    rig_stop(&sv)
    running=false
    rig_verify_clean(t,folder)
}

// What the packages of several systems and games share is on the disk once,
// and counts once for their account.
@(test)
packages_alike_are_kept_once :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"release-shared")
    sv:Rig
    SHARED,OWN :: 2_000_000,150_000
    INDEX :: 40_000 // of a package: its tree, its table, and the nodes over its chunks and what frames them
    if !rig_start(t,&sv,folder,{release_account_quota=SHARED+4*(OWN+INDEX)}) {return}
    defer rig_stop(&sv)
    assets:=hub.rig_noise(SHARED)
    parts:=make([dynamic]string,context.temp_allocator)
    // Large ones, and many far under the smallest chunk that content cuts.
    for at:=0;at<SHARED-200_000;at+=100_000 {append(&parts,assets[at:][:100_000])}
    for at:=SHARED-200_000;at<SHARED;at+=2_000 {append(&parts,assets[at:][:2_000])}
    package_of :: proc(assets:[]string) -> []string {
        out:=make([]string,2*len(assets),context.temp_allocator)
        for x,i in assets { // its own between any two, as where the names of two games mix
            out[2*i]=x
            out[2*i+1]=hub.rig_noise(OWN/len(assets))
        }
        return out
    }
    for name,i in ([]string{"alice","bob"}) {
        l:remote.Session
        if !testing.expect_value(t,remote.session_open_guest(&l,rig_name(&sv)),kai.Error.None) {return}
        defer remote.session_close(&l)
        user:=rig_join(t,&sv,&l,name)
        e:=publish_parts(t,&l,user,u8(2*i+1),1,{package_of(parts[:]),package_of(parts[:]),package_of(parts[:])})
        testing.expectf(t,e==.None,"%s, three systems: %v %s",name,e,l.why)
        // Another game of the same assets takes only its own part.
        e=publish_parts(t,&l,user,u8(2*i+2),1,{package_of(parts[:])})
        testing.expectf(t,e==.None,"%s, another game: %v %s",name,e,l.why)
    }
    used,e:=hub.blobs_used(&sv.blobs)
    whole:=i64(8*(SHARED+OWN))
    testing.expectf(t,e==.None && used<SHARED+8*(OWN+INDEX),"%d bytes on the disk of %d",used,whole)
}
