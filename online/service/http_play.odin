package service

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
import "mirai:kai/hub"
import wire "mirai:net"
import "mirai:online"
import "mirai:std/base"
import "mirai:transport"

HTTP_JOBS :: 16

@(private)
Play_Http :: struct {
    listener:net.TCP_Socket,
    port:int,
    accept:^thread.Thread,
    jobs:[HTTP_JOBS]Http_Job,
    lock:sync.Mutex,
    downloads:[16]Download_Job,
    reads:hub.Rate_Table,
}

@(private)
Http_Job :: struct {
    sv:^Service,
    socket:net.TCP_Socket,
    ip:kai.Ip,
    handed_off:bool,
    worker:^thread.Thread,
}

@(private)
http_start :: proc(sv:^Service) -> bool {
    h:=&sv.play_http
    if sv.config.web_root!="" && !os.is_dir(sv.config.web_root) {return false}
    ep,ok:=net.parse_endpoint(sv.config.http_addr)
    if !ok || ep.port<0 {return false}
    e:net.Network_Error
    if h.listener,e=net.listen_tcp(ep);e!=nil {return false}
    bound,be:=net.bound_endpoint(h.listener)
    if be==nil {
        h.port=bound.port
        h.accept=thread.create_and_start_with_poly_data(sv,http_accept,hub.server_context(sv))
    }
    if h.accept==nil {net.close(h.listener);return false}
    return true
}

// After sv.stopping is set.
@(private)
http_stop :: proc(sv:^Service) {
    h:=&sv.play_http
    if h.accept!=nil {
        // A connection to it wakes accept: at the address it is bound to, or the loopback of its family.
        wake:=net.Endpoint{net.IP4_Loopback,h.port}
        if bound,e:=net.bound_endpoint(h.listener);e==nil {
            switch a in bound.address {
            case net.IP4_Address: if a!=net.IP4_Any {wake.address=a}
            case net.IP6_Address: wake.address=a==net.IP6_Any?net.IP6_Loopback:a
            }
        }
        if s,e:=net.dial_tcp_from_endpoint(wake);e==nil {net.close(s)}
        hub.connection_join(&h.accept)
        net.close(h.listener)
        for &j in h.jobs {hub.connection_join(&j.worker)}
    }
    for &d in h.downloads {hub.connection_join(&d.worker)}
}

@(private)
http_accept :: proc(sv:^Service) {
    defer kai.thread_end()
    h:=&sv.play_http
    for {
        socket,ep,e:=net.accept_tcp(h.listener)
        if sync.atomic_load(&sv.stopping) {
            if e==nil {net.close(socket)}
            return
        }
        if e!=nil {continue}
        slot:^Http_Job
        for &j in h.jobs {
            if j.worker==nil || thread.is_done(j.worker) {slot=&j;break}
        }
        if slot==nil {net.close(socket);continue}
        hub.connection_join(&slot.worker)
        slot^={sv=sv,socket=socket,ip=kai.ip_of(ep.address)}
        slot.worker=thread.create_and_start_with_poly_data(slot,http_run,hub.server_context(sv))
        if slot.worker==nil {net.close(socket)}
    }
}

// One request per connection, no transfer codings or pipelining.
@(private)
Http_Request :: struct {path,forwarded,byte_range:string}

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
    if method!="GET" || first!="HTTP/1.1" || !strings.has_prefix(q.path,"/") ||
       len(q.path)>512 || strings.contains(q.path,"..") {return}
    for c in q.path {
        if c<'!' || c>'~' || c=='%' || c=='\\' || c=='#' {return}
    }
    host,length:=false,false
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
            if length || value!="0" {return}
            length=true
        } else if strings.equal_fold(name,"Transfer-Encoding") ||
                  strings.equal_fold(name,"Expect") {return}
    }
    return q,host && n==end+4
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
http_header :: proc(j:^Http_Job,status:int,mime:string,size:i64,extra:="") -> bool {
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
    return hub.http_send(j.socket,transmute([]u8)header)
}

