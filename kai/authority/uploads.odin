package authority

import "base:runtime"
import "mirai:kai"

// The devices that send a repository its objects now, in one document: what
// each sent stays on the server while its upload is renewed, before any ref
// names it.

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
