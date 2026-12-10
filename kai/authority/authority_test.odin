package authority

import "base:runtime"
import "core:bytes"
import "core:math/rand"
import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:kai"
import "mirai:store"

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
            if len(doc)==0 {
                key,_:=delete_key(&m.docs,name)
                delete_key(&m.versions,name)
                delete(key)
                return {},.None
            }
            m.docs[name]=slice.clone(doc)
            m.versions[name]=m.writes
        } else {
            key:=strings.clone(name)
            m.docs[key]=slice.clone(doc)
            m.versions[key]=m.writes
        }
        return memory_version(m.writes),.None
    }
    list :: proc(data:rawptr,prefix:string,allocator:runtime.Allocator) -> (names:[]string,error:Error) {
        m:=(^Memory)(data)
        found:=make([dynamic]string,allocator)
        for name in m.docs {
            if strings.has_prefix(name,prefix) {append(&found,strings.clone(name,allocator))}
        }
        return found[:],.None
    }
    return {data=m,get=get,put=put,list=list}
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
    Act :: enum {Member_Add,Member_Remove,Leave,Repo_Add,Repo_Rename,Repo_Remove,Invite,Token,Bookmark,Head,Lock,Take_Over,Refs_Read}
    try :: proc(b:Backing,actor:u8,act:Act) -> Error {
        who:=key(actor)
        switch act {
        case .Member_Add: return member_set(b,ORG,who,{key=key(20),role=.Reader,name="dee",device="pc"})
        case .Member_Remove: return member_remove(b,ORG,who,key(READER),NOW)
        case .Leave: return member_remove(b,ORG,who,who,NOW)
        case .Repo_Add: return repo_set(b,ORG,who,{id=repo(2),name="tools"})
        case .Repo_Rename: return repo_set(b,ORG,who,{id=repo(GAME),name="game2"})
        case .Repo_Remove: return repo_remove(b,ORG,who,repo(GAME))
        case .Invite: return invite_make(b,ORG,who,secret(1),.Writer,"",NOW,3600)
        case .Token: return token_make(b,ORG,who,secret(2),{.Cache_Read},"ci",NOW,3600)
        case .Bookmark:
            _,e:=bookmark_move(b,ORG,repo(GAME),who,"main",{},rev(1),NOW)
            return e
        case .Head: return head_set(b,ORG,repo(GAME),who,rev(1),NOW)
        case .Lock:
            _,e:=lock_set(b,ORG,repo(GAME),who,"a.scene",NOW)
            return e
        case .Take_Over:
            _,e:=lock_set(b,ORG,repo(GAME),who,"a.scene",NOW,true)
            return e
        case .Refs_Read:
            _,e:=refs_read(b,ORG,repo(GAME),who)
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
        {WRITER,.Lock,.None},{READER,.Lock,.Unauthorized},{ADMIN,.Take_Over,.None},{WRITER,.Take_Over,.Unauthorized},
        {READER,.Refs_Read,.None},{STRANGER,.Refs_Read,.Unauthorized},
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
    testing.expect_value(t,member_remove(b,ORG,admin,admin,NOW),Error.Last_Admin)
    testing.expect_value(t,member_set(b,ORG,admin,{key=key(WRITER),role=.Admin,name="bo",device="mac"}),Error.None)
    testing.expect_value(t,member_set(b,ORG,key(WRITER),{key=admin,role=.Reader,name="ana",device="pc"}),Error.None)
    admin=key(WRITER)
    testing.expect_value(t,member_set(b,ORG,admin,{key=key(30),role=kai.Role(9),name="srv",device="vm"}),Error.Invalid_Argument)
    testing.expect_value(t,member_set(b,ORG,admin,{key=key(30),role=.Reader,name="",device="vm"}),Error.Invalid_Argument)
    testing.expect_value(t,member_set(b,ORG,admin,{role=.Reader,name="zed",device="vm"}),Error.Invalid_Argument)
    testing.expect_value(t,member_remove(b,ORG,admin,key(40),NOW),Error.Missing)
    testing.expect_value(t,repo_set(b,ORG,admin,{id=repo(2),name="GAME"}),Error.Exists)
    testing.expect_value(t,repo_set(b,ORG,admin,{id=repo(2),name="con"}),Error.Invalid_Argument)
    testing.expect_value(t,repo_set(b,ORG,admin,{name="tools"}),Error.Invalid_Argument)
    testing.expect_value(t,repo_set(b,ORG,admin,{id=repo(GAME),name="Game",access=.Public}),Error.None)
    testing.expect_value(t,repo_remove(b,ORG,admin,repo(8)),Error.Missing)
    testing.expect_value(t,member_set(b,kai.Org_Id{0=8},admin,{key=key(30),role=.Reader,name="zed",device="vm"}),Error.Missing)
    o,e:=org_read(b,ORG)
    testing.expect_value(t,e,Error.None)
    testing.expect_value(t,len(o.members),3)
    testing.expect_value(t,len(o.repos),1)
    testing.expect(t,o.repos[0].access==.Public && o.repos[0].name=="Game")
}

// The role of a device in a repository is what the org and the repository
// say together, and nothing gives one by default: a member of role None, and
// a device that is no member, read only what says so.
@(test)
a_role_in_a_repository_is_what_the_org_and_the_repository_say :: proc(t:^testing.T) {
    NOBODY :: 4
    m:Memory
    defer memory_destroy(&m)
    b,ok:=studio(t,&m)
    if !ok {return}
    admin:=key(ADMIN)
    testing.expect_value(t,member_set(b,ORG,admin,{key=key(NOBODY),role=.None,name="dee",device="pc"}),Error.None)
    Case :: struct {access:Repo_Access,min_role:kai.Role,listed:u8,listed_role:kai.Role,who:u8,expect:kai.Role}
    cases:=[]Case{
        // By the role in the org.
        {.Org,.None,0,{},ADMIN,.Admin},{.Org,.None,0,{},WRITER,.Writer},{.Org,.None,0,{},READER,.Reader},
        {.Org,.None,0,{},NOBODY,.None},{.Org,.None,0,{},STRANGER,.None},
        // Anyone reads a public one, and no more than reads it.
        {.Public,.None,0,{},NOBODY,.Reader},{.Public,.None,0,{},STRANGER,.Reader},{.Public,.None,0,{},WRITER,.Writer},
        // Below its least role in the org, a member has none here.
        {.Org,.Writer,0,{},READER,.None},{.Org,.Writer,0,{},WRITER,.Writer},{.Org,.Admin,0,{},WRITER,.None},{.Org,.Admin,0,{},ADMIN,.Admin},
        {.Public,.Writer,0,{},READER,.Reader},
        // Listed: only whom it lists, the admins, and those of its least role.
        {.Listed,.None,0,{},WRITER,.None},{.Listed,.None,0,{},READER,.None},{.Listed,.None,0,{},ADMIN,.Admin},{.Listed,.None,0,{},STRANGER,.None},
        {.Listed,.Writer,0,{},WRITER,.Writer},{.Listed,.Writer,0,{},READER,.None},
        // The role a repository lists for a member stands over its role in the org.
        {.Listed,.None,NOBODY,.Writer,NOBODY,.Writer},{.Org,.None,NOBODY,.Reader,NOBODY,.Reader},{.Org,.None,WRITER,.Reader,WRITER,.Reader},
        {.Org,.None,READER,.None,READER,.None},{.Public,.None,READER,.None,READER,.Reader},{.Org,.None,NOBODY,.Admin,NOBODY,.Admin},
        {.Org,.None,NOBODY,.Writer,READER,.Reader},
    }
    for c in cases {
        x:=Repo{id=repo(GAME),access=c.access,min_role=c.min_role,name="game",roles=make([dynamic]Repo_Role,context.temp_allocator)}
        if c.listed!=0 {append(&x.roles,Repo_Role{key(c.listed),c.listed_role})}
        if !testing.expect_value(t,repo_set(b,ORG,admin,x),Error.None) {return}
        o,_:=org_read(b,ORG)
        role:=org_repo_role(&o,repo(GAME),key(c.who))
        testing.expectf(t,role==c.expect,"%v: %v",c,role)
        // What the server's calls allow follows it: a reader reads, a writer moves refs and holds files.
        _,read:=refs_read(b,ORG,repo(GAME),key(c.who))
        testing.expectf(t,(read==.None)==(c.expect>=.Reader),"%v reads: %v",c,read)
        wrote:=head_set(b,ORG,repo(GAME),key(c.who),rev(1),NOW)
        testing.expectf(t,(wrote==.None)==(c.expect>=.Writer),"%v writes: %v",c,wrote)
    }
    o,_:=org_read(b,ORG)
    testing.expect_value(t,org_repo_role(&o,repo(8),admin),kai.Role.None)
    testing.expect_value(t,org_repo_role(&o,repo(GAME),{}),kai.Role.None)

    // What a repository may not say, and what leaves with a member.
    listed :: proc(access:Repo_Access,roles:..Repo_Role) -> Repo {
        x:=Repo{id=repo(GAME),access=access,name="game",roles=make([dynamic]Repo_Role,context.temp_allocator)}
        append(&x.roles,..roles)
        return x
    }
    own:=listed(.Org)
    own.owner_repo=own.id
    least:=listed(.Org)
    least.min_role=kai.Role(9)
    for x in ([]Repo{listed(Repo_Access(9)),own,least,listed(.Listed,Repo_Role{key(STRANGER),.Reader}),listed(.Listed,Repo_Role{key(READER),kai.Role(9)}),
        listed(.Listed,Repo_Role{key(READER),.Reader},Repo_Role{key(WRITER),.Reader}),listed(.Listed,Repo_Role{key(READER),.Reader},Repo_Role{key(READER),.Writer}),listed(.Listed,Repo_Role{{},.Reader})}) {
        testing.expectf(t,repo_set(b,ORG,admin,x)==.Invalid_Argument,"%v is kept",x)
    }
    testing.expect_value(t,repo_set(b,ORG,admin,listed(.Listed,Repo_Role{key(WRITER),.Reader},Repo_Role{key(NOBODY),.Writer})),Error.None)
    testing.expect_value(t,member_remove(b,ORG,admin,key(NOBODY),NOW),Error.None)
    o,_=org_read(b,ORG)
    testing.expect(t,len(o.repos[0].roles)==1 && o.repos[0].roles[0].key==key(WRITER),"a role outlives its member")
    testing.expect_value(t,member_set(b,ORG,admin,{key=key(NOBODY),role=.None,name="dee",device="pc"}),Error.None)
    o,_=org_read(b,ORG)
    testing.expect_value(t,org_repo_role(&o,repo(GAME),key(NOBODY)),kai.Role.None)

    // A repository taken out leaves no document: one of its id listed again begins empty.
    testing.expect_value(t,repo_set(b,ORG,admin,listed(.Org)),Error.None)
    testing.expect_value(t,head_set(b,ORG,repo(GAME),key(WRITER),rev(1),NOW),Error.None)
    testing.expect_value(t,repo_forget(b,ORG,repo(GAME)),Error.Exists)
    testing.expect_value(t,repo_remove(b,ORG,admin,repo(GAME)),Error.None)
    // The backing says which orgs there are and which repositories have documents.
    orgs,oe:=orgs_list(b)
    testing.expect(t,oe==.None && len(orgs)==1 && orgs[0]==ORG)
    kept,ke:=repos_kept(b,ORG)
    testing.expect(t,ke==.None && len(kept)==1 && kept[0]==repo(GAME),"a repository taken out keeps its documents until forgotten")
    testing.expect_value(t,repo_forget(b,ORG,repo(GAME)),Error.None)
    testing.expect_value(t,repo_forget(b,ORG,repo(GAME)),Error.None)
    testing.expect_value(t,len(m.docs),1)
    kept,ke=repos_kept(b,ORG)
    testing.expect(t,ke==.None && len(kept)==0)
    testing.expect_value(t,repo_set(b,ORG,admin,listed(.Org)),Error.None)
    refs,re:=refs_read(b,ORG,repo(GAME),admin)
    testing.expect(t,re==.None && len(refs.heads)==0)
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
    testing.expect_value(t,member_remove(b,ORG,admin,second,NOW),Error.None)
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
        held,e:=bookmark_move(b,ORG,repo(GAME),key(WRITER),c.name,rev(c.expect),rev(c.next),NOW+SECOND)
        testing.expectf(t,e==c.error && held==rev(c.held),"%v: %v at %v",c,e,held[0])
    }
    _,e:=bookmark_move(b,ORG,repo(8),key(WRITER),"main",{},rev(1),NOW)
    testing.expect_value(t,e,Error.Missing)
    // Who moved it where it is, and when: a move that changes nothing is nobody's.
    _,e=bookmark_move(b,ORG,repo(GAME),key(ADMIN),"main",rev(2),rev(2),NOW+9*SECOND)
    testing.expect_value(t,e,Error.None)

    testing.expect_value(t,head_set(b,ORG,repo(GAME),key(WRITER),rev(7),NOW),Error.None)
    testing.expect_value(t,head_set(b,ORG,repo(GAME),key(ADMIN),rev(8),NOW),Error.None)
    testing.expect_value(t,head_set(b,ORG,repo(GAME),key(WRITER),rev(9),NOW+SECOND),Error.None)
    refs,re:=refs_read(b,ORG,repo(GAME),key(READER))
    testing.expect_value(t,re,Error.None)
    testing.expect_value(t,len(refs.bookmarks),1)
    testing.expect(t,refs.bookmarks[0]==Bookmark{"main",rev(2),key(WRITER),NOW+SECOND})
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
    testing.expect_value(t,repo_set(b,ORG,key(ADMIN),{id=repo(GAME),name="game",access=.Public}),Error.None)
    refs,re=refs_read(b,ORG,repo(GAME),{})
    testing.expect(t,re==.None && len(refs.bookmarks)==1)
}

