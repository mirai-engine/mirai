package hub

import "core:crypto"
import "core:fmt"
import "core:mem"
import "base:runtime"
import "core:net"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:store"

// What the server answers of its authority: a team, its members,
// repositories, invites and tokens, where a repository's refs are and who
// holds which file, the log of what changed, and the members it introduces to
// one another.

// The heads of the device key that end as it adds one at target, as the refs of
// now and the commits here say, whatever the device believed: of asked those
// whose every commit target reaches, or reaches a later version of (one of
// its id written after it); and those another root that stays reaches, each
// with that root, which the write finds standing. None when a
// commit of them does not read. In the temp allocator.
@(private)
heads_ended :: proc(sv:^Server,k:^Kept,refs:^authority.Refs,key:kai.Key,target:kai.Revision,asked:[]kai.Revision) -> (replaced:[]kai.Revision,covered:[]authority.Covered) {
    own:=make([dynamic]kai.Revision,context.temp_allocator)
    for h in refs.heads {
        if h.key==key && h.target!=target {append(&own,h.target)}
    }
    if len(own)==0 {return}
    stays:=make([dynamic]kai.Revision,context.temp_allocator)
    append(&stays,target)
    for b in refs.branches {append(&stays,b.target)}
    sync.mutex_lock(&k.graph_lock)
    defer sync.mutex_unlock(&k.graph_lock)
    g:=&k.graph
    if g.revisions.allocator.procedure==nil {kai.graph_init(g,sv.allocator)}
    if kai.graph_extend(g,&k.s,stays[:])!=.None || kai.graph_extend(g,&k.s,own[:])!=.None {return}

    gone:=make([dynamic]kai.Revision,context.temp_allocator)
    pairs:=make([dynamic]authority.Covered,context.temp_allocator)
    kept:=make([]bool,len(g.revisions),context.temp_allocator)
    if kai.graph_mark(g,{target},kept)!=.None {return} // a branch may move before the write
    #reverse for h,i in own {
        by:kai.Revision
        for s in stays {
            if kai.graph_is_ancestor(g,h,s) {by=s;break}
        }
        switch {
        case by!={}: append(&pairs,authority.Covered{h,by})
        case slice.contains(asked,h) && kai.graph_replaced(g,&k.s,h,kept): append(&gone,h)
        case: continue
        }
        ordered_remove(&own,i)
    }
    // Of a chain of its heads the newest stays: none is above it.
    for h in own {
        by:=h
        for other in own {
            if other!=by && kai.graph_is_ancestor(g,by,other) {by=other}
        }
        if by!=h {append(&pairs,authority.Covered{h,by})}
    }
    return gone[:],pairs[:]
}

// Whether heads of the device key reach each of targets: the server holds
// those whole.
@(private)
heads_reach :: proc(sv:^Server,k:^Kept,refs:^authority.Refs,key:kai.Key,targets:[]kai.Revision) -> bool {
    own:=make([dynamic]kai.Revision,context.temp_allocator)
    for h in refs.heads {
        if h.key==key {append(&own,h.target)}
    }
    sync.mutex_lock(&k.graph_lock)
    defer sync.mutex_unlock(&k.graph_lock)
    g:=&k.graph
    if g.revisions.allocator.procedure==nil {kai.graph_init(g,sv.allocator)}
    if kai.graph_extend(g,&k.s,own[:])!=.None {return false}
    for x in targets {kai.graph_reaches(g,own[:],x) or_return}
    return true
}

// Holds a repository the team lists while a request changes its documents, so
// it is not removed meanwhile; given back with store_done; open: its store
// open too, for what reads it. With no hold, what it answered the request with.
@(private)
repo_hold :: proc(se:^Caller,id:u32,team:kai.Team_Id,repo:kai.Repo_Id,open:=false) -> (k:^Kept,refused:bool) {
    // A repository its asker does not read is the same to it listed or not.
    x,_:=session_standing(se,team,repo)
    if !x.listed || x.repo_role<.Reader {return nil,settle(se,id,x.role>=.Reader?.Missing:.Unauthorized)}
    refusal:kai.Refusal
    if k,refusal=store_take(se.sv,team,repo,open);k==nil {return nil,refuse_store(se,id,refusal)}
    return k,false
}

// A move of a branch from the commit from (zero: from nowhere) to the
// commit to, both whole in the store of k.
@(private)
Step :: struct {
    forward:bool,          // to comes from from, or is it
    tree:store.Hash,       // of to
    ids:[2]kai.Commit_Id,  // of from and to
}

