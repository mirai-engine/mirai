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
    opts:=Options{release_allow=slice.to_dynamic([]kai.Key{owner.key},context.temp_allocator),release_max_bytes=size,
                         release_quota=size+10}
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
    _,_,large:=online.release_upload_begin(&p,digest,size+1)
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
    _,_,full:=online.release_upload_begin(&p,{0=1},11)
    testing.expect_value(t,full,kai.Error.No_Space)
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
    path:=object_path(&sv,{owner.key,a.digest})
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
    _,_,quota:=online.release_upload_begin(&p,{0=9},5)
    testing.expect_value(t,quota,kai.Error.No_Space)
    remote.session_close(&p)
    rig_stop(&sv)
    running=false
    testing.expect(t,os.write_entire_file(path,"broken")==nil)
    n,_:=rig_verify_text(folder)
    testing.expect_value(t,n,1)
    testing.expect(t,os.remove(path)==nil)
    n,_=rig_verify_text(folder)
    testing.expect_value(t,n,1)
}

@(test)
release_stage_limits_and_sweep :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-staging")
    sv:Rig
    p:remote.Session
    if !rig_start(t,&sv,folder) {return}
    owner:=kai.identity_make()
    if testing.expect_value(t,remote.session_open(&p,rig_name(&sv),owner),kai.Error.None) {
        _,_,denied:=online.release_upload_begin(&p,{0=1},1)
        testing.expect_value(t,denied,kai.Error.Unauthorized)
    }
    remote.session_close(&p)
    rig_stop(&sv)
    if !rig_start(t,&sv,folder,{release_open=true,release_max_bytes=online.RELEASE_BYTES_MAX}) {return}
    defer rig_stop(&sv)
    if !testing.expect_value(t,remote.session_open(&p,rig_name(&sv),owner),kai.Error.None) {return}
    defer remote.session_close(&p)
    rig_join(t,&sv,&p,"alice")
    _,_,started:=online.release_upload_begin(&p,{0=1},2)
    testing.expect_value(t,started,kai.Error.None)
    testing.expect_value(t,online.release_upload_chunk(&p,0,{1}),kai.Error.None)
    _,_,over:=online.release_upload_begin(&p,{0=2},online.RELEASE_BYTES_MAX)
    testing.expect_value(t,over,kai.Error.No_Space)
    key:=Object_Key{owner.key,{0=1}}
    path:=object_path(&sv,key,true)
    service_sweep(&sv,sv.server,time.to_unix_seconds(time.now()))
    testing.expect(t,os.exists(path))
    later:=time.to_unix_seconds(time.now())+3601
    sv.sealing[key]=true
    service_sweep(&sv,sv.server,later)
    testing.expect(t,os.exists(path))
    delete_key(&sv.sealing,key)
    service_sweep(&sv,sv.server,later)
    testing.expect(t,!os.exists(path))
    _,_,ok:=online.release_upload_begin(&p,{0=2},online.RELEASE_BYTES_MAX)
    testing.expect_value(t,ok,kai.Error.None)
}

// The second device owns only the Windows object. The Linux object stays at its original key.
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
            if sv.blobs.presign_read==nil {
                names:=online.RELEASE_TARGETS
                path:=fmt.tprintf("/api/v1/games/%s/releases/%s/artifacts/%s",
                                  hub.id_text(x.game_id),hub.id_text(x.release_id),names[item.target])
                testing.expect_value(t,play_request(t,sv,path),string(data))
            }
        }
        testing.expect_value(t,online.release_rollback(owner,x.game_id,x.release_id),kai.Error.None)
    }
    _,absent:=object_head(sv,{other.identity.key,m.artifacts[0].digest})
    return testing.expect_value(t,absent,kai.Error.Missing)
}

@(test)
release_reuse_requires_exact_current_game_artifact :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-reuse")
    sv:Rig
    if !rig_start(t,&sv,folder,{release_open=true}) {return}
    defer rig_stop(&sv)
    p:remote.Session
    if !testing.expect_value(t,remote.session_open_guest(&p,rig_name(&sv)),kai.Error.None) {return}
    defer remote.session_close(&p)
    bytes:=[]u8{1,2,3}
    digest:=store.address_of_bytes(bytes)
    m:=online.Release_Manifest{game_id={0=1},release_id={0=2},publisher=rig_join(t,&sv,&p,"alice"),created_at=1,
                            engine_version={0='1'},net_version=1,artifact_count=1}
    m.artifacts[0]={entry={0='a'},digest=digest,revision=digest,tree=digest,size=3}
    testing.expect_value(t,online.release_manifest_sign(&m,&p.identity),kai.Error.None)
    if !testing.expect_value(t,online.release_publish(&p,&m,{bytes}),kai.Error.None) {return}
    // Beginning an upload with another game's digest cannot claim its sealed bytes.
    at,sealed,begin:=online.release_upload_begin(&p,digest,i64(len(bytes)))
    testing.expect(t,begin==.None && !sealed && at==0)
    testing.expect_value(t,online.release_upload_chunk(&p,at,{1,2,4}),kai.Error.None)
    testing.expect_value(t,online.release_upload_finish(&p),kai.Error.Invalid_Argument)
    for field in ([]string{"game","target","entry","digest","revision","size","corrupt","missing"}) {
        next:=m
        next.release_id={0=3}
        item:=&next.artifacts[0]
        path:=object_path(&sv,{p.identity.key,digest})
        switch field {
        case "game": next.game_id={0=2}
        case "target": item.target=.Darwin_Arm64
        case "entry": item.entry[0]='x'
        case "digest": item.digest,item.revision={0=1},{0=1}
        case "revision": item.revision={0=1}
        case "size": item.size+=1
        case "corrupt": testing.expect(t,os.write_entire_file(path,"bad")==nil)
        case "missing": testing.expect(t,os.remove(path)==nil)
        }
        testing.expect_value(t,online.release_manifest_sign(&next,&p.identity),kai.Error.None)
        err:=online.release_commit(&p,&next)
        testing.expectf(t,err!=.None,"%s accepted",field)
        current,ce:=online.release_get(&p,m.game_id)
        testing.expect(t,ce==.None && current==m)
    }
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
    if !rig_start(t,&sv,folder,{release_open=true}) {return}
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
    // Another device neither copies from the game nor learns what it holds.
    _,_,be:=online.release_upload_begin(&g,{0=1},5)
    testing.expect_value(t,be,kai.Error.None)
    _,ce:=online.release_upload_copy(&g,&m,.Linux_X86_64,0,0,{1})
    testing.expect_value(t,ce,kai.Error.Unauthorized)
    // The publisher is told when the bytes are others.
    _,_,be=online.release_upload_begin(&p,{0=1},5)
    testing.expect_value(t,be,kai.Error.None)
    copied,pe:=online.release_upload_copy(&p,&m,.Linux_X86_64,0,0,{1})
    testing.expect(t,pe==.None && !copied)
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
    if !rig_start(t,&sv,base.test_folder(t,"release-disk"),{release_open=true}) {return}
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
