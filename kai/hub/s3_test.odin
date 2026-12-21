package hub

import "core:fmt"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

@(test)
s3_aws_examples :: proc(t:^testing.T) {
    // AWS S3 API Reference, Signature Version 4 GET Object and query examples.
    cfg:=S3_Config{access_key="AKIAIOSFODNN7EXAMPLE",region="us-east-1",
                   secret_key="wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"}
    host:="examplebucket.s3.amazonaws.com"
    date:=s3_date(time.unix(1369353600,0))
    testing.expect_value(t,date,"20130524T000000Z")
    _,auth:=s3_sign(cfg,"GET",host,"/test.txt","",date,s3_sha(nil),"bytes=0-9")
    testing.expect_value(t,auth,"AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/"+
        "20130524/us-east-1/s3/aws4_request,SignedHeaders=host;range;x-amz-content-sha256;"+
        "x-amz-date,Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41")
    _,query:=s3_sign(cfg,"GET",host,"/test.txt","",date,"UNSIGNED-PAYLOAD","",86400)
    testing.expect_value(t,query,"X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential="+
        "AKIAIOSFODNN7EXAMPLE%2F20130524%2Fus-east-1%2Fs3%2Faws4_request"+
        "&X-Amz-Date=20130524T000000Z&X-Amz-Expires=86400&X-Amz-SignedHeaders=host"+
        "&X-Amz-Signature=aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404")
    for key in ([]string{"","/a","a/","a/../b","a/./b","a//b","a\\b","%2f","a?b","a\nb"}) {
        testing.expect(t,!s3_valid_key(key))
    }
    for endpoint in ([]string{"https://","file://bucket","https://a:b","http://a/../b",
                             "https://a\r\n","http://user@host","https://a:65536"}) {
        testing.expect_value(t,s3_host(endpoint),"")
    }
    c:S3_Client
    for endpoint in ([]string{"http://127.0.0.1:8000","http://localhost","http://[::1]",
                              "http://[::1]:9000","https://storage.example"}) {
        cfg.endpoint,cfg.bucket=endpoint,"bucket"
        testing.expectf(t,s3_init(&c,cfg),"rejected %s",endpoint)
    }
    for endpoint in ([]string{"http://storage.example","http://localhost.example:80",
                              "http://[::1]x","http://127.0.0.2","http://0.0.0.0"}) {
        cfg.public_endpoint=endpoint
        testing.expect(t,!s3_init(&c,cfg))
        cfg.endpoint,cfg.public_endpoint=endpoint,""
        testing.expect(t,!s3_init(&c,cfg))
    }
    url,e:=s3_presign_get(&c,"test.txt",0,"a/\"\r\n.txt")
    testing.expect(t,e==.None && strings.contains(url,"filename%3D%22a____.txt%22"))
    env:=hub_curl_env({"MIRAI_POLAR_WEBHOOK_SECRET=a","PATH=/bin","MIRAI_KAI_TOKEN=b",
                      "MIRAI_R2_SECRET_ACCESS_KEY=c","mirai_other=d","HOME=here"})
    testing.expect(t,len(env)==2 && env[0]=="PATH=/bin" && env[1]=="HOME=here")
    testing.expect_value(t,serve_command("mirai",{"--r2-secret-key","bad"}),2)
    testing.expect_value(t,serve_command("mirai",{"--r2-endpoint","file:///tmp"}),2)
}

@(private)
Mock_S3 :: struct {
    client:S3_Client,
    listener:net.TCP_Socket,
    port:int,
    worker:^thread.Thread,
    stop:bool,
    lock:sync.Mutex,
    objects:map[string][]u8,
    heads,gets,read_bytes,puts,deletes,retries:int,
    fail_put:bool,
}

