package authority

import "base:runtime"
import "core:bytes"
import "core:math/rand"
import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:kai"

// A backing in memory, with one fault: before_put runs once before the next
// put compares, as another server writing meanwhile would.
@(private="file")
Memory :: struct {
    docs:map[string][]u8,
    versions:map[string]u64,
    writes:u64,
    conflicts:int,
    before_put:proc(m:^Memory),
    t:^testing.T,
}

@(private="file")
memory_backing :: proc(m:^Memory) -> Backing {
    get :: proc(data:rawptr,name:string,allocator:runtime.Allocator) -> (out:[]u8,version:Version,error:Error) {
        m:=(^Memory)(data)
        held,found:=m.docs[name]
        if !found {return nil,{},.Missing}
        return slice.clone(held,allocator),memory_version(m.versions[name]),.None
    }
    put :: proc(data:rawptr,name:string,doc:[]u8,expect:Version) -> (version:Version,error:Error) {
        m:=(^Memory)(data)
        if fault:=m.before_put;fault!=nil {
            m.before_put=nil
            fault(m)
        }
        if memory_version(m.versions[name])!=expect {
            m.conflicts+=1
            return {},.Conflict
        }
        m.writes+=1
        if old,found:=m.docs[name];found {
            delete(old)
            m.docs[name]=slice.clone(doc)
            m.versions[name]=m.writes
        } else {
            key:=strings.clone(name)
            m.docs[key]=slice.clone(doc)
            m.versions[key]=m.writes
        }
        return memory_version(m.writes),.None
    }
    return {data=m,get=get,put=put}
}

@(private="file")
memory_version :: proc(n:u64) -> (v:Version) {
    (^u64)(&v)^=n
    return
}

@(private="file")
memory_destroy :: proc(m:^Memory) {
    for name,doc in m.docs {
        delete(doc)
        delete(name)
    }
    delete(m.docs)
    delete(m.versions)
}

@(private="file")
key :: proc(n:u8) -> (k:kai.Key) {
    k[0]=n
    return
}

@(private="file")
repo :: proc(n:u8) -> (r:kai.Repo_Id) {
    r[0]=n
    return
}

@(private="file")
rev :: proc(n:u8) -> (r:kai.Revision) {
    r[0]=n
    return
}

@(private="file")
secret :: proc(n:u8) -> (s:[32]u8) {
    for &b,i in s {b=n+u8(i)}
    return
}

@(private="file")
ORG :: kai.Org_Id{0=7}
@(private="file")
ADMIN :: 1
@(private="file")
WRITER :: 2
@(private="file")
READER :: 3
@(private="file")
STRANGER :: 9
@(private="file")
GAME :: 1
@(private="file")
NOW :: i64(1_000_000_000_000)
@(private="file")
SECOND :: i64(1_000_000_000)

// An org with an admin, a writer and a reader, and one private repository.
@(private="file")
studio :: proc(t:^testing.T,m:^Memory) -> (b:Backing,ok:bool) {
    m.t=t
    b=memory_backing(m)
    ok=testing.expect_value(t,org_create(b,ORG,"studio",{key=key(ADMIN),name="ana",device="pc"}),Error.None)
    ok&&=testing.expect_value(t,member_set(b,ORG,key(ADMIN),{key=key(WRITER),role=.Writer,name="bo",device="mac"}),Error.None)
    ok&&=testing.expect_value(t,member_set(b,ORG,key(ADMIN),{key=key(READER),role=.Reader,name="cy",device="pc"}),Error.None)
    ok&&=testing.expect_value(t,repo_set(b,ORG,key(WRITER),{id=repo(GAME),name="game"}),Error.None)
    return
}

