package hub

import "core:encoding/json"
import "core:encoding/base64"
import "core:fmt"
import "core:net"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import wire "mirai:net"
import "mirai:std/base"

@(private)
Play_Http :: struct {
    using service:Service_Listener,
    lock:sync.Mutex,
    downloads:[16]Download_Job,
    reads:Rate_Table,
    billing:Web_Billing,
}

@(private)
http_start :: proc(sv:^Server) -> bool {
    h:=&sv.http
    if sv.options.web_root!="" && !os.is_dir(sv.options.web_root) {return false}
    ep,ok:=net.parse_endpoint(sv.options.http_addr)
    if !ok || ep.port<0 {return false}
    h.billing.started=time.to_unix_nanoseconds(time.now())
    return service_start(&h.service,sv,ep,http_run)
}

@(private)
http_stop :: proc(sv:^Server) {
    h:=&sv.http
    service_stop(&h.service)
    for &d in h.downloads {connection_join(&d.worker)}
}

// One request per connection, no transfer codings or pipelining.
@(private)
Http_Request :: struct {
    path,forwarded,byte_range,embed_origin:string,
    delivery:Billing_Delivery,
    webhook,billing:bool,
    body:[]u8,
}

@(private)
http_read :: proc(socket:net.TCP_Socket,buf:[]u8) -> (q:Http_Request,ok:bool) {
    start:=time.tick_now()
    n,end:=0,-1
    for end<0 && n<8192 {
        if time.tick_since(start)>5*time.Second {return}
        count,e:=net.recv_tcp(socket,buf[n:8192])
        if e!=nil || count<=0 {return}
        n+=count
        end=strings.index(string(buf[:n]),"\r\n\r\n")
    }
    if end<0 {return}
    rest:=string(buf[:end])
    first,_:=strings.split_iterator(&rest,"\r\n")
    method,_:=strings.split_iterator(&first," ")
    q.path,_=strings.split_iterator(&first," ")
    q.webhook=method=="POST" && q.path==BILLING_PATH
    q.billing=method=="POST" && (q.path==BILLING_LOGIN || q.path==BILLING_CHECKOUT ||
                                q.path==BILLING_CANCEL)
    post:=q.webhook || q.billing
    if method!="GET" && !post || first!="HTTP/1.1" || !strings.has_prefix(q.path,"/") ||
       len(q.path)>512 || strings.contains(q.path,"..") {return}
    for c in q.path {
        if c<'!' || c>'~' || c=='%' || c=='\\' || c=='#' {return}
    }
    host,length,custom:=false,false,false
    size:=0
    for line in strings.split_iterator(&rest,"\r\n") {
        i:=strings.index_byte(line,':')
        if i<=0 {return}
        name:=line[:i]
        for c in name {
            if !(c>='a' && c<='z' || c>='A' && c<='Z' || c>='0' && c<='9' || c=='-') {return}
        }
        for c in line[i+1:] {if c<32 && c!='\t' || c==127 {return}}
        value:=strings.trim(line[i+1:]," \t")
        if strings.equal_fold(name,"Host") {
            if host || value=="" || len(value)>255 {return}
            host=true
        } else if strings.equal_fold(name,"X-Forwarded-For") {
            if q.forwarded!="" || value=="" {return}
            q.forwarded=value
        } else if strings.equal_fold(name,"Range") {
            if q.byte_range!="" || value=="" {return}
            q.byte_range=value
        } else if strings.equal_fold(name,"Content-Length") {
            if length || value=="" || !post && value!="0" {return}
            length=true
            for c in value {
                if c<'0' || c>'9' {return}
                size=size*10+int(c-'0')
                if size>BILLING_BODY_MAX {return}
            }
        } else if q.billing && strings.equal_fold(name,"X-Kai-Origin") {
            if q.embed_origin!="" || value=="" || len(value)>263 {return}
            q.embed_origin=value
        } else if q.billing && strings.equal_fold(name,"X-Kai-Billing") {
            if custom || value!="1" {return}
            custom=true
        } else if q.webhook && strings.equal_fold(name,"Webhook-Id") {
            if q.delivery.id!="" || value=="" {return}
            q.delivery.id=value
        } else if q.webhook && strings.equal_fold(name,"Webhook-Timestamp") {
            if q.delivery.timestamp!="" || value=="" {return}
            q.delivery.timestamp=value
        } else if q.webhook && strings.equal_fold(name,"Webhook-Signature") {
            if q.delivery.signature!="" || value=="" {return}
            q.delivery.signature=value
        } else if strings.equal_fold(name,"Transfer-Encoding") ||
                  strings.equal_fold(name,"Expect") {return}
    }
    start_body:=end+4
    if !host || n>start_body+size || post && (!length || size==0) {return}
    if q.billing && (!custom || size>kai.BILLING_CODE_SIZE) {return}
    if post {
        body,err:=make([]u8,size,context.temp_allocator)
        if err!=nil {return}
        used:=copy(body,buf[start_body:n])
        for used<size {
            if time.tick_since(start)>5*time.Second {return}
            count,e:=net.recv_tcp(socket,body[used:])
            if e!=nil || count<=0 {return}
            used+=count
        }
        q.body=body
    }
    return q,true
}

