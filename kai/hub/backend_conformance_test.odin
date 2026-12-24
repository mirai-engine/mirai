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

// What every Blob_Backend does, whatever keeps the bytes: a new one is right
// when it passes backend_conforms. name says which in a failure.
@(private="file")
backend_conforms :: proc(t:^testing.T,name:string,b:^Blob_Backend,folder:string) {
    staged:=fmt.tprintf("%s/staged",folder)
    stage :: proc(t:^testing.T,path,bytes:string) {
        testing.expect(t,os.write_entire_file(path,transmute([]u8)bytes)==nil)
    }
    whole:=rig_noise(100_000)
    // A put takes its file; the same bytes again are the same blob, others are refused and change nothing.
    for x in ([]struct {name,bytes:string,want:kai.Error}{
        {"space/one",whole,.None},{"space/one",whole,.None},
        {"space/one","other bytes",.Corrupt},{"space/one",whole[:len(whole)-1],.Corrupt},
        {"space/two","hello",.None},{"space/deep/three","hello",.None},{"apart/two","there",.None},
        {"",whole,.Invalid_Argument},{"/x",whole,.Invalid_Argument},{"space/",whole,.Invalid_Argument},
        {"space/../two",whole,.Invalid_Argument},{"a b",whole,.Invalid_Argument},
    }) {
        stage(t,staged,x.bytes)
        e:=b.put(b.data,x.name,staged)
        testing.expectf(t,e==x.want,"%s: put %q: %v, not %v",name,x.name,e,x.want)
        testing.expectf(t,os.exists(staged)==(e!=.None),"%s: put %q takes its file as it succeeds",name,x.name)
    }
    for x in ([]struct {name:string,size:i64,error:kai.Error}{
        {"space/one",i64(len(whole)),.None},{"space/two",5,.None},{"space/none",0,.Missing},
        {"none/two",0,.Missing},{"../two",0,.Invalid_Argument},
    }) {
        size,e:=b.head(b.data,x.name)
        testing.expectf(t,e==x.error && size==x.size,"%s: head %s: %d %v",name,x.name,size,e)
    }
    // A range is whole or an error, from the first byte to the last.
    n:=i64(len(whole))
    for x in ([]struct {name:string,offset,size:i64,reads:bool}{
        {"space/one",0,n,true},{"space/one",0,1,true},{"space/one",n-1,1,true},{"space/one",70_000,5_000,true},
        {"space/one",n-1,2,false},{"space/one",n,1,false},{"space/one",-1,2,false},{"space/one",0,0,false},
        {"space/one",max(i64)-1,4,false},{"space/none",0,1,false},{"space/../two",0,1,false},
    }) {
        out:=make([]u8,x.size,context.temp_allocator)
        e:=b.get_range(b.data,x.name,x.offset,out)
        testing.expectf(t,(e==.None)==x.reads,"%s: read %s [%d,+%d): %v",name,x.name,x.offset,x.size,e)
        if x.reads {testing.expectf(t,string(out)==whole[x.offset:][:x.size],"%s: read [%d,+%d): other bytes",name,x.offset,x.size)}
    }
    out:[1]u8
    testing.expect_value(t,b.get_range(b.data,"space/none",0,out[:]),kai.Error.Missing)
    names :: proc(t:^testing.T,b:^Blob_Backend,folder:string) -> string {
        blobs,e:=b.list(b.data,folder)
        testing.expect_value(t,e,kai.Error.None)
        said:=make([dynamic]string,context.temp_allocator)
        for x in blobs {
            testing.expect(t,x.modified>0)
            append(&said,fmt.tprintf("%s:%d",x.name,x.size))
        }
        slice.sort(said[:])
        return strings.join(said[:]," ",context.temp_allocator)
    }
    testing.expect_value(t,names(t,b,"apart/"),"apart/two:5")
    testing.expect_value(t,names(t,b,"space/deep/"),"space/deep/three:5")
    testing.expect_value(t,names(t,b,"nothing/"),"")
    for bad in ([]string{"","space","/","../"}) {
        _,e:=b.list(b.data,bad)
        testing.expectf(t,e==.Invalid_Argument,"%s: list %q: %v",name,bad,e)
    }
    bytes,be:=blobs_bytes(b,"apart/")
    testing.expect(t,be==.None && bytes==5)

    // A URL gives a range of one name and no other, and puts one once.
    if b.presign_read!=nil {
        url,e:=b.presign_read(b.data,"space/one",60)
        testing.expect_value(t,e,kai.Error.None)
        code,body:=url_request("GET",url,"Range: bytes=70000-70009\r\n")
        testing.expectf(t,code==206 && body==whole[70000:70010],"%s: a presigned range: %d",name,code)
        code,_=url_request("GET",strings.concatenate({url[:strings.index(url,"space/one")],"space/two",
                                 url[strings.index(url,"?"):]},context.temp_allocator),"Range: bytes=0-1\r\n")
        testing.expectf(t,code==403,"%s: a URL reads another name: %d",name,code)
        url,e=b.presign_read(b.data,"space/two",60,"a \"game\".mrel")
        testing.expect_value(t,e,kai.Error.None)
        code,body=url_request("GET",url,"Range: bytes=0-4\r\n")
        testing.expectf(t,code==206 && body=="hello","%s: a presigned read with a name: %d",name,code)
        for bad in ([]struct {name:string,seconds:i64}{{"../two",60},{"space/one",-1},{"space/one",604801}}) {
            _,e=b.presign_read(b.data,bad.name,bad.seconds)
            testing.expectf(t,e==.Invalid_Argument,"%s: presign %v: %v",name,bad,e)
        }
    }
    if b.presign_write!=nil {
        url,e:=b.presign_write(b.data,"space/sent",60)
        testing.expect_value(t,e,kai.Error.None)
        code,_:=url_request("GET",url,"Range: bytes=0-1\r\n")
        testing.expectf(t,code==403,"%s: a URL that writes reads: %d",name,code)
        for want in ([2]int{200,412}) {
            code,_=url_request("PUT",url,"If-None-Match: *\r\n","sent")
            testing.expectf(t,code==want,"%s: a presigned put: %d",name,code)
        }
        size,he:=b.head(b.data,"space/sent")
        testing.expect(t,he==.None && size==4)
    }

    // A name that went is Missing, may go again and may be put anew.
    for _ in 0..<2 {testing.expect_value(t,b.delete(b.data,"space/one"),kai.Error.None)}
    testing.expect_value(t,b.delete(b.data,"space/../two"),kai.Error.Invalid_Argument)
    _,gone:=b.head(b.data,"space/one")
    testing.expect_value(t,gone,kai.Error.Missing)
    _,stays:=b.head(b.data,"space/two")
    testing.expect_value(t,stays,kai.Error.None)
    stage(t,staged,"anew")
    testing.expect_value(t,b.put(b.data,"space/one",staged),kai.Error.None)
    size,e:=b.head(b.data,"space/one")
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
every_backend_keeps_blobs_alike :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-backend")
    disk:=Disk_Blobs{fmt.tprintf("%s/disk",folder)}
    testing.expect(t,os.make_directory(disk.root)==nil)
    b:=disk_blobs(&disk)
    backend_conforms(t,"disk",&b,folder)
    m:Mock_S3
    if !testing.expect(t,mock_start(&m)) {return}
    defer mock_stop(&m)
    m.client.cfg.public_endpoint=m.client.cfg.endpoint
    b=s3_blobs(&m.client)
    backend_conforms(t,"S3",&b,folder)
    // What a bucket answers for now is asked again, and what it denies is not.
    for name,i in ([]string{"retry","denied"}) {
        _,e:=s3_request(&m.client,"HEAD",name)
        testing.expect_value(t,e,i==0?kai.Error.Missing:kai.Error.Unauthorized)
    }
    testing.expect_value(t,m.retries,2)
}
