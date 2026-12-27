package online

import "core:testing"
import "core:sync"
import "core:fmt"
import "core:os"
import "mirai:std/base"
import "mirai:kai"
import "mirai:kai/remote"
import "mirai:store"

@(test)
release_refuses_corrupt_download :: proc(t:^testing.T) {
    script :: proc(f:^remote.Fake,c:^kai.Conn) {
        buffer:=make([]u8,kai.FRAME_MAX,context.temp_allocator)
        kind,id,_,ok:=remote.fake_receive(f,c,buffer)
        if ok && Msg(kind)==.Release_Download_Chunk {remote.fake_send(c,.Ok,id,{1,2,4})}
    }
    for disk in 0..<2 {
        f:remote.Fake
        if !testing.expect(t,remote.fake_start(&f,script)) {return}
        defer remote.fake_stop(&f)
        l:remote.Session
        if !testing.expect_value(t,remote.session_open(&l,remote.fake_name(&f),kai.identity_make()),kai.Error.None) {
            return
        }
        defer remote.session_close(&l)
        owner:=kai.identity_make()
        m:=Release_Manifest{game_id={0=1},publisher={0=9},release_id={0=1},created_at=1,
                                engine_version={0='1'},net_version=1,artifact_count=1}
        digest:=store.address_of_bytes({1,2,3})
        m.artifacts[0]={size=3,entry={0='a'},digest=digest,revision=digest,tree=digest}
        testing.expect_value(t,release_manifest_sign(&m,&owner),kai.Error.None)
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
        testing.expect(t,!os.exists(release_part_path(&m.artifacts[0],path)))
    }
}

@(test)
release_cancel_during_second_chunk_keeps_original :: proc(t:^testing.T) {
    cancel:=false
    f:remote.Fake
    script :: proc(f:^remote.Fake,c:^kai.Conn) {
        buffer:=make([]u8,kai.FRAME_MAX,context.temp_allocator)
        kind,id,_,ok:=remote.fake_receive(f,c,buffer)
        if !ok || Msg(kind)!=.Release_Download_Chunk {return}
        if !remote.fake_send(c,.Ok,id,make([]u8,kai.FRAME_FILL,context.temp_allocator)) {return}
        kind,_,_,ok=remote.fake_receive(f,c,buffer)
        if ok && Msg(kind)==.Release_Download_Chunk {sync.atomic_store((^bool)(f.data),true)}
    }
    if !testing.expect(t,remote.fake_start(&f,script,&cancel)) {return}
    defer remote.fake_stop(&f)
    l:remote.Session
    if !testing.expect(t,remote.session_open_guest(&l,remote.fake_name(&f),&cancel)==.None) {return}
    defer remote.session_close(&l)
    progress:remote.Progress
    l.progress=&progress
    owner:=kai.identity_make()
    m:=Release_Manifest{game_id={0=1},publisher={0=9},release_id={0=1},created_at=1,
                            engine_version={0='1'},net_version=1,artifact_count=1}
    digest:=store.address_of_bytes(make([]u8,kai.FRAME_FILL+1,context.temp_allocator))
    m.artifacts[0]={size=kai.FRAME_FILL+1,entry={0='a'},digest=digest,revision=digest,tree=digest}
    if !testing.expect(t,release_manifest_sign(&m,&owner)==.None) {return}
    root:=base.test_folder(t,"cancel-download")
    path:=fmt.tprintf("%s/out",root)
    testing.expect(t,os.write_entire_file(path,"original")==nil)
    e:=release_download_to_file(&l,&m,.Linux_X86_64,path,kai.FRAME_FILL+1)
    testing.expect(t,e!=.None && sync.atomic_load(&cancel))
    testing.expect(t,progress.total==2 && progress.chunks==1 && progress.bytes==kai.FRAME_FILL)
    data,err:=os.read_entire_file(path,context.temp_allocator)
    entries,se:=os.read_all_directory_by_path(root,context.temp_allocator)
    testing.expect(t,err==nil && string(data)=="original" && se==nil && len(entries)==2)
    part,pe:=os.read_entire_file(release_part_path(&m.artifacts[0],path),context.temp_allocator)
    testing.expect(t,pe==nil && len(part)==kai.FRAME_FILL)
}

// A download continues after what is on disk, unless that is damaged.
@(test)
a_download_goes_on_where_it_ended :: proc(t:^testing.T) {
    Host :: struct {data:[]u8,first,asked:i64} // the first offset asked for and the bytes given
    script :: proc(f:^remote.Fake,c:^kai.Conn) {
        h:=(^Host)(f.data)
        buffer:=make([]u8,kai.FRAME_MAX,context.temp_allocator)
        for {
            kind,id,body,ok:=remote.fake_receive(f,c,buffer)
            if !ok || Msg(kind)!=.Release_Download_Chunk {return}
            r:=kai.Reader{data=body,at=size_of(Game_Id)+size_of(Release_Id)+1}
            at,n:=i64(kai.read_value(&r,i64le)),i64(kai.read_value(&r,u32le))
            if h.asked==0 {h.first=at}
            h.asked+=n
            if !remote.fake_send(c,.Ok,id,h.data[at:][:n]) {return}
        }
    }
    data:=make([]u8,2*kai.FRAME_FILL+9,context.temp_allocator)
    for &b,i in data {b=u8(i*7+i>>8)}
    size:=i64(len(data))
    owner:=kai.identity_make()
    digest:=store.address_of_bytes(data)
    m:=Release_Manifest{game_id={0=1},publisher={0=9},release_id={0=1},created_at=1,
                            engine_version={0='1'},net_version=1,artifact_count=1}
    m.artifacts[0]={size=i64le(size),entry={0='a'},digest=digest,revision=digest,tree=digest}
    if !testing.expect(t,release_manifest_sign(&m,&owner)==.None) {return}
    Case :: struct {name:string,part:int,damaged:bool,first,asked:i64}
    for c in ([]Case{
        {"nothing on disk",0,false,0,size},
        {"cut off",kai.FRAME_FILL+5,false,kai.FRAME_FILL+5,size-kai.FRAME_FILL-5},
        {"whole",len(data),false,0,0},
        {"damaged",kai.FRAME_FILL,true,kai.FRAME_FILL,size-kai.FRAME_FILL+size},
        {"too long",len(data)+3,true,0,size},
    }) {
        host:=Host{data=data}
        f:remote.Fake
        if !testing.expect(t,remote.fake_start(&f,script,&host)) {return}
        l:remote.Session
        if testing.expect(t,remote.session_open_guest(&l,remote.fake_name(&f))==.None) {
            path:=fmt.tprintf("%s/out",base.test_folder(t,"release-resume"))
            part:=release_part_path(&m.artifacts[0],path)
            if c.part>0 {
                bytes:=make([]u8,c.part,context.temp_allocator)
                copy(bytes,data)
                if c.damaged {bytes[1]~=1}
                testing.expect(t,os.write_entire_file(part,bytes)==nil)
            }
            testing.expect_value(t,release_download_to_file(&l,&m,.Linux_X86_64,path,size),kai.Error.None)
            out,e:=os.read_entire_file(path,context.temp_allocator)
            testing.expectf(t,e==nil && string(out)==string(data) && !os.exists(part),"%s: the file",c.name)
        }
        remote.session_close(&l)
        remote.fake_stop(&f)
        testing.expectf(t,host.first==c.first && host.asked==c.asked,"%s: from %d, %d bytes",
                        c.name,host.first,host.asked)
    }
}