@(private)
http_client :: proc(peer,proxy:kai.Ip,forwarded:string) -> kai.Ip {
    if proxy!={} && peer==proxy && forwarded!="" {
        // The trusted last hop appends or overwrites the rightmost address.
        last:=strings.trim_space(forwarded[strings.last_index_byte(forwarded,',')+1:])
        if addr:=net.parse_address(last);addr!=nil {return kai.ip_of(addr)}
    }
    return peer
}

@(private)
http_header :: proc(j:^Service_Job,status:int,mime:string,size:i64,extra:="") -> bool {
    reason:="Bad Request"
    switch status {
    case 200: reason="OK"
    case 206: reason="Partial Content"
    case 307: reason="Temporary Redirect"
    case 416: reason="Range Not Satisfiable"
    case 503: reason="Service Unavailable"
    case 403: reason="Forbidden"
    case 404: reason="Not Found"
    case 409: reason="Conflict"
    case 429: reason="Too Many Requests"
    case 500: reason="Internal Server Error"
    }
    header:=fmt.tprintf("HTTP/1.1 %d %s\r\nConnection: close\r\nCache-Control: no-store\r\n"+
        "Content-Security-Policy: default-src 'self'; object-src 'none'; base-uri 'none'; "+
        "frame-ancestors 'none'\r\n"+
        "Referrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff\r\n"+
        "Content-Type: %s\r\nContent-Length: %d\r\n%s\r\n",status,reason,mime,size,extra)
    return kai.raw_send(j.socket,transmute([]u8)header)
}

@(private)
http_json :: proc(j:^Service_Job,data:any,status:=200) -> int {
    bytes,e:=json.marshal(data,{},context.temp_allocator)
    if e!=nil {return 500}
    if http_header(j,status,"application/json",i64(len(bytes))) {kai.raw_send(j.socket,bytes)}
    return 0
}

@(private)
http_run :: proc(j:^Service_Job) {
    defer kai.thread_end()
    defer {if !j.handed_off {net.close(j.socket)}}
    kai.socket_tune(j.socket)
    if net.set_option(j.socket,.Receive_Timeout,3*time.Second)!=nil ||
       net.set_option(j.socket,.Send_Timeout,3*time.Second)!=nil {return}
    buf:[8192]u8
    q,ok:=http_read(j.socket,buf[:])
    status:=400
    if ok {
        j.ip=http_client(j.ip,j.sv.options.trusted_proxy,q.forwarded)
        h:=&j.sv.http
        sync.mutex_lock(&h.lock)
        allowed:=rate_take(&h.reads,rate_ip(j.ip),time.to_unix_seconds(time.now()),60,120)
        sync.mutex_unlock(&h.lock)
        status=allowed?http_dispatch(j,q):429
    }
    if status!=0 {http_json(j,struct {active:bool}{false},status)}
}

