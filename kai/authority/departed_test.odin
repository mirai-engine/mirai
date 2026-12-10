package authority

import "core:testing"
import "mirai:kai"

// An org records each device that left it and when, forgets the record when
// the device is a member again, and with as many as it keeps lets go of the
// one that left longest ago; what it writes of them reads back.
@(test)
an_org_records_who_left_until_it_returns :: proc(t:^testing.T) {
    key :: proc(n:int) -> (k:kai.Key) {
        k[0],k[1],k[2]=u8(n),u8(n>>8),1
        return
    }
    admin:=key(0)
    o,e:=org_make(kai.Org_Id{0=1},"studio",{key=admin,name="ana",device="desk"},context.temp_allocator)
    testing.expect_value(t,e,Error.None)
    member :: proc(n:int) -> Member {return {key=key(n),role=.Writer,name="bo",device="laptop"}}
    testing.expect_value(t,org_member_set(&o,admin,member(1)),Error.None)
    testing.expect_value(t,org_member_set(&o,admin,member(2)),Error.None)
    testing.expect_value(t,org_member_remove(&o,admin,key(2),700),Error.None)
    testing.expect_value(t,org_member_remove(&o,key(1),key(1),900),Error.None)
    testing.expect(t,len(o.departed)==2 && o.departed[0]==Departed{key(1),900} && o.departed[1]==Departed{key(2),700},"who was removed and who left are recorded, by key")
    bytes,_:=org_bytes(&o)
    back,de:=org_of_bytes(bytes)
    testing.expect(t,de==.None && len(back.departed)==2 && back.departed[1]==o.departed[1],"and read back")
    // A member again, by an admin or by an invite, is none that left.
    testing.expect_value(t,org_member_set(&o,admin,member(1)),Error.None)
    secret:=[32]u8{0=7}
    testing.expect_value(t,org_invite_add(&o,admin,{hash=secret_hash(secret),role=.Reader,expires=2000},1000),Error.None)
    _,re:=org_invite_redeem(&o,secret,member(2),1000)
    testing.expect_value(t,re,Error.None)
    testing.expect_value(t,len(o.departed),0)
    bytes,_=org_bytes(&o)
    _,de=org_of_bytes(bytes)
    testing.expect_value(t,de,Error.None)
    // Past what it keeps, the one that left longest ago goes.
    for n in 0..<DEPARTED_MAX+1 {
        testing.expect_value(t,org_member_set(&o,admin,member(10+n)),Error.None)
        testing.expect_value(t,org_member_remove(&o,admin,key(10+n),i64(5000+n)),Error.None)
    }
    _,first:=place(o.departed[:],key(10))
    _,last:=place(o.departed[:],key(10+DEPARTED_MAX))
    testing.expect(t,len(o.departed)==DEPARTED_MAX && !first && last)
}
