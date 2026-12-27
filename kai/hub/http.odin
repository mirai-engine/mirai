package hub

import "core:crypto/hash"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:unicode/utf8"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:store"

WEB_APP :: #load("web_app.html",string)
HTTP_HEADER_MAX :: 16<<10
HTTP_BODY_MAX :: 1<<20

// One request per connection. The acceptor owns the thread handles and only
// reuses a slot after joining its worker. No socket waits block shutdown.
HTTP_Server :: struct {
    listener:net.TCP_Socket,
    accept:^thread.Thread,
    workers:[64]HTTP_Worker,
    lock:sync.Mutex, // subscriptions
    streams:int,
    script_hash:[44]u8,
    // All ceremony state and rates are protected by sv.membership_lock.
    google_flows:map[[32]u8]Google_Flow,
    google_exchanges:[4]struct {busy:bool,ip:kai.Ip},
    challenges:map[[32]u8]Web_Challenge,
    auth_rate,recovery_rate:Rate_Table,
}
HTTP_Worker :: struct {
    sv:^Server,
    socket:net.TCP_Socket,
    ip:kai.Ip,
    task:^thread.Thread,
    busy:bool, // atomic
    watch:kai.Repo_Id,
    pending:bit_set[HTTP_Event],
}
HTTP_Request :: struct {
    worker:^HTTP_Worker,
    sv:^Server,
    method,path,cookie,oauth,host:string,
    query:map[string]string,
    csrf,secure:bool,
    body:[]u8,
    user:authority.User,
    key:kai.Key,
    grant:Web_Grant,
    ip:kai.Ip, // Client rate bucket, resolved once from the unmasked peer.
}
HTTP_Response :: struct {
    status:int,
    mime,body,headers:string,
    stream:bool,
    raw:store.Hash,
    kept:^Kept,
    size:u64,
}

@(private)
http_origin_valid :: proc(url:string) -> bool {
    origin:=strings.trim_suffix(url,"/")
    host:=strings.trim_prefix(origin,"https://")
    if host==origin {host=strings.trim_prefix(origin,"http://")}
    if host==origin || host=="" || len(origin)>2048 || host[0]==':' {return false}
    for c in host {
        switch c {
        case 'a'..='z','0'..='9','-','.',':','[',']':
        case: return false
        }
    }
    port:string
    if host[0]=='[' {
        end:=strings.index_byte(host,']')
        if end<2 {return false}
        if _,ok:=net.parse_ip6_address(host[1:end]);!ok {return false}
        port=host[end+1:]
    } else {
        name,_:=http_split(host,':')
        if strings.contains_any(name,"[]") {return false}
        port=host[len(name):]
    }
    if port=="" {return true}
    if port[0]!=':' || len(port)<2 || port[1]=='0' {return false}
    n:=web_number(port[1:])
    return n>0 && n<=65535 && n!=(strings.has_prefix(origin,"https://")?443:80)
}

// Trust a single bare address only from a local proxy with a configured origin.
// Check the exact peer before masking IPv6 addresses to their /64 rate bucket.
@(private)
http_client_ip :: proc(peer:kai.Ip,public,real:string) -> kai.Ip {
    if public!="" && (peer==kai.ip_of(net.IP4_Loopback) || peer==kai.Ip{15=1}) && len(real)>0 && len(real)<=45 {
        if strings.contains(real,":") {
            if v6,ok:=net.parse_ip6_address(real);real[0]!='[' && ok {return rate_ip(kai.ip_of(v6))}
        } else if strings.count(real,".")==3 && real[len(real)-1]!='.' {
            if v4,ok:=net.parse_ip4_address(real);ok {return rate_ip(kai.ip_of(v4))}
        }
    }
    return rate_ip(peer)
}

@(private)
http_start :: proc(sv:^Server) -> bool {
    addr:=sv.options.http
    if strings.has_prefix(addr,":") {addr=fmt.tprintf("0.0.0.0%s",addr)}
    if strings.has_prefix(addr,"localhost:") {addr=fmt.tprintf("127.0.0.1%s",addr[len("localhost"):])}
    ep,ok:=net.parse_endpoint(addr)
    if !ok || ep.port<0 || !strings.contains(addr,":") {return false}
    listener,e:=net.listen_tcp(ep)
    if e!=nil {return false}
    bound,be:=net.bound_endpoint(listener)
    if be!=nil || net.set_blocking(listener,false)!=nil {net.close(listener);return false}
    sv.http_port=bound.port
    // Pin the embedded script. Repository content can never supply another.
    html:=WEB_APP
    script:=html[strings.index(html,"<script>")+len("<script>"):strings.last_index(html,"</script>")]
    digest:[32]u8
    hash.hash_bytes_to_buffer(.SHA256,transmute([]u8)script,digest[:])
    base64.encode_into_buf(sv.http.script_hash[:],digest[:])
    sv.http.listener=listener
    sv.http.accept=thread.create_and_start_with_poly_data(sv,http_accept,server_context(sv))
    if sv.http.accept==nil {net.close(listener);return false}
    return true
}

