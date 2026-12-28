package hub

import "core:mem"
import "core:slice"
import "core:sync"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:store"

// What of a repository's store is given to who reads it and writes nothing
// there: what branches and open solutions reach, and to members what live
// sessions and ephemeral refs show them too. Any other chunk, a device's backup above
// all, is to them one the server does not hold.

// Whom the chunks of a repository are given to.
@(private)
Shown_To :: enum u8 {Anyone,Readers,Whole}

// The chunks some commits reach, kept from one request to the next.
@(private)
Shown :: struct {
    tips:[]kai.Revision,            // sorted: the commits
    past:[]kai.Revision,            // sorted: what they reach of these is not here
    gone:int,                       // files removed for good by then
    chunks:map[store.Hash]struct{}, // a node here has all it names here
    closed:map[store.Hash]struct{}, // files whose chunks were not read yet
}

@(private)
shown_destroy :: proc(x:^Shown,allocator:mem.Allocator) {
    delete(x.tips,allocator)
    delete(x.past,allocator)
    delete(x.chunks)
    delete(x.closed)
    x^={}
}

// Whom the session is in a repository of team it reads. A cache is whole to
// who reads it.
@(private)
session_shown :: proc(se:^Caller,team:kai.Team_Id,repo:kai.Repo_Id) -> Shown_To {
    x,_:=session_standing(se,team,repo)
    if repo==kai.CACHE || repo==kai.RELEASES || x.repo_role>=.Writer || session_scope(se,team,.Read) {return .Whole}
    return x.peer?.Readers:.Anyone
}

// The commits shown with what they come from, each list sorted, in the temp
// allocator: branches and open solutions, plus live sessions and ephemeral refs
// for members.
@(private)
shown_tips :: proc(sv:^Server,k:^Kept,refs:^authority.Refs,to:Shown_To) -> (branches,live:[]kai.Revision,ok:bool) {
    sorted :: proc(list:[]kai.Revision) -> []kai.Revision {
        slice.sort_by(list,proc(a,b:kai.Revision) -> bool {
            a,b:=a,b
            return mem.compare(a[:],b[:])<0
        })
        return slice.unique(list)
    }
    tips,more:=make([dynamic]kai.Revision,0,len(refs.branches),context.temp_allocator),make([dynamic]kai.Revision,context.temp_allocator)
    for x in refs.branches {append(&tips,x.target)}
    solutions,e:=authority.proposal_tips(sv.backing,k.repo)
    if e!=.None {return nil,nil,false}
    append(&tips,..solutions)
    if to==.Readers {
        sync.mutex_lock(&sv.lock)
        for &p in k.proposals {append(&more,p.revision)}
        for &x in sv.slots {
            if x.open && x.watching && x.live.repo==k.repo && x.live.revision!={} {append(&more,x.live.revision)}
        }
        sync.mutex_unlock(&sv.lock)
    }
    return sorted(tips[:]),sorted(more[:]),true
}

// Whether one of tips is want or comes from it. One walk of the graph in
// memory, whatever the tips.
@(private)
tips_reach :: proc(sv:^Server,k:^Kept,tips:[]kai.Revision,want:kai.Revision) -> bool {
    sync.mutex_lock(&k.graph_lock)
    defer sync.mutex_unlock(&k.graph_lock)
    return kai.graph_reaches(graph_with(sv,k,tips),tips,want)
}

// The graph in memory of the repository of k with tips in it, those that read.
// Under its lock.
@(private="file")
graph_with :: proc(sv:^Server,k:^Kept,tips:[]kai.Revision) -> ^kai.Graph_Index {
    g:=&k.graph
    if g.revisions.allocator.procedure==nil {kai.graph_init(g,sv.allocator)}
    for x in tips {kai.graph_extend(g,&k.s,{x})}
    return g
}

