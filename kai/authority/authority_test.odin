package authority

import "base:runtime"
import "core:bytes"
import "core:fmt"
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

// Takes the lock of path for who, checked against main where it is now.
@(private="file")
lock :: proc(b:Backing,org:kai.Org_Id,r:kai.Repo_Id,who:kai.Key,path:string,now:i64,force:=false) -> (holder:kai.Key,error:Error) {
    refs,_,e:=refs_load(b,org,r,context.temp_allocator)
    if e!=.None {return {},e}
    stands:Hold
    stands,error=hold_set(b,org,r,who,{path=path,kind=.Lock,holders={who}},now,force,refs_bookmark(&refs,kai.BOOKMARK_DEFAULT))
    if stands.by!={} {holder=hold_holder(&stands)}
    return
}

// An org with an admin, a writer and a reader, and one private repository.
@(private="file")
studio :: proc(t:^testing.T,m:^Memory) -> (b:Backing,ok:bool) {
    m.t=t
    b=memory_backing(m)
    ok=testing.expect_value(t,org_create(b,ORG,"studio",{key=key(ADMIN),name="ana",device="pc"},NOW),Error.None)
    ok&&=testing.expect_value(t,member_set(b,ORG,key(ADMIN),{key=key(WRITER),role=.Writer,name="bo",device="mac"},NOW),Error.None)
    ok&&=testing.expect_value(t,member_set(b,ORG,key(ADMIN),{key=key(READER),role=.Reader,name="cy",device="pc"},NOW),Error.None)
    ok&&=testing.expect_value(t,repo_set(b,ORG,key(WRITER),{id=repo(GAME),name="game"},NOW),Error.None)
    return
}

