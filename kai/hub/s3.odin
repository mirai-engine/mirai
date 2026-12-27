package hub

import "core:crypto/hmac"
import "core:crypto/sha2"
import "core:encoding/xml"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import "mirai:std/base"
import "mirai:kai"
import "mirai:std/subprocess"

// Strings live as long as the server, like the other Server_Options.
S3_Config :: struct {
    endpoint,bucket,region,prefix,access_key,secret_key,public_endpoint:string,
    presign_seconds:i64,
}

S3_Client :: struct {cfg:S3_Config}

@(private)
s3_atom :: proc(s:string) -> bool {
    if s=="" || s=="." || s==".." {return false}
    for c in transmute([]u8)s {
        if !(c>='a' && c<='z' || c>='A' && c<='Z' || c>='0' && c<='9' ||
             c=='-' || c=='_' || c=='.' || c=='~') {return false}
    }
    return true
}

@(private)
s3_valid_key :: proc(key:string) -> bool {
    if len(key)==0 || len(key)>1024 || key[len(key)-1]=='/' {return false}
    rest:=key
    for rest!="" {
        part,_:=strings.split_iterator(&rest,"/")
        if !s3_atom(part) {return false}
    }
    return true
}

@(private)
s3_host :: proc(endpoint:string) -> string {
    host:=strings.trim_prefix(endpoint,"https://")
    if host==endpoint {host=strings.trim_prefix(endpoint,"http://")}
    if host==endpoint || len(host)>260 {return ""}
    port:=host
    name,_:=strings.split_iterator(&port,":")
    if host=="[::1]" || strings.has_prefix(host,"[::1]:") {
        name="[::1]"
        port=strings.trim_prefix(host,"[::1]:")
    } else if !s3_atom(name) || strings.contains(name,"..") || strings.contains_any(name,"_~") ||
              name[0]=='.' || name[len(name)-1]=='.' {return ""}
    if strings.has_prefix(endpoint,"http://") &&
       name!="127.0.0.1" && name!="localhost" && name!="[::1]" {return ""}
    if name!=host {
        number,ok:=strconv.parse_int(port,10)
        if !ok || number<=0 || number>65535 || fmt.tprintf("%d",number)!=port {return ""}
    }
    return host
}

@(private)
s3_init :: proc(c:^S3_Client,cfg:S3_Config) -> bool {
    v:=cfg
    if v.region=="" {v.region="auto"}
    if v.prefix=="" {v.prefix="mirai"}
    if v.presign_seconds==0 {v.presign_seconds=300}
    if v.public_endpoint=="" {v.public_endpoint=v.endpoint}
    if s3_host(v.endpoint)=="" || s3_host(v.public_endpoint)=="" ||
       !s3_atom(v.bucket) || len(v.bucket)>63 || !s3_atom(v.region) || len(v.region)>64 ||
       !s3_valid_key(v.prefix) || len(v.prefix)>768 || !s3_atom(v.access_key) ||
       len(v.access_key)>128 || v.secret_key=="" || len(v.secret_key)>256 ||
       v.presign_seconds<1 || v.presign_seconds>604800 {return false}
    c.cfg=v
    return true
}

@(private)
s3_escape :: proc(s:string) -> string {
    HEX := "0123456789ABCDEF"
    buf:=make([]u8,3*len(s),context.temp_allocator)
    n:=0
    for c in transmute([]u8)s {
        if c>='a' && c<='z' || c>='A' && c<='Z' || c>='0' && c<='9' ||
           c=='-' || c=='_' || c=='.' || c=='~' {
            buf[n]=c
            n+=1
        } else {
            buf[n],buf[n+1],buf[n+2]='%',HEX[c>>4],HEX[c&15]
            n+=3
        }
    }
    return string(buf[:n])
}

@(private)
s3_date :: proc(now:time.Time) -> string {
    y,m,d:=time.date(now)
    h,i,s:=time.clock(now)
    return fmt.tprintf("%04d%02d%02dT%02d%02d%02dZ",y,int(m),d,h,i,s)
}

