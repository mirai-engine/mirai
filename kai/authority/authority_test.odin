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
Memory :: struct {
    docs:map[string][]u8,
    versions:map[string]u64,
    writes:u64,
    conflicts:int,
    before_put:proc(m:^Memory),
    t:^testing.T,
}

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
TEAM :: kai.Team_Id{0=7}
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
lock :: proc(b:Backing,team:kai.Team_Id,r:kai.Repo_Id,who:kai.Key,path:string,now:i64,force:=false) -> (holder:kai.Key,error:Error) {
    refs,_,e:=refs_load(b,r,context.temp_allocator)
    if e!=.None {return {},e}
    stands:Lock
    stands,error=lock_set(b,r,who,{path=path,kind=.Taken,holders={who}},now,force,refs_branch(&refs,kai.BRANCH_DEFAULT))
    if stands.by!={} {holder=lock_holder(&stands)}
    return
}

// A team with an admin, a writer and a reader, and one private repository.
studio :: proc(t:^testing.T,m:^Memory) -> (b:Backing,ok:bool) {
    m.t=t
    b=memory_backing(m)
    for n in ([]u8{1,2,3,4,5,6,20,21,22,31,32}) {
        if !testing.expect_value(t,user_create(b,principal(n),fmt.tprintf("user%d",n),"Name",{key=key(n),name="pc",added_at=NOW}),Error.None) {return b,false}
    }
    ok=testing.expect_value(t,team_create(b,TEAM,"studio","Studio",key(ADMIN),NOW),Error.None)
    ok&&=testing.expect_value(t,team_member_set(b,TEAM,key(ADMIN),{principal(WRITER),.Writer},NOW),Error.None)
    ok&&=testing.expect_value(t,team_member_set(b,TEAM,key(ADMIN),{principal(READER),.Reader},NOW),Error.None)
    ok&&=testing.expect_value(t,repo_create(b,key(WRITER),{id=repo(GAME),owner=team_owner(TEAM),name="game"},NOW),Error.None)
    return
}

principal :: proc(n:u8) -> kai.Principal_Id {return {0=n}}

token_allows :: proc(b:Backing,id:kai.Team_Id,secret:[32]u8,scope:Scope,now:i64) -> bool {
    o,e:=team_read(b,id)
    return e==.None && team_token_allows(&o,secret,scope,now)
}

@(test)
repo_admin_cannot_take_ownership :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b,ok:=studio(t,&m)
    if !ok {return}
    id:=repo(GAME)
    testing.expect_value(t,repo_member_set(b,id,key(ADMIN),{principal(WRITER),.Admin},NOW),Error.None)
    r,_:=repo_read(b,id)
    testing.expect_value(t,repo_role(b,&r,principal(WRITER)),kai.Role.Admin)
    testing.expect_value(t,repo_transfer(b,id,key(WRITER),user_owner(principal(WRITER)),NOW),Error.Unauthorized)
    testing.expect_value(t,repo_transfer(b,id,key(ADMIN),user_owner(principal(WRITER)),NOW),Error.Unauthorized)
    r,_=repo_read(b,id)
    testing.expect_value(t,r.owner,team_owner(TEAM))
}

@(test)
inherited_members_cannot_spend_a_repo_invite :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b,ok:=studio(t,&m)
    if !ok {return}
    id:=repo(GAME)
    x:=Invite{id={0=1},role=.Reader,hash=secret(1),expires=NOW+SECOND,max_uses=1}
    testing.expect_value(t,repo_invite_make(b,id,key(ADMIN),x,NOW),Error.None)
    _,e:=repo_invite_redeem(b,id,key(WRITER),x.hash,NOW)
    testing.expect_value(t,e,Error.Exists)
    r,_:=repo_read(b,id)
    testing.expect(t,len(r.members)==0 && len(r.invites)==1 && r.invites[0].uses==0)
    testing.expect_value(t,repo_role(b,&r,principal(WRITER)),kai.Role.Writer)
    role,used:=repo_invite_redeem(b,id,key(4),x.hash,NOW)
    testing.expect(t,used==.None && role==.Reader)
}

@(test)
a_user_keeps_one_active_device :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b,ok:=studio(t,&m)
    if !ok {return}
    id:=principal(ADMIN)
    testing.expect_value(t,user_device_revoke(b,id,key(ADMIN)),Error.Last_Admin)
    testing.expect_value(t,user_device_add(b,id,{key=key(40),name="laptop"}),Error.None)
    testing.expect_value(t,user_device_revoke(b,id,key(ADMIN)),Error.None)
    testing.expect_value(t,user_device_revoke(b,id,key(40)),Error.Last_Admin)
    testing.expect_value(t,user_of(b,key(40)),id)
}

// A token gives its scopes, and only those, until it ends or an admin ends it.
@(test)
a_token_gives_its_scopes_until_it_ends :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b,ok:=studio(t,&m)
    if !ok {return}
    admin:=key(ADMIN)
    testing.expect_value(t,team_token_make(b,TEAM,admin,secret(1),{},"ci",NOW,60),Error.Invalid_Argument)
    testing.expect_value(t,team_token_make(b,TEAM,admin,secret(1),{.Cache_Read},"ci",NOW,TOKEN_SECONDS_MAX+1),Error.Invalid_Argument)
    testing.expect_value(t,team_token_make(b,TEAM,admin,secret(1),{.Cache_Read,.Cache_Write},"ci",NOW,60),Error.None)
    testing.expect_value(t,team_token_make(b,TEAM,admin,secret(1),{.Read},"ci",NOW,60),Error.Exists)
    Case :: struct {secret:u8,scope:Scope,after:i64,allows:bool}
    cases:=[]Case{
        {1,.Cache_Read,1,true},{1,.Cache_Write,59,true},{1,.Read,1,false},{1,.Cache_Read,60,false},{2,.Cache_Read,1,false},
    }
    for c in cases {
        testing.expectf(t,token_allows(b,TEAM,secret(c.secret),c.scope,NOW+c.after*SECOND)==c.allows,"%v",c)
    }
    testing.expect(t,!token_allows(b,kai.Team_Id{0=8},secret(1),.Cache_Read,NOW+SECOND))
    held:=secret(1)
    for _,doc in m.docs {testing.expect(t,!bytes.contains(doc,held[:]),"a document holds a token's secret")}
    testing.expect_value(t,team_token_drop(b,TEAM,admin,secret_hash(secret(1)),NOW),Error.None)
    testing.expect(t,!token_allows(b,TEAM,secret(1),.Cache_Read,NOW+SECOND))
    testing.expect_value(t,team_token_drop(b,TEAM,admin,secret_hash(secret(1)),NOW),Error.Missing)
}

