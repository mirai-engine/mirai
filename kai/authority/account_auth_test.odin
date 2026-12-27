package authority

import "core:bytes"
import "core:testing"
import "mirai:kai"

@(test)
account_grants_leave_device_records_distinct :: proc(t:^testing.T) {
    state:Memory
    defer memory_destroy(&state)
    b,ok:=studio(t,&state)
    if !ok {return}
    game:=kai.Repo_Id{0=1}
    a,second:=kai.Key{0=1},kai.Key{0=40}
    testing.expect_value(t,user_device_add(b,principal(1),{key=second,name="laptop"}),Error.None)
    testing.expect_value(t,user_device_add(b,principal(3),{key=second,name="other"}),Error.Exists)
    for k in ([2]kai.Key{a,second}) {
        testing.expect_value(t,head_set(b,game,k,{0=k[0]},5),Error.None)
    }
    _,held:=lock_set(b,game,a,{kind=.Taken,path="x",holders={a}},6)
    testing.expect_value(t,held,Error.None)
    _,denied:=lock_set(b,game,second,{kind=.Taken,path="x",holders={second}},7)
    testing.expect_value(t,denied,Error.Locked)
    refs,_,read:=refs_load(b,game,context.temp_allocator)
    testing.expect(t,read==.None && len(refs.heads)==2 && refs.heads[0].key==a &&
                   refs.heads[1].key==second && refs.locks[0].by==a)
    testing.expect_value(t,user_device_revoke(b,principal(1),a),Error.None)
    who,revoked:=device_lookup(b,a)
    testing.expect(t,revoked && who==principal(1) && user_of(b,a)=={})
    testing.expect_value(t,head_set(b,game,a,{0=3},10),Error.Unauthorized)
    testing.expect_value(t,head_set(b,game,second,{0=3},10),Error.None)
    testing.expect_value(t,user_of(b,{0=41}),kai.Principal_Id{})
    testing.expect_value(t,user_of(b,second),principal(1))
}

@(test)
google_ownership_is_unique_and_private :: proc(t:^testing.T) {
    state:Memory
    defer memory_destroy(&state)
    b,ok:=studio(t,&state)
    if !ok {return}
    digest:=[32]u8{0=12,31=23}
    u,e:=user_create_google(b,"Sol","Sol",digest)
    if !testing.expect(t,e==.None) {return}
    stored,se:=user_read(b,u.id)
    testing.expect(t,se==.None && stored.google==digest && stored.recovery_hash=={} && active_credentials(&stored,true)==1)
    public,_:=user_public(&stored)
    data,_:=user_public_bytes(&public)
    testing.expect(t,!bytes.contains(data,digest[:]))
    _,duplicate:=user_create_google(b,"Otra","Otra",digest)
    testing.expect_value(t,duplicate,Error.Exists)
    testing.expect_value(t,user_google_link(b,principal(1),digest),Error.Exists)
    testing.expect_value(t,user_google_link(b,u.id,{0=32}),Error.Exists)
    testing.expect_value(t,user_google_link(b,u.id,{}),Error.Invalid_Argument)
    testing.expect_value(t,user_google_unlink(b,u.id),Error.Last_Admin)
    testing.expect_value(t,user_device_add(b,u.id,{key={0=90},name="Laptop"}),Error.None)
    testing.expect_value(t,user_google_unlink(b,u.id),Error.None)
    testing.expect_value(t,user_google_link(b,principal(1),digest),Error.None)
    c,_:=catalog_read(b)
    _,taken:=catalog_owner(&c,"otra")
    testing.expect(t,!taken && c.google_owner[digest]==principal(1))
}

@(test)
google_keeps_unlinked_v2_documents_readable :: proc(t:^testing.T) {
    // Before Google, the recovery hash was followed directly by the passkey
    // count, and the fifth catalog index directly by the pending kind.
    w:=doc_writer(.User,context.temp_allocator)
    identity_write(&w,principal(1),"Sol","Sol",{{key={0=12},name="Phone"}})
    kai.write_value(&w,[32]u8{})
    kai.write_value(&w,u16le(0))
    u,e:=user_of_bytes(w.data[:])
    if !testing.expect(t,e==.None && u.google=={}) {return}
    same,_:=user_bytes(&u)
    testing.expect(t,bytes.equal(same,w.data[:]))
    v2:=[8+5*4+1]u8{}
    c,ce:=catalog_decode(v2[:],context.temp_allocator)
    if !testing.expect(t,ce==.None && len(c.google_owner)==0) {return}
    encoded:=catalog_encode(&c)
    testing.expect(t,bytes.equal(encoded.data[DOC_HEAD_BYTES:],v2[:]))
    u.google={0=99}
    linked,_:=user_bytes(&u)
    for i in 0..<len(linked) {
        _,cut:=user_of_bytes(linked[:i])
        testing.expect_value(t,cut,Error.Corrupt)
    }
    c.google_owner[u.google]=u.id
    encoded=catalog_encode(&c)
    for i in DOC_HEAD_BYTES..<len(encoded.data) {
        _,cut:=catalog_decode(encoded.data[DOC_HEAD_BYTES:i],context.temp_allocator)
        testing.expect_value(t,cut,Error.Corrupt)
    }
}
