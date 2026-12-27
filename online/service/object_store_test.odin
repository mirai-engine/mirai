package service

import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "mirai:kai"
import "mirai:kai/hub"
import "mirai:kai/remote"
import "mirai:online"
import "mirai:std/base"
import "mirai:store"

@(test)
s3_release_redirect :: proc(t:^testing.T) {
    m:hub.Mock_S3
    if !testing.expect(t,hub.mock_start(&m)) {return}
    defer hub.mock_stop(&m)
    folder:=base.test_folder(t,"kai-r2")
    sv:Rig
    if !rig_start(t,&sv,folder,{http_addr="127.0.0.1:0",release_open=true},{s3=m.client.cfg}) {
        return
    }
    {
        defer rig_stop(&sv)
        p:remote.Session
        defer remote.session_close(&p)
        owner:=kai.identity_make()
        if !testing.expect_value(t,remote.session_open(&p,rig_name(&sv),owner),kai.Error.None) {
            return
        }
        bytes:=transmute([]u8)string("sealed release")
        hash:=store.address_of_bytes(bytes)
        manifest:=online.Release_Manifest{game_id={0=1},release_id={0=2},created_at=1,
            engine_version={0='1'},net_version=1,visibility=.Public,artifact_count=1}
        manifest.artifacts[0]={entry={0='a'},size=i64le(len(bytes)),digest=hash,revision=hash,tree=hash}
        testing.expect_value(t,online.release_manifest_sign(&manifest,&owner),kai.Error.None)
        if !testing.expect_value(t,online.release_publish(&p,&manifest,{bytes}),kai.Error.None) {
            return
        }
        _,registered:=online.account_register(&p,"alice","Alice","Desktop")
        if !testing.expect_value(t,registered,kai.Error.None) ||
           !release_add_windows(t,&sv,&p,&manifest) {return}
        path:=fmt.tprintf("/api/v1/games/%s/releases/%s/artifacts/linux_x86_64",
                         hub.id_text(manifest.game_id),hub.id_text(manifest.release_id))
        sync.mutex_lock(&m.lock)
        testing.expect_value(t,m.puts,2)
        before,heads:=m.gets,m.heads
        sync.mutex_unlock(&m.lock)
        play_request(t,&sv,path,"",416,"Range: bytes=99-\r\n")
        socket,e:=net.dial_tcp_from_endpoint({net.IP4_Loopback,sv.play_http.port})
        if !testing.expect(t,e==nil) {return}
        defer net.close(socket)
        net.set_option(socket,.Receive_Timeout,3*time.Second)
        request:=fmt.tprintf("GET %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n\r\n",path,sv.play_http.port)
        testing.expect(t,hub.http_send(socket,transmute([]u8)request))
        buf:[4096]u8
        n:=0
        for n<len(buf) {
            count,re:=net.recv_tcp(socket,buf[n:])
            if count<=0 || re!=nil {break}
            n+=count
        }
        response:=string(buf[:n])
        for part in ([]string{"HTTP/1.1 307 Temporary Redirect","Cache-Control: no-store",
            "Referrer-Policy: no-referrer","Content-Length: 0","X-Amz-Expires=300",
            "X-Amz-SignedHeaders=host&response-content-disposition=attachment%3B%20filename%3D%22",
            fmt.tprintf("mirai-%s-%s-linux_x86_64.mrel%%22&X-Amz-Signature=",
                        hub.id_text(manifest.game_id),hub.id_text(manifest.release_id)),
            fmt.tprintf("Location: https://public.test/bucket/mirai/releases/%s-%s?",
                        hub.id_text(owner.key),hub.id_text(hash))}) {
            testing.expectf(t,strings.contains(response,part),"missing %s",part)
        }
        testing.expect(t,strings.has_suffix(response,"\r\n\r\n"))
        sync.mutex_lock(&m.lock)
        testing.expect_value(t,m.gets,before)
        testing.expect_value(t,m.heads,heads)
        sync.mutex_unlock(&m.lock)
    }
    v:Service
    testing.expect_value(t,hub.server_verify(hub.rig_root(folder),{},m.client.cfg,extension(&v)),0)
}
