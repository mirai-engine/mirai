package hub

import "core:fmt"
import "core:net"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:kai"
import "mirai:std/base"
import "mirai:store"

// What blobs do, with their chunks on the disk and in a bucket.
@(private="file")
blobs_conform :: proc(t:^testing.T,sv:^Server,folder:string) {
    d:=&sv.blobs
    name:=d.bucket==nil?"disk":"bucket"
    staged:=fmt.tprintf("%s/staged",folder)
    stage :: proc(t:^testing.T,path,bytes:string) {
        testing.expect(t,os.write_entire_file(path,transmute([]u8)bytes)==nil)
    }
    whole:=rig_noise(100_000)
    far:=Blob_Pieces{{30_000,40_000,30_000},{1,3}}
    // A put takes its file; the same bytes again are the same blob, others are refused and change nothing.
    for x in ([]struct {name,bytes:string,pieces:Blob_Pieces,want:kai.Error}{
        {"space/one",whole,far,.None},{"space/one",whole,far,.None},
        {"space/one","other bytes",{},.Corrupt},{"space/one",whole[:len(whole)-1],{},.Corrupt},
        {"space/two","hello",{},.None},{"space/deep/three","hello",{},.None},{"apart/two","there",{},.None},
        {"space/five",whole,{{30_000,40_000},{0,2}},.Invalid_Argument},{"space/five",whole,{{100_001},{0,1}},.Invalid_Argument},
        {"",whole,{},.Invalid_Argument},{"/x",whole,{},.Invalid_Argument},{"space/",whole,{},.Invalid_Argument},
        {"space/../two",whole,{},.Invalid_Argument},{"a b",whole,{},.Invalid_Argument},{"packs/x",whole,{},.Invalid_Argument},
    }) {
        stage(t,staged,x.bytes)
        e:=blob_put(d,x.name,staged,x.pieces)
        testing.expectf(t,e==x.want,"%s: put %q: %v, not %v",name,x.name,e,x.want)
        testing.expectf(t,os.exists(staged)==(e!=.None),"%s: put %q takes its file as it succeeds",name,x.name)
    }
    for x in ([]struct {name:string,size:i64,error:kai.Error}{
        {"space/one",i64(len(whole)),.None},{"space/two",5,.None},{"space/none",0,.Missing},
        {"none/two",0,.Missing},{"../two",0,.Invalid_Argument},
    }) {
        size,e:=blob_size(d,x.name)
        testing.expectf(t,e==x.error && size==x.size,"%s: size of %s: %d %v",name,x.name,size,e)
    }
    // A range is whole or an error, from the first byte to the last.
    n:=i64(len(whole))
    for x in ([]struct {name:string,offset,size:i64,reads:bool}{
        {"space/one",0,n,true},{"space/one",0,1,true},{"space/one",n-1,1,true},{"space/one",60_000,20_000,true},
        {"space/one",n-1,2,false},{"space/one",n,1,false},{"space/one",-1,2,false},{"space/one",0,0,false},
        {"space/one",max(i64)-1,4,false},{"space/none",0,1,false},{"space/../two",0,1,false},
    }) {
        out:=make([]u8,x.size,context.temp_allocator)
        e:=blob_read(d,x.name,x.offset,out)
        testing.expectf(t,(e==.None)==x.reads,"%s: read %s [%d,+%d): %v",name,x.name,x.offset,x.size,e)
        if x.reads {testing.expectf(t,string(out)==whole[x.offset:][:x.size],"%s: read [%d,+%d): other bytes",name,x.offset,x.size)}
    }
    names :: proc(t:^testing.T,d:^Blobs,folder:string) -> string {
        blobs,e:=blob_list(d,folder)
        testing.expect_value(t,e,kai.Error.None)
        said:=make([dynamic]string,context.temp_allocator)
        for x in blobs {
            testing.expect(t,x.modified>0)
            append(&said,fmt.tprintf("%s:%d",x.name,x.size))
        }
        slice.sort(said[:])
        return strings.join(said[:]," ",context.temp_allocator)
    }
    testing.expect_value(t,names(t,d,"apart/"),"apart/two:5")
    testing.expect_value(t,names(t,d,"space/"),"space/deep/three:5 space/one:100000 space/two:5")
    testing.expect_value(t,names(t,d,"nothing/"),"")
    for bad in ([]string{"","space","/","../"}) {
        _,e:=blob_list(d,bad)
        testing.expectf(t,e==.Invalid_Argument,"%s: list %q: %v",name,bad,e)
    }
    // What two blobs share is there and weighs once.
    more:=strings.concatenate({rig_noise(10_000),whole[30_000:]},context.temp_allocator)
    before,_:=blobs_used(d)
    stage(t,staged,more)
    testing.expect_value(t,blob_put(d,"space/more",staged,{{10_000,40_000,30_000},{1,3}}),kai.Error.None)
    after,_:=blobs_used(d)
    testing.expectf(t,after-before<20_000,"%s: %d bytes more for 10000 new ones",name,after-before)
    seen:=make(map[store.Hash]struct{},context.temp_allocator)
    first,_:=blob_weigh(d,"space/one",&seen)
    second,_:=blob_weigh(d,"space/more",&seen)
    testing.expectf(t,first>=n && first<n+1000 && second>=10_000 && second<11_000,"%s: weigh %d and %d",name,first,second)

    // A bucket says where the far pieces are, and each URL opens its bytes alone.
    answer,le:=blob_locate(d,"space/one",{{0,n}})
    testing.expect_value(t,le,kai.Error.None)
    r:=kai.Reader{data=answer}
    reads:=int(kai.read_value(&r,u16le))
    testing.expect_value(t,reads,d.bucket==nil?0:1)
    if reads==1 {
        url:=kai.read_sized(&r)
        from,size:=i64(kai.read_value(&r,u64le)),i64(kai.read_value(&r,u32le))
        parts:=int(kai.read_value(&r,u16le))
        testing.expect_value(t,parts,2)
        code,body:=url_request("GET",url,fmt.tprintf("Range: bytes=%d-%d\r\n",from,from+size-1))
        testing.expect_value(t,code,206)
        for want in ([2]struct {offset,size:int}{{30_000,40_000},{70_000,30_000}}) {
            x:=kai.read_value(&r,kai.Located_Part)
            testing.expect(t,int(x.offset)==want.offset && int(x.size)==want.size)
            got:=body[x.at:][:x.size]
            testing.expect(t,got==whole[want.offset:][:want.size] && store.address_of_bytes(transmute([]u8)got)==x.address)
        }
        testing.expect(t,!r.short && r.at==len(answer))
        for wrong in ([]string{fmt.tprintf("Range: bytes=%d-%d\r\n",from,from+size),fmt.tprintf("Range: bytes=%d-%d\r\n",from+1,from+size-1),""}) {
            code,_=url_request("GET",url,wrong)
            testing.expectf(t,code==403,"a URL opened %q: %d",wrong,code)
        }
    }

    // A name that went is Missing, may go again and may be put anew. Its chunks go
    // with a sweep, but for those another name holds.
    for _ in 0..<2 {testing.expect_value(t,blob_delete(d,"space/one"),kai.Error.None)}
    testing.expect_value(t,blob_delete(d,"space/../two"),kai.Error.Invalid_Argument)
    _,gone:=blob_size(d,"space/one")
    testing.expect_value(t,gone,kai.Error.Missing)
    sv.options.sweep_reclaim=true
    swept:Swept
    blobs_sweep(sv,time.time_add(time.now(),2*store.GRACE),&swept)
    testing.expect_value(t,swept.reason,store.Sweep_Incomplete.None)
    out:=make([]u8,len(more),context.temp_allocator)
    testing.expect_value(t,blob_read(d,"space/more",0,out),kai.Error.None)
    testing.expectf(t,string(out)==more,"%s: a blob outlives the one it shared with",name)
    for _ in 0..<2 {testing.expect_value(t,blob_delete(d,"space/more"),kai.Error.None)}
    blobs_sweep(sv,time.time_add(time.now(),4*store.GRACE),&swept)
    left,_:=blobs_used(d)
    testing.expectf(t,left<5_000,"%s: %d bytes stay for ten",name,left)
    stage(t,staged,"anew")
    testing.expect_value(t,blob_put(d,"space/one",staged),kai.Error.None)
    size,e:=blob_size(d,"space/one")
    testing.expect(t,e==.None && size==4)
}