@(private)
s3_sha :: proc(bytes:[]u8) -> string {
    h:sha2.Context_256
    sha2.init_256(&h)
    sha2.update(&h,bytes)
    digest:[32]u8
    sha2.final(&h,digest[:])
    return id_text(digest)
}

// Canonical headers are also the source of the wire headers. Range is signed
// on hub reads and deliberately left to the downloader on presigned GETs.
@(private)
s3_sign :: proc(v:S3_Config,method,host,path,query,date,payload,span:string,
                expires:i64=0) -> (headers,authorization:string) {
    scope:=fmt.tprintf("%s/%s/s3/aws4_request",date[:8],v.region)
    credential:=fmt.tprintf("%s/%s",v.access_key,scope)
    signed:="host"
    headers=fmt.tprintf("host:%s\n",host)
    params:=query
    if method=="PUT" {
        headers=fmt.tprintf("%sif-none-match:*\n",headers)
        signed="host;if-none-match"
    }
    if expires>0 {
        params=fmt.tprintf("X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=%s"+
            "&X-Amz-Date=%s&X-Amz-Expires=%d&X-Amz-SignedHeaders=%s",
            s3_escape(credential),date,expires,s3_escape(signed))
        // Lowercase response overrides sort after all X-Amz parameters.
        if query!="" {params=fmt.tprintf("%s&%s",params,query)}
    } else {
        if span!="" {
            headers=fmt.tprintf("%srange:%s\n",headers,span)
            signed="host;range"
        }
        headers=fmt.tprintf("%sx-amz-content-sha256:%s\nx-amz-date:%s\n",headers,payload,date)
        signed=fmt.tprintf("%s;x-amz-content-sha256;x-amz-date",signed)
    }
    canonical:=fmt.tprintf("%s\n%s\n%s\n%s\n%s\n%s",method,path,params,headers,signed,payload)
    message:=fmt.tprintf("AWS4-HMAC-SHA256\n%s\n%s\n%s",
                         date,scope,s3_sha(transmute([]u8)canonical))
    key:=transmute([]u8)fmt.tprintf("AWS4%s",v.secret_key)
    mac:[32]u8
    for value in ([5]string{date[:8],v.region,"s3","aws4_request",message}) {
        hmac.sum(.SHA256,mac[:],transmute([]u8)value,key)
        key=mac[:]
    }
    if expires>0 {return headers,fmt.tprintf("%s&X-Amz-Signature=%s",params,id_text(mac))}
    return headers,fmt.tprintf("AWS4-HMAC-SHA256 Credential=%s,SignedHeaders=%s,Signature=%s",
                               credential,signed,id_text(mac))
}

@(private)
s3_presign :: proc(c:^S3_Client,method,key:string,expires:i64,filename:="",
                       allocator:=context.temp_allocator) ->
    (url:string,error:kai.Error) {
    v:=c.cfg
    seconds:=expires==0?v.presign_seconds:expires
    if !s3_valid_key(key) || seconds<1 || seconds>604800 {return "",.Invalid_Argument}
    path:=fmt.tprintf("/%s/%s",v.bucket,key)
    override:=""
    if filename!="" {
        safe:[255]u8
        if len(filename)>len(safe) {return "",.Invalid_Argument}
        for b,i in transmute([]u8)filename {
            valid:=b>='a' && b<='z' || b>='A' && b<='Z' || b>='0' && b<='9' ||
                   b=='-' || b=='_' || b=='.' && i>0
            safe[i]=valid?b:'_'
        }
        value:=fmt.tprintf(`attachment; filename="%s"`,string(safe[:len(filename)]))
        override=fmt.tprintf("response-content-disposition=%s",s3_escape(value))
    }
    _,query:=s3_sign(v,method,s3_host(v.public_endpoint),path,override,s3_date(time.now()),
                     "UNSIGNED-PAYLOAD","",seconds)
    cloned,e:=strings.clone(fmt.tprintf("%s%s?%s",v.public_endpoint,path,query),allocator)
    return cloned,e==nil?.None:.Out_Of_Memory
}