// Each change of an org is its role's: a table of who tries what.
@(test)
only_who_may_changes_an_org :: proc(t:^testing.T) {
    Act :: enum {Member_Add,Member_Remove,Leave,Repo_Add,Repo_Rename,Repo_Remove,Invite,Token,Bookmark,Head,Lock,Take_Over,Refs_Read}
    try :: proc(b:Backing,actor:u8,act:Act) -> Error {
        who:=key(actor)
        switch act {
        case .Member_Add: return member_set(b,ORG,who,{key=key(20),role=.Reader,name="dee",device="pc"},NOW)
        case .Member_Remove: return member_remove(b,ORG,who,key(READER),NOW)
        case .Leave: return member_remove(b,ORG,who,who,NOW)
        case .Repo_Add: return repo_set(b,ORG,who,{id=repo(2),name="tools"},NOW)
        case .Repo_Rename: return repo_set(b,ORG,who,{id=repo(GAME),name="game2"},NOW)
        case .Repo_Remove: return repo_remove(b,ORG,who,repo(GAME),NOW)
        case .Invite: return invite_make(b,ORG,who,secret(1),.Writer,"",NOW,3600)
        case .Token: return token_make(b,ORG,who,secret(2),{.Cache_Read},"ci",NOW,3600)
        case .Bookmark:
            _,e:=bookmark_move(b,ORG,repo(GAME),who,"main",{},rev(1),NOW)
            return e
        case .Head: return head_set(b,ORG,repo(GAME),who,rev(1),NOW)
        case .Lock:
            _,e:=lock(b,ORG,repo(GAME),who,"a.scene",NOW)
            return e
        case .Take_Over:
            _,e:=lock(b,ORG,repo(GAME),who,"a.scene",NOW,true)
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
    testing.expect_value(t,org_create(b,ORG,"again",{key=key(5),name="eve",device="pc"},NOW),Error.Exists)
    testing.expect_value(t,member_set(b,ORG,admin,{key=admin,role=.Writer,name="ana",device="pc"},NOW),Error.Last_Admin)
    testing.expect_value(t,member_remove(b,ORG,admin,admin,NOW),Error.Last_Admin)
    testing.expect_value(t,member_set(b,ORG,admin,{key=key(WRITER),role=.Admin,name="bo",device="mac"},NOW),Error.None)
    testing.expect_value(t,member_set(b,ORG,key(WRITER),{key=admin,role=.Reader,name="ana",device="pc"},NOW),Error.None)
    admin=key(WRITER)
    testing.expect_value(t,member_set(b,ORG,admin,{key=key(30),role=kai.Role(9),name="srv",device="vm"},NOW),Error.Invalid_Argument)
    testing.expect_value(t,member_set(b,ORG,admin,{key=key(30),role=.Reader,name="",device="vm"},NOW),Error.Invalid_Argument)
    testing.expect_value(t,member_set(b,ORG,admin,{role=.Reader,name="zed",device="vm"},NOW),Error.Invalid_Argument)
    testing.expect_value(t,member_remove(b,ORG,admin,key(40),NOW),Error.Missing)
    testing.expect_value(t,repo_set(b,ORG,admin,{id=repo(2),name="GAME"},NOW),Error.Exists)
    testing.expect_value(t,repo_set(b,ORG,admin,{id=repo(2),name="con"},NOW),Error.Invalid_Argument)
    testing.expect_value(t,repo_set(b,ORG,admin,{name="tools"},NOW),Error.Invalid_Argument)
    testing.expect_value(t,repo_set(b,ORG,admin,{id=repo(GAME),name="Game",access=.Public},NOW),Error.None)
    testing.expect_value(t,repo_remove(b,ORG,admin,repo(8),NOW),Error.Missing)
    testing.expect_value(t,member_set(b,kai.Org_Id{0=8},admin,{key=key(30),role=.Reader,name="zed",device="vm"},NOW),Error.Missing)
    o,e:=org_read(b,ORG)
    testing.expect_value(t,e,Error.None)
    testing.expect_value(t,len(o.members),3)
    testing.expect_value(t,len(o.repos),1)
    testing.expect(t,o.repos[0].access==.Public && o.repos[0].name=="Game")

    // A key among who left that comes back, set by an admin or admitted by an
    // invite, is a member and no longer among who left: the document reads.
    for invited in ([]bool{false,true}) {
        back:=Member{key=key(50),role=.Reader,name="gil",device="pc"}
        held,version,le:=org_load(b,ORG,context.temp_allocator)
        if at,found:=place(held.departed[:],back.key);!found {inject_at(&held.departed,at,Departed{back.key,NOW})}
        testing.expect(t,le==.None && org_save(b,&held,version,context.temp_allocator)==.None)
        if invited {
            testing.expect_value(t,invite_make(b,ORG,admin,secret(9),.Reader,"",NOW,3600),Error.None)
            _,re:=invite_redeem(b,ORG,secret(9),back,NOW+SECOND)
            testing.expect_value(t,re,Error.None)
        } else {
            testing.expect_value(t,member_set(b,ORG,admin,back,NOW),Error.None)
        }
        o,e=org_read(b,ORG)
        _,member:=org_role(&o,back.key)
        _,left:=place(o.departed[:],back.key)
        testing.expectf(t,e==.None && member && !left,"who came back (by an invite: %v) reads: %v",invited,e)
        testing.expect_value(t,member_remove(b,ORG,admin,back.key,NOW),Error.None)
    }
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
    testing.expect_value(t,member_set(b,ORG,admin,{key=key(NOBODY),role=.None,name="dee",device="pc"},NOW),Error.None)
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
        if !testing.expect_value(t,repo_set(b,ORG,admin,x,NOW),Error.None) {return}
        o,_:=org_read(b,ORG)
        role:=org_repo_role(&o,repo(GAME),key(c.who))
        testing.expectf(t,role==c.expect,"%v: %v",c,role)
        // What the server's calls allow follows it: a reader reads, a writer moves refs and holds files.
        _,read:=refs_read(b,ORG,repo(GAME),key(c.who))
        testing.expectf(t,(read==.None)==(c.expect>=.Reader),"%v reads: %v",c,read)
        wrote:=head_set(b,ORG,repo(GAME),key(c.who),rev(1),NOW)
        testing.expectf(t,(wrote==.None)==(c.expect>=.Writer),"%v writes: %v",c,wrote)
        // Who does not read it is told what it is told of one the org does not list.
        if c.expect<.Reader {
            _,unlisted:=refs_read(b,ORG,repo(8),key(c.who))
            testing.expectf(t,read==unlisted && wrote==head_set(b,ORG,repo(8),key(c.who),rev(1),NOW),"%v learns the repository is there: %v, and %v of one that is not",c,read,unlisted)
        }
        // It works in it, and meets who else does, when it would read it were it not public.
        works:=org_repo_peer(&o,repo(GAME),key(c.who))
        if c.access==.Public {
            x.access=.Org
            testing.expect_value(t,repo_set(b,ORG,admin,x,NOW),Error.None)
            o,_=org_read(b,ORG)
        }
        testing.expectf(t,works==(org_repo_role(&o,repo(GAME),key(c.who))>=.Reader),"%v works in it: %v",c,works)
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
    // An owner is a repository the org lists, which no other owns.
    unlisted_owner:=listed(.Listed)
    unlisted_owner.owner_repo=repo(8)
    for x in ([]Repo{listed(Repo_Access(9)),own,least,unlisted_owner,listed(.Listed,Repo_Role{key(STRANGER),.Reader}),listed(.Listed,Repo_Role{key(READER),kai.Role(9)}),
        listed(.Listed,Repo_Role{key(READER),.Reader},Repo_Role{key(WRITER),.Reader}),listed(.Listed,Repo_Role{key(READER),.Reader},Repo_Role{key(READER),.Writer}),listed(.Listed,Repo_Role{{},.Reader})}) {
        testing.expectf(t,repo_set(b,ORG,admin,x,NOW)==.Invalid_Argument,"%v is kept",x)
    }
    part:=Repo{id=repo(9),access=.Listed,owner_repo=repo(GAME),name="game-env"}
    testing.expect_value(t,repo_set(b,ORG,admin,part,NOW),Error.None)
    nested:=Repo{id=repo(10),access=.Listed,owner_repo=repo(9),name="game-env-key"}
    testing.expect_value(t,repo_set(b,ORG,admin,nested,NOW),Error.Invalid_Argument)
    testing.expect_value(t,repo_remove(b,ORG,admin,repo(9),NOW),Error.None)
    testing.expect_value(t,repo_set(b,ORG,admin,listed(.Listed,Repo_Role{key(WRITER),.Reader},Repo_Role{key(NOBODY),.Writer}),NOW),Error.None)
    testing.expect_value(t,member_remove(b,ORG,admin,key(NOBODY),NOW),Error.None)
    o,_=org_read(b,ORG)
    testing.expect(t,len(o.repos[0].roles)==1 && o.repos[0].roles[0].key==key(WRITER),"a role outlives its member")
    testing.expect_value(t,member_set(b,ORG,admin,{key=key(NOBODY),role=.None,name="dee",device="pc"},NOW),Error.None)
    o,_=org_read(b,ORG)
    testing.expect_value(t,org_repo_role(&o,repo(GAME),key(NOBODY)),kai.Role.None)

    // Who reads a public repository as anyone does is given what was
    // published, its bookmarks, and nothing of its members: no head, hold or
    // journal. Who has a role in it, or bears a token that reads the org,
    // reads it whole.
    testing.expect_value(t,repo_set(b,ORG,admin,listed(.Public),NOW),Error.None)
    testing.expect_value(t,head_set(b,ORG,repo(GAME),key(WRITER),rev(2),NOW),Error.None)
    _,moved:=bookmark_move(b,ORG,repo(GAME),key(WRITER),"main",{},rev(1),NOW)
    _,locked:=lock(b,ORG,repo(GAME),key(WRITER),"a.mesh",NOW)
    testing.expect(t,moved==.None && locked==.None)
    for x in ([]struct {who:u8,scoped,whole:bool}{{STRANGER,false,false},{NOBODY,false,false},{0,false,false},{READER,false,true},{ADMIN,false,true},{STRANGER,true,true}}) {
        published:bool
        refs,e:=refs_read(b,ORG,repo(GAME),x.who!=0?key(x.who):{},x.scoped,published=&published)
        testing.expectf(t,e==.None && published!=x.whole && refs_bookmark(&refs,"main")==rev(1),"%v reads the bookmarks: %v",x,e)
        testing.expectf(t,(len(refs.heads)>0)==x.whole && (len(refs.holds)==1)==x.whole && (len(refs.moves)==1)==x.whole,"%v reads of its members: %d heads, %d holds, %d moves",x,len(refs.heads),len(refs.holds),len(refs.moves))
    }
    testing.expect_value(t,repo_remove(b,ORG,admin,repo(GAME),NOW),Error.None)
    testing.expect_value(t,repo_forget(b,ORG,repo(GAME)),Error.None)

    // A repository taken out leaves no document: one of its id listed again begins empty.
    testing.expect_value(t,repo_set(b,ORG,admin,listed(.Org),NOW),Error.None)
    testing.expect_value(t,head_set(b,ORG,repo(GAME),key(WRITER),rev(1),NOW),Error.None)
    testing.expect_value(t,repo_forget(b,ORG,repo(GAME)),Error.Exists)
    testing.expect_value(t,repo_remove(b,ORG,admin,repo(GAME),NOW),Error.None)
    // The backing says which orgs there are and which repositories have documents.
    orgs,oe:=orgs_list(b)
    testing.expect(t,oe==.None && len(orgs)==1 && orgs[0]==ORG)
    kept,ke:=repos_kept(b,ORG)
    testing.expect(t,ke==.None && len(kept)==1 && kept[0]==repo(GAME),"a repository taken out keeps its documents until forgotten")
    testing.expect_value(t,repo_forget(b,ORG,repo(GAME)),Error.None)
    testing.expect_value(t,repo_forget(b,ORG,repo(GAME)),Error.None)
    testing.expect_value(t,len(m.docs),2) // the org and its log
    kept,ke=repos_kept(b,ORG)
    testing.expect(t,ke==.None && len(kept)==0)
    testing.expect_value(t,repo_set(b,ORG,admin,listed(.Org),NOW),Error.None)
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
    testing.expect_value(t,invite_drop(b,ORG,key(WRITER),secret_hash(secret(41)),NOW),Error.Unauthorized)
    testing.expect_value(t,invite_drop(b,ORG,admin,secret_hash(secret(41)),NOW),Error.None)
    testing.expect_value(t,invite_drop(b,ORG,admin,secret_hash(secret(41)),NOW),Error.Missing)

    // A second admin's invite and token end when it is removed.
    second:=key(WRITER)
    testing.expect_value(t,member_set(b,ORG,admin,{key=second,role=.Admin,name="bo",device="mac"},NOW),Error.None)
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
    testing.expect_value(t,token_drop(b,ORG,admin,secret_hash(secret(1)),NOW),Error.None)
    testing.expect(t,!token_allows(b,ORG,secret(1),.Cache_Read,NOW+SECOND))
    testing.expect_value(t,token_drop(b,ORG,admin,secret_hash(secret(1)),NOW),Error.Missing)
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
    // The journal keeps each move that changed something, oldest first: the
    // one that made a bookmark says so, whatever its mover said.
    journal,je:=refs_read(b,ORG,repo(GAME),key(READER))
    moved:=[]Move{
        {"main",{},rev(1),key(WRITER),NOW+SECOND,.Create},{"main",rev(1),rev(2),key(WRITER),NOW+SECOND,.Publish},
        {"dev",{},rev(6),key(WRITER),NOW+SECOND,.Create},{"dev",rev(6),{},key(WRITER),NOW+SECOND,.Publish},
    }
    testing.expect(t,je==.None && slice.equal(journal.moves[:],moved))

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
    _,re=refs_read(b,ORG,repo(8),key(STRANGER))
    testing.expect_value(t,re,Error.Unauthorized)
    _,re=refs_read(b,ORG,repo(8),key(READER))
    testing.expect_value(t,re,Error.Missing)
    testing.expect_value(t,repo_set(b,ORG,key(ADMIN),{id=repo(GAME),name="game",access=.Public},NOW),Error.None)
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

// The journal of a repository keeps its last MOVES_MAX moves, the oldest
// going first, and says of each why it was made: a revert is one more move.
@(test)
the_journal_keeps_the_last_moves_and_why :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b,ok:=studio(t,&m)
    if !ok {return}
    place :: proc(n:int) -> (r:kai.Revision) {
        r[0],r[1]=u8(n),u8(n>>8)
        return
    }
    COUNT :: MOVES_MAX+3
    for n in 0..<COUNT {
        _,e:=bookmark_move(b,ORG,repo(GAME),key(WRITER),"main",place(n),place(n+1),NOW+i64(n),n==COUNT-1?.Revert:.Publish)
        if !testing.expect_value(t,e,Error.None) {return}
        free_all(context.temp_allocator)
    }
    _,e:=bookmark_move(b,ORG,repo(GAME),key(WRITER),"main",place(COUNT),place(COUNT+1),NOW,Move_Why(9))
    testing.expect_value(t,e,Error.Invalid_Argument)
    refs,re:=refs_read(b,ORG,repo(GAME),key(READER))
    testing.expect_value(t,re,Error.None)
    if !testing.expect_value(t,len(refs.moves),MOVES_MAX) {return}
    testing.expect(t,refs.moves[0]==Move{"main",place(3),place(4),key(WRITER),NOW+3,.Publish})
    testing.expect(t,refs.moves[MOVES_MAX-1]==Move{"main",place(COUNT-1),place(COUNT),key(WRITER),NOW+COUNT-1,.Revert})

    // An obliterate is an admin's and moves no bookmark: the journal keeps it
    // where main stands, and each object is removed once, sorted.
    _,e=bookmark_move(b,ORG,repo(GAME),key(WRITER),"main",place(COUNT),place(COUNT+1),NOW,.Obliterate)
    testing.expect_value(t,e,Error.Invalid_Argument)
    two,one:=store.Hash{0=2},store.Hash{0=1}
    _,e=obliterate(b,ORG,repo(GAME),key(WRITER),{one},NOW)
    testing.expect_value(t,e,Error.Unauthorized)
    _,e=obliterate(b,ORG,repo(GAME),key(ADMIN),{one,{}},NOW)
    testing.expect_value(t,e,Error.Invalid_Argument)
    added,oe:=obliterate(b,ORG,repo(GAME),key(ADMIN),{two,one,two},NOW+1)
    testing.expect(t,oe==.None && added==2)
    added,oe=obliterate(b,ORG,repo(GAME),key(ADMIN),{one},NOW+2)
    testing.expect(t,oe==.None && added==0)
    refs,re=refs_read(b,ORG,repo(GAME),key(WRITER))
    testing.expect_value(t,re,Error.None)
    testing.expect(t,len(refs.obliterated)==2 && refs.obliterated[0]==Obliterated{one,key(ADMIN),NOW+1} && refs.obliterated[1].object==two)
    testing.expect(t,refs.moves[MOVES_MAX-1]==Move{"main",place(COUNT),place(COUNT),key(ADMIN),NOW+1,.Obliterate})
    testing.expect_value(t,refs_bookmark(&refs,"main"),place(COUNT))
}

// The lines of the log of ORG as its admin reads them, oldest first.
@(private="file")
log_lines :: proc(t:^testing.T,b:Backing) -> []Audit_Entry {
    text,e:=audit_read(b,ORG,key(ADMIN),int(max(u16)))
    testing.expect_value(t,e,Error.None)
    out:=make([dynamic]Audit_Entry,context.temp_allocator)
    rest:=string(text)
    for line in strings.split_lines_iterator(&rest) {
        entry,ok:=audit_parse(line)
        testing.expectf(t,ok,"a line of the log does not read: %q",line)
        append(&out,entry)
    }
    return out[:]
}

// Every write of the authority that another member sees leaves one line in
// the org's log: who did it, when, in which repository and what. A write
// that is refused or changes nothing leaves none, nor does a device's own
// head or lock; two writers at once both keep their line; past its bound the
// log goes on in a new segment and the full one never changes; and only an
// admin reads it, the last lines first to go when it asks for few.
@(test)
audit_log_records_every_authority_write :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b,ok:=studio(t,&m)
    if !ok {return}
    made:=log_lines(t,b)
    if !testing.expect_value(t,len(made),4) {return}
    testing.expect(t,made[0]==Audit_Entry{NOW,key(ADMIN),{},"made the org studio"} && made[3].by==key(WRITER) && made[3].repo==repo(GAME))

    Write :: struct {what:string,by,repo:u8,error:Error,run:proc(b:Backing) -> Error}
    AT :: NOW+5*SECOND
    writes:=[]Write{
        {"member dee@laptop (140000000000) is reader",ADMIN,0,.None,proc(b:Backing) -> Error {return member_set(b,ORG,key(ADMIN),{key=key(20),role=.Reader,name="dee",device="laptop"},AT)}},
        {"",0,0,.Unauthorized,proc(b:Backing) -> Error {return member_set(b,ORG,key(WRITER),{key=key(20),role=.Admin,name="dee",device="laptop"},AT)}},
        {"member 140000000000 is out of the org",ADMIN,0,.None,proc(b:Backing) -> Error {return member_remove(b,ORG,key(ADMIN),key(20),AT)}},
        {"repository tools is for the org, least role none",WRITER,2,.None,proc(b:Backing) -> Error {return repo_set(b,ORG,key(WRITER),{id=repo(2),name="tools"},AT)}},
        {"",0,0,.None,proc(b:Backing) -> Error {return repo_set(b,ORG,key(WRITER),{id=repo(2),name="tools"},AT)}},
        {"repository tools is for anyone to read, least role none",ADMIN,2,.None,proc(b:Backing) -> Error {return repo_set(b,ORG,key(ADMIN),{id=repo(2),name="tools",access=.Public},AT)}},
        {"repository tools is for those it lists, least role writer; bo@mac (020000000000) reader; cy@pc (030000000000) writer",ADMIN,2,.None,proc(b:Backing) -> Error {
            x:=Repo{id=repo(2),name="tools",access=.Listed,min_role=.Writer,roles=make([dynamic]Repo_Role,context.temp_allocator)}
            append(&x.roles,Repo_Role{key(WRITER),.Reader},Repo_Role{key(READER),.Writer})
            return repo_set(b,ORG,key(ADMIN),x,AT)
        }},
        {"repository tools is for those it lists, least role writer; cy@pc (030000000000) none; bo@mac (020000000000) by its role in the org",ADMIN,2,.None,proc(b:Backing) -> Error {
            x:=Repo{id=repo(2),name="tools",access=.Listed,min_role=.Writer,roles=make([dynamic]Repo_Role,context.temp_allocator)}
            append(&x.roles,Repo_Role{key(READER),.None})
            return repo_set(b,ORG,key(ADMIN),x,AT)
        }},
        {"repository removed from the org",ADMIN,2,.None,proc(b:Backing) -> Error {return repo_remove(b,ORG,key(ADMIN),repo(2),AT)}},
        {"",0,0,.Missing,proc(b:Backing) -> Error {return repo_remove(b,ORG,key(ADMIN),repo(2),AT)}},
        {"invite",ADMIN,0,.None,proc(b:Backing) -> Error {return invite_make(b,ORG,key(ADMIN),secret(1),.Writer,"eli",AT,3600)}},
        {"invite",21,0,.None,proc(b:Backing) -> Error {
            _,e:=invite_redeem(b,ORG,secret(1),{key=key(21),name="whoever",device="laptop"},AT)
            return e
        }},
        {"invite",ADMIN,0,.None,proc(b:Backing) -> Error {return invite_make(b,ORG,key(ADMIN),secret(2),.Reader,"",AT,3600)}},
        {"invite",ADMIN,0,.None,proc(b:Backing) -> Error {return invite_drop(b,ORG,key(ADMIN),secret_hash(secret(2)),AT)}},
        {"token",ADMIN,0,.None,proc(b:Backing) -> Error {return token_make(b,ORG,key(ADMIN),secret(3),{.Read},"ci",AT,24*3600)}},
        {"token",ADMIN,0,.None,proc(b:Backing) -> Error {return token_drop(b,ORG,key(ADMIN),secret_hash(secret(3)),AT)}},
        {"bookmark main made at 0a0000000000",WRITER,GAME,.None,proc(b:Backing) -> Error {
            _,e:=bookmark_move(b,ORG,repo(GAME),key(WRITER),"main",{},rev(1),AT,.Publish,{1={0=10}})
            return e
        }},
        {"bookmark main moved from 0a0000000000 to 0b0000000000: revert",ADMIN,GAME,.None,proc(b:Backing) -> Error {
            _,e:=bookmark_move(b,ORG,repo(GAME),key(ADMIN),"main",rev(1),rev(2),AT,.Revert,{{0=10},{0=11}})
            return e
        }},
        {"bookmark dev made at 0b0000000000",WRITER,GAME,.None,proc(b:Backing) -> Error {
            _,e:=bookmark_move(b,ORG,repo(GAME),key(WRITER),"dev",{},rev(2),AT,.Revert,{1={0=11}})
            return e
        }},
        {"bookmark dev removed, from 0b0000000000",WRITER,GAME,.None,proc(b:Backing) -> Error {
            _,e:=bookmark_move(b,ORG,repo(GAME),key(WRITER),"dev",rev(2),{},AT,.Publish,{0={0=11}})
            return e
        }},
        {"",0,0,.None,proc(b:Backing) -> Error {
            _,e:=bookmark_move(b,ORG,repo(GAME),key(WRITER),"main",rev(2),rev(2),AT)
            return e
        }},
        {"",0,0,.Moved,proc(b:Backing) -> Error {
            _,e:=bookmark_move(b,ORG,repo(GAME),key(WRITER),"main",rev(1),rev(3),AT)
            return e
        }},
        {"",0,0,.Unauthorized,proc(b:Backing) -> Error {
            _,e:=bookmark_move(b,ORG,repo(GAME),key(READER),"main",rev(2),rev(3),AT)
            return e
        }},
        {"",0,0,.None,proc(b:Backing) -> Error {return head_set(b,ORG,repo(GAME),key(WRITER),rev(7),AT)}},
        {"",0,0,.None,proc(b:Backing) -> Error {
            _,e:=lock(b,ORG,repo(GAME),key(WRITER),"a.scene",AT)
            return e
        }},
    }
    count:=len(made)
    for w,i in writes {
        testing.expectf(t,w.run(b)==w.error,"write %d: %v",i,w.error)
        lines:=log_lines(t,b)
        if w.what=="" {
            testing.expectf(t,len(lines)==count,"write %d left a line: %q",i,lines[len(lines)-1].what)
            continue
        }
        if !testing.expectf(t,len(lines)==count+1,"write %d left %d lines",i,len(lines)-count) {return}
        count+=1
        last:=lines[count-1]
        testing.expectf(t,last.at==AT && last.by==key(w.by) && last.repo==(w.repo==0?kai.Repo_Id{}:repo(w.repo)) && strings.has_prefix(last.what,w.what),"write %d: %v",i,last)
        free_all(context.temp_allocator)
    }

    // Two that write the log at once both keep their line.
    m.before_put=proc(m:^Memory) {
        testing.expect_value(m.t,audit(memory_backing(m),ORG,{},key(WRITER),NOW,context.temp_allocator,"the other's"),Error.None)
    }
    testing.expect_value(t,audit(b,ORG,{},key(ADMIN),NOW,context.temp_allocator,"a line\nof two\x7f"),Error.None)
    lines:=log_lines(t,b)
    testing.expect(t,m.conflicts==1 && len(lines)==count+2 && lines[count].what=="the other's" && lines[count+1].what=="a line of two ")
    count+=2

    // Past its bound the log goes on in the next segment; the full one stays as it was.
    filler:=fmt.tprintf("%d %s - filler\n",NOW,strings.repeat("ab",size_of(kai.Key),context.temp_allocator))
    name:[DOC_NAME]u8
    first:=strings.clone(audit_doc(ORG,0,name[:]),context.temp_allocator)
    held,version,ge:=b.get(b.data,first,context.temp_allocator)
    full:=strings.builder_make(context.temp_allocator)
    strings.write_bytes(&full,held)
    for strings.builder_len(full)+len(filler)<=AUDIT_SEGMENT {strings.write_string(&full,filler)}
    _,pe:=b.put(b.data,first,full.buf[:],version)
    testing.expect(t,ge==.None && pe==.None)
    testing.expect_value(t,member_set(b,ORG,key(ADMIN),{key=key(22),role=.Reader,name="fay",device="pc"},AT),Error.None)
    numbers,_:=audit_segments(b,ORG,context.temp_allocator)
    testing.expect(t,slice.equal(numbers,[]u32{0,1}) && slice.equal(m.docs[first],full.buf[:]))
    text,re:=audit_read(b,ORG,key(ADMIN),2)
    testing.expect(t,re==.None && string(text)==strings.concatenate({filler,fmt.tprintf("%d 01%s - member fay@pc (160000000000) is reader\n",AT,strings.repeat("00",31,context.temp_allocator))},context.temp_allocator))

    // A read answers with whole lines within its bound, the newest ones.
    for n in 2..=4 {
        _,se:=b.put(b.data,audit_doc(ORG,u32(n),name[:]),full.buf[len(held):],{})
        testing.expect_value(t,se,Error.None)
    }
    testing.expect_value(t,member_remove(b,ORG,key(ADMIN),key(22),AT),Error.None)
    lines=log_lines(t,b)
    text,re=audit_read(b,ORG,key(ADMIN),int(max(u16)))
    testing.expect(t,re==.None && len(text)<=AUDIT_READ_MAX && len(text)>AUDIT_READ_MAX-len(filler)-128 && lines[len(lines)-1].what=="member 160000000000 is out of the org")
    numbers,_=audit_segments(b,ORG,context.temp_allocator)
    testing.expect(t,slice.equal(numbers,[]u32{0,1,2,3,4}))

    _,re=audit_read(b,ORG,key(WRITER),10)
    testing.expect_value(t,re,Error.Unauthorized)
    _,re=audit_read(b,ORG,key(STRANGER),10)
    testing.expect_value(t,re,Error.Unauthorized)
    _,re=audit_read(b,ORG,key(ADMIN),0)
    testing.expect_value(t,re,Error.Invalid_Argument)
    _,re=audit_read(b,kai.Org_Id{0=8},key(ADMIN),10)
    testing.expect_value(t,re,Error.Missing)
}

// A line of a log that is not one is no entry: cut, with a field that does
// not read, with nothing done or with bytes no text has; changed anywhere it
// is refused or reads as some line, never past its end.
@(test)
hostile_log_lines_are_refused :: proc(t:^testing.T) {
    KEY :: "0100000000000000000000000000000000000000000000000000000000000000"
    REPO :: "02000000000000000000000000000000"
    good:="1000 "+KEY+" "+REPO+" bookmark main moved"
    entry,ok:=audit_parse(good)
    testing.expect(t,ok && entry==Audit_Entry{1000,key(1),repo(2),"bookmark main moved"})
    entry,ok=audit_parse("0 "+KEY+" - made the org")
    testing.expect(t,ok && entry.repo=={} && entry.what=="made the org")
    for cut in 0..<len(good)-len("bookmark main moved") {
        _,cut_ok:=audit_parse(good[:cut])
        testing.expectf(t,!cut_ok,"the line cut at %d reads",cut)
    }
    bad:=[]string{
        "","-","x "+KEY+" - what","-1 "+KEY+" - what","99999999999999999999 "+KEY+" - what","1 "+KEY[2:]+" - what","1 "+KEY+"00 - what",
        "1 zz"+KEY[2:]+" - what","1 "+KEY+" "+REPO[2:]+" what","1 "+KEY+" zz"+REPO[2:]+" what","1 "+KEY+" -- what","1 "+KEY+"  what",
        "1 "+KEY+" - ","1 "+KEY+" -","1 "+KEY+" - a\x01b","1 "+KEY+" - a\x7fb","1 "+KEY+" - a\xffb","1 "+KEY+" - a\nb",
    }
    for line in bad {
        _,bad_ok:=audit_parse(line)
        testing.expectf(t,!bad_ok,"%q reads",line)
    }
    for _ in 0..<4000 {
        changed:=transmute([]u8)strings.clone(good,context.temp_allocator)
        changed[int(rand.uint32())%len(changed)]=u8(rand.uint32())
        if x,read:=audit_parse(string(changed));read {testing.expect(t,x.at>=0 && x.what!="" && len(x.what)<=len(changed))}
    }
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
        testing.expect_value(m.t,repo_set(memory_backing(m),ORG,key(WRITER),{id=repo(2),name="tools"},NOW),Error.None)
    }
    testing.expect_value(t,member_set(b,ORG,key(ADMIN),{key=key(20),role=.Reader,name="dee",device="pc"},NOW),Error.None)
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
        _,e:=lock(memory_backing(m),ORG,repo(GAME),key(ADMIN),"a.scene",NOW)
        testing.expect_value(m.t,e,Error.None)
    }
    holder:kai.Key
    holder,e=lock(b,ORG,repo(GAME),key(WRITER),"a.scene",NOW)
    testing.expect(t,e==.Locked && holder==key(ADMIN))

    // A document that never stops changing is given up, not waited on.
    busy :: proc(m:^Memory) {
        m.writes+=1
        for name in m.versions {m.versions[name]=m.writes}
        m.before_put=busy
    }
    m.before_put=busy
    testing.expect_value(t,member_set(b,ORG,key(ADMIN),{key=key(21),role=.Reader,name="eli",device="pc"},NOW),Error.Busy)
    m.before_put=nil
    // So is the removal of a repository's documents, after as many tries as any write.
    testing.expect_value(t,repo_remove(b,ORG,key(ADMIN),repo(GAME),NOW),Error.None)
    tried:=m.conflicts
    m.before_put=busy
    testing.expect_value(t,repo_forget(b,ORG,repo(GAME)),Error.Busy)
    m.before_put=nil
    testing.expect_value(t,m.conflicts-tried,UPDATE_TRIES)
    testing.expect_value(t,repo_forget(b,ORG,repo(GAME)),Error.None)
}

