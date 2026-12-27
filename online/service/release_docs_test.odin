package service

import "core:mem"
import "core:testing"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:online"

@(test)
release_conditional_history :: proc(t:^testing.T) {
    GAME :: online.Game_Id{0=1}
    FIRST :: online.Release_Id{0=2}
    owner,laptop,stranger:=kai.identity_make(),kai.identity_make(),kai.identity_make()
    s:=Docs{key=owner.key,raced=proc(b:authority.Backing,key:kai.Key) {release_pin(b,GAME,key,FIRST,100)}}
    b:=docs_backing(&s)
    user:=docs_user(t,b,owner.key,"alice")
    testing.expect_value(t,authority.user_device_add(b,user,{key=laptop.key,name="Laptop",added_at=1}),authority.Error.None)
    doc:=docs_at(&s,release_name(GAME))
    m:=online.Release_Manifest{game_id=GAME,release_id=FIRST,publisher=user,created_at=1,
                            engine_version={0='1'},net_version=1,artifact_count=1}
    m.artifacts[0]={entry={0='a'},digest={0=1},revision={0=2},tree={0=3},size=10}
    testing.expect_value(t,online.release_manifest_sign(&m,&owner),kai.Error.None)
    proof:=[]online.Release_Digest{m.artifacts[0].digest}
    testing.expect_value(t,release_publish(b,owner.key,&m,nil),authority.Error.Missing)
    testing.expect_value(t,release_publish(b,stranger.key,&m,proof),authority.Error.Unauthorized)
    testing.expect_value(t,release_publish(b,owner.key,&m,proof),authority.Error.None)
    first:=m
    m.release_id={0=3}
    testing.expect_value(t,online.release_manifest_sign(&m,&stranger),kai.Error.None)
    testing.expect_value(t,release_publish(b,stranger.key,&m,proof),authority.Error.Unauthorized)
    testing.expect_value(t,online.release_manifest_sign(&m,&owner),kai.Error.None)
    testing.expect_value(t,release_publish(b,owner.key,&m,proof,source={0=6}),authority.Error.Stale)
    s.conflict=release_name(GAME)
    testing.expect_value(t,release_publish(b,owner.key,&m,proof),authority.Error.None)
    version:=doc.v
    testing.expect_value(t,release_publish(b,owner.key,&first,proof),authority.Error.None)
    testing.expect_value(t,doc.v,version)
    testing.expect_value(t,release_pin(b,GAME,owner.key,FIRST,50),authority.Error.None)
    held,e:=release_get(b,GAME,owner.key,FIRST)
    testing.expect(t,e==.None && held.pinned_until==100)
    testing.expect_value(t,release_rollback(b,GAME,stranger.key,FIRST),authority.Error.Unauthorized)
    testing.expect_value(t,release_rollback(b,GAME,owner.key,FIRST),authority.Error.None)
    testing.expect_value(t,release_publish(b,owner.key,&m,proof),authority.Error.None)
    d,de:=release_read(b,GAME)
    testing.expect(t,de==.None && d.head==FIRST && d.previous_head==m.release_id &&
                     len(d.releases)==2 && d.publisher==user)
    testing.expect_value(t,release_rollback(b,GAME,owner.key,FIRST),authority.Error.None)
    testing.expect_value(t,release_rollback(b,GAME,owner.key,m.release_id),authority.Error.None)
    d,de=release_read(b,GAME)
    testing.expect(t,de==.None && d.head==m.release_id && d.previous_head==FIRST)
    d.authorized_keys=make([]kai.Key,RELEASE_KEYS_MAX+1,context.temp_allocator)
    _,too_many:=release_encode(&d)
    testing.expect_value(t,too_many,authority.Error.Too_Large)
    // At the limit the current signers keep publishing, another account device cannot join.
    d.authorized_keys=d.authorized_keys[:RELEASE_KEYS_MAX]
    d.authorized_keys[0]=owner.key
    for i in 1..<RELEASE_KEYS_MAX {d.authorized_keys[i]={0=u8(i)}}
    encoded,encoded_error:=release_encode(&d)
    testing.expect_value(t,encoded_error,authority.Error.None)
    doc.data=encoded.data[:]
    // A valid checksum and 33 distinct keys must still fail the decoder.
    offset:=authority.DOC_HEAD_BYTES+size_of(online.Game_Id)+size_of(kai.Principal_Id)
    extra:=make([]u8,len(doc.data)+size_of(kai.Key),context.temp_allocator)
    copy(extra,doc.data[:offset])
    extra[offset]=RELEASE_KEYS_MAX+1
    extra[offset+1]=255
    copy(extra[offset+1+size_of(kai.Key):],doc.data[offset+1:])
    checksum:=release_checksum(extra[:len(extra)-32])
    copy(extra[len(extra)-32:],checksum[:])
    _,oversized:=release_of_bytes(extra)
    testing.expect_value(t,oversized,authority.Error.Corrupt)
    another:=m
    another.release_id={0=9}
    testing.expect_value(t,online.release_manifest_sign(&another,&laptop),kai.Error.None)
    testing.expect_value(t,release_publish(b,laptop.key,&another,proof),authority.Error.Too_Large)
    m.created_at=2
    testing.expect_value(t,online.release_manifest_sign(&m,&owner),kai.Error.None)
    testing.expect_value(t,release_publish(b,owner.key,&m,proof),authority.Error.Exists)
    testing.expect_value(t,release_set_tester(b,GAME,owner.key,stranger.key,true),authority.Error.None)
    _,te:=release_get(b,GAME,stranger.key)
    testing.expect_value(t,te,authority.Error.None)
    testing.expect_value(t,release_set_visibility(b,GAME,stranger.key,.Public),authority.Error.Unauthorized)
    testing.expect_value(t,release_set_tester(b,GAME,owner.key,stranger.key,false),authority.Error.None)
    _,revoked:=release_get(b,GAME,stranger.key)
    testing.expect_value(t,revoked,authority.Error.Unauthorized)
    for at in ([6]int{0,6,16,100,len(doc.data)/2,len(doc.data)-1}) {
        doc.data[at]~=1
        _,bad:=release_of_bytes(doc.data)
        testing.expect_value(t,bad,authority.Error.Corrupt)
        doc.data[at]~=1
        _,short:=release_of_bytes(doc.data[:at])
        testing.expect_value(t,short,authority.Error.Corrupt)
    }
    // An obsolete public head reserves its channel but cannot appear in Explore or be restored.
    d,de=release_read(b,GAME)
    if !testing.expect_value(t,de,authority.Error.None) {return}
    old:=&d.releases[release_index(&d,d.head)]
    d.visibility,old.visibility=.Public,.Public
    old.version=1
    old.artifacts[0].revision=old.artifacts[0].digest
    old.signature=kai.sign(&owner,mem.ptr_to_bytes(&old.manifest)[:offset_of(online.Release_Manifest,signature)])
    old.manifest_hash=online.release_manifest_hash(&old.manifest)
    encoded,encoded_error=release_encode(&d)
    if !testing.expect_value(t,encoded_error,authority.Error.None) {return}
    doc.data=encoded.data[:]
    _,obsolete:=public_release(b,GAME)
    testing.expect_value(t,obsolete,authority.Error.Missing)
    m.release_id={0=11}
    m.visibility=.Public
    testing.expect_value(t,online.release_manifest_sign(&m,&owner),kai.Error.None)
    testing.expect_value(t,release_publish(b,owner.key,&m,proof),authority.Error.None)
    current,live:=public_release(b,GAME)
    testing.expect(t,live==.None && current.release_id==m.release_id)
    testing.expect_value(t,release_rollback(b,GAME,owner.key,old.release_id),authority.Error.Invalid_Argument)
}

@(test)
release_history_respects_pins :: proc(t:^testing.T) {
    d:=Release_Channel{head={0=3},previous_head={0=2},
        releases=make([]Release_Entry,3,context.temp_allocator)}
    for &x,i in d.releases {x.release_id={0=u8(i+1)}}
    d.releases[0].pinned_until=100
    testing.expect_value(t,release_make_room(&d,99),authority.Error.Too_Large)
    testing.expect_value(t,release_make_room(&d,100),authority.Error.None)
    testing.expect(t,len(d.releases)==2 && d.releases[0].release_id==d.previous_head)
}
