package hub

import "core:bytes"
import "core:fmt"
import "core:os"
import "core:time"
import "core:testing"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

@(test)
release_pilot :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-release")
    sv:Server
    owner:=kai.identity_make()
    data:=transmute([]u8)rig_noise(kai.FRAME_FILL+27)
    size:=i64(len(data))
    digest:=store.address_of_bytes(data)
    opts:=Server_Options{release_allow=[]kai.Key{owner.key},release_max_bytes=size,
                         release_quota=size+10}
    if !rig_start(t,&sv,folder,opts) {return}
    p,g:remote.Session
    running:=true
    defer {
        remote.session_close(&g)
        remote.session_close(&p)
        if running {server_stop(&sv)}
    }
    if !testing.expect_value(t,remote.session_open(&p,rig_name(&sv),owner),kai.Error.None) {return}
    if !testing.expect_value(t,remote.session_open_guest(&g,rig_name(&sv)),kai.Error.None) {return}
    _,_,denied:=remote.release_upload_begin(&g,digest,size)
    testing.expect_value(t,denied,kai.Error.Unauthorized)
    _,_,large:=remote.release_upload_begin(&p,digest,size+1)
    testing.expect_value(t,large,kai.Error.No_Space)
    at,done,e:=remote.release_upload_begin(&p,digest,size)
    if !testing.expectf(t,e==.None && at==0 && !done,"start %v %s",e,p.why) {return}
    testing.expect_value(t,remote.release_upload_chunk(&p,1,data[:5]),kai.Error.Stale)
    testing.expect_value(t,remote.release_upload_chunk(&p,0,data[:13]),kai.Error.None)
    remote.session_close(&p)
    if !testing.expect_value(t,remote.session_open(&p,rig_name(&sv),owner),kai.Error.None) {return}
    at,done,e=remote.release_upload_begin(&p,digest,size)
    testing.expectf(t,e==.None && at==13 && !done,"resume %v %d",e,at)
    m:=kai.Release_Manifest{game_id={0=1},release_id={0=1},created_at=1,
                            net_version=1,visibility=.Public,artifact_count=1}
    base.text_set(m.engine_version[:],"0.2.0")
    a:=&m.artifacts[0]
    a.size,a.digest,a.revision,a.tree=i64le(size),digest,digest,digest
    base.text_set(a.entry[:],"bin/play")
    if !testing.expect_value(t,kai.release_manifest_sign(&m,&owner),kai.Error.None) {return}
    testing.expect_value(t,remote.release_commit(&p,&m),kai.Error.Missing)
    _,absent:=remote.release_get(&g,m.game_id)
    testing.expect_value(t,absent,kai.Error.Missing)
    if err:=remote.release_publish(&p,&m,{data});!testing.expectf(t,err==.None,
        "publish %v %s",err,p.why) {return}
    testing.expect_value(t,remote.release_publish(&p,&m,{nil}),kai.Error.None)
    published,ge:=remote.release_get(&g,m.game_id)
    if !testing.expect_value(t,ge,kai.Error.None) {return}
    out,de:=remote.release_download(&g,&published,.Linux_X86_64,size)
    defer delete(out)
    testing.expect_value(t,de,kai.Error.None)
    testing.expect(t,bytes.equal(data,out))
    dest:=fmt.tprintf("%s/package.mrel",folder)
    testing.expect_value(t,remote.release_download_to_file(&g,&published,.Linux_X86_64,dest,size),
                         kai.Error.None)
    file,fe:=os.read_entire_file(dest,context.temp_allocator)
    testing.expect(t,fe==nil && bytes.equal(data,file))
    _,_,full:=remote.release_upload_begin(&p,{0=1},11)
    testing.expect_value(t,full,kai.Error.No_Space)
    _,_,bad:=remote.release_upload_begin(&p,{0=1},4)
    testing.expect_value(t,bad,kai.Error.None)
    testing.expect_value(t,remote.release_upload_chunk(&p,0,data[:5]),kai.Error.Invalid_Argument)
    testing.expect_value(t,remote.release_upload_chunk(&p,0,data[:4]),kai.Error.None)
    testing.expect_value(t,remote.release_upload_finish(&p),kai.Error.Invalid_Argument)
    first:=m.release_id
    m.release_id,m.visibility={0=2},.Private
    next:=transmute([]u8)string("update")
    a.size=i64le(len(next))
    a.digest=store.address_of_bytes(next)
    a.revision=a.digest
    testing.expect_value(t,kai.release_manifest_sign(&m,&owner),kai.Error.None)
    testing.expect_value(t,remote.release_publish(&p,&m,{next}),kai.Error.None)
    _,private:=remote.release_get(&g,m.game_id)
    testing.expect_value(t,private,kai.Error.Unauthorized)
    _,_,private_list:=remote.release_list(&g,m.game_id)
    testing.expect_value(t,private_list,kai.Error.Unauthorized)
    _,blocked:=remote.release_download(&g,&published,.Linux_X86_64,size)
    testing.expect_value(t,blocked,kai.Error.Unauthorized)
    head,ids,le:=remote.release_list(&p,m.game_id)
    testing.expect(t,le==.None && head==m.release_id && len(ids)==2)
    testing.expect_value(t,remote.release_rollback(&p,m.game_id,first),kai.Error.None)
    testing.expect_value(t,remote.release_rollback(&p,m.game_id,m.release_id),kai.Error.None)
    forward,fo:=remote.release_get(&p,m.game_id)
    testing.expect(t,fo==.None && forward.release_id==m.release_id)
    testing.expect_value(t,remote.release_rollback(&p,m.game_id,first),kai.Error.None)
    testing.expect_value(t,remote.release_commit(&p,&m),kai.Error.None)
    previous,pe:=remote.release_get(&p,m.game_id)
    testing.expect(t,pe==.None && previous.release_id==first)
    testing.expect_value(t,authority.release_set_visibility(sv.backing,m.game_id,owner.key,.Public),
                         authority.Error.None)
    _,hidden:=remote.release_get(&g,m.game_id,m.release_id)
    testing.expect_value(t,hidden,kai.Error.Unauthorized)
    path:=object_path(&sv,{owner.key,a.digest})
    testing.expect_value(t,remote.release_rollback(&g,m.game_id,first),kai.Error.Unauthorized)
    remote.session_close(&g)
    remote.session_close(&p)
    server_stop(&sv)
    running=false
    verify_clean(t,folder)
    if !rig_start(t,&sv,folder,opts) {return}
    running=true
    if !testing.expect_value(t,remote.session_open(&p,rig_name(&sv),owner),kai.Error.None) {return}
    current,ce:=remote.release_get(&p,m.game_id)
    testing.expect(t,ce==.None && current.release_id==first)
    _,_,quota:=remote.release_upload_begin(&p,{0=9},5)
    testing.expect_value(t,quota,kai.Error.No_Space)
    remote.session_close(&p)
    server_stop(&sv)
    running=false
    testing.expect(t,os.write_entire_file(path,"broken")==nil)
    n,_:=verify_text(folder)
    testing.expect_value(t,n,1)
    testing.expect(t,os.remove(path)==nil)
    n,_=verify_text(folder)
    testing.expect_value(t,n,1)
}