// Which heads a sweep ends, one row each: the head of a member never by its
// age, one a bookmark reaches already only while it still names that change,
// and one of a device that left the org once it left before the time given.
@(test)
heads_end_by_what_reaches_them_and_who_left :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b,ok:=studio(t,&m)
    if !ok {return}
    DAY :: 24*3600*SECOND
    LEFT_LATELY,LEFT_LONG_AGO,NEVER_LISTED :: 5,6,7
    Row :: struct {
        what:string,
        key:u8,
        target:u8,
        moved:i64,
        stays:bool,
    }
    rows:=[]Row{
        {"a member's, however old",ADMIN,1,NOW-3650*DAY,true},
        {"a member's that main reaches",WRITER,2,NOW,false},
        {"a member's that moved off what main reached",READER,4,NOW,true},
        {"of who left since the time given",LEFT_LATELY,5,NOW-400*DAY,true},
        {"of who left before it",LEFT_LONG_AGO,6,NOW,false},
        {"of a device the org never listed",NEVER_LISTED,7,NOW,false},
    }
    left_after:=NOW-30*DAY
    o,version,oe:=org_load(b,ORG,context.temp_allocator)
    testing.expect_value(t,oe,Error.None)
    append(&o.departed,Departed{key(LEFT_LATELY),left_after},Departed{key(LEFT_LONG_AGO),left_after-1})
    testing.expect_value(t,org_save(b,&o,version,context.temp_allocator),Error.None)
    refs,held,re:=refs_load(b,ORG,repo(GAME),context.temp_allocator)
    testing.expect_value(t,re,Error.None)
    for r in rows {append(&refs.heads,Head{key(r.key),rev(r.target),r.moved})}
    testing.expect_value(t,refs_save(b,ORG,repo(GAME),&refs,held,context.temp_allocator),Error.None)

    // What the sweep found main to reach: the reader's head moved since.
    published:=[]Head{{key(WRITER),rev(2),NOW},{key(READER),rev(3),NOW}}
    retired,e:=heads_retire(b,ORG,repo(GAME),published,left_after)
    testing.expect_value(t,e,Error.None)
    after,_,_:=refs_load(b,ORG,repo(GAME),context.temp_allocator)
    stay:=0
    for r in rows {
        _,found:=place(after.heads[:],key(r.key))
        testing.expectf(t,found==r.stays,"the head %s: stays %v",r.what,found)
        stay+=int(r.stays)
    }
    testing.expect_value(t,retired,len(rows)-stay)
    retired,e=heads_retire(b,ORG,repo(GAME),published,left_after)
    testing.expect(t,e==.None && retired==0,"what stayed stays")
}