// Each change of an org is its role's: a table of who tries what.
@(test)
only_who_may_changes_an_org :: proc(t:^testing.T) {
    Act :: enum {Member_Add,Member_Remove,Leave,Repo_Add,Repo_Rename,Repo_Remove,Invite,Token,Bookmark,Head,Lock,Steal,Locks_Read}
    try :: proc(b:Backing,actor:u8,act:Act) -> Error {
        who:=key(actor)
        switch act {
        case .Member_Add: return member_set(b,ORG,who,{key=key(20),role=.Reader,name="dee",device="pc"})
        case .Member_Remove: return member_remove(b,ORG,who,key(READER))
        case .Leave: return member_remove(b,ORG,who,who)
        case .Repo_Add: return repo_set(b,ORG,who,{id=repo(2),name="tools"})
        case .Repo_Rename: return repo_set(b,ORG,who,{id=repo(GAME),name="game2"})
        case .Repo_Remove: return repo_remove(b,ORG,who,repo(GAME))
        case .Invite: return invite_make(b,ORG,who,secret(1),.Writer,"",NOW,3600)
        case .Token: return token_make(b,ORG,who,secret(2),{.Cache_Read},"ci",NOW,3600)
        case .Bookmark:
            _,e:=bookmark_move(b,ORG,repo(GAME),who,"main",{},rev(1))
            return e
        case .Head: return head_set(b,ORG,repo(GAME),who,rev(1),NOW)
        case .Lock:
            _,e:=lock_take(b,ORG,repo(GAME),who,"a.scene",NOW,60)
            return e
        case .Steal:
            _,e:=lock_take(b,ORG,repo(GAME),who,"a.scene",NOW,60,true)
            return e
        case .Locks_Read:
            _,e:=locks_read(b,ORG,repo(GAME),who,NOW)
            return e
        }
        return .None
    }
    Case :: struct {actor:u8,act:Act,expect:Error}
    cases:=[]Case{
        {ADMIN,.Member_Add,.None},{WRITER,.Member_Add,.Unauthorized},{READER,.Member_Add,.Unauthorized},{STRANGER,.Member_Add,.Unauthorized},
        {ADMIN,.Member_Remove,.None},{WRITER,.Member_Remove,.Unauthorized},{STRANGER,.Member_Remove,.Unauthorized},
        {WRITER,.Leave,.None},{READER,.Leave,.None},{STRANGER,.Leave,.Unauthorized},{ADMIN,.Leave,.Last_Admin},
        {ADMIN,.Repo_Add,.None},{WRITER,.Repo_Add,.None},{READER,.Repo_Add,.Unauthorized},{STRANGER,.Repo_Add,.Unauthorized},
        {ADMIN,.Repo_Rename,.None},{WRITER,.Repo_Rename,.Unauthorized},
        {ADMIN,.Repo_Remove,.None},{WRITER,.Repo_Remove,.Unauthorized},
        {ADMIN,.Invite,.None},{WRITER,.Invite,.Unauthorized},{STRANGER,.Invite,.Unauthorized},
        {ADMIN,.Token,.None},{WRITER,.Token,.Unauthorized},
        {ADMIN,.Bookmark,.None},{WRITER,.Bookmark,.None},{READER,.Bookmark,.Unauthorized},{STRANGER,.Bookmark,.Unauthorized},
        {WRITER,.Head,.None},{READER,.Head,.Unauthorized},
        {WRITER,.Lock,.None},{READER,.Lock,.Unauthorized},{ADMIN,.Steal,.None},{WRITER,.Steal,.Unauthorized},
        {READER,.Locks_Read,.None},{STRANGER,.Locks_Read,.Unauthorized},
    }
    for c in cases {
        m:Memory
        defer memory_destroy(&m)
        b,ok:=studio(t,&m)
        if !ok {return}
        e:=try(b,c.actor,c.act)
        testing.expectf(t,e==c.expect,"%v by %v: %v, not %v",c.act,c.actor,e,c.expect)
    }
}

