package authority

import "core:bytes"
import "core:strings"
import "core:testing"
import "mirai:kai"

@(test)
roles_and_names_follow_the_current_owner :: proc(t:^testing.T) {
    state:Memory
    defer memory_destroy(&state)
    b,ok:=studio(t,&state)
    if !ok {return}
    admin:=kai.Key{0=1}
    id:=kai.Repo_Id{0=1}
    team:=team_owner({0=7})
    personal:=user_owner(principal(1))
    testing.expect_value(t,user_rename(b,principal(1),"STUDIO","Me"),Error.Exists)
    testing.expect_value(t,team_create(b,{0=90},"User1","Another",admin,1),Error.Exists)
    testing.expect_value(t,user_rename(b,principal(1),"Ana","Me"),Error.None)
    testing.expect_value(t,repo_member_set(b,id,admin,{principal(2),.Reader},1),Error.None)
    testing.expect_value(t,repo_member_set(b,id,admin,{principal(1),.Reader},1),Error.None)
    r,_:=repo_read(b,id)
    testing.expect_value(t,repo_role(b,&r,principal(1)),kai.Role.Admin)
    testing.expect_value(t,repo_role(b,&r,principal(2)),kai.Role.Reader)
    testing.expect_value(t,repo_role(b,&r,principal(3)),kai.Role.Reader)
    testing.expect_value(t,repo_set_team_access(b,id,admin,.Explicit_Only,2),Error.None)
    r,_=repo_read(b,id)
    testing.expect_value(t,repo_role(b,&r,principal(3)),kai.Role.None)
    testing.expect_value(t,repo_set_visibility(b,id,admin,.Public,3),Error.None)
    r,_=repo_read(b,id)
    testing.expect_value(t,repo_role(b,&r,{}),kai.Role.Reader)
    testing.expect(t,!repo_is_member(b,&r,principal(3)) && repo_is_member(b,&r,principal(2)))
    other:=kai.Repo_Id{0=2}
    testing.expect_value(t,repo_create(b,admin,{id=other,owner=personal,name="GAME"},4),Error.None)
    testing.expect_value(t,repo_transfer(b,id,admin,personal,5),Error.Exists)
    r,_=repo_read(b,id)
    testing.expect_value(t,r.owner,team)
    testing.expect_value(t,repo_delete(b,other,admin,6),Error.None)
    testing.expect_value(t,repo_transfer(b,id,admin,personal,7),Error.None)
    r,_=repo_read(b,id)
    testing.expect_value(t,r.owner,personal)
    testing.expect_value(t,repo_role(b,&r,principal(1)),kai.Role.Admin)
    c,_:=catalog_read(b)
    who,found:=catalog_owner(&c,"@aNA")
    testing.expect(t,found && who==personal)
    _,old:=catalog_owner(&c,"user1")
    _,stale:=catalog_repo(&c,team,"game")
    current,there:=catalog_repo(&c,personal,"Game")
    testing.expect(t,!old && !stale && there && current==id)
}

@(test)
scoped_codes_survive_only_until_expiry_drop_or_last_use :: proc(t:^testing.T) {
    state:Memory
    defer memory_destroy(&state)
    b,ok:=studio(t,&state)
    if !ok {return}
    admin:=kai.Key{0=1}
    id:=kai.Repo_Id{0=1}
    team:=kai.Team_Id{0=7}
    code:=code_make()
    hash,valid:=code_hash(code)
    normalized,accepted:=code_hash(strings.to_lower(code,context.temp_allocator))
    testing.expect(t,valid && accepted && normalized==hash && len(code)==14 && code[4]=='-' && code[9]=='-')
    for bad in ([]string{"0000-0000-0000","1111-AAAA-AAAA","IIII-OOOO-AAAA","AAAA-AAAA","AA-AAAAAAAAAA"}) {
        _,ok:=code_hash(bad)
        testing.expect(t,!ok)
    }
    x:=Invite{id={0=1},role=.Writer,hash=hash,expires=100,max_uses=2,label="Guests"}
    testing.expect_value(t,repo_invite_make(b,id,admin,x,1),Error.None)
    testing.expect_value(t,team_invite_make(b,team,admin,x,1),Error.Exists)
    for _,doc in state.docs {testing.expect(t,!bytes.contains(doc,transmute([]u8)code))}
    for n in ([]u8{4,5}) {
        c,_:=catalog_read(b)
        scope,found:=catalog_invite(&c,hash)
        testing.expect(t,found && scope.kind==.Repo && scope.id==([16]u8)(id))
        role,e:=repo_invite_redeem(b,id,{0=n},hash,2)
        testing.expect(t,e==.None && role==.Writer)
    }
    c,_:=catalog_read(b)
    _,found:=catalog_invite(&c,hash)
    testing.expect(t,!found)
    _,missing:=repo_invite_redeem(b,id,{0=6},hash,3)
    testing.expect_value(t,missing,Error.Missing)
    x.max_uses=0
    testing.expect_value(t,team_invite_make(b,team,admin,x,3),Error.None)
    for n in ([]u8{4,5}) {
        _,e:=team_invite_redeem(b,team,{0=n},hash,4)
        testing.expect_value(t,e,Error.None)
    }
    o,_:=team_read(b,team)
    testing.expect(t,len(o.invites)==1 && o.invites[0].uses==2)
    _,expired:=team_invite_redeem(b,team,{0=6},hash,100)
    testing.expect_value(t,expired,Error.Expired)
    testing.expect_value(t,team_invite_drop(b,team,admin,x.id,101),Error.None)
    c,_=catalog_read(b)
    testing.expect_value(t,len(c.invites),0)
    x.expires=INVITE_SECONDS_MAX*1_000_000_000+2
    testing.expect_value(t,repo_invite_make(b,id,admin,x,1),Error.Invalid_Argument)
}

@(test)
catalog_read_completes_an_interrupted_cas :: proc(t:^testing.T) {
    state:Memory
    defer memory_destroy(&state)
    b,ok:=studio(t,&state)
    if !ok {return}
    c,version,_:=catalog_load(b)
    u,v,_:=user_load(b,principal(1),context.temp_allocator)
    u.name="Renamed"
    doc,_:=user_bytes(&u)
    c.pending={.User,([16]u8)(u.id),v,doc}
    c.generation+=1
    w:=catalog_encode(&c)
    testing.expect_value(t,save(b,"catalog",&w,version),Error.None)
    current,e:=user_read(b,u.id)
    testing.expect(t,e==.None && current.name==u.name)
    clean,_:=catalog_read(b)
    testing.expect(t,clean.pending.kind==.None && clean.generation==c.generation)
    r,_:=repo_read(b,{0=1})
    rd,_:=repo_bytes(&r)
    for i in 0..<len(rd) {
        _,err:=repo_of_bytes(rd[:i])
        testing.expect_value(t,err,Error.Corrupt)
    }
    for i in 0..<len(doc) {
        _,err:=user_of_bytes(doc[:i])
        testing.expect_value(t,err,Error.Corrupt)
    }
}