// Brings x to what tips reach and past do not, reading only the commits it
// does not have; again from none once a tip it had is reached no more. False
// when memory ran out or one of them does not read.
@(private="file")
shown_read :: proc(sv:^Server,k:^Kept,x:^Shown,tips,past:[]kai.Revision,gone:[]store.Hash,scratch:[]u8) -> (ok:bool) {
    if x.chunks!=nil && x.gone==len(gone) && slice.equal(x.tips,tips) && slice.equal(x.past,past) {return true}
    kept:=x.chunks!=nil && x.gone==len(gone) && slice.equal(x.past,past)
    for old in x.tips {kept&&=tips_reach(sv,k,tips,old)}
    if !kept {
        shown_destroy(x,sv.allocator)
        x.chunks,x.closed=make(map[store.Hash]struct{},sv.allocator),make(map[store.Hash]struct{},sv.allocator)
    }
    defer if !ok {shown_destroy(x,sv.allocator)}
    span:=kai.span_make()
    span.obliterated=gone
    {
        sync.mutex_lock(&k.graph_lock)
        defer sync.mutex_unlock(&k.graph_lock)
        g:=graph_with(sv,k,tips)
        marked:=make([]bool,len(g.revisions),context.temp_allocator)
        found:=make([dynamic]kai.Revision,context.temp_allocator)
        for list in ([2][]kai.Revision{past,x.tips}) {
            for old in list {
                if old in g.lookup && kai.graph_mark(g,{old},marked)!=.None {return false}
            }
        }
        had:=slice.clone(marked,context.temp_allocator)
        for tip in tips {
            if tip in g.lookup && kai.graph_mark(g,{tip},marked,&found)!=.None {return false}
        }
        for revision in found {
            for p in kai.graph_parents(g,g.lookup[revision]) {
                if had[p] {kai.span_stop(&span,{g.revisions[p]})}
            }
        }
        kai.span_history(&k.s,&span,found[:])
    }
    read:=make([dynamic]store.Hash,context.temp_allocator)
    for list in ([2][]store.Hash{span.commits[:],span.folders[:]}) {
        for a in list {
            if kai.object_chunks(&k.s,a,scratch,&x.chunks,&read)!=.None {return false}
        }
    }
    for a in span.files {
        if a not_in x.chunks {x.closed[a]={}}
    }
    tips_own,e1:=slice.clone(tips,sv.allocator)
    past_own,e2:=slice.clone(past,sv.allocator)
    delete(x.tips,sv.allocator)
    delete(x.past,sv.allocator)
    x.tips,x.past,x.gone=tips_own,past_own,len(gone)
    return e1==nil && e2==nil
}

// Whether a is a chunk of x. A file is read as one of its chunks is asked, and
// every one not read yet when a is of none: who asks from the root of a file
// down never does that.
@(private="file")
shown_has :: proc(k:^Kept,x:^Shown,a:store.Hash,scratch:[]u8,read:^[dynamic]store.Hash) -> bool {
    clear(read)
    if a in x.closed {
        // One that is not whole here gives what of it is.
        kai.object_chunks(&k.s,a,scratch,&x.chunks,read)
        delete_key(&x.closed,a)
    } else if a not_in x.chunks && len(x.closed)>0 {
        for file in x.closed {kai.object_chunks(&k.s,file,scratch,&x.chunks,read)}
        clear(&x.closed)
    }
    return a in x.chunks
}

// Of addresses, those a request of to may have of the store of k, in the temp
// allocator: none of gone (sorted). False when memory ran out or what is shown
// does not read.
@(private)
shown_of :: proc(sv:^Server,k:^Kept,to:Shown_To,refs:^authority.Refs,gone,addresses:[]store.Hash) -> (may:map[store.Hash]struct{},ok:bool) {
    may=make(map[store.Hash]struct{},len(addresses),context.temp_allocator)
    if to==.Whole {
        for a in addresses {
            if !kai.hash_listed(gone,a) {may[a]={}}
        }
        return may,true
    }
    branches,live,readable:=shown_tips(sv,k,refs,to)
    if !readable {return nil,false}
    scratch:=kai.scratch_make()
    read:=make([dynamic]store.Hash,context.temp_allocator)
    sync.mutex_lock(&k.shown_lock)
    defer sync.mutex_unlock(&k.shown_lock)
    // Of the sessions first: they are few, and what they lack is asked of the branches.
    if len(live)>0 {
        if !shown_read(sv,k,&k.shown_live,live,branches,gone,scratch) {return nil,false}
        for a in addresses {
            if shown_has(k,&k.shown_live,a,scratch,&read) {may[a]={}}
        }
    }
    if !shown_read(sv,k,&k.shown,branches,nil,gone,scratch) {return nil,false}
    for a in addresses {
        if a not_in may && shown_has(k,&k.shown,a,scratch,&read) {may[a]={}}
    }
    return may,true
}