@(private)
S3_Request :: struct {
    method,host,target,headers,file:string,
    length:i64,
    out:[]u8,
    offset:i64,
}

@(private)
S3_Response :: struct {code:int,length:i64}

@(private)
S3_Stream :: struct {
    socket:net.TCP_Socket,
    pipe:^os.File,
    buffer:[16384]u8,
    lo,hi:int,
    started:time.Tick,
}

@(private)
s3_receive :: proc(s:^S3_Stream,out:[]u8) -> int {
    if time.tick_since(s.started)>300*time.Second {return 0}
    if s.pipe!=nil {
        n,_:=os.read(s.pipe,out)
        return max(0,n)
    }
    n,_:=net.recv_tcp(s.socket,out)
    return max(0,n)
}

@(private)
s3_line :: proc(s:^S3_Stream) -> (line:string,ok:bool) {
    for {
        for i in s.lo..<s.hi {
            if s.buffer[i]=='\n' {
                if i==s.lo || s.buffer[i-1]!='\r' {return "",false}
                line=string(s.buffer[s.lo:i-1])
                s.lo=i+1
                return line,true
            }
        }
        s.hi=copy(s.buffer[:],s.buffer[s.lo:s.hi])
        s.lo=0
        if s.hi==len(s.buffer) {return "",false}
        n:=s3_receive(s,s.buffer[s.hi:])
        if n==0 {return "",false}
        s.hi+=n
    }
}

@(private)
s3_exact :: proc(s:^S3_Stream,out:[]u8) -> bool {
    done:=copy(out,s.buffer[s.lo:s.hi])
    s.lo+=done
    for done<len(out) {
        n:=s3_receive(s,out[done:])
        if n==0 {return false}
        done+=n
    }
    return true
}

@(private)
s3_response :: proc(s:^S3_Stream,r:S3_Request) -> (res:S3_Response,ok:bool) {
    status:=s3_line(s) or_return
    if len(status)<12 || !strings.has_prefix(status,"HTTP/1.") {return {},false}
    res.code=strconv.parse_int(status[9:12],10) or_return
    if res.code<200 || res.code>=300 {return res,true}
    res.length=-1
    chunked,matched:=false,false
    for i:=0;;i+=1 {
        if i>=128 {return {},false}
        line:=s3_line(s) or_return
        if line=="" {break}
        rest:=line
        name,_:=strings.split_iterator(&rest,":")
        value:=strings.trim_space(rest)
        if strings.equal_fold(name,"Content-Length") {
            res.length=strconv.parse_i64(value,10) or_return
            if res.length<0 {return {},false}
        } else if strings.equal_fold(name,"Transfer-Encoding") {
            chunked=strings.equal_fold(value,"chunked")
        } else if strings.equal_fold(name,"Content-Range") {
            matched=strings.has_prefix(value,fmt.tprintf("bytes %d-%d/",
                r.offset,r.offset+i64(len(r.out))-1))
        }
    }
    if r.method=="HEAD" {return res,res.length>=0}
    if r.method!="GET" {return res,true}
    if r.offset>=0 && (!matched || res.code!=206) {return {},false}
    if chunked {
        res.length=0
        for {
            line:=s3_line(s) or_return
            size:=strconv.parse_i64(line,16) or_return
            if size<0 || size>i64(len(r.out))-res.length {return {},false}
            if size==0 {break}
            if !s3_exact(s,r.out[res.length:res.length+size]) {return {},false}
            res.length+=size
            if end:=s3_line(s) or_return;end!="" {return {},false}
        }
    } else if res.length<0 || res.length>i64(len(r.out)) ||
              !s3_exact(s,r.out[:res.length]) {return {},false}
    return res,r.offset<0 || res.length==i64(len(r.out))
}

