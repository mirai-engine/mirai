package hub

import "core:crypto"
import "core:mem"
import "core:net"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:store"

// What the server answers of its authority: an org, its members,
// repositories, invites and tokens, where a repository's refs are and who
// holds which file, and the members it introduces to one another.

// Where one member meets another, of: the address and port the server sees
// its connection come from, which is the one its router gave the port it
// meets from; or, when the server sees both at one address (two machines
// behind one router, two processes of one machine), the address and port of
// its own network it named; a member on the server's machine is met where the
// other reaches the server, at the port it named.
@(private)
meet_place :: proc(of:^kai.Conn,named:[4]u8,port:u16,to:^kai.Conn) -> (ip:[4]u8,at:u16le) {
    seen,_:=of.remote.address.(net.IP4_Address)
    other,_:=to.remote.address.(net.IP4_Address)
    own:=named[0]==10 || named[0]==127 || named[0]==192 && named[1]==168 || named[0]==172 && named[1]&0xf0==16 || named[0]==169 && named[1]==254
    switch {
    case seen==other: return own?named:([4]u8)(seen),u16le(port)
    case seen[0]==127: return kai.conn_local(to),u16le(port)
    }
    return ([4]u8)(seen),u16le(of.remote.port)
}

// Serves a request the authority answers.
@(private)
request_refs :: proc(se:^Caller,kind:kai.Msg,id:u32,org:kai.Org_Id,r:^kai.Reader) -> bool {
    sv:=se.sv
    b:=sv.backing
    now:=time.now()._nsec
    #partial switch kind {
    case .Org_Create:
        name:=kai.read_sized(r)
        person:=kai.read_sized(r)
        device:=kai.read_sized(r)
        secret:=kai.read_value(r,[32]u8)
        if !whole(r) {return false}
        if !sv.options.open && crypto.compare_constant_time(secret[:],sv.operator[:])!=1 {
            return refuse(se,id,.Unauthorized,"this server makes an org only for who holds its operator's secret: ask who runs it")
        }
        if len(folder_orgs(&sv.folder))>=sv.options.max_orgs {return refuse(se,id,.Full,"this server keeps as many orgs as it may: ask who runs it")}
        return settle(se,id,authority.org_create(b,org,name,{key=se.key,role=.Admin,name=person,device=device}))
    case .Org_Read:
        if !whole(r) {return false}
        o,e:=authority.org_read(b,org)
        if e!=.None {return settle(se,id,e)}
        role,member:=authority.org_role(&o,se.key)
        if !member {
            // Who is in no org of this server learns of one only what it made public.
            public:=make([dynamic]authority.Repo,context.temp_allocator)
            for x in o.repos {
                if x.public {append(&public,x)}
            }
            if len(public)==0 {return settle(se,id,.Missing)}
            o.members,o.repos=nil,public
        }
        if !member || role<.Admin {o.invites,o.tokens=nil,nil}
        bytes,be:=authority.org_bytes(&o)
        return settle(se,id,be,bytes)
    case .Member_Set:
        m:authority.Member
        m.key=kai.read_value(r,kai.Key)
        m.role=kai.Role(kai.read_value(r,u8))
        m.name=kai.read_sized(r)
        m.device=kai.read_sized(r)
        if !whole(r) {return false}
        e:=authority.member_set(b,org,se.key,m)
        if e==.None {server_event(sv,org,.Org,{})}
        return settle(se,id,e)
    case .Member_Remove:
        key:=kai.read_value(r,kai.Key)
        if !whole(r) {return false}
        e:=authority.member_remove(b,org,se.key,key)
        if e==.None {server_event(sv,org,.Org,{})}
        return settle(se,id,e)
    case .Repo_Set:
        x:authority.Repo
        x.id=kai.read_value(r,kai.Repo_Id)
        x.public=kai.read_value(r,u8)!=0
        x.name=kai.read_sized(r)
        if !whole(r) {return false}
        e:=authority.repo_set(b,org,se.key,x)
        if e==.None {server_event(sv,org,.Org,{})}
        return settle(se,id,e)
    case .Repo_Remove:
        repo:=kai.read_value(r,kai.Repo_Id)
        if !whole(r) {return false}
        e:=authority.repo_remove(b,org,se.key,repo)
        if e==.None {server_event(sv,org,.Org,{})}
        return settle(se,id,e)
    case .Invite_Make:
        role:=kai.Role(kai.read_value(r,u8))
        seconds:=i64(kai.read_value(r,u32le))
        person:=kai.read_sized(r)
        if !whole(r) {return false}
        secret:[32]u8
        crypto.rand_bytes(secret[:])
        return settle(se,id,authority.invite_make(b,org,se.key,secret,role,person,now,seconds),secret[:])
    case .Invite_Redeem:
        secret:=kai.read_value(r,[32]u8)
        person:=kai.read_sized(r)
        device:=kai.read_sized(r)
        if !whole(r) {return false}
        role,e:=authority.invite_redeem(b,org,secret,{key=se.key,name=person,device=device},now)
        if e==.None {
            se.role_read={}
            server_event(sv,org,.Org,{})
        }
        return settle(se,id,e,{u8(role)})
    case .Invite_Drop,.Token_Drop:
        hashed:=kai.read_value(r,[32]u8)
        if !whole(r) {return false}
        if kind==.Invite_Drop {return settle(se,id,authority.invite_drop(b,org,se.key,hashed))}
        return settle(se,id,authority.token_drop(b,org,se.key,hashed))
    case .Token_Make:
        scopes:=transmute(authority.Scopes)kai.read_value(r,u8)
        seconds:=i64(kai.read_value(r,u32le))
        label:=kai.read_sized(r)
        if !whole(r) {return false}
        secret:[32]u8
        crypto.rand_bytes(secret[:])
        return settle(se,id,authority.token_make(b,org,se.key,secret,scopes,label,now,seconds),secret[:])
    case .Refs_Read:
        repo:=kai.read_value(r,kai.Repo_Id)
        if !whole(r) {return false}
        refs,e:=authority.refs_read(b,org,repo,se.key,session_scope(se,org,.Read))
        if e!=.None {return settle(se,id,e)}
        bytes,be:=authority.refs_bytes(&refs)
        return settle(se,id,be,bytes)
    case .Locks_Read:
        repo:=kai.read_value(r,kai.Repo_Id)
        if !whole(r) {return false}
        locks,e:=authority.locks_read(b,org,repo,se.key,now)
        if e!=.None {return settle(se,id,e)}
        bytes,be:=authority.locks_bytes(&locks)
        return settle(se,id,be,bytes)
    case .Lock_Take:
        repo:=kai.read_value(r,kai.Repo_Id)
        seconds:=i64(kai.read_value(r,u32le))
        steal:=kai.read_value(r,u8)!=0
        path:=kai.read_sized(r)
        if !whole(r) {return false}
        held,e:=authority.lock_take(b,org,repo,se.key,path,now,seconds,steal)
        if e==.None {server_event(sv,org,.Locks,repo)}
        if e==.Locked {
            // Who holds it goes with the refusal: its key, after the code.
            head:[5+size_of(kai.Key)]u8
            id_bytes:=transmute([4]u8)u32le(id)
            copy(head[:],id_bytes[:])
            head[4]=u8(kai.Refusal.Locked)
            copy(head[5:],held[:])
            return kai.conn_send(se.c,.Fail,head[:])
        }
        return settle(se,id,e,held[:])
    case .Lock_Release:
        repo:=kai.read_value(r,kai.Repo_Id)
        force:=kai.read_value(r,u8)!=0
        count:=int(kai.read_value(r,u16le))
        if r.short || count>authority.LOCKS_MAX {return false}
        paths:=make([]string,count,context.temp_allocator)
        for &p in paths {p=kai.read_sized(r)}
        if !whole(r) {return false}
        released,e:=authority.lock_release(b,org,repo,se.key,paths,now,force)
        if e==.None && released>0 {server_event(sv,org,.Locks,repo)}
        n:=u16le(released)
        return settle(se,id,e,mem.ptr_to_bytes(&n))
    case .Head_Set,.Bookmark_Move:
        repo:=kai.read_value(r,kai.Repo_Id)
        expect,target:kai.Revision
        name:string
        if kind==.Bookmark_Move {expect=kai.read_value(r,kai.Revision)}
        target=kai.read_value(r,kai.Revision)
        if kind==.Bookmark_Move {name=kai.read_sized(r)}
        if !whole(r) || target=={} {return false}
        refs,e:=authority.refs_read(b,org,repo,se.key)
        if e!=.None {return settle(se,id,e)}
        if role,member,_,_:=session_role(se,org);!member || role<.Writer {return settle(se,id,.Unauthorized)}
        s:=server_store(sv,org,.Repos)
        if s==nil {return refuse(se,id,.Failed,"the org's store does not open on the server")}
        // No ref names a history with a hole: what target reaches beyond the
        // refs that stand is checked whole first, and made durable.
        known:=make([dynamic]kai.Revision,context.temp_allocator)
        for x in refs.bookmarks {append(&known,x.target)}
        for x in refs.heads {append(&known,x.target)}
        lacking,le:=kai.history_lacking(s,known[:],target)
        if le==.Unauthorized {return refuse(se,id,.Unauthorized,"a change of that history is not signed by its author: the server keeps none")}
        if store.commit(s)!=.None {return refuse(se,id,.Failed,"the server could not keep the chunks: check its disk")}
        out:struct #packed {lacking:u32le,held:kai.Revision}
        out.lacking=u32le(lacking)
        if lacking==0 {
            if kind==.Head_Set {
                e=authority.head_set(b,org,repo,se.key,target,now)
                out.held=target
            } else {
                out.held,e=authority.bookmark_move(b,org,repo,se.key,name,expect,target)
                // Where it is goes back: its mover pulls it.
                if e==.Moved {e=.None}
            }
            if e!=.None {return settle(se,id,e)}
            if out.held==target {server_event(sv,org,.Refs,repo)}
        }
        return answer(se,id,mem.ptr_to_bytes(&out))
    case .Holds:
        repo:=kai.read_value(r,kai.Repo_Id)
        revision:=kai.read_value(r,kai.Revision)
        ip:=kai.read_value(r,[4]u8)
        port:=u16(kai.read_value(r,u16le))
        if !whole(r) {return false}
        if _,member,_,_:=session_role(se,org);!member {return settle(se,id,.Unauthorized)}
        sync.mutex_lock(&sv.lock)
        x:=&sv.slots[se.slot]
        watching:=x.watching && x.watch_org==org
        if watching {x.holds_repo,x.holds,x.meet_ip,x.meet_port=repo,revision,ip,port}
        sync.mutex_unlock(&sv.lock)
        if !watching {return refuse(se,id,.Invalid,"a connection says what it holds of an org it watches: watch the org first")}
        return answer(se,id)
    case .Sources:
        repo:=kai.read_value(r,kai.Repo_Id)
        revision:=kai.read_value(r,kai.Revision)
        ip:=kai.read_value(r,[4]u8)
        port:=u16(kai.read_value(r,u16le))
        if !whole(r) {return false}
        // The server introduces members alone, and to members alone: who left
        // the org meets nobody of it.
        o,e:=authority.org_read(b,org)
        if e!=.None {return settle(se,id,e)}
        if _,member:=authority.org_role(&o,se.key);!member {return settle(se,id,.Unauthorized)}
        if _,listed:=authority.org_repo(&o,repo);!listed {return settle(se,id,.Missing)}
        Source :: struct #packed {key:kai.Key,ip:[4]u8,port:u16le}
        Meet :: struct #packed {source:Source,repo:kai.Repo_Id,revision:kai.Revision}
        sources:[kai.SOURCES_MAX]Source
        found:=0
        sync.mutex_lock(&sv.lock)
        for &x in sv.slots {
            if found==kai.SOURCES_MAX {break}
            if !x.open || !x.watching || x.watch_org!=org || x.c==nil || x.meet_port==0 || x.holds!=revision || x.holds_repo!=repo || x.c.peer==se.key {continue}
            if _,member:=authority.org_role(&o,x.c.peer);!member {continue}
            meet:=Meet{repo=repo,revision=revision}
            meet.source.key=se.key
            meet.source.ip,meet.source.port=meet_place(se.c,ip,port,x.c)
            if !event_put(&x,.Meet,mem.ptr_to_bytes(&meet)) {continue}
            sources[found].key=x.c.peer
            sources[found].ip,sources[found].port=meet_place(x.c,x.meet_ip,x.meet_port,se.c)
            found+=1
        }
        sync.mutex_unlock(&sv.lock)
        return answer(se,id,{u8(found)},mem.slice_to_bytes(sources[:found]))
    }
    return false
}