@(private)
mock_start :: proc(m:^Mock_S3) -> bool {
    listener,e:=net.listen_tcp({net.IP4_Loopback,0})
    if e!=nil {return false}
    bound,_:=net.bound_endpoint(listener)
    m.listener,m.port=listener,bound.port
    cfg:=S3_Config{endpoint=fmt.tprintf("http://127.0.0.1:%d",m.port),bucket="bucket",
                   access_key="example",secret_key="secret",public_endpoint="https://public.test"}
    if !s3_init(&m.client,cfg) {net.close(listener);return false}
    m.worker=thread.create_and_start_with_poly_data(m,proc(m:^Mock_S3) {
        defer kai.thread_end()
        m.objects=make(map[string][]u8,context.temp_allocator)
        for !sync.atomic_load(&m.stop) {
            socket,_,err:=net.accept_tcp(m.listener)
            if err!=nil {return}
            defer net.close(socket)
            net.set_option(socket,.Receive_Timeout,2*time.Second)
            net.set_option(socket,.Send_Timeout,2*time.Second)
            mock_request(m,socket)
        }
    })
    if m.worker==nil {net.close(listener);return false}
    return true
}

@(private)
mock_stop :: proc(m:^Mock_S3) {
    sync.atomic_store(&m.stop,true)
    if s,e:=net.dial_tcp_from_endpoint({net.IP4_Loopback,m.port});e==nil {net.close(s)}
    thread.join(m.worker)
    thread.destroy(m.worker)
    net.close(m.listener)
}

@(private)
mock_request :: proc(m:^Mock_S3,socket:net.TCP_Socket) {
    s:=S3_Stream{socket=socket,started=time.tick_now()}
    line,valid:=s3_line(&s)
    if !valid {return}
    request:=strings.clone(line,context.temp_allocator)
    method,_:=strings.split_iterator(&request," ")
    target,_:=strings.split_iterator(&request," ")
    key:=strings.trim_prefix(target,"/bucket/")
    length:=0
    span,sha:="",""
    auth,conditional:=false,false
    for {
        header,ok:=s3_line(&s)
        if !ok {return}
        if header=="" {break}
        name,_:=strings.split_iterator(&header,":")
        value:=strings.trim_space(header)
        switch name {
        case "Content-Length": length,_=strconv.parse_int(value,10)
        case "authorization": auth=strings.has_prefix(value,"AWS4-HMAC-SHA256 Credential=example/")
        case "range": span=strings.clone(value,context.temp_allocator)
        case "if-none-match": conditional=value=="*"
        case "x-amz-content-sha256": sha=strings.clone(value,context.temp_allocator)
        }
    }
    if !auth || length<0 || length>PACK_MAX {return}
    data:=make([]u8,length,context.temp_allocator)
    if !s3_exact(&s,data) || s3_sha(data)!=sha {return}
    sync.mutex_lock(&m.lock)
    defer sync.mutex_unlock(&m.lock)
    if method=="HEAD" {m.heads+=1}
    payload,found:=m.objects[key]
    status:=200
    extra:=""
    if strings.has_prefix(target,"/bucket?") {
        if !strings.contains(target,"list-type=2&prefix=") {return}
        prefix:=target[strings.index(target,"prefix=")+7:]
        page:="<ListBucketResult>"
        skip:=0
        if strings.contains(target,"continuation-token=") {
            if !strings.contains(target,"continuation-token=x%2B%2F%3D&") {return}
            skip=1
        }
        more:=false
        count:=0
        for name,bytes in m.objects {
            if !strings.has_prefix(s3_escape(name),prefix) {continue}
            count+=1
            if count<=skip {continue}
            if skip==0 && count>1 {more=true;break}
            page=fmt.tprintf("%s<Contents><Key>%s</Key><Size>%d</Size>"+
                "<LastModified>2024-01-01T00:00:00.000Z</LastModified></Contents>",
                page,name,len(bytes))
        }
        if more {page=fmt.tprintf("%s<NextContinuationToken>x+/=</NextContinuationToken>",page)}
        payload=transmute([]u8)fmt.tprintf("%s<IsTruncated>%t</IsTruncated></ListBucketResult>",
                                          page,more)
    } else if key=="retry" && m.retries<2 {
        status=m.retries==0?429:503
        m.retries+=1
    } else if key=="denied" {status=403}
    else if method=="PUT" {
        if !conditional || m.fail_put {status=403}
        else if found {status=412}
        else {m.objects[key]=data;m.puts+=1}
        payload=nil
    } else if !found {status=404}
    else if method=="DELETE" {
        delete_key(&m.objects,key)
        m.deletes+=1
        status=204
        payload=nil
    } else if method=="GET" {
        rest:=strings.trim_prefix(span,"bytes=")
        first,_:=strings.split_iterator(&rest,"-")
        start,a:=strconv.parse_int(first,10)
        end,b:=strconv.parse_int(rest,10)
        if !a || !b || start<0 || end<start || end>=len(payload) {status=416}
        else {
            extra=fmt.tprintf("Content-Range: bytes %d-%d/%d\r\n",start,end,len(payload))
            payload=payload[start:end+1]
            m.gets+=1
            m.read_bytes+=len(payload)
            status=206
        }
    }
    response:=fmt.tprintf("HTTP/1.1 %d Mock\r\n%sContent-Length: %d\r\n\r\n",
                          status,extra,len(payload))
    if kai.raw_send(socket,transmute([]u8)response) && method!="HEAD" {
        kai.raw_send(socket,payload)
    }
}