@(test)
release_stage_limits_and_sweep :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-staging")
    sv:Server
    p:remote.Session
    if !rig_start(t,&sv,folder) {return}
    owner:=kai.identity_make()
    if testing.expect_value(t,remote.session_open(&p,rig_name(&sv),owner),kai.Error.None) {
        _,_,denied:=remote.release_upload_begin(&p,{0=1},1)
        testing.expect_value(t,denied,kai.Error.Unauthorized)
    }
    remote.session_close(&p)
    server_stop(&sv)
    if !rig_start(t,&sv,folder,{release_open=true,release_max_bytes=kai.RELEASE_BYTES_MAX}) {return}
    defer server_stop(&sv)
    if !testing.expect_value(t,remote.session_open(&p,rig_name(&sv),owner),kai.Error.None) {return}
    defer remote.session_close(&p)
    _,_,started:=remote.release_upload_begin(&p,{0=1},2)
    testing.expect_value(t,started,kai.Error.None)
    testing.expect_value(t,remote.release_upload_chunk(&p,0,{1}),kai.Error.None)
    _,_,over:=remote.release_upload_begin(&p,{0=2},kai.RELEASE_BYTES_MAX)
    testing.expect_value(t,over,kai.Error.No_Space)
    key:=Object_Key{owner.key,{0=1}}
    path:=object_path(&sv,key,true)
    sweep_online(&sv,time.to_unix_seconds(time.now()))
    testing.expect(t,os.exists(path))
    later:=time.to_unix_seconds(time.now())+3601
    sv.sealing[key]=true
    sweep_online(&sv,later)
    testing.expect(t,os.exists(path))
    delete_key(&sv.sealing,key)
    sweep_online(&sv,later)
    testing.expect(t,!os.exists(path))
    _,_,ok:=remote.release_upload_begin(&p,{0=2},kai.RELEASE_BYTES_MAX)
    testing.expect_value(t,ok,kai.Error.None)
}