@(private)
s3_http :: proc(r:S3_Request) -> (res:S3_Response,ok:bool) {
    address:=r.host
    if address=="[::1]" || !strings.contains(address,":") {address=fmt.tprintf("%s:80",address)}
    v4,v6,e:=net.resolve(address)
    if e!=nil {return}
    ep:=v4.address!=nil?v4:v6
    if ep.address==nil {return}
    handle,ce:=net.create_socket(net.family_from_endpoint(ep),.TCP)
    if ce!=nil {return}
    socket:=handle.(net.TCP_Socket)
    defer net.close(socket)
    s:=S3_Stream{socket=socket,started=time.tick_now()}
    if net.set_blocking(socket,false)!=nil ||
       !base.socket_connect(socket,ep) {return}
    for {
        ready,connected:=base.socket_connected(socket)
        if ready && connected {break}
        if ready || time.tick_since(s.started)>5*time.Second {return}
        time.sleep(time.Millisecond)
    }
    if net.set_blocking(socket,true)!=nil ||
       net.set_option(socket,.Receive_Timeout,15*time.Second)!=nil ||
       net.set_option(socket,.Send_Timeout,15*time.Second)!=nil {return}
    head:=fmt.tprintf("%s %s HTTP/1.1\r\nConnection: close\r\nContent-Length: %d\r\n",
                      r.method,r.target,r.length)
    if !http_send(socket,transmute([]u8)head) {return}
    lines:=r.headers
    for lines!="" {
        line,_:=strings.split_iterator(&lines,"\n")
        if !http_send(socket,transmute([]u8)fmt.tprintf("%s\r\n",line)) {return}
    }
    if !http_send(socket,{'\r','\n'}) {return}
    if r.file!="" {
        f,fe:=os.open(r.file)
        if fe!=nil {return}
        defer os.close(f)
        buf:[65536]u8
        for left:=r.length;left>0; {
            n,_:=os.read(f,buf[:min(left,len(buf))])
            if n<=0 || time.tick_since(s.started)>300*time.Second ||
               !http_send(socket,buf[:n]) {return}
            left-=i64(n)
        }
    }
    return s3_response(&s,r)
}

// Sends all of bytes on a socket of HTTP: false when it failed or took no more.
http_send :: proc(socket:net.TCP_Socket,bytes:[]u8) -> bool {
    for at:=0;at<len(bytes); {
        n,e:=net.send_tcp(socket,bytes[at:])
        if e!=nil || n<=0 {return false}
        at+=n
    }
    return true
}

@(private)
hub_curl_env :: proc(env:[]string) -> []string {
    kept:=0
    for variable in env {
        GOOGLE :: "KAI_GOOGLE_"
        if len(variable)>=len(GOOGLE) && strings.equal_fold(variable[:len(GOOGLE)],GOOGLE) {continue}
        if len(variable)>=len(kai.ENV) && strings.equal_fold(variable[:len(kai.ENV)],kai.ENV) {continue}
        env[kept]=variable
        kept+=1
    }
    return env[:kept]
}

// Disable curlrc, URL globbing, proxy CONNECT headers and automatic decoding.
// Only stdin carries signed headers. The upload is a separate bounded file stream.
@(private)
s3_curl :: proc(r:S3_Request,endpoint:string) -> (res:S3_Response,ok:bool) {
    args:=[?]string{"curl","-q","--silent","--globoff","--http1.1","--raw","--include",
        "--suppress-connect-headers","--connect-timeout","5","--max-time","300","-K","-",
        "--url",fmt.tprintf("%s%s",endpoint,r.target),"--request",r.method}
    if r.method=="PUT" {args[len(args)-2],args[len(args)-1]="--upload-file",r.file}
    command:=args[:]
    if r.method=="HEAD" {args[len(args)-2]="--head";command=args[:len(args)-1]}
    env,ee:=subprocess.inherited_environment()
    if ee!=nil {return}
    child:=hub_curl_env(env[:])
    if len(child)==0 {return}
    p,e:=subprocess.start({command=command,env=child},pipes=.Separate)
    if e!=nil {return}
    defer subprocess.release(&p)
    config:="header = \"Expect:\"\n"
    lines:=r.headers
    for lines!="" {
        line,_:=strings.split_iterator(&lines,"\n")
        config=fmt.tprintf("%sheader = \"%s\"\n",config,line)
    }
    if subprocess.write(&p,transmute([]u8)config)!=len(config) {return}
    subprocess.stdin_close(&p)
    s:=S3_Stream{pipe=p.stdout,started=time.tick_now()}
    res,ok=s3_response(&s,r)
    if !ok || res.code>=300 {return}
    state,we:=subprocess.wait(&p,5*time.Second)
    return res,we==nil && state.exit_code==0
}