// One request to a URL of loopback: its status and its body.
@(private)
url_request :: proc(method,url,headers:string,body:="") -> (code:int,answer:string) {
    rest:=strings.trim_prefix(url,"http://")
    host:=rest[:strings.index_byte(rest,'/')]
    socket,e:=net.dial_tcp_from_hostname_and_port_string(host)
    if e!=nil {return}
    defer net.close(socket)
    net.set_option(socket,.Receive_Timeout,5*time.Second)
    request:=fmt.tprintf("%s %s HTTP/1.1\r\nHost: %s\r\nContent-Length: %d\r\n%s\r\n%s",
                         method,rest[len(host):],host,len(body),headers,body)
    if !http_send(socket,transmute([]u8)request) {return}
    s:=S3_Stream{socket=socket,started=time.tick_now()}
    buffer:=make([dynamic]u8,context.temp_allocator)
    part:[4096]u8
    for {
        n:=s3_receive(&s,part[:])
        if n==0 {break}
        append(&buffer,..part[:n])
    }
    text:=string(buffer[:])
    at:=strings.index(text,"\r\n\r\n")
    if at<0 || len(text)<12 {return}
    for c in text[9:12] {code=code*10+int(c-'0')}
    return code,text[at+4:]
}

@(test)
blobs_are_alike_on_disk_and_in_a_bucket :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-blobs")
    m:Mock_S3
    if !testing.expect(t,mock_start(&m)) {return}
    defer mock_stop(&m)
    m.client.cfg.public_endpoint=m.client.cfg.endpoint
    for cfg,i in ([2]S3_Config{{},m.client.cfg}) {
        sv:=new(Server,context.temp_allocator)
        sv.allocator,sv.root=context.allocator,fmt.tprintf("%s/%d",folder,i)
        testing.expect(t,blobs_open(sv,cfg))
        blobs_conform(t,sv,folder)
        blobs_close(sv)
    }
    // What a pack holds is known again after a restart, and a bucket that takes nothing is known at once.
    testing.expect_value(t,s3_ready(&m.client),kai.Error.None)
    testing.expect_value(t,s3_ready(&m.client),kai.Error.None)
    m.fail_put=true
    other:=m.client
    other.cfg.prefix="other"
    testing.expect_value(t,s3_ready(&other),kai.Error.Unauthorized)
    // What a bucket answers for now is asked again, and what it denies is not.
    for name,i in ([]string{"retry","denied"}) {
        _,e:=s3_request(&m.client,"HEAD",name)
        testing.expect_value(t,e,i==0?kai.Error.Missing:kai.Error.Unauthorized)
    }
    testing.expect_value(t,m.retries,2)
}