// The second device owns only the Windows object. The Linux object stays at its original key.
@(private)
release_add_windows :: proc(t:^testing.T,sv:^Server,owner:^remote.Session,
                            m:^kai.Release_Manifest) -> bool {
    other:remote.Session
    if !testing.expect_value(t,remote.session_open_guest(&other,rig_name(sv)),kai.Error.None) {
        return false
    }
    defer remote.session_close(&other)
    pair,e:=remote.account_pair_request(&other,"alice","Windows")
    if !testing.expect_value(t,e,kai.Error.None) {return false}
    approved:=remote.account_pair_approve(owner,pair.request_id,other.identity.key,
                                          pair.short_code,true)
    if !testing.expect_value(t,approved,kai.Error.None) {return false}
    first:=m^
    windows:=transmute([]u8)string("windows")
    digest:=store.address_of_bytes(windows)
    m.release_id,m.artifact_count={0=9},2
    m.artifacts[1]={target=.Windows_X86_64,entry={0='b'},size=i64le(len(windows)),
                    digest=digest,revision=m.artifacts[0].revision,tree=digest}
    testing.expect_value(t,kai.release_manifest_sign(m,&other.identity),kai.Error.None)
    if !testing.expect_value(t,remote.release_publish(&other,m,{nil,windows}),kai.Error.None) {
        return false
    }
    sweep_online(sv,time.to_unix_seconds(time.now())+3601)
    for x in ([2]^kai.Release_Manifest{&first,m}) {
        for &item in x.artifacts[:x.artifact_count] {
            data,err:=remote.release_download(owner,x,item.target,100,context.temp_allocator)
            testing.expect(t,err==.None && store.address_of_bytes(data)==item.digest)
            if sv.objects.presign_get==nil {
                names:=kai.RELEASE_TARGETS
                path:=fmt.tprintf("/api/v1/games/%s/releases/%s/artifacts/%s",
                                  id_text(x.game_id),id_text(x.release_id),names[item.target])
                testing.expect_value(t,play_request(t,sv,path),string(data))
            }
        }
        testing.expect_value(t,remote.release_rollback(owner,x.game_id,x.release_id),kai.Error.None)
    }
    _,absent:=sv.objects.head(sv.objects.data,{other.identity.key,m.artifacts[0].digest})
    return testing.expect_value(t,absent,kai.Error.Missing)
}

@(test)
release_reuse_requires_exact_current_game_artifact :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-reuse")
    sv:Server
    if !rig_start(t,&sv,folder,{release_open=true}) {return}
    defer server_stop(&sv)
    p:remote.Session
    if !testing.expect_value(t,remote.session_open_guest(&p,rig_name(&sv)),kai.Error.None) {return}
    defer remote.session_close(&p)
    bytes:=[]u8{1,2,3}
    digest:=store.address_of_bytes(bytes)
    m:=kai.Release_Manifest{game_id={0=1},release_id={0=2},created_at=1,
                            engine_version={0='1'},net_version=1,artifact_count=1}
    m.artifacts[0]={entry={0='a'},digest=digest,revision=digest,tree=digest,size=3}
    testing.expect_value(t,kai.release_manifest_sign(&m,&p.identity),kai.Error.None)
    if !testing.expect_value(t,remote.release_publish(&p,&m,{bytes}),kai.Error.None) {return}
    // Beginning an upload with another game's digest cannot claim its sealed bytes.
    at,sealed,begin:=remote.release_upload_begin(&p,digest,i64(len(bytes)))
    testing.expect(t,begin==.None && !sealed && at==0)
    testing.expect_value(t,remote.release_upload_chunk(&p,at,{1,2,4}),kai.Error.None)
    testing.expect_value(t,remote.release_upload_finish(&p),kai.Error.Invalid_Argument)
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
        testing.expect_value(t,kai.release_manifest_sign(&next,&p.identity),kai.Error.None)
        err:=remote.release_commit(&p,&next)
        testing.expectf(t,err!=.None,"%s accepted",field)
        current,ce:=remote.release_get(&p,m.game_id)
        testing.expect(t,ce==.None && current==m)
    }
}
