package hub

import "core:log"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:store"

// The files a repository published, kept a second time as packs in the server's
// bucket (--r2-chunks), so a large download reads them from there, by ranges of
// URLs the server signs, and not through the server's own line. The store on the
// disk stays the authority: the bucket is only offered for what the store holds,
// whoever downloads checks each chunk against its address, and what the bucket
// does not give comes from the server. Only what a branch reaches goes there.

PACKED_ANSWER :: 512<<10 // bytes of an answer past which it offers no more packs

// Brings the packs of every repository up to date: first what is in the bucket
// is learnt, then what its branches reach and is not there goes, then packs
// that are mostly dead, or hold anything removed for good, are written again.
// A failure of the bucket leaves the rest to the next pass.
server_packs :: proc(sv:^Server,now:=time.Time{}) -> (sealed:int,compacted:int,error:kai.Error) {
    if !sv.options.r2_chunks || sv.s3.cfg=={} {return}
    at:=now=={}?time.now():now
    teams,_:=authority.teams_list(sv.backing)
    for team in teams {
        o,e:=authority.team_read(sv.backing,team)
        if e!=.None {continue}
        for x in o.repos {
            if sync.atomic_load(&sv.stopping) {return}
            if !store_exists(sv,team,x.id) {continue}
            if pe:=repo_packs(sv,team,x.id,at,&sealed,&compacted);pe!=.None {
                log.warnf("the packs of repository %s are not up to date in the bucket: %s",id_text(x.id),kai.error_text(pe))
                error=pe
            }
        }
    }
    if e:=packs_forget(sv);e!=.None {error=e}
    return
}

// Takes from the bucket the packs of the repositories no team lists any more.
@(private)
packs_forget :: proc(sv:^Server) -> kai.Error {
    blobs:=sv.blobs.list(sv.blobs.data,"repos/") or_return
    kept:=make(map[Store_Place]bool,context.temp_allocator)
    for x in blobs {
        rest:=strings.trim_prefix(x.name,"repos/")
        team_name,_:=strings.split_iterator(&rest,"/")
        repo_name,_:=strings.split_iterator(&rest,"/")
        p:Store_Place
        if !kai.hex_parse(team_name,p.team[:]) || !kai.hex_parse(repo_name,p.repo[:]) {continue}
        keep,known:=kept[p]
        if !known {
            o,e:=authority.team_read(sv.backing,p.team)
            _,listed:=authority.team_repo(&o,p.repo)
            // A team that does not read now still has its repositories.
            keep=e==.None?listed:e!=.Missing
            kept[p]=keep
        }
        if !keep {sv.blobs.delete(sv.blobs.data,x.name) or_return}
    }
    return .None
}

