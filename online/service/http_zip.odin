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
// that starts once it is unpacked. Its assets are compressed already, so nothing is
// encoded and the length is known before the first byte. Each file is read once, its
// checksum said after it: the format has that of deflated files alone for who reads one
// from start to end, so their bytes go in blocks of deflate that hold them as they are.

@(private) DOWNLOADS_PER_IP :: 2
@(private) ZIP_MAX :: 1<<32-1 // of a file without the extension for larger ones, and of its places
@(private) ZIP_BLOCK :: 1<<16-1 // bytes a block of deflate holds as they are, after 5 of its own
@(private) ZIP_AFTER :: 16 // bytes that say the checksum and the sizes after a file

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
zip_deflated :: proc(size:u64) -> u64 {return size+5*max(1,(size+ZIP_BLOCK-1)/ZIP_BLOCK)}

@(private)
zip_head :: proc(w:^kai.Writer,f:^Zip_File,central:bool) {
    mode:=u32(f.kind==.Executable?0o100755:0o100644)
    kai.write_value(w,u32le(central?0x02014b50:0x04034b50))
    if central {kai.write_value(w,u16le(3<<8|20))} // made on Unix: the mode of the file counts
    // Version, UTF-8 names and sizes after the file, deflated, 1980-01-01.
    for x in ([5]u16le{20,1<<11|1<<3,8,0,1<<5|1}) {kai.write_value(w,x)}
    sizes:=central?[3]u32le{u32le(f.crc),u32le(zip_deflated(f.size)),u32le(f.size)}:{}
    kai.write_value(w,sizes)
    kai.write_value(w,u16le(len(f.path)))
    kai.write_value(w,u16le(0))
    if central {
        for x in ([3]u16le{0,0,0}) {kai.write_value(w,x)}
        kai.write_value(w,u32le(mode<<16))
        kai.write_value(w,u32le(f.at))
    }
    kai.write_string(w,f.path)
}

// Sends the bytes of a file, the next ones of chunks, and what its checksum is.
@(private)
zip_send :: proc(j:^Http_Job,f:^Zip_File,chunks:^hub.Chunks_Read,block:[]u8) -> bool {
    rest,left:=f.bytes,f.size
    for {
        n:=int(min(left,ZIP_BLOCK))
        left-=u64(n)
        block[0]=u8(left==0)
        sizes:=transmute([4]u8)[2]u16le{u16le(n),~u16le(n)}
        copy(block[1:],sizes[:])
        for at:=0;at<n; {
            if len(rest)==0 {
                e:kai.Error
                rest,e=hub.chunks_next(chunks)
                if e!=.None || len(rest)==0 {return false}
            }
            taken:=copy(block[5+at:5+n],rest)
            at,rest=at+taken,rest[taken:]
        }
        f.crc=hash.crc32(block[5:5+n],f.crc)
        if sync.atomic_load(&j.sv.stopping) || !hub.http_send(j.socket,block[:5+n]) {return false}
        if left==0 {break}
    }
    after:=transmute([ZIP_AFTER]u8)[4]u32le{0x08074b50,u32le(f.crc),u32le(zip_deflated(f.size)),u32le(f.size)}
    return len(rest)==0 && hub.http_send(j.socket,after[:])
}

// The release says which it is in its mirai.play, as an installation writes it.
@(private)
zip_play :: proc(s:^store.Store,d:^Download_Job,f:^Zip_File) {
    if f.path!="mirai.play" || f.size==0 || f.size>=512 {return}
    o,e:=store.object_open(s,f.address)
    if e!=.None {return}
    defer store.object_close(&o)
    bytes:=make([]u8,int(f.size),context.temp_allocator)
    if store.object_size(&o)!=f.size || store.object_read(&o,0,bytes)!=.None {return}
    template:=string(bytes)
    game,_:=strings.split_iterator(&template,"\n")
    _,_=strings.split_iterator(&template,"\n")
    if game!=hub.id_text(d.game) {return}
    f.bytes=transmute([]u8)fmt.tprintf("%s\n%s\n%s",game,hub.id_text(d.release),template)
    f.size=u64(len(f.bytes))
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
    pieces:=make([dynamic]store.Entry,context.temp_allocator)
    scratch:=kai.scratch_make()
    total,ends:u64=0,22
    for f,i in found {
        x:=&files[i]
        x.file=f
        zip_play(s,d,x)
        if x.bytes==nil && x.size>0 && te==.None {
            first,size:=len(pieces),u64(0)
            te=kai.object_leaves(s,x.address,scratch,&pieces)
            for piece in pieces[first:] {size+=piece.size}
            if te==.None && size!=x.size {te=.Corrupt}
        }
        x.at=u32(min(total,ZIP_MAX))
        total+=u64(30+len(x.path)+ZIP_AFTER)+zip_deflated(x.size)
        ends+=u64(46+len(x.path))
    }
    if te!=.None || total+ends>ZIP_MAX || len(files)>int(max(u16)) {
        http_json(j,struct {active:bool}{false},te!=.None?500:404)
        return
    }
    if !http_header(j,200,"application/zip",i64(total+ends),"Content-Disposition: attachment\r\n") {return}
    chunks:=hub.chunks_begin(j.sv,s,pieces[:])
    defer hub.chunks_end(&chunks)
    block:=make([]u8,5+ZIP_BLOCK,context.temp_allocator)
    w:=kai.writer_make(context.temp_allocator)
    for &x in files {
        clear(&w.data)
        zip_head(&w,&x,false)
        if w.failed || !hub.http_send(j.socket,w.data[:]) || !zip_send(j,&x,&chunks,block) {return}
    }
    clear(&w.data)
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
