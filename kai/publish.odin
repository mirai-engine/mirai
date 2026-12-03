package kai

import "core:fmt"
import "core:slice"
import "core:sync"
import "core:time"
import "mirai:store"

// Publishing moves a shared bookmark for the whole org and, when the org has
// nodes (its servers), uploads all it names to each of them first: the
// bookmark moves here only once every node holds it whole, as a push that
// fails leaves the remote as it was. A commit moves no shared bookmark: it
// is the device's own record (commit_share), which the agent tells the org's
// connected machines at once and the others when they connect.

PUBLISH_WAIT :: 10*time.Second  // at most, a publish waits this long for the org's nodes to connect
PUBLISH_QUIET :: 30*time.Second // a node that takes nothing and holds nothing new for this long fails the publish

// What a publish moved.
Published :: struct {
    nodes:int,     // nodes of the org that hold the bookmark whole now; 0 when the org has none
    bytes:i64,     // of the chunks this machine sent them meanwhile
    server:string, // host:port the org lists for its node, in the temp allocator; "" when none
}

// Moves the shared bookmark name of a repository of org to target for the
// whole org. With nodes in the org it signs the next record, tells each node
// of it and returns once every one holds all it names (a node takes a record
// only then, peer_refs_whole), and only then moves the bookmark here. A node
// not connected within PUBLISH_WAIT, one whose connection ends and one that
// takes nothing for PUBLISH_QUIET fail it, as does a record another machine
// published meanwhile: the bookmark stays where it was. Why in why.
agent_publish :: proc(a:^Agent,org:Org_Id,repo:Repo_Id,name:string,target:Revision,why:^string=nil) -> (published:Published,error:Error) {
    s,se:=team_store(&a.team,org)
    if se!=.None {return {},agent_fail(why,se,"this machine is no member of that org: join it with an invite from one of its admins")}
    o,_,oe:=org_effective_head(s,org,context.temp_allocator)
    if oe!=.None {return {},agent_fail(why,oe,"this machine is no member of that org: join it with an invite from one of its admins")}
    list:=make([dynamic]Bookmark_Ref,context.temp_allocator)
    if refs,_,re:=repo_refs_head(s,org,repo,context.temp_allocator);re==.None {
        for b in refs.bookmarks {
            if b.name!=name {append(&list,b)}
        }
    }
    append(&list,Bookmark_Ref{name,target})
    address,e:=repo_refs_sign(s,&o,repo,&a.team.identity,list[:],time.now()._nsec)
    #partial switch e {
    case .None:
    case .Unauthorized: return {},agent_fail(why,e,"only a writer of the org publishes: ask an admin for the role")
    case .Missing: return {},agent_fail(why,e,"the repository is not in the org: publish it from its project first")
    case: return {},agent_fail(why,e,"the store refused the bookmarks: give this user access to the store")
    }
    nodes:=make([dynamic]Key,context.temp_allocator)
    for m in o.members {
        if m.role==.Node && m.key!=a.team.identity.key {append(&nodes,m.key)}
    }
    if len(nodes)>0 {
        _,published.server,_=org_server(&o)
        if ce:=store.commit(s);ce!=.None {return {},agent_fail(why,store_error(ce),"the store refused the bookmarks: give this user access to the store")}
        published.bytes=agent_publish_wait(a,s,org,repo,address,nodes[:],published.server,why) or_return
        published.nodes=len(nodes)
    }
    repo_refs_accept(s,&o,address)
    if _,held,he:=repo_refs_head(s,org,repo,context.temp_allocator);he!=.None || held!=address {
        return {},agent_fail(why,.Invalid_Argument,"another machine published to this repository meanwhile, so main did not move: update from main, then publish again")
    }
    if ce:=store.commit(s);ce!=.None {return {},agent_fail(why,store_error(ce),"the store refused the bookmarks: give this user access to the store")}
    agent_changed(a)
    return
}

