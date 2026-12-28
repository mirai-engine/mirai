package service

import "core:fmt"
import "core:slice"
import "core:sync"
import "core:testing"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/hub"
import "mirai:kai/remote"
import "mirai:online"
import "mirai:std/base"

// With a bucket the packages are there once, whoever may download one reads it
// from there, and the server sends what the bucket does not give.
@(test)
a_bucket_holds_the_packages_and_serves_them :: proc(t:^testing.T) {
    m:hub.Mock_S3
    if !testing.expect(t,hub.mock_start(&m)) {return}
    defer hub.mock_stop(&m)
    cfg:=m.client.cfg
    cfg.public_endpoint=cfg.endpoint
    m.client.cfg=cfg
    folder:=base.test_folder(t,"kai-bucket")
    sv:Rig
    if !rig_start(t,&sv,folder,{http_addr="127.0.0.1:0"},{s3=cfg}) {return}
    defer rig_stop(&sv)
    p,g:remote.Session
    defer {remote.session_close(&p);remote.session_close(&g)}
    for l in ([2]^remote.Session{&p,&g}) {
        if !testing.expect_value(t,remote.session_open_guest(l,rig_name(&sv)),kai.Error.None) {return}
    }
    alice:=rig_join(t,&sv,&p,"alice")
    shared:=[4]string{hub.rig_noise(200_000),hub.rig_noise(100_000),hub.rig_noise(2_000),hub.rig_noise(150_000)}
    packages:[3][]string
    for &x in packages {x=slice.clone([]string{shared[0],hub.rig_noise(50_000),shared[1],shared[2],shared[3]},context.temp_allocator)}
    testing.expect_value(t,publish_parts(t,&p,alice,1,1,packages[:]),kai.Error.None)
    held:=0
    sync.mutex_lock(&m.lock)
    for _,bytes in m.objects {held+=len(bytes)}
    sync.mutex_unlock(&m.lock)
    testing.expectf(t,held>602_000 && held<610_000,"%d bytes in the bucket for 602000 distinct ones",held)
    testing.expect_value(t,release_set_visibility(sv.backing,{0=1},p.identity.key,.Public),authority.Error.None)
    x,ge:=online.release_get(&p,{0=1})
    if !testing.expect_value(t,ge,kai.Error.None) {return}
    for &a,i in x.artifacts[:x.artifact_count] {
        want,_:=release_archive(packages[i])
        Got :: struct {lock:sync.Mutex,bytes:[]u8,sum:i64}
        got:=Got{bytes=make([]u8,len(want),context.temp_allocator)}
        keep :: proc(data:rawptr,offset:i64,bytes:[]u8) -> bool {
            got:=(^Got)(data)
            sync.mutex_lock(&got.lock)
            defer sync.mutex_unlock(&got.lock)
            got.sum+=i64(len(bytes))
            return copy(got.bytes[offset:],bytes)==len(bytes)
        }
        e:=online.release_read_direct(&p,&x,&a,{{0,100},{100,i64(len(want))-100}},&got,keep)
        testing.expectf(t,e==.None && got.sum==502_000,"%v: %d bytes from the bucket",e,got.sum)
        same:=true
        for b,k in got.bytes {same&&=b==0 || b==want[k]}
        testing.expect(t,same)
        whole,de:=online.release_download(&p,&x,a.target,i64(a.size),context.temp_allocator)
        testing.expect(t,de==.None && string(whole)==string(want))
    }
    // Who may not see it is told of no place.
    testing.expect_value(t,release_set_visibility(sv.backing,{0=1},p.identity.key,.Private),authority.Error.None)
    nothing :: proc(data:rawptr,offset:i64,bytes:[]u8) -> bool {return true}
    testing.expect_value(t,online.release_read_direct(&g,&x,&x.artifacts[0],{{0,100}},nil,nothing),kai.Error.Unauthorized)
}
