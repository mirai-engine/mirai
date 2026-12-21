package remote

import "core:testing"
import "core:sync"
import "core:fmt"
import "core:os"
import "mirai:std/base"
import "mirai:kai"
import "mirai:store"

@(test)
release_refuses_corrupt_download :: proc(t:^testing.T) {
    script :: proc(f:^Fake,c:^kai.Conn) {
        buffer:=make([]u8,kai.FRAME_MAX+kai.NOISE_TAG,context.temp_allocator)
        kind,id,_,ok:=fake_receive(f,c,buffer)
        if ok && kind==.Release_Download_Chunk {fake_send(c,.Ok,id,{1,2,4})}
    }
    for disk in 0..<2 {
        f:Fake
        if !testing.expect(t,fake_start(&f,script)) {return}
        defer fake_stop(&f)
        l:Session
        if !testing.expect_value(t,session_open(&l,fake_name(&f),kai.identity_make()),kai.Error.None) {
            return
        }
        defer session_close(&l)
        owner:=kai.identity_make()
        m:=kai.Release_Manifest{game_id={0=1},release_id={0=1},created_at=1,
                                engine_version={0='1'},net_version=1,artifact_count=1}
        digest:=store.address_of_bytes({1,2,3})
        m.artifacts[0]={size=3,entry={0='a'},digest=digest,revision=digest,tree=digest}
        testing.expect_value(t,kai.release_manifest_sign(&m,&owner),kai.Error.None)
        m.signature[0]~=1
        _,signature:=release_download(&l,&m,.Linux_X86_64,3)
        testing.expect_value(t,signature,kai.Error.Unauthorized)
        m.signature[0]~=1
        _,large:=release_download(&l,&m,.Linux_X86_64,2)
        testing.expect_value(t,large,kai.Error.Too_Large)
        if disk==0 {
            data,e:=release_download(&l,&m,.Linux_X86_64,3)
            testing.expect_value(t,e,kai.Error.Corrupt)
            testing.expect(t,data==nil)
            continue
        }
        path:=fmt.tprintf("%s/out",base.test_folder(t,"release-download"))
        testing.expect(t,os.write_entire_file(path,"original")==nil)
        testing.expect_value(t,release_download_to_file(&l,&m,.Linux_X86_64,path,3),kai.Error.Corrupt)
        data,e:=os.read_entire_file(path,context.temp_allocator)
        testing.expect(t,e==nil && string(data)=="original")
    }
}

@(test)
release_cancel_during_second_chunk_keeps_original :: proc(t:^testing.T) {
    cancel:=false
    f:Fake
    script :: proc(f:^Fake,c:^kai.Conn) {
        buffer:=make([]u8,kai.FRAME_MAX+kai.NOISE_TAG,context.temp_allocator)
        kind,id,_,ok:=fake_receive(f,c,buffer)
        if !ok || kind!=.Release_Download_Chunk {return}
        if !fake_send(c,.Ok,id,make([]u8,kai.FRAME_FILL,context.temp_allocator)) {return}
        kind,_,_,ok=fake_receive(f,c,buffer)
        if ok && kind==.Release_Download_Chunk {sync.atomic_store((^bool)(f.data),true)}
    }
    if !testing.expect(t,fake_start(&f,script,&cancel)) {return}
    defer fake_stop(&f)
    l:Session
    if !testing.expect(t,session_open_guest(&l,fake_name(&f),&cancel)==.None) {return}
    defer session_close(&l)
    progress:Progress
    l.progress=&progress
    owner:=kai.identity_make()
    m:=kai.Release_Manifest{game_id={0=1},release_id={0=1},created_at=1,
                            engine_version={0='1'},net_version=1,artifact_count=1}
    digest:=store.address_of_bytes(make([]u8,kai.FRAME_FILL+1,context.temp_allocator))
    m.artifacts[0]={size=kai.FRAME_FILL+1,entry={0='a'},digest=digest,revision=digest,tree=digest}
    if !testing.expect(t,kai.release_manifest_sign(&m,&owner)==.None) {return}
    root:=base.test_folder(t,"cancel-download")
    path:=fmt.tprintf("%s/out",root)
    testing.expect(t,os.write_entire_file(path,"original")==nil)
    e:=release_download_to_file(&l,&m,.Linux_X86_64,path,kai.FRAME_FILL+1)
    testing.expect(t,e!=.None && sync.atomic_load(&cancel))
    testing.expect(t,progress.total==2 && progress.chunks==1 && progress.bytes==kai.FRAME_FILL)
    data,err:=os.read_entire_file(path,context.temp_allocator)
    entries,se:=os.read_all_directory_by_path(root,context.temp_allocator)
    testing.expect(t,err==nil && string(data)=="original" && se==nil && len(entries)==1)
}