@(private)
s3_checksum :: proc(c:^S3_Client,key,path:string,length:i64) -> (checksum:string,error:kai.Error) {
    f:^os.File
    if path!="" {
        file,e:=os.open(path)
        if e!=nil {return "",.Io}
        f=file
    }
    defer if f!=nil {os.close(f)}
    h:sha2.Context_256
    sha2.init_256(&h)
    buf,me:=make([]u8,int(min(length,1<<20)),context.allocator)
    if me!=nil {return "",.Out_Of_Memory}
    defer delete(buf)
    for at:i64=0;at<length; {
        bytes:=buf[:min(length-at,i64(len(buf)))]
        if f!=nil {
            n,_:=os.read(f,bytes)
            if n<=0 {return "",.Io}
            bytes=bytes[:n]
        } else {
            _=s3_request(c,"GET",key,at,bytes) or_return
        }
        sha2.update(&h,bytes)
        at+=i64(len(bytes))
    }
    digest:[32]u8
    sha2.final(&h,digest[:])
    return id_text(digest),.None
}

@(private)
s3_request :: proc(c:^S3_Client,method,key:string,offset:i64=-1,out:[]u8=nil,
                   file:="",query:="") -> (length:i64,error:kai.Error) {
    scratch:mem.Dynamic_Arena
    mem.dynamic_arena_init(&scratch,context.allocator,context.allocator)
    defer mem.dynamic_arena_destroy(&scratch)
    context.temp_allocator=mem.dynamic_arena_allocator(&scratch)
    v:=c.cfg
    if query=="" && !s3_valid_key(key) {return 0,.Invalid_Argument}
    path:=fmt.tprintf("/%s",v.bucket)
    if key!="" {path=fmt.tprintf("%s/%s",path,key)}
    r:=S3_Request{method=method,host=s3_host(v.endpoint),target=path,
                  file=file,out=out,offset=offset}
    if query!="" {r.target=fmt.tprintf("%s?%s",path,query)}
    payload:=s3_sha(nil)
    span:string
    if file!="" {
        r.length=object_stat(file) or_return
        payload=s3_checksum(c,key,file,r.length) or_return
    } else if method=="GET" && query=="" {
        if offset<0 || len(out)==0 || offset>max(i64)-i64(len(out)) {return 0,.Invalid_Argument}
        span=fmt.tprintf("bytes=%d-%d",offset,offset+i64(len(out))-1)
    }
    for attempt in 0..<3 {
        if attempt>0 {time.sleep(time.Duration(50*attempt)*time.Millisecond)}
        headers,auth:=s3_sign(v,method,r.host,path,query,s3_date(time.now()),payload,span)
        r.headers=fmt.tprintf("%sauthorization:%s\n",headers,auth)
        res:S3_Response
        ok:bool
        if strings.has_prefix(v.endpoint,"https://") {res,ok=s3_curl(r,v.endpoint)}
        else {res,ok=s3_http(r)}
        if !ok {return 0,.Io}
        if res.code==429 || res.code>=500 && res.code<=599 {continue}
        switch res.code {
        case 200,204,206: return res.length,.None
        case 404: return 0,.Missing
        case 401,403: return 0,.Unauthorized
        case 412:
            if method=="PUT" {
                // Sweep can retire its only good source once a seal succeeds.
                // A pre-existing object must contain the same bytes.
                size:=s3_request(c,"HEAD",key) or_return
                if size!=r.length {return 0,.Corrupt}
                existing:=s3_checksum(c,key,"",size) or_return
                if existing!=payload {return 0,.Corrupt}
                return size,.None
            }
        }
        return 0,.Io
    }
    return 0,.Io
}