// What an org never becomes, whoever asks: without an admin, with the server
// as a member, with two repositories of one name or with a name no folder has.
@(test)
an_org_keeps_its_shape :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b,ok:=studio(t,&m)
    if !ok {return}
    admin:=key(ADMIN)
    testing.expect_value(t,org_create(b,ORG,"again",{key=key(5),name="eve",device="pc"}),Error.Exists)
    testing.expect_value(t,member_set(b,ORG,admin,{key=admin,role=.Writer,name="ana",device="pc"}),Error.Last_Admin)
    testing.expect_value(t,member_remove(b,ORG,admin,admin),Error.Last_Admin)
    testing.expect_value(t,member_set(b,ORG,admin,{key=key(WRITER),role=.Admin,name="bo",device="mac"}),Error.None)
    testing.expect_value(t,member_set(b,ORG,key(WRITER),{key=admin,role=.Reader,name="ana",device="pc"}),Error.None)
    admin=key(WRITER)
    testing.expect_value(t,member_set(b,ORG,admin,{key=key(30),role=kai.Role(9),name="srv",device="vm"}),Error.Invalid_Argument)
    testing.expect_value(t,member_set(b,ORG,admin,{key=key(30),role=.Reader,name="",device="vm"}),Error.Invalid_Argument)
    testing.expect_value(t,member_set(b,ORG,admin,{role=.Reader,name="zed",device="vm"}),Error.Invalid_Argument)
    testing.expect_value(t,member_remove(b,ORG,admin,key(40)),Error.Missing)
    testing.expect_value(t,repo_set(b,ORG,admin,{id=repo(2),name="GAME"}),Error.Exists)
    testing.expect_value(t,repo_set(b,ORG,admin,{id=repo(2),name="con"}),Error.Invalid_Argument)
    testing.expect_value(t,repo_set(b,ORG,admin,{name="tools"}),Error.Invalid_Argument)
    testing.expect_value(t,repo_set(b,ORG,admin,{id=repo(GAME),name="Game",public=true}),Error.None)
    testing.expect_value(t,repo_remove(b,ORG,admin,repo(8)),Error.Missing)
    testing.expect_value(t,member_set(b,kai.Org_Id{0=8},admin,{key=key(30),role=.Reader,name="zed",device="vm"}),Error.Missing)
    o,e:=org_read(b,ORG)
    testing.expect_value(t,e,Error.None)
    testing.expect_value(t,len(o.members),3)
    testing.expect_value(t,len(o.repos),1)
    testing.expect(t,o.repos[0].public && o.repos[0].name=="Game")
}

// An invite admits one device, one time, within its time, with the role and
// the name it carries; the server keeps no secret, and the invites and tokens
// of a member end with it.
@(test)
an_invite_admits_one_device_once_within_its_time :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b,ok:=studio(t,&m)
    if !ok {return}
    admin:=key(ADMIN)
    testing.expect_value(t,invite_make(b,ORG,admin,secret(1),kai.Role(9),"",NOW,3600),Error.Invalid_Argument)
    testing.expect_value(t,invite_make(b,ORG,admin,secret(1),.Writer,"",NOW,0),Error.Invalid_Argument)
    testing.expect_value(t,invite_make(b,ORG,admin,secret(1),.Writer,"",NOW,INVITE_SECONDS_MAX+1),Error.Invalid_Argument)
    testing.expect_value(t,invite_make(b,ORG,admin,secret(1),.Writer,"dee",NOW,3600),Error.None)
    testing.expect_value(t,invite_make(b,ORG,admin,secret(1),.Reader,"",NOW,3600),Error.Exists)
    testing.expect_value(t,invite_make(b,ORG,admin,secret(40),.Reader,"",NOW,60),Error.None)
    held:=secret(1)
    for _,doc in m.docs {testing.expect(t,!bytes.contains(doc,held[:]),"a document holds an invite's secret")}

    joiner:=Member{key=key(20),name="whoever",device="laptop"}
    _,e:=invite_redeem(b,ORG,secret(3),joiner,NOW+SECOND)
    testing.expect_value(t,e,Error.Missing)
    _,e=invite_redeem(b,ORG,secret(1),{key=key(WRITER),name="bo",device="mac"},NOW+SECOND)
    testing.expect_value(t,e,Error.Exists)
    _,e=invite_redeem(b,ORG,secret(40),joiner,NOW+61*SECOND)
    testing.expect_value(t,e,Error.Expired)
    role:kai.Role
    role,e=invite_redeem(b,ORG,secret(1),joiner,NOW+SECOND)
    testing.expect_value(t,e,Error.None)
    testing.expect_value(t,role,kai.Role.Writer)
    _,e=invite_redeem(b,ORG,secret(1),{key=key(21),name="other",device="laptop"},NOW+SECOND)
    testing.expect_value(t,e,Error.Missing)
    o,_:=org_read(b,ORG)
    at,found:=place(o.members[:],key(20))
    testing.expect(t,found && o.members[at].name=="dee" && o.members[at].device=="laptop" && o.members[at].role==.Writer)
    // The one past its time went when the next was made.
    testing.expect_value(t,invite_make(b,ORG,admin,secret(41),.Reader,"",NOW+120*SECOND,60),Error.None)
    o,_=org_read(b,ORG)
    testing.expect_value(t,len(o.invites),1)
    testing.expect_value(t,invite_drop(b,ORG,key(WRITER),secret_hash(secret(41))),Error.Unauthorized)
    testing.expect_value(t,invite_drop(b,ORG,admin,secret_hash(secret(41))),Error.None)
    testing.expect_value(t,invite_drop(b,ORG,admin,secret_hash(secret(41))),Error.Missing)

    // A second admin's invite and token end when it is removed.
    second:=key(WRITER)
    testing.expect_value(t,member_set(b,ORG,admin,{key=second,role=.Admin,name="bo",device="mac"}),Error.None)
    testing.expect_value(t,invite_make(b,ORG,second,secret(50),.Admin,"",NOW,3600),Error.None)
    testing.expect_value(t,token_make(b,ORG,second,secret(51),{.Read},"",NOW,3600),Error.None)
    testing.expect(t,token_allows(b,ORG,secret(51),.Read,NOW+SECOND))
    testing.expect_value(t,member_remove(b,ORG,admin,second),Error.None)
    _,e=invite_redeem(b,ORG,secret(50),{key=key(22),name="mal",device="pc"},NOW+SECOND)
    testing.expect_value(t,e,Error.Missing)
    testing.expect(t,!token_allows(b,ORG,secret(51),.Read,NOW+SECOND))
}