@(private)
http_json :: proc(j:^Http_Job,data:any,status:=200) -> int {
    bytes,e:=json.marshal(data,{},context.temp_allocator)
    if e!=nil {return 500}
    if http_header(j,status,"application/json",i64(len(bytes))) {hub.http_send(j.socket,bytes)}
    return 0
}

@(private)
http_run :: proc(j:^Http_Job) {
    defer kai.thread_end()
    defer {if !j.handed_off {net.close(j.socket)}}
    net.set_option(j.socket,.TCP_Nodelay,true)
    if net.set_option(j.socket,.Receive_Timeout,3*time.Second)!=nil ||
       net.set_option(j.socket,.Send_Timeout,3*time.Second)!=nil {return}
    buf:[8192]u8
    q,ok:=http_read(j.socket,buf[:])
    status:=400
    if ok {
        j.ip=http_client(j.ip,j.sv.config.trusted_proxy,q.forwarded)
        h:=&j.sv.play_http
        sync.mutex_lock(&h.lock)
        allowed:=hub.rate_take(&h.reads,hub.rate_ip(j.ip),time.to_unix_seconds(time.now()),60,120)
        sync.mutex_unlock(&h.lock)
        status=allowed?http_dispatch(j,q):429
    }
    if status!=0 {http_json(j,struct {active:bool}{false},status)}
}