@(test)
s3_object_lifecycle :: proc(t:^testing.T) {
    m:Mock_S3
    if !testing.expect(t,mock_start(&m)) {return}
    defer mock_stop(&m)
    sv:Server
    s,ok:=s3_objects(&sv,m.client.cfg)
    if !testing.expect(t,ok) {return}
    defer s.close(s.data)
    c:=&sv.s3
    for name,i in ([]string{"retry","denied","../bad"}) {
        _,e:=s3_request(c,"HEAD",name)
        expected:=[3]kai.Error{.Missing,.Unauthorized,.Invalid_Argument}
        testing.expect_value(t,e,expected[i])
    }
    path:=fmt.tprintf("%s/staged",base.test_folder(t,"s3-object"))
    for owner in ([]u8{1,2,1}) {
        key:=Object_Key{owner={0=owner},digest={0=3}}
        testing.expect(t,os.write_entire_file(path,"hello")==nil)
        testing.expect_value(t,s.put(s.data,key,path),kai.Error.None)
        testing.expect(t,!os.exists(path))
        n,e:=s.head(s.data,key)
        testing.expect(t,e==.None && n==5)
        out:[3]u8
        testing.expect_value(t,s.get(s.data,key,1,out[:]),kai.Error.None)
        testing.expect_value(t,string(out[:]),"ell")
        testing.expect_value(t,s.get(s.data,key,-1,out[:]),kai.Error.Invalid_Argument)
    }
    n,e:=s.size(s.data)
    testing.expectf(t,e==.None && n==10,"size %d error %v",n,e)
    key:=Object_Key{owner={0=1},digest={0=3}}
    testing.expect_value(t,s.remove(s.data,key),kai.Error.None)
    _,err:=s.head(s.data,key)
    testing.expect_value(t,err,kai.Error.Missing)
    sync.mutex_lock(&m.lock)
    defer sync.mutex_unlock(&m.lock)
    testing.expect(t,m.retries==2 && m.puts==2 && m.deletes==1)
}