// A branch moves only from where its mover saw it, a device's head only by
// that device, and who reads them is a member, or anyone once it is public.
@(test)
a_branch_moves_only_from_where_its_mover_saw_it :: proc(t:^testing.T) {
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
        held,e:=branch_move(b,repo(GAME),key(WRITER),c.name,rev(c.expect),rev(c.next),NOW+SECOND)
        testing.expectf(t,e==c.error && held==rev(c.held),"%v: %v at %v",c,e,held[0])
    }
    _,e:=branch_move(b,repo(8),key(WRITER),"main",{},rev(1),NOW)
    testing.expect_value(t,e,Error.Missing)
    // Who moved it where it is, and when: a move that changes nothing is nobody's.
    _,e=branch_move(b,repo(GAME),key(ADMIN),"main",rev(2),rev(2),NOW+9*SECOND)
    testing.expect_value(t,e,Error.None)
    // The journal keeps each move that changed something, oldest first: the
    // one that made a branch says so, whatever its mover said.
    journal,je:=refs_read(b,repo(GAME),key(READER))
    moved:=[]Move{
        {"main",{},rev(1),key(WRITER),NOW+SECOND,.Create},{"main",rev(1),rev(2),key(WRITER),NOW+SECOND,.Publish},
        {"dev",{},rev(6),key(WRITER),NOW+SECOND,.Create},{"dev",rev(6),{},key(WRITER),NOW+SECOND,.Publish},
    }
    testing.expect(t,je==.None && slice.equal(journal.moves[:],moved))

    testing.expect_value(t,head_set(b,repo(GAME),key(WRITER),rev(7),NOW),Error.None)
    testing.expect_value(t,head_set(b,repo(GAME),key(ADMIN),rev(8),NOW),Error.None)
    testing.expect_value(t,head_set(b,repo(GAME),key(WRITER),rev(9),NOW+SECOND,{rev(7),rev(3)}),Error.None)
    refs,re:=refs_read(b,repo(GAME),key(WRITER))
    testing.expect_value(t,re,Error.None)
    testing.expect_value(t,len(refs.branches),1)
    testing.expect(t,refs.branches[0]==Branch{"main",rev(2),key(WRITER),NOW+SECOND,false})
    testing.expect_value(t,refs_branch(&refs,"main"),rev(2))
    testing.expect_value(t,refs_branch(&refs,"dev"),kai.Revision{})
    testing.expect(t,len(refs.heads)==2 && refs.heads[0]==Head{key(ADMIN),rev(8),NOW} && refs.heads[1]==Head{key(WRITER),rev(9),NOW+SECOND})
    // A device ends its own heads alone, and has HEADS_DEVICE_MAX at most: one
    // more takes the place of its oldest, never of another device's.
    testing.expect_value(t,head_set(b,repo(GAME),key(ADMIN),{},NOW,{rev(8),rev(9)}),Error.None)
    refs,_=refs_read(b,repo(GAME),key(WRITER))
    testing.expect(t,len(refs.heads)==1 && refs.heads[0].target==rev(9))
    for k in 1..=HEADS_DEVICE_MAX {testing.expect_value(t,head_set(b,repo(GAME),key(ADMIN),rev(u8(k)),NOW+i64(k)),Error.None)}
    testing.expect_value(t,head_set(b,repo(GAME),key(ADMIN),rev(1),NOW+SECOND),Error.None)
    testing.expect_value(t,head_set(b,repo(GAME),key(ADMIN),rev(200),NOW+SECOND),Error.None)
    refs,_=refs_read(b,repo(GAME),key(WRITER))
    for x in ([]struct{who,at:u8,stays:bool}{{ADMIN,1,true},{ADMIN,2,false},{ADMIN,3,true},{ADMIN,200,true},{WRITER,9,true}}) {
        h:=Head{key=key(x.who),target=rev(x.at)}
        _,found:=place(refs.heads[:],head_id(&h))
        testing.expectf(t,found==x.stays,"the head at %d stays at the bound: %v",x.at,found)
    }
    log,_:=audit_read(b,team_owner(TEAM),key(ADMIN),1)
    testing.expect(t,strings.contains(string(log),"backup 020000000000 ended"),"the log names the backup that went")
    testing.expect_value(t,head_set(b,repo(GAME),key(WRITER),rev(210),NOW),Error.None)
    refs,_=refs_read(b,repo(GAME),key(WRITER))
    testing.expect_value(t,len(refs.heads),HEADS_DEVICE_MAX+2)
    // One that another root reaches ends only while that root stands: a head
    // of its own, a branch or the new one, not another device's.
    covered:=[]Covered{{rev(3),rev(4)},{rev(4),rev(222)},{rev(5),rev(2)},{rev(6),rev(201)},{rev(7),rev(210)},{rev(8),rev(8)}}
    testing.expect_value(t,head_set(b,repo(GAME),key(ADMIN),rev(201),NOW,nil,covered),Error.None)
    refs,_=refs_read(b,repo(GAME),key(WRITER))
    for x in ([]struct{at:u8,stays:bool}{{3,false},{4,true},{5,false},{6,false},{7,true},{8,true},{201,true}}) {
        found:=false
        for h in refs.heads {found||=h==Head{key(ADMIN),rev(x.at),h.at}}
        testing.expectf(t,found==x.stays,"the head at %d stays: %v",x.at,found)
    }

    _,re=refs_read(b,repo(GAME),key(STRANGER))
    testing.expect_value(t,re,Error.Unauthorized)
    _,re=refs_read(b,repo(8),key(STRANGER))
    testing.expect_value(t,re,Error.Missing)
    _,re=refs_read(b,repo(8),key(READER))
    testing.expect_value(t,re,Error.Missing)
    testing.expect_value(t,repo_set_visibility(b,repo(GAME),key(ADMIN),.Public,NOW),Error.None)
    refs,re=refs_read(b,repo(GAME),{})
    testing.expect(t,re==.None && len(refs.branches)==1)
}

// Which heads a sweep ends, one row each: the head of a member never by its
// age, one a branch reaches already only while it still names that commit,
// and one of a device that left the team once it left before the time given.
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
        {"a member's a branch reached that went meanwhile",WRITER,4,NOW,true},
        {"of who left since the time given",LEFT_LATELY,5,NOW-400*DAY,true},
        {"of who left before it",LEFT_LONG_AGO,6,NOW,false},
        {"of a device the team never listed",NEVER_LISTED,7,NOW,false},
    }
    left_after:=NOW-30*DAY
    for n in ([]u8{LEFT_LATELY,LEFT_LONG_AGO}) {
        testing.expect_value(t,team_member_set(b,TEAM,key(ADMIN),{principal(n),.Reader},NOW),Error.None)
        testing.expect_value(t,team_member_remove(b,TEAM,key(ADMIN),principal(n),left_after-i64(n-LEFT_LATELY)),Error.None)
    }
    refs,held,re:=refs_load(b,repo(GAME),context.temp_allocator)
    testing.expect_value(t,re,Error.None)
    for r in rows {append(&refs.heads,Head{key(r.key),rev(r.target),r.moved})}
    testing.expect_value(t,refs_save(b,repo(GAME),&refs,held,context.temp_allocator),Error.None)

    // What the sweep found a branch to reach: one of them ended since.
    published:=[]Published{{{key(WRITER),rev(2),NOW},rev(9)},{{key(WRITER),rev(4),NOW},rev(8)},{{key(READER),rev(3),NOW},rev(9)}}
    _,made:=branch_move(b,repo(GAME),key(WRITER),"main",{},rev(9),NOW)
    testing.expect_value(t,made,Error.None)
    _,made=branch_move(b,repo(GAME),key(WRITER),"side",{},rev(8),NOW)
    testing.expect_value(t,made,Error.None)
    // The branch that reached one goes between the read of the refs and the
    // write: that head is all that holds its line now.
    m.before_put=proc(m:^Memory) {
        _,e:=branch_move(memory_backing(m),repo(GAME),key(ADMIN),"side",rev(8),{},NOW)
        testing.expect_value(m.t,e,Error.None)
    }
    m.conflicts=0
    retired,e:=heads_retire(b,repo(GAME),published,left_after)
    testing.expect(t,e==.None && m.conflicts==1,"the write was tried again")
    after,_,_:=refs_load(b,repo(GAME),context.temp_allocator)
    stay:=0
    for r in rows {
        head:=Head{key=key(r.key),target=rev(r.target)}
        _,found:=place(after.heads[:],head_id(&head))
        testing.expectf(t,found==r.stays,"the head %s: stays %v",r.what,found)
        stay+=int(r.stays)
    }
    testing.expect_value(t,retired,len(rows)-stay)
    retired,e=heads_retire(b,repo(GAME),published,left_after)
    testing.expect(t,e==.None && retired==0,"what stayed stays")
}

// A branch main does not reach goes only by force, a protected one not even so,
// and a move of main that takes both in removes the other alone.
@(test)
a_branch_goes_only_when_nothing_is_lost_with_it :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b,ok:=studio(t,&m)
    if !ok {return}
    for name,i in ([3]string{"main","release","work"}) {
        _,e:=branch_move(b,repo(GAME),key(WRITER),name,{},rev(u8(i+1)),NOW)
        testing.expect_value(t,e,Error.None)
    }
    for x in ([]struct{who:u8,name:string,protected:bool,error:Error}{
        {READER,"release",true,.Unauthorized},{WRITER,"release",true,.Unauthorized},
        {ADMIN,"none",true,.Missing},{ADMIN,"main",true,.Invalid_Argument},{ADMIN,"a\nb",true,.Invalid_Argument},
        {ADMIN,"release",true,.None},{ADMIN,"release",true,.None},
    }) {
        testing.expectf(t,branch_protect(b,repo(GAME),key(x.who),x.name,x.protected,NOW)==x.error,"%v",x)
    }
    // It moves as any other and stays protected.
    _,e:=branch_move(b,repo(GAME),key(WRITER),"release",rev(2),rev(4),NOW)
    testing.expect_value(t,e,Error.None)
    taken:=[]Branch{{name="release",target=rev(4)},{name="work",target=rev(3)}}
    _,e=branch_move(b,repo(GAME),key(WRITER),"main",rev(1),rev(5),NOW,taken=taken)
    testing.expect_value(t,e,Error.None)
    _,e=branch_move(b,repo(GAME),key(WRITER),"side",{},rev(6),NOW)
    testing.expect_value(t,e,Error.None)
    for x in ([]struct{what,name:string,expect,held:u8,alone,open:bool,error:Error}{
        {"taken in by main","work",3,0,false,false,.Moved},
        {"protected","release",4,4,false,false,.Protected},
        {"alone","side",6,6,true,false,.Unmerged},
        {"moved since, alone or not","side",3,6,true,false,.Moved},
        {"forced, or held by main","side",6,0,false,false,.None},
        {"protected no more","release",4,0,false,true,.None},
    }) {
        if x.open {testing.expect_value(t,branch_protect(b,repo(GAME),key(ADMIN),x.name,false,NOW),Error.None)}
        held,me:=branch_move(b,repo(GAME),key(WRITER),x.name,rev(x.expect),{},NOW,alone=x.alone)
        testing.expectf(t,me==x.error && held==rev(x.held),"%s: %v at %d",x.what,me,held[0])
        refs,_:=refs_read(b,repo(GAME),key(READER))
        testing.expectf(t,refs_branch(&refs,x.name)==rev(x.held),"%s: where it is",x.what)
    }
}