// An upload holds its time while its device renews it, up to its days: one
// renewed goes on from when it began, one quiet too long or begun too long
// ago ends, and the last to end takes the document with it.
@(test)
an_upload_lives_while_renewed_and_no_longer_than_its_days :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b,ok:=studio(t,&m)
    if !ok {return}
    DAY :: 24*3600*SECOND
    since :: proc(t:^testing.T,b:Backing,now:i64,loc:=#caller_location) -> i64 {
        s,e:=uploads_since(b,ORG,repo(GAME),now)
        testing.expect_value(t,e,Error.None,loc)
        return s
    }
    testing.expect_value(t,since(t,b,NOW),0)
    testing.expect_value(t,upload_end(b,ORG,repo(GAME),key(WRITER)),Error.None)
    docs:=len(m.docs)
    testing.expect_value(t,upload_renew(b,ORG,repo(GAME),key(WRITER),NOW),Error.None)
    testing.expect_value(t,upload_renew(b,ORG,repo(GAME),key(ADMIN),NOW+DAY),Error.None)
    testing.expect_value(t,upload_renew(b,ORG,repo(GAME),{},NOW),Error.Invalid_Argument)
    testing.expect_value(t,len(m.docs),docs+1)
    // The oldest that goes on, whenever it was renewed, and never earlier for a renewal out of order.
    testing.expect_value(t,upload_renew(b,ORG,repo(GAME),key(WRITER),NOW+6*DAY),Error.None)
    testing.expect_value(t,upload_renew(b,ORG,repo(GAME),key(WRITER),NOW+5*DAY),Error.None)
    testing.expect_value(t,since(t,b,NOW+(6+UPLOAD_QUIET_DAYS)*DAY-1),NOW)
    // The admin's is quiet too long by then; the writer's goes on to its last day.
    testing.expect_value(t,upload_renew(b,ORG,repo(GAME),key(WRITER),NOW+12*DAY),Error.None)
    testing.expect_value(t,since(t,b,NOW+UPLOAD_DAYS*DAY-1),NOW)
    testing.expect_value(t,len(m.docs),docs+1)
    testing.expect_value(t,since(t,b,NOW+UPLOAD_DAYS*DAY),0)
    testing.expect_value(t,len(m.docs),docs)
    // One past its time begins again; one a ref names ends.
    testing.expect_value(t,upload_renew(b,ORG,repo(GAME),key(WRITER),NOW),Error.None)
    testing.expect_value(t,upload_renew(b,ORG,repo(GAME),key(WRITER),NOW+20*DAY),Error.None)
    testing.expect_value(t,since(t,b,NOW+21*DAY),NOW+20*DAY)
    testing.expect_value(t,upload_end(b,ORG,repo(GAME),key(WRITER)),Error.None)
    testing.expect_value(t,since(t,b,NOW+21*DAY),0)
    testing.expect_value(t,len(m.docs),docs)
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

    _,e=bookmark_move(b,ORG,repo(GAME),key(WRITER),"main",{},rev(1),NOW)
    testing.expect_value(t,e,Error.None)
    m.before_put=proc(m:^Memory) {
        _,e:=bookmark_move(memory_backing(m),ORG,repo(GAME),key(ADMIN),"main",rev(1),rev(3),NOW)
        testing.expect_value(m.t,e,Error.None)
    }
    held:kai.Revision
    held,e=bookmark_move(b,ORG,repo(GAME),key(WRITER),"main",rev(1),rev(2),NOW)
    testing.expect(t,e==.Moved && held==rev(3))

    m.before_put=proc(m:^Memory) {
        _,e:=lock_set(memory_backing(m),ORG,repo(GAME),key(ADMIN),"a.scene",NOW)
        testing.expect_value(m.t,e,Error.None)
    }
    holder:kai.Key
    holder,e=lock_set(b,ORG,repo(GAME),key(WRITER),"a.scene",NOW)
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

