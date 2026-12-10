package hub

import "core:crypto"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:store"

// What the server answers of its authority: an org, its members,
// repositories, invites and tokens, where a repository's refs are and who
// holds which file, the log of what changed, and the members it introduces to
// one another.

// Where one member meets another, of: the address and port the server sees
// its connection come from, which is the one its router gave the port it
// meets from; or, when the server sees both at one address (two machines
// behind one router, two processes of one machine), the address and port of
// its own network it named; a member on the server's machine is met where the
// other reaches the server, at the port it named.
@(private)
meet_place :: proc(of:^kai.Conn,named:kai.Ip,port:u16,to:^kai.Conn) -> (ip:kai.Ip,at:u16le) {
    seen:=kai.ip_of(of.remote.address)
    switch {
    case seen==kai.ip_of(to.remote.address): return kai.ip_own(named)?named:seen,u16le(port)
    case kai.ip_loopback(seen): return kai.conn_local(to),u16le(port)
    }
    return seen,u16le(of.remote.port)
}

// Holds a repository the org lists while a request changes its documents, so
// it is not removed meanwhile; given back with store_done; open: its store
// open too, for what reads it. With no hold, what it answered the request with.
@(private)
repo_hold :: proc(se:^Caller,id:u32,org:kai.Org_Id,repo:kai.Repo_Id,open:=false) -> (k:^Kept,refused:bool) {
    // A repository its asker does not read is the same to it listed or not.
    x,_:=session_standing(se,org,repo)
    if !x.listed || x.repo_role<.Reader {return nil,settle(se,id,x.role>=.Reader?.Missing:.Unauthorized)}
    refusal:kai.Refusal
    if k,refusal=store_take(se.sv,org,repo,open);k==nil {return nil,refuse_store(se,id,refusal)}
    return k,false
}

// A move of a bookmark from the change from (zero: from nowhere) to the
// change to, both whole in the store of k.
@(private)
Step :: struct {
    forward:bool,          // to comes from from, or is it
    tree:store.Hash,       // of to
    ids:[2]kai.Change_Id,  // of from and to
}

// What the graph of the repository of k says of a move: asked of the graph in
// memory, which reads from the store only the changes it did not index yet,
// so a move of a bookmark walks no history twice. ok false when a change of
// them does not read.
@(private)
history_step :: proc(sv:^Server,k:^Kept,from,to:kai.Revision) -> (step:Step,ok:bool) {
    sync.mutex_lock(&k.graph_lock)
    defer sync.mutex_unlock(&k.graph_lock)
    g:=&k.graph
    if g.revisions.allocator.procedure==nil {kai.graph_init(g,sv.allocator)}
    if kai.graph_extend(g,&k.s,from=={}?{to}:{from,to})!=.None {return}
    at:=g.lookup[to]
    step={forward=true,tree=g.trees[at],ids={1=g.change_id[at]}}
    if from!={} {step.forward,step.ids[0]=kai.graph_is_ancestor(g,from,to),g.change_id[g.lookup[from]]}
    return step,true
}

// The tree of revision, from the graph in memory; ok false when it does not read.
@(private)
history_tree :: proc(sv:^Server,k:^Kept,revision:kai.Revision) -> (tree:store.Hash,ok:bool) {
    sync.mutex_lock(&k.graph_lock)
    defer sync.mutex_unlock(&k.graph_lock)
    g:=&k.graph
    if g.revisions.allocator.procedure==nil {kai.graph_init(g,sv.allocator)}
    if kai.graph_extend(g,&k.s,{revision})!=.None {return}
    return g.trees[g.lookup[revision]],true
}

// The paths whose files differ from the tree of from (zero: no file) to the
// tree to, sorted, in the temp allocator: what a move of a bookmark changes.
@(private)
move_paths :: proc(sv:^Server,k:^Kept,from:kai.Revision,to:store.Hash) -> (paths:[]string,err:kai.Error) {
    before:store.Hash
    if from!={} {
        ok:bool
        if before,ok=history_tree(sv,k,from);!ok {return nil,.Corrupt}
    }
    diffs:=make([dynamic]kai.Diff,context.temp_allocator)
    if err=kai.tree_diff(&k.s,before,to,&diffs,context.temp_allocator);err!=.None {return nil,err}
    paths=make([]string,len(diffs),context.temp_allocator)
    for d,i in diffs {paths[i]=d.path}
    return paths,.None
}