@(private)
http_dispatch :: proc(j:^Http_Job,q:Http_Request) -> int {
    path:=q.path[1:]
    prefix,_:=strings.split_iterator(&path,"/")
    if prefix!="api" {
        root:=j.sv.config.web_root
        if root=="" {return 404}
        file,mime:="index.html","text/html; charset=utf-8"
        switch q.path {
        case "/":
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
        if http_header(j,200,mime,i64(len(bytes))) {hub.http_send(j.socket,bytes)}
        return 0
    }
    if !strings.has_prefix(path,"v1/") || strings.has_suffix(path,"/") {return 404}
    path=path[3:]
    if path=="games" {return http_catalog(j,"")}
    if strings.has_prefix(path,"games?") {
        after:=strings.trim_prefix(path,"games?after=")
        if !online.catalog_cursor_valid(after) {return 400}
        return http_catalog(j,after)
    }
    category,_:=strings.split_iterator(&path,"/")
    id,_:=strings.split_iterator(&path,"/")
    switch category {
    case "games":
        game:online.Game_Id
        if !kai.hex_parse(id,game[:]) || game=={} {return 404}
        if path!="" {return http_download(j,game,path,q.byte_range)}
        x,e:=public_release(j.sv.backing,game)
        if e!=.None {return 404}
        return http_json(j,online.Public_Game_Detail{hub.id_text(game),hub.id_text(x.release_id),hub.id_text(x.publisher),
            publisher_handle(j.sv,x.publisher),"public",base.text_get(x.engine_version[:]),
            hub.id_text(j.sv.identity.key),catalog_thumbnail(j.sv,&x),catalog_description(j.sv,&x),
            u32(x.net_version),http_artifacts(&x)})
    case "play":
        if path!="" {return 404}
        return http_play(j,id)
    }
    return 404
}

@(private)
catalog_description :: proc(sv:^Service,x:^Release_Entry) -> string {
    path:=release_cover_path(sv,x.game_id,x.release_id,"txt")
    info,e:=os.lstat(path,context.temp_allocator)
    if e!=nil || info.type!=.Regular || info.size>255 {return ""}
    data,err:=os.read_entire_file(path,context.temp_allocator)
    if err!=nil || !online.description_valid(string(data)) {return ""}
    return string(data)
}

// An operator's curated image takes precedence over the published cover.
@(private)
catalog_thumbnail :: proc(sv:^Service,x:^Release_Entry) -> string {
    path:=fmt.tprintf("%s/catalog/%s.png",sv.root,hub.id_text(x.game_id))
    if text:=catalog_image(path);text!="" {return text}
    return catalog_image(release_cover_path(sv,x.game_id,x.release_id))
}

@(private)
catalog_image :: proc(path:string) -> string {
    a:=context.temp_allocator
    info,e:=os.lstat(path,a)
    if e!=nil || info.type!=.Regular || info.size<=0 || info.size>online.COVER_LIMIT {return ""}
    bytes,re:=os.read_entire_file(path,a)
    if re!=nil || len(bytes)>online.COVER_LIMIT || !strings.has_prefix(string(bytes),"\x89PNG\r\n\x1a\n") {
        return ""
    }
    encoded,err:=base64.encode(bytes,allocator=a)
    if err!=.None {return ""}
    return string(encoded)
}

@(private)
http_catalog :: proc(j:^Http_Job,after:string) -> int {
    b:=j.sv.backing
    a:=context.temp_allocator
    prefix:=RELEASE_PREFIX
    names,e:=b.list(b.data,prefix,a)
    if e!=.None {return 500}
    Head :: struct {cursor:string,entry:Release_Entry}
    heads,me:=make([dynamic]Head,0,len(names),a)
    if me!=nil {return 500}
    for name in names {
        game:online.Game_Id
        if !strings.has_prefix(name,prefix) || !kai.hex_parse(name[len(prefix):],game[:]) ||
           name[len(prefix):]!=hub.id_text(game) {continue}
        x,problem:=public_release(b,game)
        if problem==.Unauthorized || problem==.Missing {continue}
        if problem!=.None {return 500}
        cursor:=fmt.tprintf("%016x%s",i64(x.created_at),hub.id_text(game))
        if after!="" && cursor>=after {continue}
        if _,err:=append(&heads,Head{cursor,x});err!=nil {return 500}
    }
    slice.sort_by(heads[:],proc(x,y:Head) -> bool {return x.cursor>y.cursor})
    n:=min(len(heads),online.CATALOG_PAGE_SIZE)
    games,err:=make([]online.Public_Game,n,a)
    if err!=nil {return 500}
    publishers,pe:=make([]kai.Principal_Id,n,a)
    if pe!=nil {return 500}
    for &head,i in heads[:n] {publishers[i]=head.entry.publisher}
    handles:=publisher_handles(j.sv,publishers)
    if handles==nil && n>0 {return 500}
    for &head,i in heads[:n] {
        x:=&head.entry
        items:=http_artifacts(x)
        if items==nil {return 500}
        games[i]={hub.id_text(x.game_id),hub.id_text(x.release_id),hub.id_text(x.publisher),
                  handles[i],catalog_thumbnail(j.sv,x),catalog_description(j.sv,x),items}
    }
    next:=""
    if n<len(heads) {next=heads[n-1].cursor}
    return http_json(j,online.Public_Catalog{hub.id_text(j.sv.identity.key),games,next})
}

@(private)
http_artifacts :: proc(x:^Release_Entry) -> []online.Public_Artifact {
    out,e:=make([]online.Public_Artifact,int(x.artifact_count),context.temp_allocator)
    if e!=nil {return nil}
    targets:=online.RELEASE_TARGETS
    for &a,i in x.artifacts[:x.artifact_count] {
        out[i]={targets[a.target],i64(a.size),hub.id_text(a.digest),base.text_get(a.entry[:])}
    }
    return out
}

@(private)
DOWNLOADS_PER_IP :: 2

@(private)
Download_Job :: struct {
    job:Http_Job,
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
    extra:=fmt.tprintf("Accept-Ranges: bytes\r\nX-Content-Digest: %s\r\n",hub.id_text(d.key.digest))
    if d.partial {
        extra=fmt.tprintf("%sContent-Range: bytes %d-%d/%d\r\n",extra,d.start,d.end-1,d.size)
    }
    if !http_header(j,d.partial?206:200,"application/octet-stream",d.end-d.start,extra) {return}
    buf:[online.RELEASE_CHUNK]u8
    for offset:=d.start;offset<d.end; {
        bytes:=buf[:min(i64(len(buf)),d.end-offset)]
        if sync.atomic_load(&j.sv.stopping) || object_get(j.sv,d.key,offset,bytes)!=.None ||
           !hub.http_send(j.socket,bytes) {return}
        offset+=i64(len(bytes))
        free_all(context.temp_allocator)
    }
}

@(private)
http_download :: proc(j:^Http_Job,game:online.Game_Id,suffix,byte_range:string) -> int {
    rest:=suffix
    releases,_:=strings.split_iterator(&rest,"/")
    release,_:=strings.split_iterator(&rest,"/")
    artifacts,_:=strings.split_iterator(&rest,"/")
    id:online.Release_Id
    if releases!="releases" || artifacts!="artifacts" ||
       !kai.hex_parse(release,id[:]) || id=={} {return 404}
    x,e:=public_release(j.sv.backing,game,id)
    if e!=.None {return 404}
    targets:=online.RELEASE_TARGETS
    owners,oe:=release_objects(j.sv.backing,&x)
    if oe!=.None {return 503}
    for a,i in x.artifacts[:x.artifact_count] {
        if rest!=targets[a.target] {continue}
        s:=&j.sv.blobs
        key:=Object_Key{owners[i],a.digest}
        size:=i64(a.size)
        start,end,valid:=http_range(byte_range,size)
        if !valid {
            http_header(j,416,"application/octet-stream",0,
                        fmt.tprintf("Accept-Ranges: bytes\r\nContent-Range: bytes */%d\r\n",size))
            return 0
        }
        if s.presign_read!=nil {
            filename:=fmt.tprintf("mirai-%s-%s-%s.mrel",hub.id_text(game),hub.id_text(id),rest)
            url,e:=s.presign_read(s.data,object_name(j.sv,key),0,filename)
            if e!=.None {return 503}
            http_header(j,307,"application/octet-stream",0,fmt.tprintf("Location: %s\r\n",url))
            return 0
        }
        actual,err:=object_head(j.sv,key)
        if err!=.None || actual!=size {return 404}
        h:=&j.sv.play_http
        sync.mutex_lock(&h.lock)
        defer sync.mutex_unlock(&h.lock)
        bucket:=hub.rate_ip(j.ip)
        same:=0
        slot:^Download_Job
        for &d in h.downloads {
            if d.worker==nil || thread.is_done(d.worker) {slot=&d}
            else if d.job.ip==bucket {same+=1}
        }
        if slot==nil || same>=DOWNLOADS_PER_IP {return 503}
        hub.connection_join(&slot.worker)
        slot^={job={sv=j.sv,socket=j.socket,ip=bucket},key=key,start=start,end=end,size=size,
               partial=byte_range!=""}
        slot.worker=thread.create_and_start_with_poly_data(slot,download_run,hub.server_context(j.sv))
        if slot.worker==nil {return 503}
        j.handed_off=true
        return 0
    }
    return 404
}

@(private)
http_play :: proc(j:^Http_Job,token:string) -> int {
    req:wire.Play_Join
    if !kai.hex_parse(token,req.invite_token[:]) || req.invite_token=={} {return 404}
    status,e:=match_play(j.sv,req,j.ip)
    if e!=.None {return 404}
    service:=j.sv.config.public_play
    if service=="" {
        if j.sv.play.port==0 {return 503}
        service=fmt.tprintf("127.0.0.1:%d",j.sv.play.port)
    }
    m:=&status.m
    hub_key:=hub.id_text(j.sv.identity.key)
    join:=wire.Play_Join_Code{hub_key=transport.Key(j.sv.identity.key),token=req.invite_token}
    base.text_set(join.service[:],service)
    code:=wire.play_code_encode(join,context.temp_allocator)
    if code=="" {return 500}
    Status :: struct {
        active:bool,
        game_id,release_id,publisher,handle:string,
        guests_allowed,joining_open:bool,
        current_players,max_players:u16,
        epoch:u64,
        artifacts:[]online.Public_Artifact,
        join_code,hub_key,token:string,
    }
    return http_json(j,Status{true,hub.id_text(m.game_id),hub.id_text(m.release_id),
        hub.id_text(status.entry.publisher),publisher_handle(j.sv,status.entry.publisher),
        m.guests_allowed==1,m.joining_open==1,
        u16(m.current_players),u16(m.max_players),u64(m.epoch),
        http_artifacts(&status.entry),code,hub_key,token})
}