@(private)
repo_packs :: proc(sv:^Server,team:kai.Team_Id,repo:kai.Repo_Id,now:time.Time,sealed,compacted:^int) -> kai.Error {
    c:=&sv.s3
    prefix:=pack_prefix(c,team,repo,.Data)
    // Held, the repository is not removed; its store is, between two packs, everyone's.
    k,refusal:=store_take(sv,team,repo)
    if k==nil {return refusal==.Missing?.None:.Io}
    defer store_done(sv,k)
    if !k.packs_read {
        index:=pack_rebuild_index(c,prefix,sv.allocator) or_return
        packs_set(k,index)
    }
    refs,e:=authority.refs_read(sv.backing,team,repo,{},true)
    gone:[]store.Hash
    if e==.None {gone,e=authority.refs_obliterated(&refs)}
    if e!=.None {return .Io}
    live:=make(map[store.Hash]bool,context.temp_allocator)
    wanted:=make([dynamic]store.Hash,context.temp_allocator)
    {
        sync.rw_mutex_shared_lock(&sv.fence)
        defer sync.rw_mutex_shared_unlock(&sv.fence)
        span:=kai.span_make()
        span.obliterated=gone
        for b in refs.branches {kai.span_history(&k.s,&span,{b.target})}
        listed:=make(map[store.Hash]struct{},allocator=context.temp_allocator)
        chunks:=make([dynamic]store.Hash,context.temp_allocator)
        scratch:=kai.scratch_make()
        for a in span.files {
            // What does not read here goes nowhere, and what it had there stays.
            if kai.object_chunks(&k.s,a,scratch,&listed,&chunks)!=.None {return .Corrupt}
        }
        for a in chunks {
            live[a]=true
            if a not_in k.packs {append(&wanted,a)}
        }
    }
    bytes,me:=make([dynamic]u8,0,PACK_TARGET,context.allocator)
    if me!=nil {return .Out_Of_Memory}
    defer delete(bytes)
    for at:=0;at<len(wanted); {
        if sync.atomic_load(&sv.stopping) || sync.atomic_load(&k.closing) {return .None}
        clear(&bytes)
        batch:=make([dynamic]Pack_Chunk,context.temp_allocator)
        size:=PACK_HEADER+PACK_FOOTER
        scratch:=kai.scratch_make()
        sync.rw_mutex_shared_lock(&sv.fence)
        for at<len(wanted) {
            chunk,ce:=store.chunk_read(&k.s,wanted[at],scratch)
            // One that a sweep took since is no more to be sent.
            if ce!=.None {at+=1;continue}
            size+=36+len(chunk)+PACK_ENTRY
            if size>PACK_TARGET && len(batch)>0 {break}
            from:=len(bytes)
            append(&bytes,..chunk)
            append(&batch,Pack_Chunk{wanted[at],bytes[from:]})
            at+=1
        }
        sync.rw_mutex_shared_unlock(&sv.fence)
        if len(batch)==0 {break}
        digest,entries:=pack_seal(c,prefix,.Data,batch[:],context.allocator) or_return
        defer delete(entries)
        sealed^+=1
        sync.rw_mutex_lock(&k.packs_lock)
        for x in entries {k.packs[x.hash]={digest,x}}
        sync.rw_mutex_unlock(&k.packs_lock)
    }
    // Which packs are worth writing again is known without reading them.
    Load :: struct {live,total:int}
    loads:=make(map[store.Hash]Load,context.temp_allocator)
    for h,x in k.packs {
        load:=loads[x.pack]
        load.total+=x.entry.size
        if live[h] {load.live+=x.entry.size}
        loads[x.pack]=load
    }
    stale:=false
    for _,x in loads {stale||=x.live<x.total && (len(gone)>0 || x.live*2<x.total)}
    if !stale {return .None}
    pack_sweep(c,prefix,live,time.to_unix_seconds(now)-i64(store.GRACE/time.Second),len(gone)>0,compacted) or_return
    index:=pack_rebuild_index(c,prefix,sv.allocator) or_return
    packs_set(k,index)
    return .None
}

@(private)
packs_set :: proc(k:^Kept,index:Pack_Index) {
    sync.rw_mutex_lock(&k.packs_lock)
    old:=k.packs
    k.packs,k.packs_read=index,true
    sync.rw_mutex_unlock(&k.packs_lock)
    delete(old)
}

// Answers where the bucket has the chunks of addresses: the packs that hold them,
// each as a URL that reads it for some minutes, and of each chunk of may which address
// asked it is, its pack and its bytes there, raw. What is not said comes by Get.
@(private)
packed_answer :: proc(se:^Caller,id:u32,team:kai.Team_Id,repo:kai.Repo_Id,k:^Kept,may:^map[store.Hash]struct{},addresses:[]store.Hash) -> bool {
    sv:=se.sv
    c:=&sv.s3
    prefix:=pack_prefix(c,team,repo,.Data)
    urls:=kai.writer_make(context.temp_allocator)
    ranges:=kai.writer_make(context.temp_allocator)
    packs:=make(map[store.Hash]u16,context.temp_allocator)
    count:=0
    sync.rw_mutex_shared_lock(&k.packs_lock)
    for a,i in addresses {
        x,held:=k.packs[a]
        if !held || a not_in may^ || !store.chunk_here(&k.s,a) {continue}
        n,named:=packs[x.pack]
        if !named {
            if len(urls.data)>PACKED_ANSWER {continue}
            url,e:=s3_presign(c,"GET",pack_key(prefix,x.pack),0)
            if e!=.None {continue}
            n=u16(len(packs))
            packs[x.pack]=n
            kai.write_sized(&urls,url)
        }
        kai.write_value(&ranges,kai.Packed_Chunk{u16le(i),u16le(n),u32le(x.entry.offset),u32le(x.entry.size)})
        count+=1
    }
    sync.rw_mutex_shared_unlock(&k.packs_lock)
    counts:=[2]u16le{u16le(len(packs)),u16le(count)}
    head:=kai.writer_make(context.temp_allocator)
    kai.write_value(&head,counts)
    kai.write_bytes(&head,urls.data[:])
    if urls.failed || ranges.failed || head.failed {return refuse(se,id,.Failed,"the server ran out of memory: try again later")}
    return answer(se,id,head.data[:],ranges.data[:])
}