@(private)
http_dispatch :: proc(j:^Service_Job,q:Http_Request) -> int {
    if q.billing {return billing_http(j,q)}
    if q.webhook {
        status:=billing_webhook(j.sv,q.delivery,q.body,time.to_unix_seconds(time.now()))
        if status==200 {return http_json(j,struct {ok:bool}{true})}
        return status
    }
    path:=q.path[1:]
    prefix,_:=strings.split_iterator(&path,"/")
    if prefix!="api" {
        root:=j.sv.options.web_root
        if root=="" {return 404}
        file,mime:="index.html","text/html; charset=utf-8"
        switch q.path {
        case "/":
        case "/billing.js": file,mime="billing.js","text/javascript; charset=utf-8"
        case "/play.js": file,mime="play.js","text/javascript; charset=utf-8"
        case "/mark.svg": file,mime="mark.svg","image/svg+xml"
        case "/styles.css": file,mime="styles.css","text/css; charset=utf-8"
        case:
            if prefix!="games" && prefix!="play" || path=="" || strings.contains(path,"/") {
                return 404
            }
        }
        // Only fixed basenames reach the filesystem. Never follow an asset symlink.
        name:=fmt.tprintf("%s/%s",root,file)
        info,e:=os.lstat(name,context.temp_allocator)
        if e!=nil || info.type!=.Regular || info.size<0 || info.size>2<<20 {return 404}
        bytes,re:=os.read_entire_file(name,context.temp_allocator)
        if re!=nil {return 404}
        if http_header(j,200,mime,i64(len(bytes))) {kai.raw_send(j.socket,bytes)}
        return 0
    }
    if !strings.has_prefix(path,"v1/") || strings.has_suffix(path,"/") {return 404}
    path=path[3:]
    if path=="games" {return http_catalog(j,"")}
    if strings.has_prefix(path,"games?") {
        after:=strings.trim_prefix(path,"games?after=")
        if !kai.catalog_cursor_valid(after) {return 400}
        return http_catalog(j,after)
    }
    category,_:=strings.split_iterator(&path,"/")
    id,_:=strings.split_iterator(&path,"/")
    switch category {
    case "games":
        game:kai.Game_Id
        if !kai.hex_parse(id,game[:]) || game=={} {return 404}
        if path!="" {return http_download(j,game,path,q.byte_range)}
        x,e:=authority.public_release(j.sv.backing,game)
        if e!=.None {return 404}
        return http_json(j,kai.Public_Game_Detail{id_text(game),id_text(x.release_id),id_text(x.publisher),
            publisher_handle(j.sv,x.publisher),"public",base.text_get(x.engine_version[:]),
            id_text(j.sv.identity.key),catalog_thumbnail(j.sv,&x),
            u32(x.net_version),http_artifacts(&x)})
    case "play":
        if path!="" {return 404}
        return http_play(j,id)
    }
    return 404
}

// An operator's curated image takes precedence over the published cover.
@(private)
catalog_thumbnail :: proc(sv:^Server,x:^authority.Release_Entry) -> string {
    path:=fmt.tprintf("%s/catalog/%s.png",sv.root,id_text(x.game_id))
    if text:=catalog_image(path);text!="" {return text}
    return catalog_image(release_cover_path(sv,x.game_id,x.release_id))
}

@(private)
catalog_image :: proc(path:string) -> string {
    a:=context.temp_allocator
    info,e:=os.lstat(path,a)
    if e!=nil || info.type!=.Regular || info.size<=0 || info.size>kai.COVER_LIMIT {return ""}
    bytes,re:=os.read_entire_file(path,a)
    if re!=nil || len(bytes)>kai.COVER_LIMIT || !strings.has_prefix(string(bytes),"\x89PNG\r\n\x1a\n") {
        return ""
    }
    encoded,err:=base64.encode(bytes,allocator=a)
    if err!=.None {return ""}
    return string(encoded)
}