// A lock holds until its holder drops it, publishes its path or an admin
// drops or takes it over, with no time of its own.
@(test)
a_lock_holds_until_dropped_or_taken_over :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b,ok:=studio(t,&m)
    if !ok {return}
    writer,admin:=key(WRITER),key(ADMIN)
    held,e:=lock(b,ORG,repo(GAME),writer,"levels/a.scene",NOW)
    testing.expect(t,e==.None && held==writer)
    held,e=lock(b,ORG,repo(GAME),admin,"levels/a.scene",NOW+SECOND)
    testing.expect(t,e==.Locked && held==writer)
    writes:=m.writes
    held,e=lock(b,ORG,repo(GAME),writer,"levels/a.scene",NOW+400*24*3600*SECOND)
    testing.expect(t,e==.None && held==writer && m.writes==writes,"its holder has it still, and nothing is written")
    held,e=lock(b,ORG,repo(GAME),admin,"levels/a.scene",NOW+800*24*3600*SECOND)
    testing.expect(t,e==.Locked && held==writer,"no time frees it")
    held,e=lock(b,ORG,repo(GAME),writer,"levels/b.scene",NOW+2*SECOND)
    testing.expect_value(t,e,Error.None)
    refs,re:=refs_read(b,ORG,repo(GAME),key(READER))
    testing.expect(t,re==.None && len(refs.holds)==2 && refs.holds[0].path=="levels/a.scene" && refs.holds[0].kind==.Lock && refs.holds[0].at==NOW)
    testing.expect(t,len(refs.holds[0].holders)==1 && refs.holds[0].holders[0]==writer && refs.holds[0].by==writer && refs.holds[1].at==NOW+2*SECOND)

    dropped,de:=hold_drop(b,ORG,repo(GAME),admin,{"levels/a.scene","levels/b.scene","levels/none"},NOW)
    testing.expect(t,de==.None && dropped==0,"an admin drops another's lock only with force")
    dropped,de=hold_drop(b,ORG,repo(GAME),writer,{"levels/a.scene"},NOW,true)
    testing.expect_value(t,de,Error.Unauthorized)
    dropped,de=hold_drop(b,ORG,repo(GAME),key(READER),{"levels/a.scene"},NOW)
    testing.expect_value(t,de,Error.Unauthorized)
    dropped,de=hold_drop(b,ORG,repo(GAME),writer,{"levels/a.scene","levels/none"},NOW)
    testing.expect(t,de==.None && dropped==1)
    held,e=lock(b,ORG,repo(GAME),admin,"levels/b.scene",NOW+3*SECOND,true)
    testing.expect(t,e==.None && held==admin,"an admin takes it over")
    held,e=lock(b,ORG,repo(GAME),writer,"levels/a.scene",NOW+3*SECOND)
    lines:=len(log_lines(t,b))
    dropped,de=hold_drop(b,ORG,repo(GAME),admin,{"levels/a.scene","levels/b.scene"},NOW+4*SECOND,true)
    testing.expect(t,de==.None && dropped==2)
    logged:=log_lines(t,b)
    testing.expect(t,len(logged)==lines+1 && logged[lines].what=="lock of levels/a.scene dropped","an admin's drop of another's lock is in the log, of its own not")
    refs,re=refs_read(b,ORG,repo(GAME),writer)
    testing.expect(t,re==.None && len(refs.holds)==0)

    // A lock under another's lock, or over one, is refused.
    held,e=lock(b,ORG,repo(GAME),writer,"art",NOW)
    testing.expect(t,e==.None && held==writer)
    held,e=lock(b,ORG,repo(GAME),admin,"art/hero.mesh",NOW)
    testing.expect(t,e==.Locked && held==writer,"a folder's lock holds what is under it")
    held,e=lock(b,ORG,repo(GAME),writer,"art/hero.mesh",NOW)
    testing.expect(t,e==.None && held==writer)
    held,e=lock(b,ORG,repo(GAME),admin,"levels/x/a.scene",NOW)
    held,e=lock(b,ORG,repo(GAME),writer,"levels",NOW)
    testing.expect(t,e==.Locked && held==admin,"no folder is locked over another's file")

    for path in ([]string{"","/a","a/","a//b","a/../b","./a","a\\b","a\x01b"}) {
        _,e=lock(b,ORG,repo(GAME),writer,path,NOW)
        testing.expectf(t,e==.Invalid_Argument,"%q: %v",path,e)
    }
    _,e=lock(b,ORG,repo(8),writer,"a",NOW)
    testing.expect_value(t,e,Error.Missing)
    // A lock is checked against where main is: one checked against another place is told it moved.
    _,e=hold_set(b,ORG,repo(GAME),writer,{path="b",kind=.Lock,holders={writer}},NOW,main=rev(5))
    testing.expect_value(t,e,Error.Moved)
    // A lock names its taker alone, and no role.
    for h in ([]Hold{{path="b",kind=.Lock,holders={admin}},{path="b",kind=.Lock},{path="b",kind=.Lock,min_role=.Writer,holders={writer}}}) {
        _,e=hold_set(b,ORG,repo(GAME),writer,h,NOW)
        testing.expectf(t,e==.Invalid_Argument,"%v: %v",h,e)
    }
}