// What the graph of the repository of k says of a move: asked of the graph in
// memory, which reads from the store only the commits it did not index yet,
// so a move of a branch walks no history twice. ok false when a commit of
// them does not read.
@(private)
history_step :: proc(sv:^Server,k:^Kept,from,to:kai.Revision) -> (step:Step,ok:bool) {
    sync.mutex_lock(&k.graph_lock)
    defer sync.mutex_unlock(&k.graph_lock)
    g:=&k.graph
    if g.revisions.allocator.procedure==nil {kai.graph_init(g,sv.allocator)}
    if kai.graph_extend(g,&k.s,from=={}?{to}:{from,to})!=.None {return}
    at:=g.lookup[to]
    step={forward=true,tree=g.trees[at],ids={1=g.commit_id[at]}}
    if from!={} {step.forward,step.ids[0]=kai.graph_is_ancestor(g,from,to),g.commit_id[g.lookup[from]]}
    return step,true
}

// The branches of refs main takes in as it moves from from to to
// (kai.graph_taken), as they stand. In the temp allocator.
@(private)
branches_taken :: proc(sv:^Server,k:^Kept,refs:^authority.Refs,from,to:kai.Revision) -> []authority.Branch {
    others:=make([dynamic]authority.Branch,context.temp_allocator)
    tips:=make([dynamic]kai.Revision,context.temp_allocator)
    for x in refs.branches {
        if x.name==kai.BRANCH_DEFAULT {continue}
        append(&others,x)
        append(&tips,x.target)
    }
    sync.mutex_lock(&k.graph_lock)
    defer sync.mutex_unlock(&k.graph_lock)
    taken,e:=kai.graph_taken(&k.graph,&k.s,from,to,tips[:])
    if e!=.None {return nil}
    #reverse for on,i in taken {if !on {ordered_remove(&others,i)}}
    return others[:]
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
// tree to, sorted, in the temp allocator: what a move of a branch changes.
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

// Makes a repository public unless a branch of it reaches, or ever did, a file
// named like a secret that was not removed for good: whoever reads one takes
// its history. No branch moves from the last look to the write.
@(private)
public_set :: proc(sv:^Server,k:^Kept,team:kai.Team_Id,who:kai.Key,x:authority.Repo,now:i64) -> (why:string,refusal:kai.Refusal,error:authority.Error) {
    looked:[]kai.Revision
    looked,why,refusal=secrets_look(sv,k,team,x.id,nil)
    if refusal!=.None {return}
    sync.rw_mutex_lock(&k.gate.lock)
    defer sync.rw_mutex_unlock(&k.gate.lock)
    _,why,refusal=secrets_look(sv,k,team,x.id,looked)
    if refusal!=.None {return}
    return "",.None,authority.repo_set(sv.backing,team,who,x,now)
}

// Looks for files named like secrets in what the branches of a repository
// reach and none of looked does: where the branches are, and why it is
// refused, all in the temp allocator.
@(private)
secrets_look :: proc(sv:^Server,k:^Kept,team:kai.Team_Id,repo:kai.Repo_Id,looked:[]kai.Revision) -> (tips:[]kai.Revision,why:string,refusal:kai.Refusal) {
    NAMED :: 3
    UNREAD :: "the history of that repository does not read whole on the server to look for keys or credentials in it, so its access stays as it was"
    gone,refs,refused:=repo_gone(sv,team,repo)
    if refused!=.None {return nil,UNREAD,refused}
    g:kai.Graph_Index
    kai.graph_init(&g,context.temp_allocator)
    held:=make([dynamic]kai.Revision,context.temp_allocator)
    append(&held,..looked)
    names:=make([dynamic]string,context.temp_allocator)
    for b in refs.branches {
        found,e:=kai.secret_paths(&k.s,&g,held[:],b.target,gone)
        if e!=.None {return nil,UNREAD,.Failed}
        for x in found {
            if len(names)<=NAMED {append(&names,len(names)<NAMED?x.path:"...")}
        }
        append(&held,b.target)
    }
    if len(names)>0 {
        return nil,fmt.tprintf("its history holds files named like keys or credentials, which anyone would read, so its access stays as it was: "+kai.PROGRAM+" team repo <team> obliterate removes one for good. They are %s",strings.join(names[:],", ",context.temp_allocator)),.Invalid
    }
    return held[:],"",.None
}

// Refuses with Locked, naming the lock in the way after the code: who
// stands behind it, its key, and its path.
@(private)
refuse_locked :: proc(se:^Caller,id:u32,h:^authority.Lock) -> bool {
    w:=kai.writer_make(context.temp_allocator)
    kai.write_value(&w,u32le(id))
    kai.write_value(&w,kai.Refusal.Locked)
    kai.write_value(&w,authority.lock_holder(h))
    kai.write_sized(&w,h.path)
    return kai.conn_send(se.c,.Fail,w.data[:])
}

// Serves a request the authority answers.
@(private)
request_refs :: proc(se:^Caller,kind:kai.Msg,id:u32,team:kai.Team_Id,r:^kai.Reader) -> bool {
    sv:=se.sv
    b:=sv.backing
    now:=time.now()._nsec
    #partial switch kind {
    case .Team_Create:
        name:=kai.read_sized(r)
        person:=kai.read_sized(r)
        device:=kai.read_sized(r)
        secret:=kai.read_value(r,[32]u8)
        if !whole(r) {return false}
        operator:=is_operator(sv,secret)
        if !sv.options.open && !operator {
            return refuse(se,id,.Unauthorized,"this server makes a team only for who holds its operator's secret: ask who runs it")
        }
        // Serialize listing, quota/open checks, and creation so concurrent
        // Team_Create calls cannot bypass --max-teams or the 1-free-team cap.
        free:=sv.options.open && !operator
        refusal:kai.Refusal
        why:string
        e:authority.Error
        {
            sync.mutex_lock(&sv.open.lock)
            defer sync.mutex_unlock(&sv.open.lock)
            teams,le:=authority.teams_list(b)
            switch {
            case le!=.None: e=le
            case len(teams)>=sv.options.max_teams:
                refusal,why=.Full,"this server keeps as many teams as it may: ask who runs it"
            case:
                if free {
                    if denied:=open_check(se,teams,now);denied!="" {refusal,why=.Unauthorized,denied}
                }
                if refusal==.None {
                    e=authority.team_create(b,team,name,{key=se.key,role=.Admin,name=person,device=device},now,free)
                    if free && e==.None {append(&sv.open.made,Open_Made{rate_ip(kai.ip_of(se.c.remote.address)),now})}
                }
            }
        }
        if refusal!=.None {return refuse(se,id,refusal,why)}
        if e==.None {
            se.standing={}
            caller_admit(se,true)
            server_event(sv,team,.Team,{})
        }
        return settle(se,id,e)
    case .Team_Read:
        if !whole(r) {return false}
        o,e:=authority.team_read(b,team)
        if e!=.None {return settle(se,id,e)}
        role,member:=authority.team_role(&o,se.key)
        if authority.team_device_view(&o,se.key) {
            bytes,be:=authority.team_bytes(&o)
            return settle(se,id,be,bytes)
        }
        if role<.Admin {
            // Who is no admin learns of the team the repositories it reads,
            // with its own role in each, and no invite or token; who has no
            // role in the team learns of the members it works with in a
            // repository alone, and who is in no team of this server only of
            // one that made something public. A token that reads shows every
            // repository, as a clone looks for one by name, and nobody.
            bears:=session_scope(se,team,.Read)
            seen:=make([dynamic]authority.Repo,context.temp_allocator)
            for x in o.repos {
                if !bears && authority.team_repo_role(&o,x.id,se.key)<.Reader {continue}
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
                        with||=authority.team_repo_peer(&o,x.id,se.key) && authority.team_repo_peer(&o,x.id,m.key)
                    }
                    if with {append(&known,m)}
                }
                o.members=known
            }
            o.repos,o.invites,o.tokens,o.departed=seen,nil,nil,nil
        }
        bytes,be:=authority.team_bytes(&o)
        return settle(se,id,be,bytes)
    case .Member_Set:
        m:authority.Member
        m.key=kai.read_value(r,kai.Key)
        m.role=kai.Role(kai.read_value(r,u8))
        m.name=kai.read_sized(r)
        m.device=kai.read_sized(r)
        if !whole(r) {return false}
        e:=authority.member_set(b,team,se.key,m,now)
        if e==.None {
            se.standing={}
            server_event(sv,team,.Team,{})
        }
        return settle(se,id,e)
    case .Member_Remove:
        key:=kai.read_value(r,kai.Key)
        if !whole(r) {return false}
        e:=authority.member_remove(b,team,se.key,key,now)
        if e==.None {
            se.standing={}
            server_event(sv,team,.Team,{})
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
        o,oe:=authority.team_read(b,team)
        if oe!=.None {return settle(se,id,oe)}
        if role,_:=authority.team_role(&o,se.key);role<.Writer {return settle(se,id,.Unauthorized)}
        was,listed:=authority.team_repo(&o,x.id)
        opens:=listed && x.access==.Public && was.access!=.Public
        k,refusal:=store_take(sv,team,x.id,opens)
        if k==nil {return refuse_store(se,id,refusal)}
        defer store_done(sv,k)
        e:authority.Error
        if opens {
            why:string
            if why,refusal,e=public_set(sv,k,team,se.key,x,now);refusal!=.None {return refuse(se,id,refusal,why)}
        } else {
            e=authority.repo_set(b,team,se.key,x,now)
        }
        if e!=.None {return settle(se,id,e)}
        se.standing={}
        server_event(sv,team,.Team,{})
        return answer(se,id)
    case .Repo_Remove:
        repo:=kai.read_value(r,kai.Repo_Id)
        if !whole(r) {return false}
        e:=authority.repo_remove(b,team,se.key,repo,now)
        if e==.None {
            se.standing={}
            repo_drop(sv,team,repo)
            server_event(sv,team,.Team,{})
        }
        return settle(se,id,e)
    case .Invite_Make:
        role:=kai.Role(kai.read_value(r,u8))
        seconds:=i64(kai.read_value(r,u32le))
        person:=kai.read_sized(r)
        if !whole(r) {return false}
        secret:[32]u8
        crypto.rand_bytes(secret[:])
        e:=authority.invite_make(b,team,se.key,secret,role,person,now,seconds)
        if e==.None {server_event(sv,team,.Team,{})}
        return settle(se,id,e,secret[:])
    case .Invite_Redeem:
        secret:=kai.read_value(r,[32]u8)
        person:=kai.read_sized(r)
        device:=kai.read_sized(r)
        if !whole(r) {return false}
        role,e:=authority.invite_redeem(b,team,secret,{key=se.key,name=person,device=device},now)
        if e==.None {
            se.standing={}
            caller_admit(se,true)
            server_event(sv,team,.Team,{})
        }
        return settle(se,id,e,{u8(role)})
    case .Invite_Drop,.Token_Drop:
        hashed:=kai.read_value(r,[32]u8)
        if !whole(r) {return false}
        e:=kind==.Invite_Drop?authority.invite_drop(b,team,se.key,hashed,now):authority.token_drop(b,team,se.key,hashed,now)
        if e==.None {server_event(sv,team,.Team,{})}
        return settle(se,id,e)
    case .Token_Make:
        scopes:=transmute(authority.Scopes)kai.read_value(r,u8)
        seconds:=i64(kai.read_value(r,u32le))
        label:=kai.read_sized(r)
        if !whole(r) {return false}
        secret:[32]u8
        crypto.rand_bytes(secret[:])
        e:=authority.token_make(b,team,se.key,secret,scopes,label,now,seconds)
        if e==.None {server_event(sv,team,.Team,{})}
        return settle(se,id,e,secret[:])
    case .Refs_Read:
        repo:=kai.read_value(r,kai.Repo_Id)
        if !whole(r) {return false}
        refs,e:=authority.refs_read(b,team,repo,se.key,session_scope(se,team,.Read))
        if e!=.None {return settle(se,id,e)}
        bytes,be:=authority.refs_bytes(&refs)
        return settle(se,id,be,bytes)
    case .Lock_Set:
        repo:=kai.read_value(r,kai.Repo_Id)
        lock_kind:=kai.read_value(r,u8)
        min_role:=kai.read_value(r,u8)
        force:=kai.read_value(r,u8)
        base:=kai.read_value(r,store.Hash)
        path:=kai.read_sized(r)
        count:=int(kai.read_value(r,u16le))
        if r.short || lock_kind>u8(max(authority.Lock_Kind)) || min_role>u8(max(kai.Role)) || force>1 || count>authority.HOLDERS_MAX {return false}
        holders:=make([]kai.Key,count,context.temp_allocator)
        for &k in holders {k=kai.read_value(r,kai.Key)}
        if !whole(r) {return false}
        h:=authority.Lock{path=path,kind=authority.Lock_Kind(lock_kind),min_role=kai.Role(min_role),holders=holders}
        if h.kind==.Protected && base!={} {return refuse(se,id,.Invalid,"a protected path stands on no version of a file: its base is zero")}
        k,refused:=repo_hold(se,id,team,repo,h.kind==.Taken)
        if k==nil {return refused}
        defer store_done(sv,k)
        stands:authority.Lock
        e:=authority.Error.Busy
        for _ in 0..<authority.UPDATE_TRIES {
            // Who locks a file edits the version main has of it: base, the
            // address the file has where its machine stands (zero: none).
            main:kai.Revision
            if h.kind==.Taken {
                refs,re:=authority.refs_read(b,team,repo,se.key)
                if re!=.None {return settle(se,id,re)}
                main=authority.refs_branch(&refs,kai.BRANCH_DEFAULT)
                held:kai.Tree_Entry
                if main!={} && kai.path_valid(path) {
                    tree,read:=history_tree(sv,k,main)
                    fe:kai.Error
                    if read {held,fe=kai.tree_entry(&k.s,tree,path)}
                    if !read || fe!=.None {return refuse(se,id,.Failed,"a commit of main does not read on the server")}
                }
                if held.address!=base {return refuse(se,id,.Stale,fmt.tprintf("%s is another version in %s than on this machine: "+kai.PROGRAM+" pull takes it, then lock it again",path,kai.BRANCH_DEFAULT))}
            }
            if stands,e=authority.lock_set(b,team,repo,se.key,h,now,force==1,main);e!=.Moved {break}
        }
        if e==.None {server_event(sv,team,.Refs,repo)}
        if e==.Locked {return refuse_locked(se,id,&stands)}
        return settle(se,id,e)
    case .Lock_Drop:
        repo:=kai.read_value(r,kai.Repo_Id)
        force:=kai.read_value(r,u8)
        count:=int(kai.read_value(r,u16le))
        if r.short || force>1 || count>authority.LOCKS_MAX {return false}
        paths:=make([]string,count,context.temp_allocator)
        for &p in paths {p=kai.read_sized(r)}
        if !whole(r) {return false}
        k,refused:=repo_hold(se,id,team,repo)
        if k==nil {return refused}
        defer store_done(sv,k)
        dropped,e:=authority.lock_drop(b,team,repo,se.key,paths,now,force==1)
        if e==.None && dropped>0 {server_event(sv,team,.Refs,repo)}
        n:=u16le(dropped)
        return settle(se,id,e,mem.ptr_to_bytes(&n))
    case .Ephemeral_List,.Ephemeral_Drop:
        repo:=kai.read_value(r,kai.Repo_Id)
        name:=kai.read_sized(r)
        if !whole(r) {return false}
        if repo=={} || (kind==.Ephemeral_Drop || name!="") && !kai.branch_name_valid(name) {
            return settle(se,id,.Invalid_Argument)
        }
        k,refused:=repo_hold(se,id,team,repo)
        if k==nil {return refused}
        defer store_done(sv,k)
        body,e:=proposal_apply(se,k,team,kind,name)
        return settle(se,id,e,body)
    case .Head_Set,.Branch_Move,.Ephemeral_Set:
        repo:=kai.read_value(r,kai.Repo_Id)
        expect,target:kai.Revision
        name:string
        seconds:u32
        if kind==.Branch_Move {expect=kai.read_value(r,kai.Revision)}
        target=kai.read_value(r,kai.Revision)
        force:u8
        if kind==.Branch_Move {
            force=kai.read_value(r,u8)
            name=kai.read_sized(r)
            if force>1 {return false}
        }
        if kind==.Ephemeral_Set {
            seconds=u32(kai.read_value(r,u32le))
            name=kai.read_sized(r)
            if !whole(r) {return false}
            if repo=={} || target=={} || !kai.branch_name_valid(name) ||
               seconds==0 || seconds>kai.EPHEMERAL_SECONDS_MAX {
                return settle(se,id,.Invalid_Argument)
            }
        }
        lists:[2][]kai.Revision // those it ends, and with no target those that stay in their place
        if kind==.Head_Set {
            for &list in lists[:target=={}?2:1] {
                count:=int(kai.read_value(r,u16le))
                if count>authority.HEADS_DEVICE_MAX {return false}
                me:runtime.Allocator_Error
                if list,me=make([]kai.Revision,count,context.temp_allocator);me!=nil {return settle(se,id,.Out_Of_Memory)}
                for &x in list {x=kai.read_value(r,kai.Revision)}
            }
        }
        ended,kept:=lists[0],lists[1]
        if !whole(r) || target=={} && len(ended)==0 && expect=={} {return false}
        if x,_:=session_standing(se,team,repo);x.repo_role<.Writer {return settle(se,id,.Unauthorized)}
        out:struct #packed {lacking:u32le,held:kai.Revision}
        if target=={} && kind==.Branch_Move {
            k,refusal:=store_take(sv,team,repo)
            if k==nil {return refuse_store(se,id,refusal)}
            defer store_done(sv,k)
            refs,e:=authority.refs_read(b,team,repo,se.key)
            if e!=.None {return settle(se,id,e)}
            // What only the branch holds goes by the word of who removes it.
            main:=authority.refs_branch(&refs,kai.BRANCH_DEFAULT)
            step,read:=history_step(sv,k,expect,main!={}?main:expect)
            alone:=force==0 && (main=={} || !read || !step.forward)
            out.held,e=authority.branch_move(b,team,repo,se.key,name,expect,{},now,step.ids,alone=alone)
            if e!=.None && e!=.Moved {return settle(se,id,e)}
            if out.held=={} {server_event(sv,team,.Refs,repo)}
            return answer(se,id,mem.ptr_to_bytes(&out))
        }
        if target=={} {
            if len(kept)>0 {
                k,refusal:=store_take(sv,team,repo)
                if k==nil {return refuse_store(se,id,refusal)}
                defer store_done(sv,k)
                refs,re:=authority.refs_read(b,team,repo,se.key)
                if re!=.None {return settle(se,id,re)}
                if !heads_reach(sv,k,&refs,se.key,kept) {return settle(se,id,.Invalid_Argument)}
            }
            pause(sv,.Ref_Write)
            if e:=authority.head_set(b,team,repo,se.key,{},now,ended,nil,kept);e!=.None {return settle(se,id,e)}
            server_event(sv,team,.Refs,repo)
            return answer(se,id,mem.ptr_to_bytes(&out))
        }
        if kind!=.Ephemeral_Set {
            if _,limit:=team_room(sv,team,.Repos);limit!=.None {
                if limit==.Full {return refuse(se,id,limit,full_why(sv,.Repos))}
                return settle(se,id,.Io)
            }
        }
        k,refusal:=store_take(sv,team,repo)
        if k==nil {return refuse_store(se,id,refusal)}
        defer store_done(sv,k)
        gate_enter(k)
        // Read refs under the gate so tombstones added by a concurrent Obliterate
        // (which holds the gate exclusive) are never missed before checking tree_names.
        refs,e:=authority.refs_read(b,team,repo,se.key)
        if e!=.None {return settle(se,id,e)}
        s:=&k.s
        // No ref names a history with a hole: what target reaches beyond the
        // refs that stand is checked whole first, and made durable.
        known:=make([dynamic]kai.Revision,context.temp_allocator)
        for x in refs.branches {append(&known,x.target)}
        for x in refs.heads {append(&known,x.target)}
        gone,ge:=authority.refs_obliterated(&refs)
        if ge!=.None {return settle(se,id,ge)}
        lacking,le:=kai.history_lacking(s,known[:],target,gone)
        if le==.Unauthorized {return refuse(se,id,.Unauthorized,"a commit of that history is not signed by its author: the server keeps none")}
        if le!=.None {return settle(se,id,.Io)}
        if kind==.Ephemeral_Set && lacking>0 {return settle(se,id,.Missing)}
        if store.commit(s)!=.None {return refuse(se,id,.Failed,"the server could not keep the chunks: check its disk")}
        out.lacking=u32le(lacking)
        if lacking==0 {
            // What an admin removed for good no ref names again.
            object,read:=kai.tree_names(s,target,gone)
            if read!=.None {return settle(se,id,.Io)}
            if object!={} {return refuse(se,id,.Gone,GONE_WHY)}
            if kind==.Ephemeral_Set {
                _,err:=proposal_apply(se,k,team,kind,name,target,seconds)
                if err==.None {upload_finish(se,team,repo)}
                return settle(se,id,err)
            }
            pause(sv,.Ref_Write)
            if kind==.Head_Set {
                replaced,covered:=heads_ended(sv,k,&refs,se.key,target,ended)
                e=authority.head_set(b,team,repo,se.key,target,now,replaced,covered)
                if e==.Too_Large {return refuse(se,id,.Invalid,HEADS_WHY)}
                out.held=target
            } else {
                at:=authority.refs_branch(&refs,name)
                step,read:=history_step(sv,k,expect,target)
                switch {
                case step.forward && read:
                case at!=expect:
                    // It is not where its mover saw it: where it is goes back.
                    out.held=at
                    return answer(se,id,mem.ptr_to_bytes(&out))
                case !read: return refuse(se,id,.Failed,"a commit of that history does not read on the server")
                case: return refuse(se,id,.Diverged,fmt.tprintf("%s is at a commit this one does not come from, and what is published only moves forward: "+kai.PROGRAM+" pull takes it, then publish again; "+kai.PROGRAM+" restore and a publish take it back to how it was",name))
                }
                // What it changes is measured from where it is, or, for a
                // branch it makes, from main, which it forks from.
                from:=expect!={} || name==kai.BRANCH_DEFAULT?expect:authority.refs_branch(&refs,kai.BRANCH_DEFAULT)
                changed,diff_err:=move_paths(sv,k,from,step.tree)
                if diff_err!=.None {return refuse(se,id,.Failed,"a commit of that history does not read on the server")}
                stands:authority.Lock
                taken:[]authority.Branch
                if name==kai.BRANCH_DEFAULT {taken=branches_taken(sv,k,&refs,expect,target)}
                out.held,e=authority.branch_move(b,team,repo,se.key,name,expect,target,now,step.ids,changed,&stands,taken)
                if e==.Locked {return refuse_locked(se,id,&stands)}
                // Where it is goes back: its mover pulls it.
                if e==.Moved {e=.None}
            }
            if e!=.None {return settle(se,id,e)}
            if out.held==target {ref_wrote(se,k,team,repo,target)}
            if out.held==target {server_event(sv,team,.Refs,repo)}
        }
        return answer(se,id,mem.ptr_to_bytes(&out))
    case .Branch_Protect:
        repo:=kai.read_value(r,kai.Repo_Id)
        protected:=kai.read_value(r,u8)
        name:=kai.read_sized(r)
        if !whole(r) || protected>1 {return false}
        k,refused:=repo_hold(se,id,team,repo)
        if k==nil {return refused}
        defer store_done(sv,k)
        e:=authority.branch_protect(b,team,repo,se.key,name,protected==1,now)
        if e==.None {server_event(sv,team,.Refs,repo)}
        return settle(se,id,e)
    case .Head_Retire:
        repo:=kai.read_value(r,kai.Repo_Id)
        key:=kai.read_value(r,kai.Key)
        targets:=kai.addresses_read(r)
        if !whole(r) || key=={} || len(targets)>authority.HEADS_DEVICE_MAX {return false}
        k,refused:=repo_hold(se,id,team,repo)
        if k==nil {return refused}
        defer store_done(sv,k)
        retired,e:=authority.head_retire(b,team,repo,se.key,key,targets,now)
        if e==.None && retired>0 {server_event(sv,team,.Refs,repo)}
        n:=u16le(retired)
        return settle(se,id,e,mem.ptr_to_bytes(&n))
    case .Obliterate:
        repo:=kai.read_value(r,kai.Repo_Id)
        count:=int(kai.read_value(r,u16le))
        if r.short || count>authority.OBLITERATED_MAX {return false}
        objects:=make([]store.Hash,count,context.temp_allocator)
        for &o in objects {o=kai.read_value(r,store.Hash)}
        if !whole(r) {return false}
        k,refused:=repo_hold(se,id,team,repo,true)
        if k==nil {return refused}
        defer store_done(sv,k)
        // Hold sweep_lock and gate exclusive across authority.obliterate so no
        // concurrent Head_Set/Branch_Move can publish a ref naming these objects
        // against a stale tombstone list before sweep_repo reclaims them.
        sync.mutex_lock(&k.gate.sweep_lock)
        defer sync.mutex_unlock(&k.gate.sweep_lock)
        sync.rw_mutex_lock(&k.gate.lock)
        added,e:=authority.obliterate(b,team,repo,se.key,objects,now)
        sync.rw_mutex_unlock(&k.gate.lock)
        if e!=.None {return settle(se,id,e)}
        // What only those objects held leaves the disk at once, or now, when a
        // sweep before left some of it.
        here:=false
        for o in objects {here||=store.chunk_here(&k.s,o)}
        if added>0 {server_event(sv,team,.Refs,repo)}
        if added>0 || here {
            swept:Swept
            sweep_repo_locked(sv,k,team,repo,time.now(),&swept,reclaim=true)
        }
        n:=u16le(added)
        return answer(se,id,mem.ptr_to_bytes(&n))
    case .Audit_Read:
        limit:=int(kai.read_value(r,u16le))
        if !whole(r) {return false}
        text,e:=authority.audit_read(b,team,se.key,limit)
        return settle(se,id,e,text)
    case .Holds:
        repo:=kai.read_value(r,kai.Repo_Id)
        revision:=kai.read_value(r,kai.Revision)
        if !whole(r) {return false}
        // A machine says it holds only what it works in, of none when repo is zero.
        o,e:=authority.team_read(b,team)
        if e!=.None {return settle(se,id,e)}
        if _,member:=authority.team_role(&o,se.key);!member || repo!={} && !authority.team_repo_peer(&o,repo,se.key) {return settle(se,id,.Unauthorized)}
        sync.mutex_lock(&sv.lock)
        x:=&sv.slots[se.slot]
        watching:=x.watching && x.watch_team==team
        if watching {x.holds_repo,x.holds=repo,revision}
        sync.mutex_unlock(&sv.lock)
        if !watching {return refuse(se,id,.Invalid,"a connection says what it holds of a team it watches: watch the team first")}
        return answer(se,id)
    case .Sources:
        repo:=kai.read_value(r,kai.Repo_Id)
        revision:=kai.read_value(r,kai.Revision)
        if !whole(r) {return false}
        // The server introduces those that work in the repository alone, and
        // to them alone: who left the team, or reads it only as anyone reads
        // a public one, meets nobody for it.
        o,e:=authority.team_read(b,team)
        if e!=.None {return settle(se,id,e)}
        if _,e=authority.repo_seen(&o,repo,se.key);e!=.None {return settle(se,id,e)}
        if !authority.team_repo_peer(&o,repo,se.key) {return settle(se,id,.Unauthorized)}
        sources:[kai.SOURCES_MAX]kai.Source
        found:=0
        sync.mutex_lock(&sv.lock)
        for &x in sv.slots {
            if found==kai.SOURCES_MAX {break}
            if !x.open || !x.watching || x.watch_team!=team || x.c==nil || revision=={} || x.holds!=revision || x.holds_repo!=repo || x.c.peer==se.key {continue}
            if !authority.team_repo_peer(&o,repo,x.c.peer) {continue}
            meet:=kai.Meeting{source={se.key,se.c.node},repo=repo,revision=revision}
            if !event_put(&x,team,.Meet,mem.ptr_to_bytes(&meet)) {continue}
            kai.link_introduce(&sv.link,se.c.node,x.c.node,.Direct)
            sources[found]={x.c.peer,x.c.node}
            found+=1
        }
        sync.mutex_unlock(&sv.lock)
        return answer(se,id,{u8(found)},mem.slice_to_bytes(sources[:found]))
    }
    return false
}

