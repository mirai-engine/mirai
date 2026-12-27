package authority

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
    b.accounts={nil,proc(data:rawptr,k:kai.Key) -> (kai.Principal_Id,bool) {
        return principal(1),k[0]==42
    }}
    testing.expect_value(t,user_of(b,{0=41}),principal(1))
    testing.expect_value(t,user_of(b,{0=42}),kai.Principal_Id{})
    testing.expect_value(t,user_of(b,{0=2}),kai.Principal_Id{})
    testing.expect_value(t,user_of(b,a),kai.Principal_Id{})
}