// What another holds moves only with its holder: a move of a bookmark that
// changes a path another's lock holds, or that a rule keeps from its mover,
// is refused with that hold and changes nothing; its holder's move goes, and
// drops its locks of the paths it changed, and only those.
@(test)
a_held_path_moves_only_with_its_holder :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b,ok:=studio(t,&m)
    if !ok {return}
    writer,admin:=key(WRITER),key(ADMIN)
    _,e:=bookmark_move(b,ORG,repo(GAME),admin,"main",{},rev(1),NOW,changed={"art/hero.mesh"})
    testing.expect_value(t,e,Error.None)
    for path in ([]string{"art/hero.mesh","art/tree.mesh","levels/a.scene"}) {
        _,e=lock(b,ORG,repo(GAME),writer,path,NOW)
        testing.expect_value(t,e,Error.None)
    }
    for x in ([]struct {path:string,against:string} {{"art/hero.mesh","art/hero.mesh"},{"art/tree.mesh/x","art/tree.mesh"}}) {
        stands:Hold
        held,me:=bookmark_move(b,ORG,repo(GAME),admin,"main",rev(1),rev(2),NOW,changed={"a.txt",x.path},stands=&stands)
        testing.expectf(t,me==.Locked && held==rev(1) && stands.path==x.against && hold_holder(&stands)==writer,"%s: %v at %s",x.path,me,stands.path)
    }
    refs,_,_:=refs_load(b,ORG,repo(GAME),context.temp_allocator)
    testing.expect(t,refs_bookmark(&refs,"main")==rev(1) && len(refs.holds)==3,"a refused move changes nothing")
    // Who changes no held path moves it.
    _,e=bookmark_move(b,ORG,repo(GAME),admin,"main",rev(1),rev(2),NOW,changed={"a.txt","art"})
    testing.expect_value(t,e,Error.None)
    // The holder's publish drops the locks of what it changed, and keeps the rest.
    _,e=bookmark_move(b,ORG,repo(GAME),writer,"main",rev(2),rev(3),NOW,changed={"art/hero.mesh","b.txt"})
    testing.expect_value(t,e,Error.None)
    refs,_,_=refs_load(b,ORG,repo(GAME),context.temp_allocator)
    if !testing.expect_value(t,len(refs.holds),2) {return}
    testing.expect(t,refs.holds[0].path=="art/tree.mesh" && refs.holds[1].path=="levels/a.scene","only the paths published are let go")
    _,e=bookmark_move(b,ORG,repo(GAME),admin,"main",rev(3),rev(4),NOW,changed={"art/hero.mesh"})
    testing.expect_value(t,e,Error.None)
}

