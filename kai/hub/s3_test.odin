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
    url,e:=s3_presign(&c,"test.txt",5,3)
    testing.expect(t,e==.None && strings.contains(url,"X-Amz-SignedHeaders=host%3Brange&"))
    env:=hub_curl_env({kai.ENV+"S3_ACCESS_KEY_ID=a","PATH=/bin","KAI_GOOGLE_CLIENT_SECRET=test","kai_google_client_id=test",kai.ENV_KAI+"TOKEN=b",
                      kai.ENV+"S3_SECRET_ACCESS_KEY=c",strings.to_lower(kai.ENV+"other=d",context.temp_allocator),"HOME=here"})
    testing.expect(t,len(env)==2 && env[0]=="PATH=/bin" && env[1]=="HOME=here")
    testing.expect_value(t,serve_command({"--s3-secret-key","bad"}),2)
    testing.expect_value(t,serve_command({"--s3-endpoint","file:///tmp"}),2)
}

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

mock_stop :: proc(m:^Mock_S3) {
    sync.atomic_store(&m.stop,true)
    if s,e:=net.dial_tcp_from_endpoint({net.IP4_Loopback,m.port});e==nil {net.close(s)}
    thread.join(m.worker)
    thread.destroy(m.worker)
    net.close(m.listener)
}

mock_param :: proc(query,name:string) -> string {
    at:=strings.index(query,name)
    if at<0 {return ""}
    value:=query[at+len(name):]
    end:=strings.index_byte(value,'&')
    return end<0?value:value[:end]
}

mock_request :: proc(m:^Mock_S3,socket:net.TCP_Socket) {
    s:=S3_Stream{socket=socket,started=time.tick_now()}
    line,valid:=s3_line(&s)
    if !valid {return}
    request:=strings.clone(line,context.temp_allocator)
    method,_:=strings.split_iterator(&request," ")
    target,_:=strings.split_iterator(&request," ")
    path,_,signature:=strings.partition(target,"?")
    key:=strings.trim_prefix(path,"/bucket/")
    length:=0
    span,sha:="",""
    auth,conditional:=false,false
    for {
        header,ok:=s3_line(&s)
        if !ok {return}
        if header=="" {break}
        name,_:=strings.split_iterator(&header,":")
        value:=strings.trim_space(header)
        switch strings.to_lower(name,context.temp_allocator) {
        case "content-length": length,_=strconv.parse_int(value,10)
        case "authorization": auth=strings.has_prefix(value,"AWS4-HMAC-SHA256 Credential=example/")
        case "range": span=strings.clone(value,context.temp_allocator)
        case "if-none-match": conditional=value=="*"
        case "x-amz-content-sha256": sha=strings.clone(value,context.temp_allocator)
        }
    }
    presigned:=strings.has_prefix(signature,"X-Amz-Algorithm=")
    if length<0 || length>2*PACK_TARGET {return}
    if presigned {
        // Signed again from what it says of itself, it must say the same.
        date:=mock_param(signature,"X-Amz-Date=")
        expires,_:=strconv.parse_i64(mock_param(signature,"X-Amz-Expires="),10)
        if len(date)!=16 || expires<=0 {return}
        _,want:=s3_sign(m.client.cfg,method,s3_host(m.client.cfg.public_endpoint),path,"",date,
                        "UNSIGNED-PAYLOAD",strings.contains(signature,"%3Brange&")?span:"",expires)
        auth=want==signature
    }
    if !auth {
        http_send(socket,transmute([]u8)string("HTTP/1.1 403 Mock\r\nContent-Length: 0\r\n\r\n"))
        return
    }
    data:=make([]u8,length,context.temp_allocator)
    if !s3_exact(&s,data) || !presigned && s3_sha(data)!=sha {return}
    sync.mutex_lock(&m.lock)
    defer sync.mutex_unlock(&m.lock)
    if method=="HEAD" {m.heads+=1}
    payload,found:=m.objects[key]
    status:=200
    extra:=""
    if key=="retry" && m.retries<2 {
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
    if http_send(socket,transmute([]u8)response) && method!="HEAD" {
        http_send(socket,payload)
    }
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

// A URL opens the range it was signed for and no other. A bucket that takes nothing
// is known at once; what it answers for now is asked again, and what it denies is not.
@(test)
a_bucket_opens_what_was_signed :: proc(t:^testing.T) {
    m:Mock_S3
    if !testing.expect(t,mock_start(&m)) {return}
    defer mock_stop(&m)
    m.client.cfg.public_endpoint=m.client.cfg.endpoint
    whole:=rig_noise(1000)
    testing.expect_value(t,pack_upload(&m.client,"x/one",transmute([]u8)whole),kai.Error.None)
    url,e:=s3_presign(&m.client,"x/one",100,50)
    testing.expect_value(t,e,kai.Error.None)
    code,body:=url_request("GET",url,"Range: bytes=100-149\r\n")
    testing.expect(t,code==206 && body==whole[100:150])
    for wrong in ([]string{"Range: bytes=100-150\r\n","Range: bytes=101-149\r\n",""}) {
        code,_=url_request("GET",url,wrong)
        testing.expectf(t,code==403,"a URL opened %q: %d",wrong,code)
    }
    for _ in 0..<2 {testing.expect_value(t,s3_ready(&m.client),kai.Error.None)}
    sync.mutex_lock(&m.lock)
    m.fail_put=true
    sync.mutex_unlock(&m.lock)
    other:=m.client
    other.cfg.prefix="other"
    testing.expect_value(t,s3_ready(&other),kai.Error.Unauthorized)
    for name,i in ([]string{"retry","denied"}) {
        _,re:=s3_request(&m.client,"HEAD",name)
        testing.expect_value(t,re,i==0?kai.Error.Missing:kai.Error.Unauthorized)
    }
    testing.expect_value(t,m.retries,2)
}