// The heads of a device end by its own word, or by an admin's.
@(test)
a_head_is_retired_by_its_device_or_an_admin :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b,ok:=studio(t,&m)
    if !ok {return}
    for k in 1..=4 {testing.expect_value(t,head_set(b,repo(GAME),key(WRITER),rev(u8(k)),NOW),Error.None)}
    for x in ([]struct{who,of:u8,targets:[]kai.Revision,retired,left:int,error:Error}{
        {READER,WRITER,{rev(1)},0,4,.Unauthorized},
        {STRANGER,WRITER,{rev(1)},0,4,.Unauthorized},
        {WRITER,ADMIN,{rev(1)},0,4,.Unauthorized},
        {WRITER,WRITER,{rev(1),rev(9)},1,3,.None},
        {ADMIN,ADMIN,{rev(2)},0,3,.None},
        {ADMIN,WRITER,{rev(2),rev(3)},2,1,.None},
    }) {
        retired,e:=head_retire(b,repo(GAME),key(x.who),key(x.of),x.targets,NOW)
        refs,_:=refs_kept(b,repo(GAME))
        testing.expectf(t,e==x.error && retired==x.retired && len(refs.heads)==x.left,"%v: %v, %d",x,e,retired)
    }
    log,_:=audit_read(b,team_owner(TEAM),key(ADMIN),1)
    testing.expect(t,strings.contains(string(log),"2 backups of device 020000000000 ended"))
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
        s,e:=uploads_since(b,repo(GAME),now)
        testing.expect_value(t,e,Error.None,loc)
        return s
    }
    testing.expect_value(t,since(t,b,NOW),0)
    testing.expect_value(t,upload_end(b,repo(GAME),key(WRITER)),Error.None)
    docs:=len(m.docs)
    testing.expect_value(t,upload_renew(b,repo(GAME),key(WRITER),NOW),Error.None)
    testing.expect_value(t,upload_renew(b,repo(GAME),key(ADMIN),NOW+DAY),Error.None)
    testing.expect_value(t,upload_renew(b,repo(GAME),{},NOW),Error.Invalid_Argument)
    testing.expect_value(t,len(m.docs),docs+1)
    // The oldest that goes on, whenever it was renewed, and never earlier for a renewal out of order.
    testing.expect_value(t,upload_renew(b,repo(GAME),key(WRITER),NOW+6*DAY),Error.None)
    testing.expect_value(t,upload_renew(b,repo(GAME),key(WRITER),NOW+5*DAY),Error.None)
    testing.expect_value(t,since(t,b,NOW+(6+UPLOAD_QUIET_DAYS)*DAY-1),NOW)
    // The admin's is quiet too long by then; the writer's goes on to its last day.
    testing.expect_value(t,upload_renew(b,repo(GAME),key(WRITER),NOW+12*DAY),Error.None)
    testing.expect_value(t,since(t,b,NOW+UPLOAD_DAYS*DAY-1),NOW)
    testing.expect_value(t,len(m.docs),docs+1)
    testing.expect_value(t,since(t,b,NOW+UPLOAD_DAYS*DAY),0)
    testing.expect_value(t,len(m.docs),docs)
    // One past its time begins again; one a ref names ends.
    testing.expect_value(t,upload_renew(b,repo(GAME),key(WRITER),NOW),Error.None)
    testing.expect_value(t,upload_renew(b,repo(GAME),key(WRITER),NOW+20*DAY),Error.None)
    testing.expect_value(t,since(t,b,NOW+21*DAY),NOW+20*DAY)
    testing.expect_value(t,upload_end(b,repo(GAME),key(WRITER)),Error.None)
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
        _,e:=branch_move(b,repo(GAME),key(WRITER),"main",place(n),place(n+1),NOW+i64(n))
        if !testing.expect_value(t,e,Error.None) {return}
        free_all(context.temp_allocator)
    }
    refs,re:=refs_read(b,repo(GAME),key(READER))
    testing.expect_value(t,re,Error.None)
    if !testing.expect_value(t,len(refs.moves),MOVES_MAX) {return}
    testing.expect(t,refs.moves[0]==Move{"main",place(3),place(4),key(WRITER),NOW+3,.Publish})
    testing.expect(t,refs.moves[MOVES_MAX-1]==Move{"main",place(COUNT-1),place(COUNT),key(WRITER),NOW+COUNT-1,.Publish})

    // An obliterate is an admin's and moves no branch: the journal keeps it
    // where main stands, and each object is removed once, sorted.
    two,one:=store.Hash{0=2},store.Hash{0=1}
    _,e:=obliterate(b,repo(GAME),key(WRITER),{one},NOW)
    testing.expect_value(t,e,Error.Unauthorized)
    _,e=obliterate(b,repo(GAME),key(ADMIN),{one,{}},NOW)
    testing.expect_value(t,e,Error.Invalid_Argument)
    added,oe:=obliterate(b,repo(GAME),key(ADMIN),{two,one,two},NOW+1)
    testing.expect(t,oe==.None && added==2)
    added,oe=obliterate(b,repo(GAME),key(ADMIN),{one},NOW+2)
    testing.expect(t,oe==.None && added==0)
    refs,re=refs_read(b,repo(GAME),key(WRITER))
    testing.expect_value(t,re,Error.None)
    testing.expect(t,len(refs.obliterated)==2 && refs.obliterated[0]==Obliterated{one,key(ADMIN),NOW+1} && refs.obliterated[1].object==two)
    testing.expect(t,refs.moves[MOVES_MAX-1]==Move{"main",place(COUNT),place(COUNT),key(ADMIN),NOW+1,.Obliterate})
    testing.expect_value(t,refs_branch(&refs,"main"),place(COUNT))
}