// A lock holds until its holder drops it or an admin takes it over, with no
// time of its own; a publish drops the paths it names that its member holds.
@(test)
a_lock_holds_until_dropped_or_taken_over :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b,ok:=studio(t,&m)
    if !ok {return}
    writer,admin:=key(WRITER),key(ADMIN)
    held,e:=lock_set(b,ORG,repo(GAME),writer,"levels/a.scene",NOW)
    testing.expect(t,e==.None && held==writer)
    held,e=lock_set(b,ORG,repo(GAME),admin,"levels/a.scene",NOW+SECOND)
    testing.expect(t,e==.Locked && held==writer)
    writes:=m.writes
    held,e=lock_set(b,ORG,repo(GAME),writer,"levels/a.scene",NOW+400*24*3600*SECOND)
    testing.expect(t,e==.None && held==writer && m.writes==writes,"its holder has it still, and nothing is written")
    held,e=lock_set(b,ORG,repo(GAME),admin,"levels/a.scene",NOW+800*24*3600*SECOND)
    testing.expect(t,e==.Locked && held==writer,"no time frees it")
    held,e=lock_set(b,ORG,repo(GAME),writer,"levels/b.scene",NOW+2*SECOND)
    testing.expect_value(t,e,Error.None)
    refs,re:=refs_read(b,ORG,repo(GAME),key(READER))
    testing.expect(t,re==.None && len(refs.holds)==2 && refs.holds[0].path=="levels/a.scene" && refs.holds[0].kind==.Lock && refs.holds[0].at==NOW)
    testing.expect(t,len(refs.holds[0].holders)==1 && refs.holds[0].holders[0]==writer && refs.holds[0].by==writer && refs.holds[1].at==NOW+2*SECOND)

    dropped,de:=lock_drop(b,ORG,repo(GAME),admin,{"levels/a.scene","levels/b.scene","levels/none"})
    testing.expect(t,de==.None && dropped==0,"a member drops its own alone")
    dropped,de=lock_drop(b,ORG,repo(GAME),writer,{"levels/a.scene"},true)
    testing.expect_value(t,de,Error.Unauthorized)
    dropped,de=lock_drop(b,ORG,repo(GAME),key(READER),{"levels/a.scene"})
    testing.expect_value(t,de,Error.Unauthorized)
    dropped,de=lock_drop(b,ORG,repo(GAME),writer,{"levels/a.scene","levels/none"})
    testing.expect(t,de==.None && dropped==1)
    held,e=lock_set(b,ORG,repo(GAME),admin,"levels/b.scene",NOW+3*SECOND,true)
    testing.expect(t,e==.None && held==admin,"an admin takes it over")
    held,e=lock_set(b,ORG,repo(GAME),writer,"levels/a.scene",NOW+3*SECOND)
    dropped,de=lock_drop(b,ORG,repo(GAME),admin,{"levels/a.scene","levels/b.scene"},true)
    testing.expect(t,de==.None && dropped==2)
    refs,re=refs_read(b,ORG,repo(GAME),writer)
    testing.expect(t,re==.None && len(refs.holds)==0)

    for path in ([]string{"","/a","a/","a//b","a/../b","./a","a\\b","a\x01b"}) {
        _,e=lock_set(b,ORG,repo(GAME),writer,path,NOW)
        testing.expectf(t,e==.Invalid_Argument,"%q: %v",path,e)
    }
    _,e=lock_set(b,ORG,repo(8),writer,"a",NOW)
    testing.expect_value(t,e,Error.Missing)
}