// Tells every node the record at address and waits until each tells it back,
// which it does once it holds all the record names; the bytes sent to them
// meanwhile.
@(private)
agent_publish_wait :: proc(a:^Agent,s:^store.Store,org:Org_Id,repo:Repo_Id,address:store.Hash,nodes:[]Key,server:string,why:^string) -> (bytes:i64,error:Error) {
    at:=server!=""?server:"the org's server"
    agent_org_wait(a,org,PUBLISH_WAIT)
    peers:=peers_live(a)
    defer peers_unpin(a,peers)
    held:=make([]^Peer,len(nodes),context.temp_allocator)
    for p in peers {
        if k,found:=slice.linear_search(nodes,p.conn.peer);found && held[k]==nil {held[k]=p}
    }
    for p in held {
        if p==nil {return 0,agent_fail(why,.Unreachable,fmt.tprintf("%s is not reachable, so main did not move: check that mirai kai serve runs there and that this machine reaches it, then publish again",at))}
    }
    mine:=repo_refs_get(s,address,false,context.temp_allocator) or_return
    k:=Tell_Key{kind=.Repo,org=org}
    id:=repo
    copy(k.id[:16],id[:])
    sent:=make([]i64,len(held),context.temp_allocator)
    for p,i in held {
        sent[i]=sync.atomic_load(&p.sent)
        if !peer_tell(p,{{kind=.Repo,org=org,id=k.id,address=address}}) {
            return 0,agent_fail(why,.Unreachable,fmt.tprintf("the connection to %s ended, so main did not move: publish again",at))
        }
    }
    quiet:=time.tick_now()
    last:i64
    for {
        whole,ended:=true,false
        bytes=0
        for p,i in held {
            bytes+=sync.atomic_load(&p.sent)-sent[i]
            sync.mutex_lock(&p.lock)
            told,ok:=p.told[k]
            whole&&=ok && told==address
            ended||=p.phase==.Ended
            sync.mutex_unlock(&p.lock)
        }
        if whole {return bytes,.None}
        if ended || sync.atomic_load(&a.stopping) {
            return bytes,agent_fail(why,.Unreachable,fmt.tprintf("the connection to %s ended before it held main, so main did not move: publish again",at))
        }
        if r,held_address,he:=repo_refs_head(s,org,repo,context.temp_allocator);he==.None && held_address!=address && r.seq>=mine.seq {
            return bytes,agent_fail(why,.Invalid_Argument,"another machine published to this repository meanwhile, so main did not move: update from main, then publish again")
        }
        if bytes!=last {last,quiet=bytes,time.tick_now()}
        if time.tick_since(quiet)>=PUBLISH_QUIET {
            return bytes,agent_fail(why,.Unreachable,fmt.tprintf("%s took nothing for %d s and did not take main, so main did not move: check that it runs this version of Mirai and that this machine writes in its org, then publish again",at,int(PUBLISH_QUIET/time.Second)))
        }
        time.sleep(20*time.Millisecond)
    }
}

// How many other machines of org are connected now: those a commit or a
// publish reaches at once.
agent_org_peers :: proc(a:^Agent,org:Org_Id) -> (n:int) {
    peers:=peers_live(a)
    defer peers_unpin(a,peers)
    for p in peers {
        if _,ok:=agent_role(a,org,p.conn.peer);ok && p.conn.peer!=a.team.identity.key {n+=1}
    }
    return
}

// Waits, at most timeout, for the members a process that just started asks
// first (agent_org_wait), then until each connected member of org told of the
// shared bookmarks of repo it holds and this store took them when newer: an
// update or a publish then reads where they are as the org holds them, not as
// this store last heard. Whether they settled.
agent_refs_settle :: proc(a:^Agent,org:Org_Id,repo:Repo_Id,timeout:time.Duration) -> bool {
    started:=time.tick_now()
    agent_org_wait(a,org,timeout)
    s,se:=team_store(&a.team,org)
    if se!=.None {return false}
    k:=Tell_Key{kind=.Repo,org=org}
    id:=repo
    copy(k.id[:16],id[:])
    for {
        o,_,oe:=org_effective_head(s,org,context.temp_allocator)
        if oe!=.None {return false}
        settled:=true
        peers:=peers_live(a)
        for p in peers {
            if _,member:=org_role(&o,p.conn.peer);!member {continue}
            sync.mutex_lock(&p.lock)
            told,ok:=p.told[k]
            // A member tells all it holds in its Hello: one that told nothing yet may still tell of the repository.
            heard:=len(p.told)>0
            sync.mutex_unlock(&p.lock)
            if !heard {settled=false} else if ok {
                // Here is not taken: its puller moves the head after it fetched the record.
                _,follows,fe:=repo_refs_follows(s,&o,told)
                if fe==.Missing || follows {settled=false}
            }
        }
        peers_unpin(a,peers)
        if settled {return true}
        if sync.atomic_load(&a.stopping) || time.tick_since(started)>=timeout {return false}
        time.sleep(20*time.Millisecond)
    }
}