// The lines of the log of TEAM as its admin reads them, oldest first.
@(private="file")
log_lines :: proc(t:^testing.T,b:Backing) -> []Audit_Entry {
    text,e:=audit_read(b,team_owner(TEAM),key(ADMIN),int(max(u16)))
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
// the team's log: who did it, when, in which repository and what. A write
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
    testing.expect(t,made[0].by==key(ADMIN) && strings.has_prefix(made[0].what,"team studio Create") && made[3].by==key(WRITER) && made[3].repo==repo(GAME))

    Write :: struct {what:string,by,repo:u8,error:Error,run:proc(b:Backing) -> Error}
    AT :: NOW+5*SECOND
    writes:=[]Write{
        {"team studio Set",ADMIN,0,.None,proc(b:Backing) -> Error {return team_member_set(b,TEAM,key(ADMIN),{principal(20),.Reader},AT)}},
        {"",0,0,.Unauthorized,proc(b:Backing) -> Error {return team_member_set(b,TEAM,key(WRITER),{principal(20),.Admin},AT)}},
        {"team studio Remove",ADMIN,0,.None,proc(b:Backing) -> Error {return team_member_remove(b,TEAM,key(ADMIN),principal(20),AT)}},
        {"repo tools Create",WRITER,2,.None,proc(b:Backing) -> Error {return repo_create(b,key(WRITER),{id=repo(2),owner=team_owner(TEAM),name="tools"},AT)}},
        {"repo tools Set_Visibility",ADMIN,2,.None,proc(b:Backing) -> Error {return repo_set_visibility(b,repo(2),key(ADMIN),.Public,AT)}},
        {"repo tools Delete",ADMIN,2,.None,proc(b:Backing) -> Error {return repo_delete(b,repo(2),key(ADMIN),AT)}},
        {"team studio Token_Make",ADMIN,0,.None,proc(b:Backing) -> Error {return team_token_make(b,TEAM,key(ADMIN),secret(3),{.Read},"ci",AT,24*3600)}},
        {"team studio Token_Drop",ADMIN,0,.None,proc(b:Backing) -> Error {return team_token_drop(b,TEAM,key(ADMIN),secret_hash(secret(3)),AT)}},
        {"branch main made at 0a0000000000",WRITER,GAME,.None,proc(b:Backing) -> Error {
            _,e:=branch_move(b,repo(GAME),key(WRITER),"main",{},rev(1),AT,{1={0=10}})
            return e
        }},
        {"branch main moved from 0a0000000000 to 0b0000000000: push",ADMIN,GAME,.None,proc(b:Backing) -> Error {
            _,e:=branch_move(b,repo(GAME),key(ADMIN),"main",rev(1),rev(2),AT,{{0=10},{0=11}})
            return e
        }},
        {"branch dev made at 0b0000000000",WRITER,GAME,.None,proc(b:Backing) -> Error {
            _,e:=branch_move(b,repo(GAME),key(WRITER),"dev",{},rev(2),AT,{1={0=11}})
            return e
        }},
        {"branch dev removed, from 0b0000000000",WRITER,GAME,.None,proc(b:Backing) -> Error {
            _,e:=branch_move(b,repo(GAME),key(WRITER),"dev",rev(2),{},AT,{0={0=11}})
            return e
        }},
        {"",0,0,.None,proc(b:Backing) -> Error {
            _,e:=branch_move(b,repo(GAME),key(WRITER),"main",rev(2),rev(2),AT)
            return e
        }},
        {"",0,0,.Moved,proc(b:Backing) -> Error {
            _,e:=branch_move(b,repo(GAME),key(WRITER),"main",rev(1),rev(3),AT)
            return e
        }},
        {"",0,0,.Unauthorized,proc(b:Backing) -> Error {
            _,e:=branch_move(b,repo(GAME),key(READER),"main",rev(2),rev(3),AT)
            return e
        }},
        {"",0,0,.None,proc(b:Backing) -> Error {return head_set(b,repo(GAME),key(WRITER),rev(7),AT)}},
        {"",0,0,.None,proc(b:Backing) -> Error {
            _,e:=lock(b,TEAM,repo(GAME),key(WRITER),"a.scene",AT)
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
        testing.expect_value(m.t,audit(memory_backing(m),([16]u8)(TEAM),{},key(WRITER),NOW,context.temp_allocator,"the other's"),Error.None)
    }
    testing.expect_value(t,audit(b,([16]u8)(TEAM),{},key(ADMIN),NOW,context.temp_allocator,"a line\nof two\x7f"),Error.None)
    lines:=log_lines(t,b)
    testing.expect(t,m.conflicts==1 && len(lines)==count+2 && lines[count].what=="the other's" && lines[count+1].what=="a line of two ")
    count+=2

    // Past its bound the log goes on in the next segment; the full one stays as it was.
    filler:=fmt.tprintf("%d %s - filler\n",NOW,strings.repeat("ab",size_of(kai.Key),context.temp_allocator))
    name:[DOC_NAME]u8
    first:=strings.clone(audit_doc(([16]u8)(TEAM),0,name[:]),context.temp_allocator)
    held,version,ge:=b.get(b.data,first,context.temp_allocator)
    full:=strings.builder_make(context.temp_allocator)
    strings.write_bytes(&full,held)
    for strings.builder_len(full)+len(filler)<=AUDIT_SEGMENT {strings.write_string(&full,filler)}
    _,pe:=b.put(b.data,first,full.buf[:],version)
    testing.expect(t,ge==.None && pe==.None)
    testing.expect_value(t,team_member_set(b,TEAM,key(ADMIN),{principal(22),.Reader},AT),Error.None)
    numbers,_:=audit_segments(b,([16]u8)(TEAM),context.temp_allocator)
    testing.expect(t,slice.equal(numbers,[]u32{0,1}) && slice.equal(m.docs[first],full.buf[:]))
    text,re:=audit_read(b,team_owner(TEAM),key(ADMIN),2)
    testing.expect(t,re==.None && strings.has_prefix(string(text),filler) && strings.contains(string(text),"team studio Set"))

    // A read answers with whole lines within its bound, the newest ones.
    for n in 2..=4 {
        _,se:=b.put(b.data,audit_doc(([16]u8)(TEAM),u32(n),name[:]),full.buf[len(held):],{})
        testing.expect_value(t,se,Error.None)
    }
    testing.expect_value(t,team_member_remove(b,TEAM,key(ADMIN),principal(22),AT),Error.None)
    lines=log_lines(t,b)
    text,re=audit_read(b,team_owner(TEAM),key(ADMIN),int(max(u16)))
    testing.expect(t,re==.None && len(text)<=AUDIT_READ_MAX && len(text)>AUDIT_READ_MAX-len(filler)-128 && strings.has_prefix(lines[len(lines)-1].what,"team studio Remove"))
    numbers,_=audit_segments(b,([16]u8)(TEAM),context.temp_allocator)
    testing.expect(t,slice.equal(numbers,[]u32{0,1,2,3,4}))

    _,re=audit_read(b,team_owner(TEAM),key(WRITER),10)
    testing.expect_value(t,re,Error.Unauthorized)
    _,re=audit_read(b,team_owner(TEAM),key(STRANGER),10)
    testing.expect_value(t,re,Error.Unauthorized)
    _,re=audit_read(b,team_owner(TEAM),key(ADMIN),0)
    testing.expect_value(t,re,Error.Invalid_Argument)
    _,re=audit_read(b,team_owner({0=8}),key(ADMIN),10)
    testing.expect_value(t,re,Error.Unauthorized)
}

// A line of a log that is not one is no entry: cut, with a field that does
// not read, with nothing done or with bytes no text has; changed anywhere it
// is refused or reads as some line, never past its end.
@(test)
hostile_log_lines_are_refused :: proc(t:^testing.T) {
    KEY :: "0100000000000000000000000000000000000000000000000000000000000000"
    REPO :: "02000000000000000000000000000000"
    good:="1000 "+KEY+" "+REPO+" branch main moved"
    entry,ok:=audit_parse(good)
    testing.expect(t,ok && entry==Audit_Entry{1000,key(1),repo(2),"branch main moved"})
    entry,ok=audit_parse("0 "+KEY+" - made the team")
    testing.expect(t,ok && entry.repo=={} && entry.what=="made the team")
    for cut in 0..<len(good)-len("branch main moved") {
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
        testing.expect_value(m.t,repo_create(memory_backing(m),key(WRITER),{id=repo(2),owner=team_owner(TEAM),name="tools"},NOW),Error.None)
    }
    testing.expect_value(t,team_member_set(b,TEAM,key(ADMIN),{principal(20),.Reader},NOW),Error.None)
    testing.expect_value(t,m.conflicts,1)
    o,_:=team_read(b,TEAM)
    catalog,_:=catalog_read(b)
    testing.expect(t,len(o.members)==4 && len(catalog.repos)==2)

    testing.expect_value(t,team_invite_make(b,TEAM,key(ADMIN),{id={0=1},hash=secret_hash(secret(1)),role=.Reader,max_uses=1,expires=NOW+3600*SECOND},NOW),Error.None)
    m.before_put=proc(m:^Memory) {
        _,e:=team_invite_redeem(memory_backing(m),TEAM,key(31),secret_hash(secret(1)),NOW+SECOND)
        testing.expect_value(m.t,e,Error.None)
    }
    _,e:=team_invite_redeem(b,TEAM,key(32),secret_hash(secret(1)),NOW+SECOND)
    testing.expect_value(t,e,Error.Missing)
    o,_=team_read(b,TEAM)
    first:=team_role(&o,principal(31))!=.None
    second:=team_role(&o,principal(32))!=.None
    testing.expect(t,first && !second)

    _,e=branch_move(b,repo(GAME),key(WRITER),"main",{},rev(1),NOW)
    testing.expect_value(t,e,Error.None)
    m.before_put=proc(m:^Memory) {
        _,e:=branch_move(memory_backing(m),repo(GAME),key(ADMIN),"main",rev(1),rev(3),NOW)
        testing.expect_value(m.t,e,Error.None)
    }
    held:kai.Revision
    held,e=branch_move(b,repo(GAME),key(WRITER),"main",rev(1),rev(2),NOW)
    testing.expect(t,e==.Moved && held==rev(3))

    // Of the branches main takes in, one published to meanwhile stays.
    for name,i in ([]string{"done","more"}) {
        _,e=branch_move(b,repo(GAME),key(WRITER),name,{},rev(20+u8(i)),NOW)
        testing.expect_value(t,e,Error.None)
    }
    m.before_put=proc(m:^Memory) {
        _,e:=branch_move(memory_backing(m),repo(GAME),key(ADMIN),"more",rev(21),rev(22),NOW)
        testing.expect_value(m.t,e,Error.None)
    }
    held,e=branch_move(b,repo(GAME),key(WRITER),"main",rev(3),rev(4),NOW,taken={{name="done",target=rev(20)},{name="more",target=rev(21)}})
    refs,_:=refs_kept(b,repo(GAME))
    last:=refs.moves[len(refs.moves)-1]
    testing.expectf(t,e==.None && refs_branch(&refs,"done")=={} && refs_branch(&refs,"more")==rev(22) && last.name=="done" && last.from==rev(20) && last.why==.Merge,"%v %v",e,refs.branches)

    m.before_put=proc(m:^Memory) {
        _,e:=lock(memory_backing(m),TEAM,repo(GAME),key(ADMIN),"a.scene",NOW)
        testing.expect_value(m.t,e,Error.None)
    }
    holder:kai.Key
    holder,e=lock(b,TEAM,repo(GAME),key(WRITER),"a.scene",NOW)
    testing.expect(t,e==.Locked && holder==key(ADMIN))

    // A document that never stops changing is given up, not waited on.
    busy :: proc(m:^Memory) {
        m.writes+=1
        for name in m.versions {m.versions[name]=m.writes}
        m.before_put=busy
    }
    m.before_put=busy
    testing.expect_value(t,team_member_set(b,TEAM,key(ADMIN),{principal(21),.Reader},NOW),Error.Busy)
    m.before_put=nil
    // So is the removal of a repository's documents, after as many tries as any write.
    testing.expect_value(t,repo_delete(b,repo(GAME),key(ADMIN),NOW),Error.None)
    tried:=m.conflicts
    m.before_put=busy
    testing.expect_value(t,repo_forget(b,repo(GAME)),Error.Busy)
    m.before_put=nil
    testing.expect_value(t,m.conflicts-tried,UPDATE_TRIES)
    testing.expect_value(t,repo_forget(b,repo(GAME)),Error.None)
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
    held,e:=lock(b,TEAM,repo(GAME),writer,"levels/a.scene",NOW)
    testing.expect(t,e==.None && held==writer)
    held,e=lock(b,TEAM,repo(GAME),admin,"levels/a.scene",NOW+SECOND)
    testing.expect(t,e==.Locked && held==writer)
    writes:=m.writes
    held,e=lock(b,TEAM,repo(GAME),writer,"levels/a.scene",NOW+400*24*3600*SECOND)
    testing.expect(t,e==.None && held==writer && m.writes==writes,"its holder has it still, and nothing is written")
    held,e=lock(b,TEAM,repo(GAME),admin,"levels/a.scene",NOW+800*24*3600*SECOND)
    testing.expect(t,e==.Locked && held==writer,"no time frees it")
    held,e=lock(b,TEAM,repo(GAME),writer,"levels/b.scene",NOW+2*SECOND)
    testing.expect_value(t,e,Error.None)
    refs,re:=refs_read(b,repo(GAME),key(READER))
    testing.expect(t,re==.None && len(refs.locks)==2 && refs.locks[0].path=="levels/a.scene" && refs.locks[0].kind==.Taken && refs.locks[0].at==NOW)
    testing.expect(t,len(refs.locks[0].holders)==1 && refs.locks[0].holders[0]==writer && refs.locks[0].by==writer && refs.locks[1].at==NOW+2*SECOND)

    dropped,de:=lock_drop(b,repo(GAME),admin,{"levels/a.scene","levels/b.scene","levels/none"},NOW)
    testing.expect(t,de==.None && dropped==0,"an admin drops another's lock only with force")
    dropped,de=lock_drop(b,repo(GAME),writer,{"levels/a.scene"},NOW,true)
    testing.expect_value(t,de,Error.Unauthorized)
    dropped,de=lock_drop(b,repo(GAME),key(READER),{"levels/a.scene"},NOW)
    testing.expect_value(t,de,Error.Unauthorized)
    dropped,de=lock_drop(b,repo(GAME),writer,{"levels/a.scene","levels/none"},NOW)
    testing.expect(t,de==.None && dropped==1)
    held,e=lock(b,TEAM,repo(GAME),admin,"levels/b.scene",NOW+3*SECOND,true)
    testing.expect(t,e==.None && held==admin,"an admin takes it over")
    held,e=lock(b,TEAM,repo(GAME),writer,"levels/a.scene",NOW+3*SECOND)
    lines:=len(log_lines(t,b))
    dropped,de=lock_drop(b,repo(GAME),admin,{"levels/a.scene","levels/b.scene"},NOW+4*SECOND,true)
    testing.expect(t,de==.None && dropped==2)
    logged:=log_lines(t,b)
    testing.expect(t,len(logged)==lines+1 && logged[lines].what=="lock of levels/a.scene dropped","an admin's drop of another's lock is in the log, of its own not")
    refs,re=refs_read(b,repo(GAME),writer)
    testing.expect(t,re==.None && len(refs.locks)==0)

    // A lock under another's lock, or over one, is refused.
    held,e=lock(b,TEAM,repo(GAME),writer,"art",NOW)
    testing.expect(t,e==.None && held==writer)
    held,e=lock(b,TEAM,repo(GAME),admin,"art/hero.mesh",NOW)
    testing.expect(t,e==.Locked && held==writer,"a folder's lock holds what is under it")
    held,e=lock(b,TEAM,repo(GAME),writer,"art/hero.mesh",NOW)
    testing.expect(t,e==.None && held==writer)
    held,e=lock(b,TEAM,repo(GAME),admin,"levels/x/a.scene",NOW)
    held,e=lock(b,TEAM,repo(GAME),writer,"levels",NOW)
    testing.expect(t,e==.Locked && held==admin,"no folder is locked over another's file")

    for path in ([]string{"","/a","a/","a//b","a/../b","./a","a\\b","a\x01b"}) {
        _,e=lock(b,TEAM,repo(GAME),writer,path,NOW)
        testing.expectf(t,e==.Invalid_Argument,"%q: %v",path,e)
    }
    _,e=lock(b,TEAM,repo(8),writer,"a",NOW)
    testing.expect_value(t,e,Error.Missing)
    // A lock is checked against where main is: one checked against another place is told it moved.
    _,e=lock_set(b,repo(GAME),writer,{path="b",kind=.Taken,holders={writer}},NOW,main=rev(5))
    testing.expect_value(t,e,Error.Moved)
    // A lock names its taker alone, and no role.
    for h in ([]Lock{{path="b",kind=.Taken,holders={admin}},{path="b",kind=.Taken},{path="b",kind=.Taken,min_role=.Writer,holders={writer}}}) {
        _,e=lock_set(b,repo(GAME),writer,h,NOW)
        testing.expectf(t,e==.Invalid_Argument,"%v: %v",h,e)
    }
}

// A locked path moves only with its holder: a move of a branch that
// changes a path another locked, or a protected one its mover may not change,
// is refused with that lock and changes nothing; its holder's move goes, and
// drops its locks of the paths it changed, and only those.
@(test)
a_locked_path_moves_only_with_its_holder :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b,ok:=studio(t,&m)
    if !ok {return}
    writer,admin:=key(WRITER),key(ADMIN)
    _,e:=branch_move(b,repo(GAME),admin,"main",{},rev(1),NOW,changed={"art/hero.mesh"})
    testing.expect_value(t,e,Error.None)
    for path in ([]string{"art/hero.mesh","art/tree.mesh","levels/a.scene"}) {
        _,e=lock(b,TEAM,repo(GAME),writer,path,NOW)
        testing.expect_value(t,e,Error.None)
    }
    for x in ([]struct {path:string,against:string} {{"art/hero.mesh","art/hero.mesh"},{"art/tree.mesh/x","art/tree.mesh"}}) {
        stands:Lock
        held,me:=branch_move(b,repo(GAME),admin,"main",rev(1),rev(2),NOW,changed={"a.txt",x.path},stands=&stands)
        testing.expectf(t,me==.Locked && held==rev(1) && stands.path==x.against && lock_holder(&stands)==writer,"%s: %v at %s",x.path,me,stands.path)
    }
    refs,_,_:=refs_load(b,repo(GAME),context.temp_allocator)
    testing.expect(t,refs_branch(&refs,"main")==rev(1) && len(refs.locks)==3,"a refused move changes nothing")
    // Who changes no locked path moves it.
    _,e=branch_move(b,repo(GAME),admin,"main",rev(1),rev(2),NOW,changed={"a.txt","art"})
    testing.expect_value(t,e,Error.None)
    // A side branch leaves main's version as it was, which is what a lock is of.
    _,e=branch_move(b,repo(GAME),writer,"side",{},rev(3),NOW,changed={"art/hero.mesh","b.txt"})
    testing.expect_value(t,e,Error.None)
    refs,_,_=refs_load(b,repo(GAME),context.temp_allocator)
    testing.expect(t,refs_branch(&refs,"side")==rev(3) && len(refs.locks)==3,"a publish to another branch than main lets no lock go")
    // The holder's publish drops the locks of what it changed, and keeps the rest.
    _,e=branch_move(b,repo(GAME),writer,"main",rev(2),rev(3),NOW,changed={"art/hero.mesh","b.txt"})
    testing.expect_value(t,e,Error.None)
    refs,_,_=refs_load(b,repo(GAME),context.temp_allocator)
    if !testing.expect_value(t,len(refs.locks),2) {return}
    testing.expect(t,refs.locks[0].path=="art/tree.mesh" && refs.locks[1].path=="levels/a.scene","only the paths published are let go")
    _,e=branch_move(b,repo(GAME),admin,"main",rev(3),rev(4),NOW,changed={"art/hero.mesh"})
    testing.expect_value(t,e,Error.None)
}

// An admin protects a path: who changes it, by role or by key, until an admin
// ends it. No publish does, and a lock under it is taken only by who may
// change it.
@(test)
a_protected_path_stays_across_publishes :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b,ok:=studio(t,&m)
    if !ok {return}
    writer,admin,reader:=key(WRITER),key(ADMIN),key(READER)
    testing.expect_value(t,team_member_set(b,TEAM,admin,{principal(4),.Writer},NOW),Error.None)
    maps:=Lock{path="maps",kind=.Protected,min_role=.Admin,holders={writer}}
    _,e:=lock_set(b,repo(GAME),writer,maps,NOW)
    testing.expect_value(t,e,Error.Unauthorized)
    stands:Lock
    stands,e=lock_set(b,repo(GAME),admin,maps,NOW)
    testing.expect(t,e==.None && stands.by==admin && stands.kind==.Protected)
    logged:=log_lines(t,b)
    testing.expect_value(t,logged[len(logged)-1].what,"protected path maps: admins and up, 020000000000")
    // Its holder publishes under it as often as it likes, and it stays protected.
    at:=kai.Revision{}
    for n in u8(1)..=3 {
        _,e=branch_move(b,repo(GAME),writer,"main",at,rev(n),NOW,changed={"maps/a.scene"})
        testing.expectf(t,e==.None,"publish %d: %v",n,e)
        at=rev(n)
    }
    _,e=branch_move(b,repo(GAME),admin,"main",at,rev(4),NOW,changed={"maps/b/c.scene"})
    testing.expect_value(t,e,Error.None)
    at=rev(4)
    _,e=branch_move(b,repo(GAME),key(4),"main",at,rev(5),NOW,changed={"maps/a.scene"},stands=&stands)
    testing.expect(t,e==.Locked && stands.path=="maps" && lock_holder(&stands)==admin,"who may not change it is refused")
    refs,_:=refs_read(b,repo(GAME),reader)
    testing.expect(t,len(refs.locks)==1 && refs.locks[0].kind==.Protected,"no publish ends it")
    // A lock under it is its writers' alone, and one on its path nobody's.
    holder:kai.Key
    holder,e=lock(b,TEAM,repo(GAME),key(4),"maps/a.scene",NOW)
    testing.expect(t,e==.Locked && holder==admin)
    holder,e=lock(b,TEAM,repo(GAME),writer,"maps/a.scene",NOW)
    testing.expect(t,e==.None && holder==writer)
    holder,e=lock(b,TEAM,repo(GAME),writer,"maps",NOW)
    testing.expect(t,e==.Locked && holder==admin)
    // An admin changes it, or drops it; a writer does not.
    stands,e=lock_set(b,repo(GAME),admin,{path="maps",kind=.Protected,min_role=.Writer},NOW+SECOND)
    testing.expect(t,e==.None && stands.min_role==.Writer && len(stands.holders)==0)
    count,de:=lock_drop(b,repo(GAME),writer,{"maps"},NOW)
    testing.expect(t,de==.None && count==0)
    count,de=lock_drop(b,repo(GAME),admin,{"maps"},NOW)
    testing.expect(t,de==.None && count==1)
    // Its holders are keys, sorted and each once.
    for holders in ([][]kai.Key{{key(4),writer},{writer,writer},{{}}}) {
        _,e=lock_set(b,repo(GAME),admin,{path="maps",kind=.Protected,holders=holders},NOW)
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
sample_team :: proc() -> (o:Team) {
    o={id=TEAM,handle="studio",name="Studio",maker=principal(1),cache_policy=.Tokens_Only}
    a:=context.temp_allocator
    o.members=make([dynamic]Team_Member,a)
    append(&o.members,Team_Member{principal(1),.Admin},Team_Member{principal(2),.Writer},Team_Member{principal(3),.Reader})
    o.departed=make([dynamic]Departed,a)
    append(&o.departed,Departed{principal(7),NOW},Departed{principal(8),NOW})
    o.invites=make([dynamic]Invite,a)
    append(&o.invites,Invite{id={0=1},hash=secret(1),role=.Reader,by=principal(1),expires=NOW})
    o.tokens=make([dynamic]Token,a)
    append(&o.tokens,Token{secret(2),{.Read},principal(1),NOW,"ci"})
    return
}

@(private="file")
sample_refs :: proc() -> (r:Refs) {
    a:=context.temp_allocator
    r=refs_make(a)
    append(&r.branches,Branch{"dev",rev(1),key(1),NOW,true},Branch{"main",rev(2),key(2),NOW,false})
    append(&r.heads,Head{key(1),rev(3),NOW},Head{key(2),rev(4),NOW})
    append(&r.locks,Lock{"a.scene",.Taken,.None,key(1),NOW,slice.clone([]kai.Key{key(1)},a)},Lock{"b",.Protected,.Writer,key(1),NOW,slice.clone([]kai.Key{key(2),key(3)},a)},Lock{"c",.Protected,.Admin,key(1),NOW,nil})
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

@(private="file")
sample_artifacts :: proc() -> (a:Artifacts) {
    a.records=make([dynamic]Artifact_Record,context.temp_allocator)
    append(&a.records,Artifact_Record{rev(1),"linux","",{0=1},5,key(1),NOW,0,0},
                      Artifact_Record{rev(2),"mac","debug",{0=2},0,key(2),NOW+SECOND,3,14})
    return
}

@(private="file")
artifacts_reads :: proc(doc:[]u8) -> Error {
    _,e:=artifacts_of_bytes(doc)
    return e
}

// A team's document read as a server reads it, with its rules: its id, an admin.
@(private="file")
team_reads :: proc(doc:[]u8) -> Error {
    hostile:Memory
    defer {
        delete(hostile.docs)
        delete(hostile.versions)
    }
    name:[DOC_NAME]u8
    hostile.docs[doc_name("team",TEAM)]=doc
    hostile.versions[doc_name("team",TEAM)]=1
    _,e:=team_read(memory_backing(&hostile),TEAM)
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
// changed anywhere; none reads past its end or becomes a team with no admin,
// with the server as a member, a role for who is no member, a lock of two, or
// a list out of order.
@(test)
hostile_documents_are_refused :: proc(t:^testing.T) {
    counts:=size_of(Doc_Head)+16+8+8+16+1
    hostile(t,"team",sample_team,team_encode,team_reads,counts,1,[]Fault(Team){
        {"another team's id",proc(o:^Team) {o.id=kai.Team_Id{0=8}}},
        {"no admin",proc(o:^Team) {o.members[0].role=.Writer}},
        {"a cache policy it does not know",proc(o:^Team) {o.cache_policy=Cache_Policy(9)}},
        {"a member of no key",proc(o:^Team) {o.members[0].user={}}},
        {"a member's role it does not know",proc(o:^Team) {o.members[1].role=kai.Role(9)}},
        {"a member twice",proc(o:^Team) {o.members[2].user=o.members[1].user}},
        {"a member among who left",proc(o:^Team) {o.departed[0].user=principal(3)}},
        {"who left twice",proc(o:^Team) {o.departed[1].user=o.departed[0].user}},
        {"who left with no id",proc(o:^Team) {o.departed[0].user={}}},
        {"an invalid handle",proc(o:^Team) {o.handle="a/b"}},
        {"an invite's role it does not know",proc(o:^Team) {o.invites[0].role=kai.Role(4)}},
        {"a token of no scope",proc(o:^Team) {o.tokens[0].scopes={}}},
        {"a token's scope it does not know",proc(o:^Team) {o.tokens[0].scopes=transmute(Scopes)u8(0x80)}},
    })
    hostile(t,"refs",sample_refs,refs_encode,refs_reads,size_of(Doc_Head),5,[]Fault(Refs){
        {"a branch nobody moved",proc(r:^Refs) {r.branches[0].by={}}},
        {"a branch nowhere",proc(r:^Refs) {r.branches[0].target={}}},
        {"a branch's name with a line end",proc(r:^Refs) {r.branches[0].name="a\nb"}},
        {"its branches out of order",proc(r:^Refs) {slice.swap(r.branches[:],0,1)}},
        {"a branch twice",proc(r:^Refs) {r.branches[1].name=r.branches[0].name}},
        {"a head of no key",proc(r:^Refs) {r.heads[0].key={}}},
        {"a head nowhere",proc(r:^Refs) {r.heads[0].target={}}},
        {"its heads out of order",proc(r:^Refs) {slice.swap(r.heads[:],0,1)}},
        {"a head twice",proc(r:^Refs) {r.heads[1]=r.heads[0]}},
        {"a lock of two holders",proc(r:^Refs) {r.locks[0].holders=r.locks[1].holders}},
        {"a lock of no holder",proc(r:^Refs) {r.locks[0].holders=nil}},
        {"a lock with a least role",proc(r:^Refs) {r.locks[0].min_role=.Writer}},
        {"a lock of a kind it does not know",proc(r:^Refs) {r.locks[1].kind=Lock_Kind(2)}},
        {"a lock's least role it does not know",proc(r:^Refs) {r.locks[1].min_role=kai.Role(4)}},
        {"a lock nobody set",proc(r:^Refs) {r.locks[1].by={}}},
        {"a lock of a path that names no file",proc(r:^Refs) {r.locks[1].path="b//c"}},
        {"a lock's holders out of order",proc(r:^Refs) {slice.swap(r.locks[1].holders,0,1)}},
        {"a holder twice",proc(r:^Refs) {r.locks[1].holders[1]=r.locks[1].holders[0]}},
        {"a holder of no key",proc(r:^Refs) {r.locks[1].holders[0]={}}},
        {"its locks out of order",proc(r:^Refs) {slice.swap(r.locks[:],1,2)}},
        {"a path locked twice",proc(r:^Refs) {r.locks[2].path=r.locks[1].path}},
        {"a move from where it goes",proc(r:^Refs) {r.moves[1].to=r.moves[1].from}},
        {"an obliterate that moved a branch",proc(r:^Refs) {r.moves[2].to=rev(1)}},
        {"a move nobody made",proc(r:^Refs) {r.moves[0].by={}}},
        {"a move of a reason it does not know",proc(r:^Refs) {r.moves[0].why=Move_Why(4)}},
        {"a move of no branch",proc(r:^Refs) {r.moves[0].name=""}},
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
    hostile(t,"artifacts",sample_artifacts,artifacts_encode,artifacts_reads,size_of(Doc_Head),1,[]Fault(Artifacts){
        {"a build of no commit",proc(a:^Artifacts) {a.records[0].commit={}}},
        {"a build of no bytes",proc(a:^Artifacts) {a.records[0].digest={}}},
        {"a build of a size below zero",proc(a:^Artifacts) {a.records[0].size=-1}},
        {"a build nobody recorded",proc(a:^Artifacts) {a.records[1].by={}}},
        {"a build of no platform",proc(a:^Artifacts) {a.records[1].platform=""}},
        {"a label with a line break",proc(a:^Artifacts) {a.records[1].label="a\nb"}},
    })

    // What the samples say is what reads back.
    o:=sample_team()
    w:=team_encode(&o,context.temp_allocator)
    back,e:=team_of_bytes(w.data[:])
    testing.expect(t,e==.None && back.cache_policy==.Tokens_Only && back.maker==principal(ADMIN) && len(back.departed)==2 && len(back.members)==3)
    r:=sample_refs()
    rw:=refs_encode(&r,context.temp_allocator)
    refs,re:=refs_of_bytes(rw.data[:])
    testing.expect(t,re==.None && len(refs.locks)==3 && refs.locks[1].kind==.Protected && len(refs.locks[1].holders)==2 && len(refs.moves)==3 && refs.moves[1]==r.moves[1] && refs.obliterated[1]==r.obliterated[1])
    u:=sample_uploads()
    uw:=uploads_encode(&u,context.temp_allocator)
    ub,ue:=uploads_bytes(&u)
    uploads,de:=uploads_of_bytes(uw.data[:])
    testing.expect(t,ue==.None && de==.None && slice.equal(ub,uw.data[:]) && slice.equal(uploads.uploads[:],u.uploads[:]))
}

// Records stay as long as they say: a number of the newest of their platform
// and label, or a number of days. One of the same build takes the place of
// the one before it, and only who may writes or reads them.
@(test)
builds_are_recorded_by_commit :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b,ready:=studio(t,&m)
    if !ready {return}
    REPO :: kai.Repo_Id{0=GAME}
    Made :: struct {commit:u8,platform,label:string,keep_count,keep_days:u16,day:i64}
    for c in ([]struct {name:string,made:[]Made,day:i64,left:[]u8}{
        {"no bound",{{1,"mac","",0,0,0},{2,"mac","",0,0,0}},9999,{1,2}},
        {"the newest two",{{1,"mac","",2,0,0},{2,"mac","",2,0,0},{3,"mac","",2,0,0}},0,{2,3}},
        {"of each platform and label",{{1,"mac","",1,0,0},{2,"linux","",1,0,0},{3,"mac","debug",1,0,0},{4,"mac","",1,0,0}},0,{2,3,4}},
        {"one kept for ever among them",{{1,"mac","",0,0,0},{2,"mac","",1,0,0},{3,"mac","",1,0,0}},0,{1,3}},
        {"days",{{1,"mac","",0,3,0},{2,"mac","",0,3,2}},3,{2}},
        {"the same build again",{{1,"mac","",0,0,0},{2,"mac","",0,0,0},{1,"mac","",0,0,1}},1,{2,1}},
    }) {
        for x in c.made {
            r:=Artifact_Record{commit=rev(x.commit),platform=x.platform,label=x.label,digest={0=1},size=1,keep_count=x.keep_count,keep_days=x.keep_days}
            testing.expect_value(t,artifact_set(b,REPO,key(ADMIN),r,NOW+x.day*DAY),Error.None)
        }
        found,e:=artifact_list(b,REPO,key(ADMIN),{},"","",NOW+c.day*DAY)
        testing.expect_value(t,e,Error.None)
        ok:=len(found.records)==len(c.left)
        if ok {
            for n,i in c.left {ok&&=found.records[i].commit==rev(n) && found.records[i].by==key(ADMIN)}
        }
        testing.expectf(t,ok,"%s: %v",c.name,found.records[:])
        // A sweep takes out what a list no longer shows.
        _,xe:=artifacts_expire(b,REPO,NOW+c.day*DAY)
        kept,ke:=artifacts_kept(b,REPO)
        testing.expect(t,xe==.None && ke==.None && len(kept.records)==len(c.left))
        for x in c.made {_,_=artifact_drop(b,REPO,key(ADMIN),rev(x.commit),"","")}
        kept,ke=artifacts_kept(b,REPO)
        testing.expect(t,ke==.None && len(kept.records)==0)
    }
    r:=Artifact_Record{commit=rev(1),platform="mac",digest={0=1}}
    stranger:=key(STRANGER)
    testing.expect_value(t,artifact_set(b,REPO,stranger,r,NOW),Error.Unauthorized)
    testing.expect_value(t,artifact_set(b,REPO,stranger,r,NOW,scoped=true),Error.None)
    testing.expect_value(t,artifact_set(b,{0=8},stranger,r,NOW,scoped=true),Error.Missing)
    _,le:=artifact_list(b,REPO,stranger,{},"","",NOW)
    testing.expect_value(t,le,Error.Unauthorized)
    testing.expect_value(t,artifact_set(b,REPO,key(READER),r,NOW),Error.Unauthorized)
    _,le=artifact_list(b,REPO,key(READER),{},"","",NOW)
    testing.expect_value(t,le,Error.None)
    _,de:=artifact_drop(b,REPO,stranger,rev(1),"","")
    testing.expect_value(t,de,Error.Unauthorized)
    // Past the bound a build that would be kept is refused, and one that ends another's time is not.
    full:=Artifacts{records=make([dynamic]Artifact_Record,context.temp_allocator)}
    for i in 0..<ARTIFACTS_MAX {
        append(&full.records,Artifact_Record{commit={0=u8(i),1=u8(i>>8),2=1},platform="mac",digest={0=1},by=stranger,created_at=NOW,keep_days=i==0?1:0})
    }
    _,v,_:=artifacts_load(b,REPO,context.temp_allocator)
    testing.expect_value(t,artifacts_save(b,REPO,&full,v,context.temp_allocator),Error.None)
    r.commit=rev(1)
    testing.expect_value(t,artifact_set(b,REPO,key(ADMIN),r,NOW),Error.Too_Large)
    testing.expect_value(t,artifact_set(b,REPO,key(ADMIN),r,NOW+DAY),Error.None)
}

@(test)
passkey_catalog_recovery_and_last_credential :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b:=memory_backing(&m)
    u:=User{id=principal(27),handle="alice",name="Alice"}
    p:=Passkey{id={0,1,255},public_key={1,2,3},name="First",sign_count=7}
    other:=Passkey{id={0,2,255},public_key={4,5,6},name="Second"}
    testing.expect_value(t,user_create_passkey(b,u,p,secret(1),1),Error.None)
    testing.expect_value(t,user_create_passkey(b,{id=principal(8),handle="bob",name="Bob"},p,secret(2),1),Error.Exists)
    testing.expect_value(t,user_passkey_remove(b,u.id,p.id,1),Error.Last_Admin)
    testing.expect_value(t,user_device_attach_as(b,u.id,key(7),"Desktop",2),Error.None)
    testing.expect_value(t,user_device_revoke_as(b,u.id,key(7),3),Error.None)
    testing.expect_value(t,user_passkey_remove(b,u.id,p.id,4),Error.Last_Admin)
    testing.expect_value(t,user_recovery_set(b,u.id,{},5),Error.Invalid_Argument)
    testing.expect_value(t,user_recovery_set(b,{},secret(1),6),Error.Invalid_Argument)
    held,e:=user_read(b,u.id)
    if !testing.expect(t,e==.None && len(held.passkeys)==1) {return}
    testing.expect_value(t,held.passkeys[0].sign_count,u32(7))
    doc,_:=user_bytes(&held)
    for i in 0..<len(doc) {
        _,err:=user_of_bytes(doc[:i])
        testing.expect_value(t,err,Error.Corrupt)
    }
    testing.expect_value(t,user_recover_passkey(b,"Alice",secret(3),other,secret(2),7),Error.Unauthorized)
    testing.expect_value(t,user_recover_passkey(b,"Alice",secret(1),other,secret(2),8),Error.None)
    testing.expect_value(t,user_recover_passkey(b,"Alice",secret(1),p,secret(3),9),Error.Unauthorized)
    c,_:=catalog_read(b)
    _,old:=catalog_passkey(&c,p.id)
    actor,ok:=catalog_passkey(&c,other.id)
    testing.expect(t,!old && ok && actor==u.id)
    testing.expect_value(t,user_device_attach_as(b,u.id,key(8),"Laptop",10),Error.None)
    testing.expect_value(t,user_passkey_remove(b,u.id,other.id,11),Error.None)
    testing.expect_value(t,user_device_revoke_as(b,u.id,key(8),12),Error.Last_Admin)
    testing.expect_value(t,team_create(b,TEAM,"work","Work",key(8),13),Error.None)
    testing.expect_value(t,repo_create_as(b,u.id,{id=repo(9),owner=team_owner(TEAM),name="test"},14),Error.None)
}

@(test)
passkey_upgrade_legacy_user_and_catalog :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b:=memory_backing(&m)
    id:=principal(15)
    u:=User{id=id,handle="guest",name="Guest",devices=make([dynamic]Device,context.temp_allocator)}
    append(&u.devices,Device{key=key(15),name="PC"})
    wire,_:=user_wire_bytes(&u)
    testing.expect(t,wire[6]==1 && wire[7]==0)
    _,e:=b.put(b.data,doc_name("user",id),wire,{})
    testing.expect_value(t,e,Error.None)
    w:=doc_begin(.Catalog,1,context.temp_allocator)
    kai.write_value(&w,u64le(1))
    kai.write_value(&w,u32le(1))
    kai.write_sized(&w,u.handle)
    kai.write_value(&w,user_owner(id))
    kai.write_value(&w,u32le(0))
    kai.write_value(&w,u32le(1))
    kai.write_value(&w,key(15))
    kai.write_value(&w,id)
    kai.write_value(&w,u32le(0))
    kai.write_value(&w,Doc_Kind.None)
    testing.expect_value(t,save(b,"catalog",&w,{}),Error.None)
    testing.expect_value(t,user_of(b,key(15)),id)
    p:=Passkey{id={1},public_key={1},name="Phone"}
    testing.expect_value(t,user_passkey_add(b,id,p,1),Error.None)
    upgraded,ue:=user_read(b,id)
    testing.expect(t,ue==.None && len(upgraded.passkeys)==1 && len(upgraded.devices)==1)
    after,_:=user_wire_bytes(&upgraded)
    testing.expect(t,bytes.equal(wire,after))
}

@(test)
passkey_recovery_rechecks_hash_after_cas_conflict :: proc(t:^testing.T) {
    m:=Memory{t=t}
    defer memory_destroy(&m)
    b:=memory_backing(&m)
    id:=principal(1)
    first:=Passkey{id={1},public_key={1},name="Phone"}
    testing.expect_value(t,user_create_passkey(b,{id=id,handle="a",name="A"},first,secret(1),1),Error.None)
    m.before_put=proc(m:^Memory) {
        winner:=Passkey{id={2},public_key={2},name="PC"}
        testing.expect_value(m.t,user_recover_passkey(memory_backing(m),"a",secret(1),winner,secret(2),2),Error.None)
    }
    testing.expect_value(t,user_recover_passkey(b,"a",secret(1),first,secret(3),3),Error.Unauthorized)
    c,e:=catalog_read(b)
    testing.expect(t,e==.None && m.conflicts==1 && len(c.passkey_owner)==1 && c.passkey_owner["\x02"]==id)
}

@(test)
passkey_index_allocation_failure :: proc(t:^testing.T) {
    fail :: proc(data:rawptr,mode:runtime.Allocator_Mode,size,alignment:int,old:rawptr,old_size:int,
                 loc:=#caller_location) -> ([]byte,runtime.Allocator_Error) {
        return nil,.Out_Of_Memory
    }
    a:=runtime.Allocator{procedure=fail}
    c:=Catalog{passkey_owner=make(map[string]kai.Principal_Id,a)}
    testing.expect_value(t,index_passkey(&c,"credential",principal(1)),Error.Out_Of_Memory)
    testing.expect_value(t,len(c.passkey_owner),0)
    c.passkey_owner=make(map[string]kai.Principal_Id,context.temp_allocator)
    testing.expect_value(t,index_passkey(&c,"credential",principal(1)),Error.None)
    w:=catalog_encode(&c)
    body,e:=body_of(w.data[:],.Catalog)
    if !testing.expect_value(t,e,Error.None) {return}
    _,e=catalog_decode(body,a,2)
    testing.expect_value(t,e,Error.Out_Of_Memory)
}