// Refuses with Locked, naming the hold in the way after the code: who
// stands behind it, its key, and its path.
@(private)
refuse_held :: proc(se:^Caller,id:u32,h:^authority.Hold) -> bool {
    w:=kai.writer_make(context.temp_allocator)
    kai.write_value(&w,u32le(id))
    kai.write_value(&w,kai.Refusal.Locked)
    kai.write_value(&w,authority.hold_holder(h))
    kai.write_sized(&w,h.path)
    return kai.conn_send(se.c,.Fail,w.data[:])
}

// Whether tree is the tree of a place the bookmark name was moved to before,
// as the journal of refs keeps it: what a revert takes it back to.
@(private)
journal_holds :: proc(k:^Kept,refs:^authority.Refs,name:string,tree:store.Hash) -> bool {
    sync.mutex_lock(&k.graph_lock)
    defer sync.mutex_unlock(&k.graph_lock)
    for m in refs.moves {
        if m.name!=name || kai.graph_extend(&k.graph,&k.s,{m.to})!=.None {continue}
        if k.graph.trees[k.graph.lookup[m.to]]==tree {return true}
    }
    return false
}

// Whether a bookmark of refs is at want or comes from it: what was published
// of the repository of k reaches it. One walk of the graph in memory,
// whatever the bookmarks.
@(private)
published_reaches :: proc(sv:^Server,k:^Kept,refs:^authority.Refs,want:kai.Revision) -> bool {
    sync.mutex_lock(&k.graph_lock)
    defer sync.mutex_unlock(&k.graph_lock)
    g:=&k.graph
    if g.revisions.allocator.procedure==nil {kai.graph_init(g,sv.allocator)}
    tips:=make([dynamic]kai.Revision,0,len(refs.bookmarks),context.temp_allocator)
    for x in refs.bookmarks {
        if kai.graph_extend(g,&k.s,{x.target})==.None {append(&tips,x.target)}
    }
    return kai.graph_reaches(g,tips[:],want)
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
        operator:=is_operator(sv,secret)
        if !sv.options.open && !operator {
            return refuse(se,id,.Unauthorized,"this server makes an org only for who holds its operator's secret: ask who runs it")
        }
        // Serialize listing, quota/open checks, and creation so concurrent
        // Org_Create calls cannot bypass --max-orgs or the 1-free-org cap.
        free:=sv.options.open && !operator
        refusal:kai.Refusal
        why:string
        e:authority.Error
        {
            sync.mutex_lock(&sv.open.lock)
            defer sync.mutex_unlock(&sv.open.lock)
            orgs,le:=authority.orgs_list(b)
            switch {
            case le!=.None: e=le
            case len(orgs)>=sv.options.max_orgs:
                refusal,why=.Full,"this server keeps as many orgs as it may: ask who runs it"
            case:
                if free {
                    if denied:=open_check(se,orgs,now);denied!="" {refusal,why=.Unauthorized,denied}
                }
                if refusal==.None {
                    e=authority.org_create(b,org,name,{key=se.key,role=.Admin,name=person,device=device},now,free)
                    if free && e==.None {append(&sv.open.made,Open_Made{address_of(se.c),now})}
                }
            }
        }
        if refusal!=.None {return refuse(se,id,refusal,why)}
        if e==.None {server_event(sv,org,.Org,{})}
        return settle(se,id,e)
    case .Org_Read:
        if !whole(r) {return false}
        o,e:=authority.org_read(b,org)
        if e!=.None {return settle(se,id,e)}
        role,member:=authority.org_role(&o,se.key)
        if role<.Admin {
            // Who is no admin learns of the org the repositories it reads,
            // with its own role in each, and no invite or token; who has no
            // role in the org learns of the members it works with in a
            // repository alone, and who is in no org of this server only of
            // one that made something public.
            seen:=make([dynamic]authority.Repo,context.temp_allocator)
            for x in o.repos {
                if authority.org_repo_role(&o,x.id,se.key)<.Reader {continue}
                shown:=x
                shown.roles=make([dynamic]authority.Repo_Role,context.temp_allocator)
                for own in x.roles {
                    if own.key==se.key {append(&shown.roles,own)}
                }
                append(&seen,shown)
            }
            if !member && len(seen)==0 {return settle(se,id,.Missing)}
            if role<.Reader {
                known:=make([dynamic]authority.Member,context.temp_allocator)
                for m in o.members {
                    with:=m.key==se.key
                    for x in o.repos {
                        with||=authority.org_repo_peer(&o,x.id,se.key) && authority.org_repo_peer(&o,x.id,m.key)
                    }
                    if with {append(&known,m)}
                }
                o.members=known
            }
            o.repos,o.invites,o.tokens,o.departed=seen,nil,nil,nil
        }
        bytes,be:=authority.org_bytes(&o)
        return settle(se,id,be,bytes)
    case .Member_Set:
        m:authority.Member
        m.key=kai.read_value(r,kai.Key)
        m.role=kai.Role(kai.read_value(r,u8))
        m.name=kai.read_sized(r)
        m.device=kai.read_sized(r)
        if !whole(r) {return false}
        e:=authority.member_set(b,org,se.key,m,now)
        if e==.None {
            se.standing={}
            server_event(sv,org,.Org,{})
        }
        return settle(se,id,e)
    case .Member_Remove:
        key:=kai.read_value(r,kai.Key)
        if !whole(r) {return false}
        e:=authority.member_remove(b,org,se.key,key,now)
        if e==.None {
            se.standing={}
            server_event(sv,org,.Org,{})
        }
        return settle(se,id,e)
    case .Repo_Set:
        x:authority.Repo
        x.id=kai.read_value(r,kai.Repo_Id)
        access:=kai.read_value(r,u8)
        min_role:=kai.read_value(r,u8)
        x.name=kai.read_sized(r)
        count:=int(kai.read_value(r,u16le))
        if r.short || access>u8(max(authority.Repo_Access)) || min_role>u8(max(kai.Role)) || count>authority.REPO_ROLES_MAX {return false}
        x.access,x.min_role=authority.Repo_Access(access),kai.Role(min_role)
        x.roles=make([dynamic]authority.Repo_Role,0,count,context.temp_allocator)
        for _ in 0..<count {
            key:=kai.read_value(r,kai.Key)
            role:=kai.read_value(r,u8)
            if r.short || role>u8(max(kai.Role)) {return false}
            append(&x.roles,authority.Repo_Role{key,kai.Role(role)})
        }
        if !whole(r) {return false}
        if x.id==kai.CACHE {return settle(se,id,.Invalid_Argument)}
        // A writer's, held while it is listed: a repository that is being
        // removed is not listed again meanwhile.
        o,oe:=authority.org_read(b,org)
        if oe!=.None {return settle(se,id,oe)}
        if role,_:=authority.org_role(&o,se.key);role<.Writer {return settle(se,id,.Unauthorized)}
        k,refusal:=store_take(sv,org,x.id,false)
        if k==nil {return refuse_store(se,id,refusal)}
        e:=authority.repo_set(b,org,se.key,x,now)
        store_done(sv,k)
        if e!=.None {return settle(se,id,e)}
        se.standing={}
        server_event(sv,org,.Org,{})
        return answer(se,id)
    case .Repo_Remove:
        repo:=kai.read_value(r,kai.Repo_Id)
        if !whole(r) {return false}
        e:=authority.repo_remove(b,org,se.key,repo,now)
        if e==.None {
            se.standing={}
            repo_drop(sv,org,repo)
            server_event(sv,org,.Org,{})
        }
        return settle(se,id,e)
    case .Invite_Make:
        role:=kai.Role(kai.read_value(r,u8))
        seconds:=i64(kai.read_value(r,u32le))
        person:=kai.read_sized(r)
        if !whole(r) {return false}
        secret:[32]u8
        crypto.rand_bytes(secret[:])
        e:=authority.invite_make(b,org,se.key,secret,role,person,now,seconds)
        if e==.None {server_event(sv,org,.Org,{})}
        return settle(se,id,e,secret[:])
    case .Invite_Redeem:
        secret:=kai.read_value(r,[32]u8)
        person:=kai.read_sized(r)
        device:=kai.read_sized(r)
        if !whole(r) {return false}
        role,e:=authority.invite_redeem(b,org,secret,{key=se.key,name=person,device=device},now)
        if e==.None {
            se.standing={}
            server_event(sv,org,.Org,{})
        }
        return settle(se,id,e,{u8(role)})
    case .Invite_Drop,.Token_Drop:
        hashed:=kai.read_value(r,[32]u8)
        if !whole(r) {return false}
        e:=kind==.Invite_Drop?authority.invite_drop(b,org,se.key,hashed,now):authority.token_drop(b,org,se.key,hashed,now)
        if e==.None {server_event(sv,org,.Org,{})}
        return settle(se,id,e)
    case .Token_Make:
        scopes:=transmute(authority.Scopes)kai.read_value(r,u8)
        seconds:=i64(kai.read_value(r,u32le))
        label:=kai.read_sized(r)
        if !whole(r) {return false}
        secret:[32]u8
        crypto.rand_bytes(secret[:])
        e:=authority.token_make(b,org,se.key,secret,scopes,label,now,seconds)
        if e==.None {server_event(sv,org,.Org,{})}
        return settle(se,id,e,secret[:])
    case .Refs_Read:
        repo:=kai.read_value(r,kai.Repo_Id)
        if !whole(r) {return false}
        refs,e:=authority.refs_read(b,org,repo,se.key,session_scope(se,org,.Read))
        if e!=.None {return settle(se,id,e)}
        bytes,be:=authority.refs_bytes(&refs)
        return settle(se,id,be,bytes)
    case .Hold_Set:
        repo:=kai.read_value(r,kai.Repo_Id)
        hold_kind:=kai.read_value(r,u8)
        min_role:=kai.read_value(r,u8)
        force:=kai.read_value(r,u8)
        base:=kai.read_value(r,store.Hash)
        path:=kai.read_sized(r)
        count:=int(kai.read_value(r,u16le))
        if r.short || hold_kind>u8(max(authority.Hold_Kind)) || min_role>u8(max(kai.Role)) || force>1 || count>authority.HOLDERS_MAX {return false}
        holders:=make([]kai.Key,count,context.temp_allocator)
        for &k in holders {k=kai.read_value(r,kai.Key)}
        if !whole(r) {return false}
        h:=authority.Hold{path=path,kind=authority.Hold_Kind(hold_kind),min_role=kai.Role(min_role),holders=holders}
        if h.kind==.Rule && base!={} {return refuse(se,id,.Invalid,"a rule stands on no version of a file: its base is zero")}
        k,refused:=repo_hold(se,id,org,repo,h.kind==.Lock)
        if k==nil {return refused}
        defer store_done(sv,k)
        stands:authority.Hold
        e:=authority.Error.Busy
        for _ in 0..<authority.UPDATE_TRIES {
            // Who locks a file edits the version main has of it: base, the
            // address the file has where its machine stands (zero: none).
            main:kai.Revision
            if h.kind==.Lock {
                refs,re:=authority.refs_read(b,org,repo,se.key)
                if re!=.None {return settle(se,id,re)}
                main=authority.refs_bookmark(&refs,kai.BOOKMARK_DEFAULT)
                held:kai.Tree_Entry
                if main!={} && kai.path_valid(path) {
                    tree,read:=history_tree(sv,k,main)
                    fe:kai.Error
                    if read {held,fe=kai.tree_entry(&k.s,tree,path)}
                    if !read || fe!=.None {return refuse(se,id,.Failed,"a change of main does not read on the server")}
                }
                if held.address!=base {return refuse(se,id,.Stale,fmt.tprintf("%s is another version in %s than on this machine: mirai kai pull takes it, then lock it again",path,kai.BOOKMARK_DEFAULT))}
            }
            if stands,e=authority.hold_set(b,org,repo,se.key,h,now,force==1,main);e!=.Moved {break}
        }
        if e==.None {server_event(sv,org,.Refs,repo)}
        if e==.Locked {return refuse_held(se,id,&stands)}
        return settle(se,id,e)
    case .Hold_Drop:
        repo:=kai.read_value(r,kai.Repo_Id)
        force:=kai.read_value(r,u8)
        count:=int(kai.read_value(r,u16le))
        if r.short || force>1 || count>authority.HOLDS_MAX {return false}
        paths:=make([]string,count,context.temp_allocator)
        for &p in paths {p=kai.read_sized(r)}
        if !whole(r) {return false}
        k,refused:=repo_hold(se,id,org,repo)
        if k==nil {return refused}
        defer store_done(sv,k)
        dropped,e:=authority.hold_drop(b,org,repo,se.key,paths,now,force==1)
        if e==.None && dropped>0 {server_event(sv,org,.Refs,repo)}
        n:=u16le(dropped)
        return settle(se,id,e,mem.ptr_to_bytes(&n))
    case .Head_Set,.Bookmark_Move:
        repo:=kai.read_value(r,kai.Repo_Id)
        expect,target:kai.Revision
        name:string
        why:u8
        if kind==.Bookmark_Move {expect=kai.read_value(r,kai.Revision)}
        target=kai.read_value(r,kai.Revision)
        if kind==.Bookmark_Move {
            why=kai.read_value(r,u8)
            name=kai.read_sized(r)
        }
        if !whole(r) || target=={} || why>u8(max(authority.Move_Why)) {return false}
        reverts:=authority.Move_Why(why)==.Revert
        if why!=u8(authority.Move_Why.Publish) && !reverts {return refuse(se,id,.Invalid,"a move of a bookmark is a publish or a revert")}
        if x,_:=session_standing(se,org,repo);x.repo_role<.Writer {return settle(se,id,.Unauthorized)}
        k,refusal:=store_take(sv,org,repo)
        if k==nil {return refuse_store(se,id,refusal)}
        defer store_done(sv,k)
        gate_enter(k)
        // Read refs under the gate so tombstones added by a concurrent Obliterate
        // (which holds the gate exclusive) are never missed before checking tree_names.
        refs,e:=authority.refs_read(b,org,repo,se.key)
        if e!=.None {return settle(se,id,e)}
        s:=&k.s
        // No ref names a history with a hole: what target reaches beyond the
        // refs that stand is checked whole first, and made durable.
        known:=make([dynamic]kai.Revision,context.temp_allocator)
        for x in refs.bookmarks {append(&known,x.target)}
        for x in refs.heads {append(&known,x.target)}
        gone,ge:=authority.refs_obliterated(&refs)
        if ge!=.None {return settle(se,id,ge)}
        lacking,le:=kai.history_lacking(s,known[:],target,gone)
        if le==.Unauthorized {return refuse(se,id,.Unauthorized,"a change of that history is not signed by its author: the server keeps none")}
        if store.commit(s)!=.None {return refuse(se,id,.Failed,"the server could not keep the chunks: check its disk")}
        out:struct #packed {lacking:u32le,held:kai.Revision}
        out.lacking=u32le(lacking)
        if lacking==0 {
            // What an admin removed for good no ref names again.
            if object,_:=kai.tree_names(s,target,gone);object!={} {return refuse(se,id,.Gone,GONE_WHY)}
            pause(sv,.Ref_Write)
            if kind==.Head_Set {
                e=authority.head_set(b,org,repo,se.key,target,now)
                out.held=target
            } else {
                at:=authority.refs_bookmark(&refs,name)
                step,read:=history_step(sv,k,expect,target)
                switch {
                case step.forward && read:
                case at!=expect:
                    // It is not where its mover saw it: where it is goes back.
                    out.held=at
                    return answer(se,id,mem.ptr_to_bytes(&out))
                case !read: return refuse(se,id,.Failed,"a change of that history does not read on the server")
                case: return refuse(se,id,.Diverged,fmt.tprintf("%s is at a change this one does not come from, and what is published only moves forward: mirai kai pull takes it, then publish again; mirai kai publish --revert takes it back to how it was",name))
                }
                if reverts && (expect=={} || target==expect || !journal_holds(k,&refs,name,step.tree)) {
                    return refuse(se,id,.Invalid,fmt.tprintf("a revert moves %s to a new change with the files of a place it was at before: mirai kai log --moves lists them",name))
                }
                // What it changes is measured from where it is, or, for a
                // bookmark it makes, from main, which it forks from.
                from:=expect!={} || name==kai.BOOKMARK_DEFAULT?expect:authority.refs_bookmark(&refs,kai.BOOKMARK_DEFAULT)
                changed,diff_err:=move_paths(sv,k,from,step.tree)
                if diff_err!=.None {return refuse(se,id,.Failed,"a change of that history does not read on the server")}
                stands:authority.Hold
                out.held,e=authority.bookmark_move(b,org,repo,se.key,name,expect,target,now,authority.Move_Why(why),step.ids,changed,&stands)
                if e==.Locked {return refuse_held(se,id,&stands)}
                // Where it is goes back: its mover pulls it.
                if e==.Moved {e=.None}
            }
            if e!=.None {return settle(se,id,e)}
            if out.held==target {ref_wrote(se,k,org,repo,target)}
            if out.held==target {server_event(sv,org,.Refs,repo)}
        }
        return answer(se,id,mem.ptr_to_bytes(&out))
    case .Obliterate:
        repo:=kai.read_value(r,kai.Repo_Id)
        count:=int(kai.read_value(r,u16le))
        if r.short || count>authority.OBLITERATED_MAX {return false}
        objects:=make([]store.Hash,count,context.temp_allocator)
        for &o in objects {o=kai.read_value(r,store.Hash)}
        if !whole(r) {return false}
        k,refused:=repo_hold(se,id,org,repo,true)
        if k==nil {return refused}
        defer store_done(sv,k)
        // Hold sweep_lock and gate exclusive across authority.obliterate so no
        // concurrent Head_Set/Bookmark_Move can publish a ref naming these objects
        // against a stale tombstone list before sweep_repo reclaims them.
        sync.mutex_lock(&k.gate.sweep_lock)
        defer sync.mutex_unlock(&k.gate.sweep_lock)
        sync.rw_mutex_lock(&k.gate.lock)
        added,e:=authority.obliterate(b,org,repo,se.key,objects,now)
        sync.rw_mutex_unlock(&k.gate.lock)
        if e!=.None {return settle(se,id,e)}
        // What only those objects held leaves the disk at once.
        if added>0 {
            server_event(sv,org,.Refs,repo)
            swept:Swept
            sweep_repo_locked(sv,k,org,repo,time.now(),&swept,reclaim=true)
        }
        n:=u16le(added)
        return answer(se,id,mem.ptr_to_bytes(&n))
    case .Audit_Read:
        limit:=int(kai.read_value(r,u16le))
        if !whole(r) {return false}
        text,e:=authority.audit_read(b,org,se.key,limit)
        return settle(se,id,e,text)
    case .Holds:
        repo:=kai.read_value(r,kai.Repo_Id)
        revision:=kai.read_value(r,kai.Revision)
        ip:=kai.read_value(r,kai.Ip)
        port:=u16(kai.read_value(r,u16le))
        if !whole(r) {return false}
        // A machine says it holds only what it works in, of none when repo is zero.
        o,e:=authority.org_read(b,org)
        if e!=.None {return settle(se,id,e)}
        if _,member:=authority.org_role(&o,se.key);!member || repo!={} && !authority.org_repo_peer(&o,repo,se.key) {return settle(se,id,.Unauthorized)}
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
        ip:=kai.read_value(r,kai.Ip)
        port:=u16(kai.read_value(r,u16le))
        if !whole(r) {return false}
        // The server introduces those that work in the repository alone, and
        // to them alone: who left the org, or reads it only as anyone reads
        // a public one, meets nobody for it.
        o,e:=authority.org_read(b,org)
        if e!=.None {return settle(se,id,e)}
        if _,e=authority.repo_seen(&o,repo,se.key);e!=.None {return settle(se,id,e)}
        if !authority.org_repo_peer(&o,repo,se.key) {return settle(se,id,.Unauthorized)}
        Source :: struct #packed {key:kai.Key,ip:kai.Ip,port:u16le}
        Meet :: struct #packed {source:Source,repo:kai.Repo_Id,revision:kai.Revision}
        sources:[kai.SOURCES_MAX]Source
        found:=0
        sync.mutex_lock(&sv.lock)
        for &x in sv.slots {
            if found==kai.SOURCES_MAX {break}
            if !x.open || !x.watching || x.watch_org!=org || x.c==nil || x.meet_port==0 || x.holds!=revision || x.holds_repo!=repo || x.c.peer==se.key {continue}
            if !authority.org_repo_peer(&o,repo,x.c.peer) {continue}
            meet:=Meet{repo=repo,revision=revision}
            meet.source.key=se.key
            meet.source.ip,meet.source.port=meet_place(se.c,ip,port,x.c)
            if !event_put(&x,org,.Meet,mem.ptr_to_bytes(&meet)) {continue}
            sources[found].key=x.c.peer
            sources[found].ip,sources[found].port=meet_place(x.c,x.meet_ip,x.meet_port,se.c)
            found+=1
        }
        sync.mutex_unlock(&sv.lock)
        return answer(se,id,{u8(found)},mem.slice_to_bytes(sources[:found]))
    }
    return false
}