// One way a document that reads stops reading.
@(private="file")
Fault :: struct($T:typeid) {
    name:string,
    break_it:proc(x:^T),
}

// A document of each kind that says all its kind may.
@(private="file")
sample_org :: proc() -> (o:Org) {
    a:=context.temp_allocator
    o,_=org_make(ORG,"studio",{key=key(1),name="ana",device="pc"},a)
    o.cache_policy=.Tokens_Only
    append(&o.members,Member{key(2),.None,"bo","mac"},Member{key(3),.Reader,"cy","pc"})
    append(&o.departed,Departed{key(7),NOW},Departed{key(8),NOW})
    roles:=make([dynamic]Repo_Role,a)
    append(&roles,Repo_Role{key(2),.Writer},Repo_Role{key(3),.None})
    append(&o.repos,Repo{id=repo(1),access=.Listed,min_role=.Writer,name="game",roles=roles},Repo{id=repo(2),access=.Public,owner_repo=repo(1),name="tools"})
    append(&o.invites,Invite{secret_hash(secret(1)),.None,key(1),NOW,"dee"})
    append(&o.tokens,Token{secret_hash(secret(2)),{.Read,.Replica},key(1),NOW,"ci"})
    return
}

@(private="file")
sample_refs :: proc() -> (r:Refs) {
    a:=context.temp_allocator
    r=refs_make(a)
    append(&r.bookmarks,Bookmark{"dev",rev(1),key(1),NOW},Bookmark{"main",rev(2),key(2),NOW})
    append(&r.heads,Head{key(1),rev(3),NOW},Head{key(2),rev(4),NOW})
    append(&r.holds,Hold{"a.scene",.Lock,.None,key(1),NOW,slice.clone([]kai.Key{key(1)},a)},Hold{"b",.Rule,.Writer,key(1),NOW,slice.clone([]kai.Key{key(2),key(3)},a)},Hold{"c",.Rule,.Admin,key(1),NOW,nil})
    append(&r.moves,Move{"main",{},rev(1),key(1),NOW,.Create},Move{"main",rev(1),rev(2),key(2),NOW,.Publish},Move{"dev",rev(1),{},key(2),NOW,.Obliterate})
    append(&r.obliterated,Obliterated{store.Hash{0=1},key(1),NOW},Obliterated{store.Hash{0=2},key(1),NOW})
    return
}