// Names belong to the repository, independent of the request buffer and connection.
@(private)
Proposal :: struct {
    name:[kai.BRANCH_NAME_MAX]u8,
    length:int,
    revision:kai.Revision,
    author:kai.Key,
    expires:i64,
}

// Under sv.lock. The sweep uses its own clock for all roots.
@(private)
proposals_expire :: proc(k:^Kept,now:i64) {
    #reverse for &p,i in k.proposals {
        if p.expires<=now {ordered_remove(&k.proposals,i)}
    }
}

// A set also holds the shared gate from the history check. The sweep takes
// the current proposals under the exclusive gate just before reclaiming.
@(private)
proposal_apply :: proc(se:^Caller,k:^Kept,team:kai.Team_Id,kind:kai.Msg,name:string,
                       revision:=kai.Revision{},seconds:u32=0) -> (
    body:[]u8,error:authority.Error,
) {
    sv:=se.sv
    o:=authority.team_read(sv.backing,team) or_return
    role:=authority.team_repo_role(&o,k.repo,se.key)
    if !authority.team_repo_peer(&o,k.repo,se.key) || kind==.Ephemeral_Set && role<.Writer {
        return nil,.Unauthorized
    }
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    now:=time.now()._nsec
    proposals_expire(k,now)
    at:=0
    for at<len(k.proposals) {
        p:=&k.proposals[at]
        if string(p.name[:p.length])>=name {break}
        at+=1
    }
    found:=at<len(k.proposals) && string(k.proposals[at].name[:k.proposals[at].length])==name
    if kind==.Ephemeral_List {
        list:=k.proposals[:]
        if name!="" {list=list[at:][:int(found)]}
        w:=kai.writer_make(context.temp_allocator)
        kai.write_value(&w,u16le(len(list)))
        for &p in list {
            kai.write_sized(&w,string(p.name[:p.length]))
            kai.write_value(&w,p.revision)
            kai.write_value(&w,p.author)
            kai.write_value(&w,i64le(p.expires))
        }
        if w.failed {return nil,.Out_Of_Memory}
        return w.data[:],.None
    }
    if kind==.Ephemeral_Drop {
        if !found {return nil,.Missing}
        if k.proposals[at].author!=se.key && role!=.Admin {return nil,.Unauthorized}
        ordered_remove(&k.proposals,at)
        return nil,.None
    }
    if found {
        if k.proposals[at].author!=se.key {return nil,.Unauthorized}
    } else {
        if len(k.proposals)>=kai.EPHEMERAL_MAX {return nil,.Busy}
        if k.proposals==nil {k.proposals=make([dynamic]Proposal,sv.allocator)}
        if ok,_:=inject_at(&k.proposals,at,Proposal{});!ok {return nil,.Out_Of_Memory}
    }
    p:=&k.proposals[at]
    p.length=copy(p.name[:],name)
    p.author,p.revision,p.expires=se.key,revision,now+i64(seconds)*i64(time.Second)
    return nil,.None
}
