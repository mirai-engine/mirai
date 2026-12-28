package service

import "core:fmt"
import "core:hash"
import "core:net"
import "core:strings"
import "core:sync"
import "core:thread"
import "mirai:kai"
import "mirai:kai/hub"
import "mirai:online"
import "mirai:store"

// A public release for whoever has no Mirai: a ZIP of its folder, made as it is sent,
// that starts once it is unpacked. Its files are stored as they are, for their assets are
// compressed already, and the length is known before the first byte.

@(private) DOWNLOADS_PER_IP :: 2
@(private) ZIP_MAX :: 1<<32-1 // of a file without the extension for larger ones, and of its places

@(private)
Download_Job :: struct {
    job:Http_Job,
    publisher:kai.Principal_Id,
    game:online.Game_Id,
    release:online.Release_Id,
    tree:store.Hash,
    worker:^thread.Thread,
}

@(private)
Zip_File :: struct {
    using file:kai.File,
    bytes:[]u8, // instead of its object
    crc,at:u32,
}

@(private)
zip_head :: proc(w:^kai.Writer,f:^Zip_File,central:bool) {
    mode:=u32(f.kind==.Executable?0o100755:0o100644)
    kai.write_value(w,u32le(central?0x02014b50:0x04034b50))
    if central {kai.write_value(w,u16le(3<<8|20))} // made on Unix: the mode of the file counts
    // Version, UTF-8 names, stored, 1980-01-01.
    for x in ([5]u16le{20,1<<11,0,0,1<<5|1}) {kai.write_value(w,x)}
    for x in ([3]u32le{u32le(f.crc),u32le(f.size),u32le(f.size)}) {kai.write_value(w,x)}
    kai.write_value(w,u16le(len(f.path)))
    kai.write_value(w,u16le(0))
    if central {
        for x in ([3]u16le{0,0,0}) {kai.write_value(w,x)}
        kai.write_value(w,u32le(mode<<16))
        kai.write_value(w,u32le(f.at))
    }
    kai.write_string(w,f.path)
}

// Gives the bytes of a file, in parts, to each.
@(private)
zip_read :: proc(s:^store.Store,f:^Zip_File,buffer:[]u8,data:rawptr,each:proc(data:rawptr,bytes:[]u8) -> bool) -> bool {
    if f.bytes!=nil || f.size==0 {return each(data,f.bytes)}
    o,e:=store.object_open(s,f.address)
    if e!=.None {return false}
    defer store.object_close(&o)
    if store.object_size(&o)!=f.size {return false}
    for at:=u64(0);at<f.size; {
        part:=buffer[:min(u64(len(buffer)),f.size-at)]
        if store.object_read(&o,at,part)!=.None || !each(data,part) {return false}
        at+=u64(len(part))
    }
    return true
}

@(private)
download_run :: proc(d:^Download_Job) {
    defer kai.thread_end()
    j:=&d.job
    defer net.close(j.socket)
    held,he:=hub.releases_take(j.sv,d.publisher)
    if he!=.None {http_json(j,struct {active:bool}{false},404);return}
    defer hub.releases_done(j.sv,held)
    s:=held.s
    found:=make([dynamic]kai.File,context.temp_allocator)
    te:=kai.tree_files(s,d.tree,&found,context.temp_allocator)
    files:=make([]Zip_File,len(found),context.temp_allocator)
    buffer:=make([]u8,256<<10,context.temp_allocator)
    total,ends:u64=0,22
    for f,i in found {
        x:=&files[i]
        x.file=f
        if f.path=="mirai.play" && f.size>0 && f.size<512 {
            // The release says which it is, as an installation writes it.
            template:string
            copied:=zip_read(s,x,buffer,&template,proc(data:rawptr,bytes:[]u8) -> bool {
                (^string)(data)^=strings.clone(string(bytes),context.temp_allocator)
                return true
            })
            game,_:=strings.split_iterator(&template,"\n")
            _,_=strings.split_iterator(&template,"\n")
            if copied && game==hub.id_text(d.game) {
                x.bytes=transmute([]u8)fmt.tprintf("%s\n%s\n%s",game,hub.id_text(d.release),template)
                x.size=u64(len(x.bytes))
            }
        }
        x.at=u32(min(total,ZIP_MAX))
        total+=u64(30+len(x.path))+x.size
        ends+=u64(46+len(x.path))
    }
    if te!=.None || total+ends>ZIP_MAX || len(files)>int(max(u16)) {
        http_json(j,struct {active:bool}{false},te!=.None?500:404)
        return
    }
    if !http_header(j,200,"application/zip",i64(total+ends),"Content-Disposition: attachment\r\n") {return}
    // Each is read twice, for the ZIP says the checksum of a file before its bytes and
    // many programs that open one do not take it after.
    for &x in files {
        if sync.atomic_load(&j.sv.stopping) {return}
        if !zip_read(s,&x,buffer,&x.crc,proc(data:rawptr,bytes:[]u8) -> bool {
            crc:=(^u32)(data)
            crc^=hash.crc32(bytes,crc^)
            return true
        }) {return}
        w:=kai.writer_make(context.temp_allocator)
        zip_head(&w,&x,false)
        if !hub.http_send(j.socket,w.data[:]) {return}
        if !zip_read(s,&x,buffer,j,proc(data:rawptr,bytes:[]u8) -> bool {
            j:=(^Http_Job)(data)
            return !sync.atomic_load(&j.sv.stopping) && (len(bytes)==0 || hub.http_send(j.socket,bytes))
        }) {return}
    }
    w:=kai.writer_make(context.temp_allocator)
    for &x in files {zip_head(&w,&x,true)}
    kai.write_value(&w,u32le(0x06054b50))
    for x in ([4]u16le{0,0,u16le(len(files)),u16le(len(files))}) {kai.write_value(&w,x)}
    kai.write_value(&w,u32le(ends-22))
    kai.write_value(&w,u32le(total))
    kai.write_value(&w,u16le(0))
    if !w.failed {hub.http_send(j.socket,w.data[:])}
}

// path: releases/<release>/artifacts/<target>.
@(private)
http_download :: proc(j:^Http_Job,game:online.Game_Id,path:string) -> int {
    rest:=path
    releases,_:=strings.split_iterator(&rest,"/")
    release,_:=strings.split_iterator(&rest,"/")
    artifacts,_:=strings.split_iterator(&rest,"/")
    id:online.Release_Id
    if releases!="releases" || artifacts!="artifacts" || !kai.hex_parse(release,id[:]) || id=={} {return 404}
    x,e:=public_release(j.sv.backing,game,id)
    if e!=.None {return 404}
    targets:=online.RELEASE_TARGETS
    for &a in x.artifacts[:x.artifact_count] {
        if rest!=targets[a.target] {continue}
        h:=&j.sv.play_http
        sync.mutex_lock(&h.lock)
        defer sync.mutex_unlock(&h.lock)
        ip:=hub.rate_ip(j.ip)
        same:=0
        slot:^Download_Job
        for &d in h.downloads {
            if d.worker==nil || thread.is_done(d.worker) {slot=&d}
            else if d.job.ip==ip {same+=1}
        }
        if slot==nil || same>=DOWNLOADS_PER_IP {return 503}
        hub.connection_join(&slot.worker)
        slot^={job={sv=j.sv,socket=j.socket,ip=ip},publisher=x.publisher,game=game,release=id,tree=a.tree}
        slot.worker=thread.create_and_start_with_poly_data(slot,download_run,hub.server_context(j.sv))
        if slot.worker==nil {return 503}
        j.handed_off=true
        return 0
    }
    return 404
}