// A token gives its scopes, and only those, until it ends or an admin ends it.
@(test)
a_token_gives_its_scopes_until_it_ends :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b,ok:=studio(t,&m)
    if !ok {return}
    admin:=key(ADMIN)
    testing.expect_value(t,token_make(b,ORG,admin,secret(1),{},"ci",NOW,60),Error.Invalid_Argument)
    testing.expect_value(t,token_make(b,ORG,admin,secret(1),{.Cache_Read},"ci",NOW,TOKEN_SECONDS_MAX+1),Error.Invalid_Argument)
    testing.expect_value(t,token_make(b,ORG,admin,secret(1),{.Cache_Read,.Cache_Write},"ci",NOW,60),Error.None)
    testing.expect_value(t,token_make(b,ORG,admin,secret(1),{.Read},"ci",NOW,60),Error.Exists)
    Case :: struct {secret:u8,scope:Scope,after:i64,allows:bool}
    cases:=[]Case{
        {1,.Cache_Read,1,true},{1,.Cache_Write,59,true},{1,.Read,1,false},{1,.Cache_Read,60,false},{2,.Cache_Read,1,false},
    }
    for c in cases {
        testing.expectf(t,token_allows(b,ORG,secret(c.secret),c.scope,NOW+c.after*SECOND)==c.allows,"%v",c)
    }
    testing.expect(t,!token_allows(b,kai.Org_Id{0=8},secret(1),.Cache_Read,NOW+SECOND))
    held:=secret(1)
    for _,doc in m.docs {testing.expect(t,!bytes.contains(doc,held[:]),"a document holds a token's secret")}
    testing.expect_value(t,token_drop(b,ORG,admin,secret_hash(secret(1))),Error.None)
    testing.expect(t,!token_allows(b,ORG,secret(1),.Cache_Read,NOW+SECOND))
    testing.expect_value(t,token_drop(b,ORG,admin,secret_hash(secret(1))),Error.Missing)
}