@(test)
s3_release_redirect :: proc(t:^testing.T) {
    m:Mock_S3
    if !testing.expect(t,mock_start(&m)) {return}
    defer mock_stop(&m)
    folder:=base.test_folder(t,"kai-r2")
    sv:Server
    if !rig_start(t,&sv,folder,{s3=m.client.cfg,http_addr="127.0.0.1:0",release_open=true}) {
        return
    }
    {
        defer server_stop(&sv)
        p:remote.Session
        defer remote.session_close(&p)
        owner:=kai.identity_make()
        if !testing.expect_value(t,remote.session_open(&p,rig_name(&sv),owner),kai.Error.None) {
            return
        }
        bytes:=transmute([]u8)string("sealed release")
        hash:=store.address_of_bytes(bytes)
        manifest:=kai.Release_Manifest{game_id={0=1},release_id={0=2},created_at=1,
            engine_version={0='1'},net_version=1,visibility=.Public,artifact_count=1}
        manifest.artifacts[0]={entry={0='a'},size=i64le(len(bytes)),digest=hash,revision=hash,tree=hash}
        testing.expect_value(t,kai.release_manifest_sign(&manifest,&owner),kai.Error.None)
        if !testing.expect_value(t,remote.release_publish(&p,&manifest,{bytes}),kai.Error.None) {
            return
        }
        _,registered:=remote.account_register(&p,"alice","Alice","Desktop")
        if !testing.expect_value(t,registered,kai.Error.None) ||
           !release_add_windows(t,&sv,&p,&manifest) {return}
        path:=fmt.tprintf("/api/v1/games/%s/releases/%s/artifacts/linux_x86_64",
                         id_text(manifest.game_id),id_text(manifest.release_id))
        sync.mutex_lock(&m.lock)
        testing.expect_value(t,m.puts,2)
        before,heads:=m.gets,m.heads
        sync.mutex_unlock(&m.lock)
        play_request(t,&sv,path,"",416,"Range: bytes=99-\r\n")
        socket,e:=net.dial_tcp_from_endpoint({net.IP4_Loopback,sv.http.port})
        if !testing.expect(t,e==nil) {return}
        defer net.close(socket)
        net.set_option(socket,.Receive_Timeout,3*time.Second)
        request:=fmt.tprintf("GET %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n\r\n",path,sv.http.port)
        testing.expect(t,kai.raw_send(socket,transmute([]u8)request))
        buf:[4096]u8
        n:=0
        for n<len(buf) {
            count,re:=net.recv_tcp(socket,buf[n:])
            if count<=0 || re!=nil {break}
            n+=count
        }
        response:=string(buf[:n])
        for part in ([]string{"HTTP/1.1 307 Temporary Redirect","Cache-Control: no-store",
            "Referrer-Policy: no-referrer","Content-Length: 0","X-Amz-Expires=300",
            "X-Amz-SignedHeaders=host&response-content-disposition=attachment%3B%20filename%3D%22",
            fmt.tprintf("mirai-%s-%s-linux_x86_64.mrel%%22&X-Amz-Signature=",
                        id_text(manifest.game_id),id_text(manifest.release_id)),
            fmt.tprintf("Location: https://public.test/bucket/mirai/releases/%s-%s?",
                        id_text(owner.key),id_text(hash))}) {
            testing.expectf(t,strings.contains(response,part),"missing %s",part)
        }
        testing.expect(t,strings.has_suffix(response,"\r\n\r\n"))
        sync.mutex_lock(&m.lock)
        testing.expect_value(t,m.gets,before)
        testing.expect_value(t,m.heads,heads)
        sync.mutex_unlock(&m.lock)
    }
    testing.expect_value(t,server_verify(rig_root(folder),{},m.client.cfg),0)
}

// Exercise the system curl process and binary pipes against the same loopback
// server. Certificate validation stays enabled for every production HTTPS call.
@(test)
s3_curl_stream :: proc(t:^testing.T) {
    m:Mock_S3
    if !testing.expect(t,mock_start(&m)) {return}
    defer mock_stop(&m)
    cfg:=m.client.cfg
    source:=rig_noise(100_000)
    path:=fmt.tprintf("%s/binary",base.test_folder(t,"s3-curl"))
    if !testing.expect(t,os.write_entire_file(path,source)==nil) {return}
    buf:[65536]u8
    for method in ([3]string{"PUT","HEAD","GET"}) {
        r:=S3_Request{method=method,host=s3_host(cfg.endpoint),target="/bucket/stream",offset=-1}
        payload,span:=s3_sha(nil),""
        if method=="PUT" {
            r.file=path
            payload=s3_sha(transmute([]u8)source)
        } else if method=="GET" {
            span="bytes=2-65537"
            r.offset=2
            r.out=buf[:]
        }
        headers,auth:=s3_sign(cfg,method,r.host,r.target,"",s3_date(time.now()),payload,span)
        r.headers=fmt.tprintf("%sauthorization:%s\n",headers,auth)
        res,ok:=s3_curl(r,cfg.endpoint)
        testing.expectf(t,ok && res.code==(method=="GET"?206:200),"curl %s %v",method,res)
        if method=="GET" {testing.expect(t,string(buf[:])==source[2:65538])}
        if method=="HEAD" {testing.expect_value(t,res.length,i64(len(source)))}
    }
}