// A rule is an admin's and says who changes a path, by role or by key, for
// as long as an admin keeps it: no publish drops it, and a lock under it is
// taken only by who it lets.
@(test)
write_rule_persists_across_publishes :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b,ok:=studio(t,&m)
    if !ok {return}
    writer,admin,reader:=key(WRITER),key(ADMIN),key(READER)
    testing.expect_value(t,member_set(b,ORG,admin,{key=key(4),role=.Writer,name="di",device="pc"},NOW),Error.None)
    rule:=Hold{path="maps",kind=.Rule,min_role=.Admin,holders={writer}}
    _,e:=hold_set(b,ORG,repo(GAME),writer,rule,NOW)
    testing.expect_value(t,e,Error.Unauthorized)
    stands:Hold
    stands,e=hold_set(b,ORG,repo(GAME),admin,rule,NOW)
    testing.expect(t,e==.None && stands.by==admin && stands.kind==.Rule)
    logged:=log_lines(t,b)
    testing.expect_value(t,logged[len(logged)-1].what,"rule of maps: admins and up, 020000000000")
    // Its holder publishes under it as often as it likes, and the rule stays.
    at:=kai.Revision{}
    for n in u8(1)..=3 {
        _,e=bookmark_move(b,ORG,repo(GAME),writer,"main",at,rev(n),NOW,changed={"maps/a.scene"})
        testing.expectf(t,e==.None,"publish %d: %v",n,e)
        at=rev(n)
    }
    _,e=bookmark_move(b,ORG,repo(GAME),admin,"main",at,rev(4),NOW,changed={"maps/b/c.scene"})
    testing.expect_value(t,e,Error.None)
    at=rev(4)
    _,e=bookmark_move(b,ORG,repo(GAME),key(4),"main",at,rev(5),NOW,changed={"maps/a.scene"},stands=&stands)
    testing.expect(t,e==.Locked && stands.path=="maps" && hold_holder(&stands)==admin,"who the rule does not let is refused")
    refs,_:=refs_read(b,ORG,repo(GAME),reader)
    testing.expect(t,len(refs.holds)==1 && refs.holds[0].kind==.Rule,"no publish drops a rule")
    // A lock under it is its writers' alone, and one on its path nobody's.
    holder:kai.Key
    holder,e=lock(b,ORG,repo(GAME),key(4),"maps/a.scene",NOW)
    testing.expect(t,e==.Locked && holder==admin)
    holder,e=lock(b,ORG,repo(GAME),writer,"maps/a.scene",NOW)
    testing.expect(t,e==.None && holder==writer)
    holder,e=lock(b,ORG,repo(GAME),writer,"maps",NOW)
    testing.expect(t,e==.Locked && holder==admin)
    // An admin changes it, or drops it; a writer does not.
    stands,e=hold_set(b,ORG,repo(GAME),admin,{path="maps",kind=.Rule,min_role=.Writer},NOW+SECOND)
    testing.expect(t,e==.None && stands.min_role==.Writer && len(stands.holders)==0)
    count,de:=hold_drop(b,ORG,repo(GAME),writer,{"maps"},NOW)
    testing.expect(t,de==.None && count==0)
    count,de=hold_drop(b,ORG,repo(GAME),admin,{"maps"},NOW)
    testing.expect(t,de==.None && count==1)
    // Its holders are keys, sorted and each once.
    for holders in ([][]kai.Key{{key(4),writer},{writer,writer},{{}}}) {
        _,e=hold_set(b,ORG,repo(GAME),admin,{path="maps",kind=.Rule,holders=holders},NOW)
        testing.expectf(t,e==.Invalid_Argument,"%v: %v",holders,e)
    }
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
    o.maker=key(ADMIN)
    append(&o.members,Member{key(2),.None,"bo","mac"},Member{key(3),.Reader,"cy","pc"})
    append(&o.departed,Departed{key(7),NOW},Departed{key(8),NOW})
    roles:=make([dynamic]Repo_Role,a)
    append(&roles,Repo_Role{key(2),.Writer},Repo_Role{key(3),.None})
    append(&o.repos,Repo{id=repo(1),access=.Listed,min_role=.Writer,name="game",roles=roles},Repo{id=repo(2),access=.Public,owner_repo=repo(1),name="tools"})
    append(&o.invites,Invite{secret_hash(secret(1)),.None,key(1),NOW,"dee"})
    append(&o.tokens,Token{secret_hash(secret(2)),{.Read,.Cache_Write},key(1),NOW,"ci"})
    return
}