@(private="file")
sample_uploads :: proc() -> (u:Uploads) {
    u.uploads=make([dynamic]Upload,context.temp_allocator)
    append(&u.uploads,Upload{key(1),NOW,NOW},Upload{key(2),NOW,NOW+SECOND})
    return
}

// An org's document read as a server reads it, with its rules: its id, an admin.
@(private="file")
org_reads :: proc(doc:[]u8) -> Error {
    hostile:Memory
    defer {
        delete(hostile.docs)
        delete(hostile.versions)
    }
    name:[DOC_NAME]u8
    hostile.docs[org_doc(ORG,name[:])]=doc
    hostile.versions[org_doc(ORG,name[:])]=1
    _,e:=org_read(memory_backing(&hostile),ORG)
    return e
}

@(private="file")
refs_reads :: proc(doc:[]u8) -> Error {
    _,e:=refs_of_bytes(doc)
    return e
}

@(private="file")
uploads_reads :: proc(doc:[]u8) -> Error {
    _,e:=uploads_of_bytes(doc)
    return e
}

// The sample of a kind reads, as it is and written again from what it read;
// cut, lengthened, with its head changed, with one of its counts past its
// bound or with one fault of its rules, it is Corrupt; changed anywhere it is
// refused or reads as some valid document, never past its end.
@(private="file")
hostile :: proc(t:^testing.T,what:string,sample:proc() -> $T,encode:proc(x:^T,allocator:runtime.Allocator) -> kai.Writer,reads:proc(doc:[]u8) -> Error,counts_at,counts:int,faults:[]Fault(T)) {
    x:=sample()
    w:=encode(&x,context.temp_allocator)
    doc:=w.data[:]
    if !testing.expectf(t,reads(doc)==.None,"the %s does not read",what) {return}
    for cut in 0..<len(doc) {
        testing.expectf(t,reads(doc[:cut])==.Corrupt,"the %s cut at %d reads",what,cut)
    }
    testing.expectf(t,reads(slice.concatenate([][]u8{doc,{0}},context.temp_allocator))==.Corrupt,"the %s with a byte after it reads",what)
    // The head: another magic, kind, reserved byte or version.
    for at in 0..<size_of(Doc_Head) {
        changed:=slice.clone(doc,context.temp_allocator)
        changed[at]~=1
        testing.expectf(t,reads(changed)==.Corrupt,"the %s with byte %d of its head changed reads",what,at)
    }
    for k in 0..<counts {
        changed:=slice.clone(doc,context.temp_allocator)
        changed[counts_at+2*k],changed[counts_at+2*k+1]=0xff,0xff
        testing.expectf(t,reads(changed)==.Corrupt,"the %s with its count %d past its bound reads",what,k)
    }
    for _ in 0..<2000 {
        changed:=slice.clone(doc,context.temp_allocator)
        changed[int(rand.uint32())%len(changed)]=u8(rand.uint32())
        e:=reads(changed)
        testing.expectf(t,e==.None || e==.Corrupt,"the %s changed: %v",what,e)
    }
    for f in faults {
        broken:=sample()
        f.break_it(&broken)
        bw:=encode(&broken,context.temp_allocator)
        testing.expectf(t,reads(bw.data[:])==.Corrupt,"the %s with %s reads",what,f.name)
    }
    free_all(context.temp_allocator)
}