// A bookmark moves only from where its mover saw it, a device's head only by
// that device, and who reads them is a member, or anyone once it is public.
@(test)
a_bookmark_moves_only_from_where_its_mover_saw_it :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b,ok:=studio(t,&m)
    if !ok {return}
    Case :: struct {name:string,expect,next:u8,held:u8,error:Error}
    cases:=[]Case{
        {"main",0,1,1,.None},     // made
        {"main",0,2,1,.Moved},    // another made it first
        {"main",1,2,2,.None},
        {"main",1,3,2,.Moved},    // a publish from behind
        {"main",2,2,2,.None},
        {"dev",5,6,0,.Moved},     // it is not there
        {"dev",0,6,6,.None},
        {"dev",6,0,0,.None},      // removed
        {"dev",6,0,0,.Moved},
        {"",0,1,0,.Invalid_Argument},
        {"a\nb",0,1,0,.Invalid_Argument},
    }
    for c in cases {
        held,e:=bookmark_move(b,ORG,repo(GAME),key(WRITER),c.name,rev(c.expect),rev(c.next))
        testing.expectf(t,e==c.error && held==rev(c.held),"%v: %v at %v",c,e,held[0])
    }
    _,e:=bookmark_move(b,ORG,repo(8),key(WRITER),"main",{},rev(1))
    testing.expect_value(t,e,Error.Missing)

    testing.expect_value(t,head_set(b,ORG,repo(GAME),key(WRITER),rev(7),NOW),Error.None)
    testing.expect_value(t,head_set(b,ORG,repo(GAME),key(ADMIN),rev(8),NOW),Error.None)
    testing.expect_value(t,head_set(b,ORG,repo(GAME),key(WRITER),rev(9),NOW+SECOND),Error.None)
    refs,re:=refs_read(b,ORG,repo(GAME),key(READER))
    testing.expect_value(t,re,Error.None)
    testing.expect_value(t,len(refs.bookmarks),1)
    testing.expect_value(t,refs_bookmark(&refs,"main"),rev(2))
    testing.expect_value(t,refs_bookmark(&refs,"dev"),kai.Revision{})
    testing.expect(t,len(refs.heads)==2 && refs.heads[0]==Head{key(ADMIN),rev(8),NOW} && refs.heads[1]==Head{key(WRITER),rev(9),NOW+SECOND})
    testing.expect_value(t,head_set(b,ORG,repo(GAME),key(ADMIN),{},NOW),Error.None)
    refs,_=refs_read(b,ORG,repo(GAME),key(READER))
    testing.expect_value(t,len(refs.heads),1)

    _,re=refs_read(b,ORG,repo(GAME),key(STRANGER))
    testing.expect_value(t,re,Error.Unauthorized)
    _,re=refs_read(b,ORG,repo(8),key(READER))
    testing.expect_value(t,re,Error.Missing)
    testing.expect_value(t,repo_set(b,ORG,key(ADMIN),{id=repo(GAME),name="game",public=true}),Error.None)
    refs,re=refs_read(b,ORG,repo(GAME),{})
    testing.expect(t,re==.None && len(refs.bookmarks)==1)
}

// A change written while another wrote the same document is made again on
// what the other left, so neither is lost; a move or an invite the other
// took first is refused then, not written over it.
@(test)
a_write_that_lost_a_race_is_made_again_on_what_won :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b,ok:=studio(t,&m)
    if !ok {return}

    m.before_put=proc(m:^Memory) {
        testing.expect_value(m.t,repo_set(memory_backing(m),ORG,key(WRITER),{id=repo(2),name="tools"}),Error.None)
    }
    testing.expect_value(t,member_set(b,ORG,key(ADMIN),{key=key(20),role=.Reader,name="dee",device="pc"}),Error.None)
    testing.expect_value(t,m.conflicts,1)
    o,_:=org_read(b,ORG)
    testing.expect(t,len(o.members)==4 && len(o.repos)==2)

    testing.expect_value(t,invite_make(b,ORG,key(ADMIN),secret(1),.Reader,"",NOW,3600),Error.None)
    m.before_put=proc(m:^Memory) {
        _,e:=invite_redeem(memory_backing(m),ORG,secret(1),{key=key(31),name="first",device="pc"},NOW+SECOND)
        testing.expect_value(m.t,e,Error.None)
    }
    _,e:=invite_redeem(b,ORG,secret(1),{key=key(32),name="second",device="pc"},NOW+SECOND)
    testing.expect_value(t,e,Error.Missing)
    o,_=org_read(b,ORG)
    _,first:=org_role(&o,key(31))
    _,second:=org_role(&o,key(32))
    testing.expect(t,first && !second)

    _,e=bookmark_move(b,ORG,repo(GAME),key(WRITER),"main",{},rev(1))
    testing.expect_value(t,e,Error.None)
    m.before_put=proc(m:^Memory) {
        _,e:=bookmark_move(memory_backing(m),ORG,repo(GAME),key(ADMIN),"main",rev(1),rev(3))
        testing.expect_value(m.t,e,Error.None)
    }
    held:kai.Revision
    held,e=bookmark_move(b,ORG,repo(GAME),key(WRITER),"main",rev(1),rev(2))
    testing.expect(t,e==.Moved && held==rev(3))

    m.before_put=proc(m:^Memory) {
        _,e:=lock_take(memory_backing(m),ORG,repo(GAME),key(ADMIN),"a.scene",NOW,60)
        testing.expect_value(m.t,e,Error.None)
    }
    holder:kai.Key
    holder,e=lock_take(b,ORG,repo(GAME),key(WRITER),"a.scene",NOW,60)
    testing.expect(t,e==.Locked && holder==key(ADMIN))

    // A document that never stops changing is given up, not waited on.
    busy :: proc(m:^Memory) {
        m.writes+=1
        for name in m.versions {m.versions[name]=m.writes}
        m.before_put=busy
    }
    m.before_put=busy
    testing.expect_value(t,member_set(b,ORG,key(ADMIN),{key=key(21),role=.Reader,name="eli",device="pc"}),Error.Busy)
    m.before_put=nil
}