@(private="file")
sample_refs :: proc() -> (r:Refs) {
    a:=context.temp_allocator
    r=refs_make(a)
    append(&r.bookmarks,Bookmark{"dev",rev(1),key(1),NOW},Bookmark{"main",rev(2),key(2),NOW})
    append(&r.heads,Head{key(1),rev(3),NOW},Head{key(2),rev(4),NOW})
    append(&r.holds,Hold{"a.scene",.Lock,.None,key(1),NOW,slice.clone([]kai.Key{key(1)},a)},Hold{"b",.Rule,.Writer,key(1),NOW,slice.clone([]kai.Key{key(2),key(3)},a)},Hold{"c",.Rule,.Admin,key(1),NOW,nil})
    append(&r.moves,Move{"main",{},rev(1),key(1),NOW,.Create},Move{"main",rev(1),rev(2),key(2),NOW,.Publish},Move{"main",rev(2),rev(2),key(1),NOW,.Obliterate})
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
    hostile(t,"org",sample_org,org_encode,org_reads,size_of(Doc_Head)+size_of(kai.Org_Id)+1+size_of(kai.Key),5,[]Fault(Org){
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
        {"two repositories of one name, whatever its case",proc(o:^Org) {o.repos[1].name="GAME"}},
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
        {"an obliterate that moved a bookmark",proc(r:^Refs) {r.moves[2].to=rev(1)}},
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
    testing.expect(t,e==.None && back.cache_policy==.Tokens_Only && back.maker==key(ADMIN) && len(back.departed)==2 && back.repos[0].access==.Listed && back.repos[0].min_role==.Writer && len(back.repos[0].roles)==2 && back.repos[1].owner_repo==repo(1))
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