@(private)
http_catalog :: proc(j:^Service_Job,after:string) -> int {
    b:=j.sv.backing
    a:=context.temp_allocator
    prefix:=authority.RELEASE_PREFIX
    names,e:=b.list(b.data,prefix,a)
    if e!=.None {return 500}
    Head :: struct {cursor:string,entry:authority.Release_Entry}
    heads,me:=make([dynamic]Head,0,len(names),a)
    if me!=nil {return 500}
    for name in names {
        game:kai.Game_Id
        if !strings.has_prefix(name,prefix) || !kai.hex_parse(name[len(prefix):],game[:]) ||
           name[len(prefix):]!=id_text(game) {continue}
        x,problem:=authority.public_release(b,game)
        if problem==.Unauthorized || problem==.Missing {continue}
        if problem!=.None {return 500}
        cursor:=fmt.tprintf("%016x%s",i64(x.created_at),id_text(game))
        if after!="" && cursor>=after {continue}
        if _,err:=append(&heads,Head{cursor,x});err!=nil {return 500}
    }
    slice.sort_by(heads[:],proc(x,y:Head) -> bool {return x.cursor>y.cursor})
    n:=min(len(heads),kai.CATALOG_PAGE_SIZE)
    games,err:=make([]kai.Public_Game,n,a)
    if err!=nil {return 500}
    for &head,i in heads[:n] {
        x:=&head.entry
        items:=http_artifacts(x)
        if items==nil {return 500}
        games[i]={id_text(x.game_id),id_text(x.release_id),id_text(x.publisher),
                  publisher_handle(j.sv,x.publisher),catalog_thumbnail(j.sv,x),items}
    }
    next:=""
    if n<len(heads) {next=heads[n-1].cursor}
    return http_json(j,kai.Public_Catalog{id_text(j.sv.identity.key),games,next})
}

@(private)
http_artifacts :: proc(x:^authority.Release_Entry) -> []kai.Public_Artifact {
    out,e:=make([]kai.Public_Artifact,int(x.artifact_count),context.temp_allocator)
    if e!=nil {return nil}
    targets:=kai.RELEASE_TARGETS
    for &a,i in x.artifacts[:x.artifact_count] {
        out[i]={targets[a.target],i64(a.size),id_text(a.digest),base.text_get(a.entry[:])}
    }
    return out
}

@(private)
DOWNLOADS_PER_IP :: 2

@(private)
Download_Job :: struct {
    job:Service_Job,
    key:Object_Key,
    start,end,size:i64, // exclusive end
    partial:bool,
    worker:^thread.Thread,
}

@(private)
http_range :: proc(value:string,size:i64) -> (start,end:i64,ok:bool) {
    if value=="" {return 0,size,true}
    if !strings.has_prefix(value,"bytes=") {return}
    rest:=value[6:]
    dash:=strings.index_byte(rest,'-')
    if dash<0 || len(rest)==1 {return}
    number :: proc(s:string) -> (i64,bool) {
        for c in s {if c<'0' || c>'9' {return 0,false}}
        consumed:int
        value,ok:=strconv.parse_i64(s,10,&consumed)
        return value,ok && consumed==len(s)
    }
    if dash==0 {
        suffix,valid:=number(rest[1:])
        return max(0,size-max(0,suffix)),size,valid && suffix>0
    }
    start,ok=number(rest[:dash])
    if !ok || start<0 || start>=size {return 0,0,false}
    if dash==len(rest)-1 {return start,size,true}
    last,valid:=number(rest[dash+1:])
    return start,min(last,size-1)+1,valid && last>=start
}

@(private)
download_run :: proc(d:^Download_Job) {
    defer kai.thread_end()
    j:=&d.job
    defer net.close(j.socket)
    s:=&j.sv.objects
    extra:=fmt.tprintf("Accept-Ranges: bytes\r\nX-Content-Digest: %s\r\n",id_text(d.key.digest))
    if d.partial {
        extra=fmt.tprintf("%sContent-Range: bytes %d-%d/%d\r\n",extra,d.start,d.end-1,d.size)
    }
    if !http_header(j,d.partial?206:200,"application/octet-stream",d.end-d.start,extra) {return}
    buf:[kai.RELEASE_CHUNK]u8
    for offset:=d.start;offset<d.end; {
        bytes:=buf[:min(i64(len(buf)),d.end-offset)]
        if sync.atomic_load(&j.sv.stopping) || s.get(s.data,d.key,offset,bytes)!=.None ||
           !kai.raw_send(j.socket,bytes) {return}
        offset+=i64(len(bytes))
        free_all(context.temp_allocator)
    }
}

