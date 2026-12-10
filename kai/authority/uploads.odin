package authority

import "base:runtime"
import "mirai:kai"

// The devices that send a repository its objects now, in one document: what
// each sent stays on the server while its upload is renewed, before any ref
// names it. An upload ends when a ref names what it sent, UPLOAD_QUIET_DAYS
// after its device last renewed it, or UPLOAD_DAYS after it began however
// often it was renewed: so a sweep keeps what was written since the oldest
// upload began, and no device holds that time back for ever.

UPLOAD_DAYS :: 14
UPLOAD_QUIET_DAYS :: 7
@(private) DAY :: 24*3600*1_000_000_000 // ns

Upload :: struct {
    key:kai.Key,
    since:i64,   // ns: when it began
    renewed:i64, // ns: when the device last said it goes on
}

Uploads :: struct {
    uploads:[dynamic]Upload, // sorted by key, each once
}

@(private)
upload_id :: proc(u:^Upload) -> kai.Key {return u.key}

@(private)
uploads_encode :: proc(u:^Uploads,allocator:runtime.Allocator) -> (w:kai.Writer) {
    w=doc_writer(.Uploads,allocator)
    kai.write_value(&w,u16le(len(u.uploads)))
    for x in u.uploads {
        kai.write_value(&w,x.key)
        kai.write_value(&w,i64le(x.since))
        kai.write_value(&w,i64le(x.renewed))
    }
    return
}

@(private)
uploads_decode :: proc(body:[]u8,allocator:runtime.Allocator) -> (uploads:Uploads,error:Error) {
    r:=kai.Reader{data=body}
    count:=int(kai.read_value(&r,u16le))
    if r.short || count>UPLOADS_MAX {return {},.Corrupt}
    uploads.uploads=make([dynamic]Upload,allocator)
    for _ in 0..<count {
        x:=Upload{key=kai.read_value(&r,kai.Key),since=i64(kai.read_value(&r,i64le)),renewed=i64(kai.read_value(&r,i64le))}
        at,found:=place(uploads.uploads[:],x.key)
        if r.short || found || at!=len(uploads.uploads) || x.key=={} || x.renewed<x.since {return {},.Corrupt}
        if _,e:=append(&uploads.uploads,x);e!=nil {return {},.Out_Of_Memory}
    }
    if r.short || r.at!=len(r.data) {return {},.Corrupt}
    return uploads,.None
}

// Whether an upload still holds what it sent at now (ns).
@(private)
upload_live :: proc(u:Upload,now:i64) -> bool {
    return now-u.since<UPLOAD_DAYS*DAY && now-u.renewed<UPLOAD_QUIET_DAYS*DAY
}

// A repository with no document has no upload under way.
@(private)
uploads_load :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,allocator:runtime.Allocator) -> (uploads:Uploads,version:Version,error:Error) {
    name:[DOC_NAME]u8
    body,held,e:=load(b,repo_doc("uploads",org,repo,name[:]),.Uploads,allocator)
    if e==.Missing {return {uploads=make([dynamic]Upload,allocator)},{},.None}
    if e!=.None {return {},{},e}
    uploads=uploads_decode(body,allocator) or_return
    return uploads,held,.None
}

// The last upload to end takes the document with it.
@(private)
uploads_save :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,uploads:^Uploads,expect:Version,allocator:runtime.Allocator) -> Error {
    name:[DOC_NAME]u8
    w:=uploads_encode(uploads,allocator)
    if len(uploads.uploads)==0 {clear(&w.data)}
    return save(b,repo_doc("uploads",org,repo,name[:]),&w,expect)
}

// --- What a server calls, in allocator, which the caller frees at once.

// Notes that the device key sends objects to a repository at now (ns): its
// upload begins, or goes on from when it began; one past its time begins
// again. Too_Large when the document keeps as many as it may.
upload_renew :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,key:kai.Key,now:i64,allocator:=context.temp_allocator) -> Error {
    if key=={} {return .Invalid_Argument}
    for _ in 0..<UPDATE_TRIES {
        uploads,version:=uploads_load(b,org,repo,allocator) or_return
        at,found:=place(uploads.uploads[:],key)
        switch {
        case found && upload_live(uploads.uploads[at],now): uploads.uploads[at].renewed=max(uploads.uploads[at].renewed,now)
        case found: uploads.uploads[at]={key,now,now}
        case: insert(&uploads.uploads,at,Upload{key,now,now},UPLOADS_MAX) or_return
        }
        if e:=uploads_save(b,org,repo,&uploads,version,allocator);e!=.Conflict {return e}
    }
    return .Busy
}

// Ends the upload of the device key: a ref names what it sent.
upload_end :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,key:kai.Key,allocator:=context.temp_allocator) -> Error {
    for _ in 0..<UPDATE_TRIES {
        uploads,version:=uploads_load(b,org,repo,allocator) or_return
        at,found:=place(uploads.uploads[:],key)
        if !found {return .None}
        ordered_remove(&uploads.uploads,at)
        if e:=uploads_save(b,org,repo,&uploads,version,allocator);e!=.Conflict {return e}
    }
    return .Busy
}

// When (ns) the oldest upload of a repository that still goes on at now
// began: what was written since then a sweep keeps. 0 with none. Those past
// their time leave the document.
uploads_since :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,now:i64,allocator:=context.temp_allocator) -> (since:i64,error:Error) {
    for _ in 0..<UPDATE_TRIES {
        uploads,version:=uploads_load(b,org,repo,allocator) or_return
        since=0
        ended:=0
        #reverse for u,i in uploads.uploads {
            if upload_live(u,now) {
                since=since==0?u.since:min(since,u.since)
                continue
            }
            ordered_remove(&uploads.uploads,i)
            ended+=1
        }
        if ended==0 {return since,.None}
        if e:=uploads_save(b,org,repo,&uploads,version,allocator);e!=.Conflict {return since,e}
    }
    return 0,.Busy
}
