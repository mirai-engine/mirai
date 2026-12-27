package authority

import "core:testing"
import "mirai:kai"

@(test)
departure_and_return_are_principal_scoped :: proc(t:^testing.T) {
    state:Memory
    defer memory_destroy(&state)
    b,ok:=studio(t,&state)
    if !ok {return}
    team:=kai.Team_Id{0=7}
    a:=kai.Key{0=1}
    testing.expect_value(t,team_member_remove(b,team,a,principal(1),700),Error.Last_Admin)
    testing.expect_value(t,team_member_remove(b,team,a,principal(2),700),Error.None)
    testing.expect_value(t,team_member_remove(b,team,{0=3},principal(3),900),Error.None)
    o,e:=team_read(b,team)
    testing.expect(t,e==.None && len(o.departed)==2 && o.departed[0]==Departed{principal(2),700} && o.departed[1]==Departed{principal(3),900})
    testing.expect_value(t,team_member_set(b,team,a,{principal(2),.Writer},1000),Error.None)
    x:=Invite{id={0=1},hash={0=2},role=.Reader,expires=2000,max_uses=1}
    testing.expect_value(t,team_invite_make(b,team,a,x,1000),Error.None)
    _,re:=team_invite_redeem(b,team,{0=3},x.hash,1001)
    testing.expect_value(t,re,Error.None)
    o,e=team_read(b,team)
    testing.expect(t,e==.None && len(o.departed)==0 && len(o.invites)==0)
}