// A lock holds until its holder releases it, its time passes or an admin
// takes it over; a publish releases the paths it names that its member holds.
@(test)
a_lock_holds_until_released_expired_or_stolen :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b,ok:=studio(t,&m)
    if !ok {return}
    writer,admin:=key(WRITER),key(ADMIN)
    held,e:=lock_take(b,ORG,repo(GAME),writer,"levels/a.scene",NOW,60)
    testing.expect(t,e==.None && held==writer)
    held,e=lock_take(b,ORG,repo(GAME),admin,"levels/a.scene",NOW+SECOND,60)
    testing.expect(t,e==.Locked && held==writer)
    held,e=lock_take(b,ORG,repo(GAME),writer,"levels/a.scene",NOW+30*SECOND,60)
    testing.expect(t,e==.None && held==writer,"its holder renews it")
    held,e=lock_take(b,ORG,repo(GAME),admin,"levels/a.scene",NOW+80*SECOND,60)
    testing.expect(t,e==.Locked,"renewed, it holds past its first time")
    held,e=lock_take(b,ORG,repo(GAME),admin,"levels/a.scene",NOW+90*SECOND,60)
    testing.expect(t,e==.None && held==admin,"past its time it is free")
    held,e=lock_take(b,ORG,repo(GAME),writer,"levels/b.scene",NOW+90*SECOND,60)
    testing.expect_value(t,e,Error.None)
    locks,le:=locks_read(b,ORG,repo(GAME),key(READER),NOW+91*SECOND)
    testing.expect(t,le==.None && len(locks.locks)==2 && locks.locks[0].path=="levels/a.scene" && locks.locks[0].holder==admin)

    released,re:=lock_release(b,ORG,repo(GAME),writer,{"levels/a.scene","levels/b.scene","levels/none"},NOW+91*SECOND)
    testing.expect(t,re==.None && released==1,"a member releases its own alone")
    released,re=lock_release(b,ORG,repo(GAME),writer,{"levels/a.scene"},NOW+91*SECOND,true)
    testing.expect_value(t,re,Error.Unauthorized)
    released,re=lock_release(b,ORG,repo(GAME),key(READER),{"levels/a.scene"},NOW+91*SECOND)
    testing.expect_value(t,re,Error.Unauthorized)
    held,e=lock_take(b,ORG,repo(GAME),writer,"levels/b.scene",NOW+92*SECOND,60)
    held,e=lock_take(b,ORG,repo(GAME),admin,"levels/b.scene",NOW+92*SECOND,60,true)
    testing.expect(t,e==.None && held==admin,"an admin takes it over")
    released,re=lock_release(b,ORG,repo(GAME),admin,{"levels/a.scene","levels/b.scene"},NOW+93*SECOND,true)
    testing.expect(t,re==.None && released==2)
    locks,le=locks_read(b,ORG,repo(GAME),writer,NOW+93*SECOND)
    testing.expect(t,le==.None && len(locks.locks)==0)

    for path in ([]string{"","/a","a/","a//b","a/../b","./a","a\\b","a\x01b"}) {
        _,e=lock_take(b,ORG,repo(GAME),writer,path,NOW,60)
        testing.expectf(t,e==.Invalid_Argument,"%q: %v",path,e)
    }
    _,e=lock_take(b,ORG,repo(GAME),writer,"a",NOW,0)
    testing.expect_value(t,e,Error.Invalid_Argument)
    _,e=lock_take(b,ORG,repo(GAME),writer,"a",NOW,LOCK_SECONDS_MAX+1)
    testing.expect_value(t,e,Error.Invalid_Argument)
    _,e=lock_take(b,ORG,repo(8),writer,"a",NOW,60)
    testing.expect_value(t,e,Error.Missing)
}