@(private)
http_stop :: proc(sv:^Server) {
    h:=sv.http
    if h.accept==nil {return}
    thread.join(h.accept)
    thread.destroy(h.accept)
    net.close(h.listener)
    for &w in h.workers {
        if w.task!=nil {thread.join(w.task);thread.destroy(w.task)}
    }
}

@(private)
http_accept :: proc(sv:^Server) {
    defer kai.thread_end()
    h:=sv.http
    for !sync.atomic_load(&sv.stopping) {
        socket,peer,e:=net.accept_tcp(h.listener)
        if e!=nil {time.sleep(8*time.Millisecond);continue}
        started:=false
        if net.set_blocking(socket,false)==nil {
            for &w in h.workers {
                if sync.atomic_load(&w.busy) {continue}
                if w.task!=nil {thread.join(w.task);thread.destroy(w.task)}
                w.sv,w.socket,w.ip=sv,socket,kai.ip_of(peer.address)
                sync.atomic_store(&w.busy,true)
                w.task=thread.create_and_start_with_poly_data(&w,http_worker,server_context(sv))
                started=w.task!=nil
                if !started {sync.atomic_store(&w.busy,false)}
                break
            }
        }
        if !started {net.close(socket)}
    }
}

@(private)
web_send :: proc(w:^HTTP_Worker,text:string) -> bool {
    data:=transmute([]u8)text
    began:=time.tick_now()
    for len(data)>0 {
        if sync.atomic_load(&w.sv.stopping) || time.tick_since(began)>10*time.Second {return false}
        n,e:=net.send_tcp(w.socket,data)
        if e!=nil && e!=.Would_Block {return false}
        if n<=0 {time.sleep(5*time.Millisecond);continue}
        data=data[n:]
    }
    return true
}

@(private)
http_worker :: proc(w:^HTTP_Worker) {
    defer sync.atomic_store(&w.busy,false)
    defer kai.thread_end()
    defer net.close(w.socket)
    q:=HTTP_Request{worker=w,sv=w.sv}
    res:HTTP_Response
    if status:=http_read(&q);status!=0 {res=http_error(status)}
    else {res=http_route(&q)}
    defer if res.kept!=nil {store_done(w.sv,res.kept)}
    if res.stream {http_stream(&q);return}
    size:=res.raw!={}?res.size:u64(len(res.body))
    if res.raw!={} {
        o,e:=store.object_open(&res.kept.s,res.raw)
        if e==.None {
            defer store.object_close(&o)
            if store.object_size(&o)==size {
                if !http_headers(w,res,size) {return}
                buf:=make([]u8,128<<10,context.temp_allocator)
                for at:=u64(0);at<size; {
                    chunk:=buf[:min(u64(len(buf)),size-at)]
                    if store.object_read(&o,at,chunk)!=.None || !web_send(w,string(chunk)) {return}
                    at+=u64(len(chunk))
                }
                return
            }
        }
        res=http_error(404)
        size=u64(len(res.body))
    }
    if http_headers(w,res,size) {web_send(w,res.body)}
}

@(private)
http_headers :: proc(w:^HTTP_Worker,res:HTTP_Response,size:u64) -> bool {
    return web_send(w,fmt.tprintf("HTTP/1.1 %d %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: close\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff\r\n%s\r\n",res.status,http_reason(res.status),res.mime,size,res.headers))
}

@(private)
http_reason :: proc(n:int) -> string {
    switch n {
    case 200: return "OK"
    case 201: return "Created"
    case 302: return "Found"
    case 400: return "Bad Request"
    case 401: return "Unauthorized"
    case 403: return "Forbidden"
    case 404: return "Not Found"
    case 405: return "Method Not Allowed"
    case 408: return "Request Timeout"
    case 409: return "Conflict"
    case 429: return "Too Many Requests"
    case 413: return "Content Too Large"
    case 503: return "Service Unavailable"
    }
    return "Internal Server Error"
}

@(private)
http_json :: proc(value:any,status:=200) -> HTTP_Response {
    data,e:=json.marshal(value,allocator=context.temp_allocator)
    if e!=nil {return {status=500,mime="application/json",body=`{"error":"encoding failed"}`}}
    return {status=status,mime="application/json",body=string(data)}
}

@(private)
http_error :: proc(status:int,why:="") -> HTTP_Response {
    return http_json(struct {error:string}{why==""?http_reason(status):why},status)
}