// Bytes that are not a document of its kind and version are Corrupt, cut or
// changed anywhere; none reads past its end or becomes an org with no admin,
// with the server as a member, a role for who is no member, a lock of two, or
// a list out of order.
@(test)
hostile_documents_are_refused :: proc(t:^testing.T) {
    hostile(t,"org",sample_org,org_encode,org_reads,size_of(Doc_Head)+size_of(kai.Org_Id)+1,5,[]Fault(Org){
        {"another org's id",proc(o:^Org) {o.id=kai.Org_Id{0=8}}},
        {"no admin",proc(o:^Org) {o.members[0].role=.Writer}},
        {"a cache policy it does not know",proc(o:^Org) {o.cache_policy=Cache_Policy(9)}},
        {"a member of no key",proc(o:^Org) {o.members[0].key={}}},
        {"a member's role it does not know",proc(o:^Org) {o.members[1].role=kai.Role(9)}},
        {"a member with no name",proc(o:^Org) {o.members[1].name=""}},
        {"its members out of order",proc(o:^Org) {slice.swap(o.members[:],1,2)}},
        {"a member twice",proc(o:^Org) {o.members[2].key=o.members[1].key}},
        {"a member among who left",proc(o:^Org) {o.departed[0].key=key(3)}},
        {"who left out of order",proc(o:^Org) {slice.swap(o.departed[:],0,1)}},
        {"who left twice",proc(o:^Org) {o.departed[1].key=o.departed[0].key}},
        {"who left with no key",proc(o:^Org) {o.departed[0].key={}}},
        {"a repository of no id",proc(o:^Org) {o.repos[0].id={}}},
        {"its repositories out of order",proc(o:^Org) {slice.swap(o.repos[:],0,1)}},
        {"a repository twice",proc(o:^Org) {o.repos[1].id=o.repos[0].id}},
        {"a repository's name no folder has",proc(o:^Org) {o.repos[0].name="con"}},
        {"an access it does not know",proc(o:^Org) {o.repos[0].access=Repo_Access(3)}},
        {"a least role it does not know",proc(o:^Org) {o.repos[0].min_role=kai.Role(4)}},
        {"a repository that owns itself",proc(o:^Org) {o.repos[0].owner_repo=o.repos[0].id}},
        {"a role for who is no member",proc(o:^Org) {o.repos[0].roles[1].key=key(7)}},
        {"a role for no key",proc(o:^Org) {o.repos[0].roles[0].key={}}},
        {"a role it does not know",proc(o:^Org) {o.repos[0].roles[0].role=kai.Role(4)}},
        {"a repository's roles out of order",proc(o:^Org) {slice.swap(o.repos[0].roles[:],0,1)}},
        {"a member's role in a repository twice",proc(o:^Org) {o.repos[0].roles[1].key=o.repos[0].roles[0].key}},
        {"an invite's role it does not know",proc(o:^Org) {o.invites[0].role=kai.Role(4)}},
        {"a token of no scope",proc(o:^Org) {o.tokens[0].scopes={}}},
        {"a token's scope it does not know",proc(o:^Org) {o.tokens[0].scopes=transmute(Scopes)u8(0x80)}},
    })
    hostile(t,"refs",sample_refs,refs_encode,refs_reads,size_of(Doc_Head),5,[]Fault(Refs){
        {"a bookmark nobody moved",proc(r:^Refs) {r.bookmarks[0].by={}}},
        {"a bookmark nowhere",proc(r:^Refs) {r.bookmarks[0].target={}}},
        {"a bookmark's name with a line end",proc(r:^Refs) {r.bookmarks[0].name="a\nb"}},
        {"its bookmarks out of order",proc(r:^Refs) {slice.swap(r.bookmarks[:],0,1)}},
        {"a bookmark twice",proc(r:^Refs) {r.bookmarks[1].name=r.bookmarks[0].name}},
        {"a head of no key",proc(r:^Refs) {r.heads[0].key={}}},
        {"a head nowhere",proc(r:^Refs) {r.heads[0].target={}}},
        {"its heads out of order",proc(r:^Refs) {slice.swap(r.heads[:],0,1)}},
        {"a device's head twice",proc(r:^Refs) {r.heads[1].key=r.heads[0].key}},
        {"a lock of two holders",proc(r:^Refs) {r.holds[0].holders=r.holds[1].holders}},
        {"a lock of no holder",proc(r:^Refs) {r.holds[0].holders=nil}},
        {"a lock with a least role",proc(r:^Refs) {r.holds[0].min_role=.Writer}},
        {"a hold of a kind it does not know",proc(r:^Refs) {r.holds[1].kind=Hold_Kind(2)}},
        {"a hold's least role it does not know",proc(r:^Refs) {r.holds[1].min_role=kai.Role(4)}},
        {"a hold nobody set",proc(r:^Refs) {r.holds[1].by={}}},
        {"a hold of a path that names no file",proc(r:^Refs) {r.holds[1].path="b//c"}},
        {"a hold's holders out of order",proc(r:^Refs) {slice.swap(r.holds[1].holders,0,1)}},
        {"a holder twice",proc(r:^Refs) {r.holds[1].holders[1]=r.holds[1].holders[0]}},
        {"a holder of no key",proc(r:^Refs) {r.holds[1].holders[0]={}}},
        {"its holds out of order",proc(r:^Refs) {slice.swap(r.holds[:],1,2)}},
        {"a path held twice",proc(r:^Refs) {r.holds[2].path=r.holds[1].path}},
        {"a move from where it goes",proc(r:^Refs) {r.moves[1].to=r.moves[1].from}},
        {"a move nobody made",proc(r:^Refs) {r.moves[0].by={}}},
        {"a move of a reason it does not know",proc(r:^Refs) {r.moves[0].why=Move_Why(4)}},
        {"a move of no bookmark",proc(r:^Refs) {r.moves[0].name=""}},
        {"what was removed out of order",proc(r:^Refs) {slice.swap(r.obliterated[:],0,1)}},
        {"an object removed twice",proc(r:^Refs) {r.obliterated[1].object=r.obliterated[0].object}},
        {"no object removed",proc(r:^Refs) {r.obliterated[0].object={}}},
        {"an object nobody removed",proc(r:^Refs) {r.obliterated[0].by={}}},
    })
    hostile(t,"uploads",sample_uploads,uploads_encode,uploads_reads,size_of(Doc_Head),1,[]Fault(Uploads){
        {"an upload of no key",proc(u:^Uploads) {u.uploads[0].key={}}},
        {"its uploads out of order",proc(u:^Uploads) {slice.swap(u.uploads[:],0,1)}},
        {"a device's upload twice",proc(u:^Uploads) {u.uploads[1].key=u.uploads[0].key}},
        {"an upload renewed before it began",proc(u:^Uploads) {u.uploads[1].renewed=u.uploads[1].since-1}},
    })

    // What the samples say is what reads back.
    o:=sample_org()
    w:=org_encode(&o,context.temp_allocator)
    back,e:=org_of_bytes(w.data[:])
    testing.expect(t,e==.None && back.cache_policy==.Tokens_Only && len(back.departed)==2 && back.repos[0].access==.Listed && back.repos[0].min_role==.Writer && len(back.repos[0].roles)==2 && back.repos[1].owner_repo==repo(1))
    r:=sample_refs()
    rw:=refs_encode(&r,context.temp_allocator)
    refs,re:=refs_of_bytes(rw.data[:])
    testing.expect(t,re==.None && len(refs.holds)==3 && refs.holds[1].kind==.Rule && len(refs.holds[1].holders)==2 && len(refs.moves)==3 && refs.moves[1]==r.moves[1] && refs.obliterated[1]==r.obliterated[1])
    u:=sample_uploads()
    uw:=uploads_encode(&u,context.temp_allocator)
    ub,ue:=uploads_bytes(&u)
    uploads,de:=uploads_of_bytes(uw.data[:])
    testing.expect(t,ue==.None && de==.None && slice.equal(ub,uw.data[:]) && slice.equal(uploads.uploads[:],u.uploads[:]))
}
