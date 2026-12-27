package service

import "core:bytes"
import "core:testing"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:online"

@(test)
match_lease_transitions :: proc(t:^testing.T) {
    for revoke in 0..=1 {
        s:=Docs{conflict=match_name({0=1})}
        b:=docs_backing(&s)
        host:=kai.identity_make()
        user:=docs_user(t,b,host.key,"alice")
        lease,release:=docs_at(&s,match_name({0=1})),docs_at(&s,release_name({0=2}))
        secret:=[32]u8{0=9}
        token:=authority.secret_hash(secret)
        l:=online.Match_Lease{match_id={0=1},game_id={0=2},release_id={0=3},host_dh={0=4},
                           epoch=1,max_players=2,current_players=1,joining_open=1}
        manifest:=online.Release_Manifest{game_id=online.Game_Id(l.game_id),
            release_id=online.Release_Id(l.release_id),publisher=user,
            engine_version={0='1'},created_at=1,net_version=1,visibility=.Public,artifact_count=1}
        manifest.artifacts[0]={entry={0='a'},size=1,digest={0=1},revision={0=2},tree={0=3}}
        online.release_manifest_sign(&manifest,&host)
        proof:=[]online.Release_Digest{manifest.artifacts[0].digest}
        testing.expect_value(t,release_publish(b,host.key,&manifest,proof),authority.Error.None)
        online.match_lease_sign(.Announce,&l,&host)
        m,e:=match_update(b,.Announce,&l,10,token)
        if !testing.expect_value(t,e,authority.Error.None) {return}
        testing.expect(t,!bytes.contains(lease.data,secret[:]) && s.conflict=="")
        testing.expect_value(t,match_admit_check(&m,10,true),authority.Error.Unauthorized)
        testing.expect_value(t,match_admit_check(&m,10,false),authority.Error.None)
        for i in 0..<len(lease.data) {
            _,short:=match_of_bytes(lease.data[:i])
            testing.expect_value(t,short,authority.Error.Corrupt)
            lease.data[i]~=1
            _,broken:=match_of_bytes(lease.data)
            testing.expect_value(t,broken,authority.Error.Corrupt)
            lease.data[i]~=1
        }
        _,expired:=match_update(b,.Announce,&l,i64(m.expires_at),token)
        testing.expect_value(t,expired,authority.Error.Expired)
        version:=release.v
        testing.expect_value(t,i64(m.expires_at),i64(100))
        x,_:=public_release(b,m.game_id,m.release_id)
        testing.expect_value(t,i64(x.pinned_until),i64(900_000_000_000))
        l.epoch=2
        l.current_players=2
        l.guests_allowed=1
        online.match_lease_sign(.Renew,&l,&host)
        m,e=match_update(b,.Renew,&l,20)
        testing.expect(t,e==.None && m.epoch==2 && m.expires_at==20+online.MATCH_LEASE_SECONDS)
        testing.expect_value(t,match_admit_check(&m,20,true),authority.Error.Too_Large)
        testing.expect_value(t,release.v,version)
        _,replayed:=match_update(b,.Renew,&l,21)
        testing.expect_value(t,replayed,authority.Error.Stale)
        l.epoch=1
        _,bad:=match_update(b,.Renew,&l,21)
        testing.expect_value(t,bad,authority.Error.Unauthorized)
        online.match_lease_sign(.Renew,&l,&host)
        _,stale:=match_update(b,.Renew,&l,21)
        testing.expect_value(t,stale,authority.Error.Stale)
        l.epoch=2
        l.revoke=u8(revoke)
        online.match_lease_sign(.Close,&l,&host)
        m,e=match_update(b,.Close,&l,22)
        testing.expect(t,e==.None && m.closed==1 && m.revoked==l.revoke)
        l.revoke=0
        l.epoch+=1
        online.match_lease_sign(.Announce,&l,&host)
        _,ended:=match_update(b,.Announce,&l,23,token)
        testing.expect_value(t,ended,authority.Error.Gone)
    }
}