@(private)
http_split :: proc(s:string,c:u8) -> (string,string) {
    at:=strings.index_byte(s,c)
    if at<0 {return s,""}
    return s[:at],s[at+1:]
}

@(private)
http_decode :: proc(s:string,query:=false) -> (string,bool) {
    buf:=make([]u8,len(s),context.temp_allocator)
    n:=0
    for i:=0;i<len(s);i+=1 {
        b:=s[i]
        if b=='%' {
            if i+2>=len(s) {return "",false}
            pair:=[2]u8{s[i+1],s[i+2]}
            for &c in pair {if c>='A' && c<='F' {c+='a'-'A'}}
            if !kai.hex_parse(string(pair[:]),buf[n:n+1]) {return "",false}
            b=buf[n]
            if !query && b=='/' {return "",false}
            i+=2
        } else if query && b=='+' {b=' '}
        if b<32 || b==127 {return "",false}
        buf[n]=b
        n+=1
    }
    out:=string(buf[:n])
    return out,utf8.valid_string(out)
}

@(private)
http_encode :: proc(s:string) -> string {
    hex := "0123456789ABCDEF"
    buf:=make([dynamic]u8,context.temp_allocator)
    for b in transmute([]u8)s {
        switch b {
        case 'a'..='z','A'..='Z','0'..='9','-','_','.','~': append(&buf,b)
        case: append(&buf,u8('%'),hex[b>>4],hex[b&15])
        }
    }
    return string(buf[:])
}

@(private)
http_recv :: proc(w:^HTTP_Worker,buf:[]u8,start:time.Tick) -> int {
    for !sync.atomic_load(&w.sv.stopping) && time.tick_since(start)<10*time.Second {
        n,e:=net.recv_tcp(w.socket,buf)
        if e==nil {return n}
        if e!=.Would_Block {break}
        time.sleep(5*time.Millisecond)
    }
    return 0
}

@(private)
http_read :: proc(q:^HTTP_Request) -> int {
    start:=time.tick_now()
    buf:=make([]u8,HTTP_HEADER_MAX,context.temp_allocator)
    end,n:=-1,0
    for end<0 {
        if n==len(buf) {return 413}
        got:=http_recv(q.worker,buf[n:],start)
        if got<=0 {return 408}
        n+=got
        end=strings.index(string(buf[:n]),"\r\n\r\n")
    }
    lines:=strings.split(string(buf[:end]),"\r\n",context.temp_allocator)
    if len(lines)==0 {return 400}
    method,rest:=http_split(lines[0],' ')
    target,version:=http_split(rest,' ')
    if version!="HTTP/1.1" && version!="HTTP/1.0" || !strings.has_prefix(target,"/") {return 400}
    path,query:=http_split(target,'?')
    ok:bool
    q.method=method
    if q.path,ok=http_decode(path);!ok {return 400}
    q.query=make(map[string]string,context.temp_allocator)
    for query!="" {
        pair,tail:=http_split(query,'&')
        key,value:=http_split(pair,'=')
        if key,ok=http_decode(key,true);!ok {return 400}
        if value,ok=http_decode(value,true);!ok {return 400}
        q.query[key]=value
        query=tail
    }
    session_name,oauth_name:=web_cookie_names(q)
    real:string
    seen_real:=false
    length:=-1
    for line in lines[1:] {
        name,value:=http_split(line,':')
        value=strings.trim_space(value)
        switch strings.to_lower(name,context.temp_allocator) {
        case "host": q.host=value
        case "x-real-ip":
            real=seen_real?"":value
            seen_real=true
        case "transfer-encoding": return 400
        case "content-length":
            if length!=-1 || len(value)>15 {return 400}
            for b in value {if b<'0' || b>'9' {return 400}}
            if length,ok=strconv.parse_int(value,10);!ok || length<0 {return 400}
            if length>HTTP_BODY_MAX {return 413}
        case "x-kai-requested": q.csrf=value=="1"
        case "x-forwarded-proto": q.secure||=value=="https"
        case "cookie":
            for part in strings.split(value,";",context.temp_allocator) {
                k,v:=http_split(strings.trim_space(part),'=')
                if k==session_name {q.cookie=v}
                if k==oauth_name {q.oauth=v}
            }
        }
    }
    q.ip=http_client_ip(q.worker.ip,q.sv.options.http_public,real)
    if length>0 {
        q.body=make([]u8,length,context.temp_allocator)
        at:=copy(q.body,buf[end+4:n])
        for at<length {
            got:=http_recv(q.worker,q.body[at:],start)
            if got<=0 {return 408}
            at+=got
        }
    }
    return 0
}
