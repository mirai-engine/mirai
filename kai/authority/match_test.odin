package authority

import "base:runtime"
import "core:bytes"
import "core:testing"
import "mirai:kai"

@(test)
match_lease_transitions :: proc(t:^testing.T) {
    Doc :: struct {data:[]u8,v:Version}
    State :: struct {lease,release:Doc,conflict:bool}
    lookup :: proc(s:^State,name:string) -> ^Doc {
        if name==release_name({0=2}) {return &s.release}
        return &s.lease
    }
    get :: proc(data:rawptr,name:string,allocator:runtime.Allocator) -> ([]u8,Version,Error) {
        s:=(^State)(data)
        d:=lookup(s,name)
        if len(d.data)==0 {return nil,{},.Missing}
        return d.data,d.v,.None
    }
    put :: proc(data:rawptr,name:string,doc:[]u8,expect:Version) -> (Version,Error) {
        s:=(^State)(data)
        d:=lookup(s,name)
        if d==&s.lease && s.conflict {s.conflict=false;return {},.Conflict}
        if d.v!=expect {return {},.Conflict}
        d.v[0]+=1
        d.data=doc
        return d.v,.None
    }
    for revoke in 0..=1 {
        s:=State{conflict=true}
        b:=Backing{data=&s,get=get,put=put}
        host:=kai.identity_make()
        secret:=[32]u8{0=9}
        token:=secret_hash(secret)
        l:=kai.Match_Lease{match_id={0=1},game_id={0=2},release_id={0=3},host_dh={0=4},
                           epoch=1,max_players=2,current_players=1,joining_open=1}
        manifest:=kai.Release_Manifest{game_id=kai.Game_Id(l.game_id),
            release_id=kai.Release_Id(l.release_id),
            engine_version={0='1'},created_at=1,net_version=1,visibility=.Public,artifact_count=1}
        manifest.artifacts[0]={entry={0='a'},size=1,digest={0=1},revision={0=2},tree={0=3}}
        kai.release_manifest_sign(&manifest,&host)
        proof:=[]kai.Release_Digest{manifest.artifacts[0].digest}
        testing.expect_value(t,release_publish(b,host.key,&manifest,proof),Error.None)
        kai.match_lease_sign(.Announce,&l,&host)
        m,e:=match_update(b,.Announce,&l,10,token)
        if !testing.expect_value(t,e,Error.None) {return}
        testing.expect(t,!bytes.contains(s.lease.data,secret[:]) && !s.conflict)
        testing.expect_value(t,match_admit_check(&m,10,true),Error.Unauthorized)
        testing.expect_value(t,match_admit_check(&m,10,false),Error.None)
        for i in 0..<len(s.lease.data) {
            _,short:=match_of_bytes(s.lease.data[:i])
            testing.expect_value(t,short,Error.Corrupt)
            s.lease.data[i]~=1
            _,broken:=match_of_bytes(s.lease.data)
            testing.expect_value(t,broken,Error.Corrupt)
            s.lease.data[i]~=1
        }
        _,expired:=match_update(b,.Announce,&l,i64(m.expires_at),token)
        testing.expect_value(t,expired,Error.Expired)
        version:=s.release.v
        testing.expect_value(t,i64(m.expires_at),i64(100))
        x,_:=public_release(b,m.game_id,m.release_id)
        testing.expect_value(t,i64(x.pinned_until),i64(900_000_000_000))
        l.epoch=2
        l.current_players=2
        l.guests_allowed=1
        kai.match_lease_sign(.Renew,&l,&host)
        m,e=match_update(b,.Renew,&l,20)
        testing.expect(t,e==.None && m.epoch==2 && m.expires_at==20+kai.MATCH_LEASE_SECONDS)
        testing.expect_value(t,match_admit_check(&m,20,true),Error.Too_Large)
        testing.expect_value(t,s.release.v,version)
        _,replayed:=match_update(b,.Renew,&l,21)
        testing.expect_value(t,replayed,Error.Stale)
        l.epoch=1
        _,bad:=match_update(b,.Renew,&l,21)
        testing.expect_value(t,bad,Error.Unauthorized)
        kai.match_lease_sign(.Renew,&l,&host)
        _,stale:=match_update(b,.Renew,&l,21)
        testing.expect_value(t,stale,Error.Stale)
        l.epoch=2
        l.revoke=u8(revoke)
        kai.match_lease_sign(.Close,&l,&host)
        m,e=match_update(b,.Close,&l,22)
        testing.expect(t,e==.None && m.closed==1 && m.revoked==l.revoke)
        l.revoke=0
        l.epoch+=1
        kai.match_lease_sign(.Announce,&l,&host)
        _,ended:=match_update(b,.Announce,&l,23,token)
        testing.expect_value(t,ended,Error.Gone)
    }
}