// Bytes that are not a document of its kind and version are Corrupt, cut or
// changed anywhere; none reads past its end or becomes an org with no admin,
// with the server as a member, or out of order.
@(test)
hostile_documents_are_refused :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b,ok:=studio(t,&m)
    if !ok {return}
    testing.expect_value(t,invite_make(b,ORG,key(ADMIN),secret(1),.Reader,"dee",NOW,3600),Error.None)
    testing.expect_value(t,token_make(b,ORG,key(ADMIN),secret(2),{.Read},"ci",NOW,3600),Error.None)
    _,e:=bookmark_move(b,ORG,repo(GAME),key(WRITER),"main",{},rev(1))
    testing.expect_value(t,e,Error.None)
    testing.expect_value(t,head_set(b,ORG,repo(GAME),key(WRITER),rev(2),NOW),Error.None)
    _,e=lock_take(b,ORG,repo(GAME),key(WRITER),"a/b.scene",NOW,60)
    testing.expect_value(t,e,Error.None)
    testing.expect_value(t,len(m.docs),3)

    decode :: proc(name:string,doc:[]u8) -> Error {
        hostile:Memory
        hostile.docs[name]=doc
        hostile.versions[name]=1
        defer {
            delete(hostile.docs)
            delete(hostile.versions)
        }
        b:=memory_backing(&hostile)
        switch {
        case strings.has_prefix(name,"org/"):
            _,e:=org_read(b,ORG)
            return e
        case strings.has_prefix(name,"refs/"):
            _,_,e:=refs_load(b,ORG,repo(GAME),context.temp_allocator)
            return e
        }
        _,_,e:=locks_load(b,ORG,repo(GAME),context.temp_allocator)
        return e
    }
    for name,doc in m.docs {
        testing.expect_value(t,decode(name,doc),Error.None)
        for cut in 0..<len(doc) {
            testing.expectf(t,decode(name,doc[:cut])==.Corrupt,"%s cut at %d reads",name,cut)
        }
        longer:=slice.concatenate([][]u8{doc,{0}},context.temp_allocator)
        testing.expect_value(t,decode(name,longer),Error.Corrupt)
        // The head: another magic, kind, reserved byte or version.
        for at in 0..<size_of(Doc_Head) {
            changed:=slice.clone(doc,context.temp_allocator)
            changed[at]~=1
            testing.expectf(t,decode(name,changed)==.Corrupt,"%s with byte %d of its head changed reads",name,at)
        }
        // Anywhere: it is refused or reads as some valid document, never past its end.
        for _ in 0..<2000 {
            changed:=slice.clone(doc,context.temp_allocator)
            changed[int(rand.uint32())%len(changed)]=u8(rand.uint32())
            e:=decode(name,changed)
            testing.expectf(t,e==.None || e==.Corrupt,"%s changed: %v",name,e)
        }
        free_all(context.temp_allocator)
    }

    // An org document, written field by field: what its rules refuse.
    Fault :: enum {None,No_Admin,No_Role,Unsorted,Twice,Other_Org}
    for fault in Fault {
        w:=doc_writer(.Org,context.temp_allocator)
        kai.write_value(&w,fault==.Other_Org?kai.Org_Id{0=8}:ORG)
        kai.write_value(&w,u16le(2))
        kai.write_value(&w,u16le(0))
        kai.write_value(&w,u16le(0))
        kai.write_value(&w,u16le(0))
        kai.write_sized(&w,"studio")
        first,second:=key(1),key(2)
        if fault==.Unsorted {first,second=second,first}
        if fault==.Twice {second=first}
        kai.write_value(&w,first)
        kai.write_value(&w,fault==.No_Admin?kai.Role.Writer:kai.Role.Admin)
        kai.write_sized(&w,"ana")
        kai.write_sized(&w,"pc")
        kai.write_value(&w,second)
        kai.write_value(&w,fault==.No_Role?kai.Role(9):kai.Role.Reader)
        kai.write_sized(&w,"bo")
        kai.write_sized(&w,"mac")
        name:[DOC_NAME]u8
        e:=decode(org_doc(ORG,name[:]),w.data[:])
        testing.expectf(t,e==(fault==.None?.None:.Corrupt),"%v: %v",fault,e)
    }
}