@(private)
S3_Item :: struct {key:string,size,modified:i64}

@(private)
s3_xml :: proc(doc:^xml.Document,parent:xml.Element_ID,name:string) -> string {
    id,ok:=xml.find_child_by_ident(doc,parent,name)
    if !ok || len(doc.elements[id].value)!=1 {return ""}
    value,_:=doc.elements[id].value[0].(string)
    return value
}

// Only retained keys and the continuation token survive reuse of the page buffer.
@(private)
s3_list :: proc(c:^S3_Client,prefix:string,suffix:="") ->
    (items:[dynamic]S3_Item,error:kai.Error) {
    if !strings.has_suffix(prefix,"/") || !s3_valid_key(prefix[:len(prefix)-1]) {
        return nil,.Invalid_Argument
    }
    buf,e:=make([]u8,4<<20,context.allocator)
    if e!=nil {return nil,.Out_Of_Memory}
    defer delete(buf)
    items=make([dynamic]S3_Item,context.temp_allocator)
    token:string
    seen:=make(map[string]bool,context.temp_allocator)
    for {
        query:=fmt.tprintf("list-type=2&prefix=%s",s3_escape(prefix))
        if token!="" {query=fmt.tprintf("continuation-token=%s&%s",s3_escape(token),query)}
        n:=s3_request(c,"GET","",out=buf,query=query) or_return
        doc,xe:=xml.parse_bytes(buf[:n],{flags={.Input_May_Be_Modified,.Trim_Whitespace}},
                                error_handler=nil)
        defer xml.destroy(doc)
        if xe!=.None {return nil,.Corrupt}
        if len(doc.elements)==0 || doc.elements[0].ident!="ListBucketResult" {return nil,.Corrupt}
        for child in doc.elements[0].value {
            id,ok:=child.(xml.Element_ID)
            if !ok || doc.elements[id].ident!="Contents" {continue}
            key:=s3_xml(doc,id,"Key")
            if !strings.has_prefix(key,prefix) {return nil,.Corrupt}
            if !strings.has_suffix(key,suffix) {continue}
            size,valid:=strconv.parse_i64(s3_xml(doc,id,"Size"),10)
            stamp:=s3_xml(doc,id,"LastModified")
            when_written,used:=time.iso8601_to_time_utc(stamp)
            if !s3_valid_key(key) ||
               !valid || size<0 || used!=len(stamp) || used==0 {return nil,.Corrupt}
            name,me:=strings.clone(key,context.temp_allocator)
            if me!=nil {return nil,.Out_Of_Memory}
            item:=S3_Item{name,size,time.to_unix_seconds(when_written)}
            if _,ae:=append(&items,item);ae!=nil {return nil,.Out_Of_Memory}
        }
        switch s3_xml(doc,0,"IsTruncated") {
        case "false": return
        case "true":
            next:=s3_xml(doc,0,"NextContinuationToken")
            if next=="" || len(next)>4096 || seen[next] {return nil,.Corrupt}
            copy_token,te:=strings.clone(next,context.temp_allocator)
            if te!=nil {return nil,.Out_Of_Memory}
            token=copy_token
            if _,me:=map_insert(&seen,token,true);me!=nil {return nil,.Out_Of_Memory}
        case: return nil,.Corrupt
        }
    }
}

@(private)
s3_bytes :: proc(c:^S3_Client,space:string) -> (bytes:i64,error:kai.Error) {
    objects:=s3_list(c,fmt.tprintf("%s/%s/",c.cfg.prefix,space)) or_return
    for item in objects {
        if item.size>max(i64)-bytes {return 0,.Too_Large}
        bytes+=item.size
    }
    return
}

S3_Usage :: struct {releases,repos,ddc:i64}

s3_usage :: proc(c:^S3_Client) -> (usage:S3_Usage,error:kai.Error) {
    usage.releases=s3_bytes(c,"releases") or_return
    usage.repos=s3_bytes(c,"repos") or_return
    usage.ddc=s3_bytes(c,"ddc") or_return
    return
}