@(private)
http_download :: proc(j:^Service_Job,game:kai.Game_Id,suffix,byte_range:string) -> int {
    rest:=suffix
    releases,_:=strings.split_iterator(&rest,"/")
    release,_:=strings.split_iterator(&rest,"/")
    artifacts,_:=strings.split_iterator(&rest,"/")
    id:kai.Release_Id
    if releases!="releases" || artifacts!="artifacts" ||
       !kai.hex_parse(release,id[:]) || id=={} {return 404}
    x,e:=authority.public_release(j.sv.backing,game,id)
    if e!=.None {return 404}
    targets:=kai.RELEASE_TARGETS
    owners,oe:=authority.release_objects(j.sv.backing,&x)
    if oe!=.None {return 503}
    for a,i in x.artifacts[:x.artifact_count] {
        if rest!=targets[a.target] {continue}
        s:=&j.sv.objects
        key:=Object_Key{owners[i],a.digest}
        size:=i64(a.size)
        start,end,valid:=http_range(byte_range,size)
        if !valid {
            http_header(j,416,"application/octet-stream",0,
                        fmt.tprintf("Accept-Ranges: bytes\r\nContent-Range: bytes */%d\r\n",size))
            return 0
        }
        if s.presign_get!=nil {
            filename:=fmt.tprintf("mirai-%s-%s-%s.mrel",id_text(game),id_text(id),rest)
            url,e:=s.presign_get(s.data,key,0,filename)
            if e!=.None {return 503}
            http_header(j,307,"application/octet-stream",0,fmt.tprintf("Location: %s\r\n",url))
            return 0
        }
        actual,err:=s.head(s.data,key)
        if err!=.None || actual!=size {return 404}
        h:=&j.sv.http
        sync.mutex_lock(&h.lock)
        defer sync.mutex_unlock(&h.lock)
        bucket:=rate_ip(j.ip)
        same:=0
        slot:^Download_Job
        for &d in h.downloads {
            if d.worker==nil || thread.is_done(d.worker) {slot=&d}
            else if d.job.ip==bucket {same+=1}
        }
        if slot==nil || same>=DOWNLOADS_PER_IP {return 503}
        connection_join(&slot.worker)
        slot^={job={sv=j.sv,socket=j.socket,ip=bucket},key=key,start=start,end=end,size=size,
               partial=byte_range!=""}
        slot.worker=thread.create_and_start_with_poly_data(slot,download_run,server_context(j.sv))
        if slot.worker==nil {return 503}
        j.handed_off=true
        return 0
    }
    return 404
}

@(private)
http_play :: proc(j:^Service_Job,token:string) -> int {
    req:wire.Play_Join
    if !kai.hex_parse(token,req.invite_token[:]) || req.invite_token=={} {return 404}
    status,e:=match_play(j.sv,req,j.ip)
    if e!=.None {return 404}
    service:=j.sv.options.public_play
    if service=="" {
        if j.sv.play.port==0 {return 503}
        service=fmt.tprintf("127.0.0.1:%d",j.sv.play.port)
    }
    m:=&status.m
    hub:=id_text(j.sv.identity.key)
    join:=wire.Play_Join_Code{hub_key=wire.Key(j.sv.identity.key),token=req.invite_token}
    base.text_set(join.service[:],service)
    code:=wire.play_code_encode(join,context.temp_allocator)
    if code=="" {return 500}
    Hints :: struct {has_ipv4,has_ipv6,has_mapped:bool}
    Status :: struct {
        active:bool,
        game_id,release_id,publisher,handle:string,
        guests_allowed,joining_open:bool,
        current_players,max_players:u16,
        epoch:u64,
        route_hints:Hints,
        artifacts:[]kai.Public_Artifact,
        join_code,hub_key,token:string,
    }
    hints:Hints
    for a in status.routes.routes[:status.routes.route_count] {
        #partial switch a.kind {
        case .IP4:
            hints.has_ipv4=true
            ep,_:=wire.address_to_endpoint(a)
            hints.has_mapped||=!kai.ip_own(kai.ip_of(ep.address))
        case .IP6: hints.has_ipv6=true
        }
    }
    return http_json(j,Status{true,id_text(m.game_id),id_text(m.release_id),
        id_text(status.entry.publisher),publisher_handle(j.sv,status.entry.publisher),
        m.guests_allowed==1,m.joining_open==1,
        u16(m.current_players),u16(m.max_players),u64(m.epoch),hints,
        http_artifacts(&status.entry),code,hub,token})
}
