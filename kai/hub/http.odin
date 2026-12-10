package hub

import "core:fmt"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:std/base"

// The web view's HTTP/1.1, plain, for a TLS reverse proxy before it: a thread
// per connection, at most WEB_CONNECTIONS, each with a deadline to receive a
// request whole and one to send. The parser has no I/O: a connection is
// handed the bytes it received and gives a request once the head and its body
// are whole. Everything is bounded: the head (request line and headers), the
// number of headers, the target and the body. What is ambiguous between two
// readers of one stream is refused rather than guessed: a Transfer-Encoding
// of any kind (no page takes a chunked body), more than one Content-Length, a
// body on a GET, folded header lines and bare line breaks. A refused request
// ends its connection.

HEAD_MAX :: 8<<10      // the request line and the headers
BODY_MAX :: 8<<10      // the body of a request: a form
HEADERS_MAX :: 32
TARGET_MAX :: 2048
WEB_ADDRESS_MAX :: 256 // bytes of the address a browser opens the web view at (--web)
REQUESTS_PER_CONNECTION :: 1000
WEB_CONNECTIONS :: 256
REQUEST_SECONDS :: 30  // to receive one request whole, the wait before it included
SEND_SECONDS :: 30     // of one send to a client
WAKE_SLICE :: 50*time.Millisecond // how often a receiving client looks at stopping: shutdown alone does not wake a receive on Winsock

// The web view of a server, under its own lock.
Web :: struct {
    listener:net.TCP_Socket,
    address:net.IP4_Address,
    port:int,
    address_text:string, // what a browser opens the web view at, with no '/' at its end (Server_Options.web)
    lock:sync.Mutex,   // of what follows
    links:map[[32]u8]Web_Session,    // by their secret (links.odin)
    sessions:map[[32]u8]Web_Session, // by their cookie's token
    clients:[WEB_CONNECTIONS]Client,
    ended:sync.Cond,   // a client's slot was freed
    stopping:bool,     // atomic, set once under lock
    accept:^thread.Thread,
}

// A connection of the web view; its slot is free when !open.
@(private)
Client :: struct {
    socket:net.TCP_Socket,
    open:bool,
}

// Listens at http (IPv4 host:port) and starts the web view's thread; web is
// the address a browser opens it at, http://<http> when "".
@(private)
web_start :: proc(sv:^Server,http,web:string) -> (why:string,ok:bool) {
    w:=&sv.web
    host,port,split:=net.split_port(http)
    address,parsed:=net.parse_ip4_address(host)
    if !split || !parsed {return "--http takes an IPv4 host:port, as 127.0.0.1:7351",false}
    if web!="" && !web_address_valid(web) {return "--web takes the address a browser opens the web view at, as https://kai.example.com",false}
    listener,le:=net.listen_tcp({address,port})
    if le!=nil {return fmt.tprintf("%s is taken: choose another --http",http),false}
    w.listener,w.address,w.port=listener,address,port
    if bound,be:=net.bound_endpoint(listener);be==nil {w.port=bound.port}
    text:=web!=""?strings.trim_right(web,"/"):fmt.tprintf("http://%s:%d",host,w.port)
    w.address_text=strings.clone(text,sv.allocator)
    w.accept=thread.create_and_start_with_poly_data(sv,web_accept_run,server_context(sv))
    if w.accept==nil {
        net.close(listener)
        return "the web view's thread does not start: memory ran out",false
    }
    return "",true
}

// Whether text is an address a browser opens: http:// or https://, a host,
// maybe a path, of printable ASCII and nothing HTML or a link would read
// apart.
web_address_valid :: proc(text:string) -> bool {
    rest:string
    switch {
    case strings.has_prefix(text,"https://"): rest=text[len("https://"):]
    case strings.has_prefix(text,"http://"): rest=text[len("http://"):]
    case: return false
    }
    if len(text)>WEB_ADDRESS_MAX || len(rest)==0 || rest[0]=='/' {return false}
    for c in transmute([]u8)text {
        switch c {
        case 0..=' ',0x7f..=0xff,'?','#','"','\'','<','>','\\': return false
        }
    }
    return true
}

// Ends every client of the web view and waits for its threads.
@(private)
web_stop :: proc(sv:^Server) {
    w:=&sv.web
    if w.accept==nil {return}
    // A client's thread frees its slot under the lock before it closes its
    // socket, so no socket shut here is another's.
    sync.mutex_lock(&w.lock)
    sync.atomic_store(&w.stopping,true)
    for c in w.clients {
        if c.open {net.shutdown(c.socket,.Both)}
    }
    sync.mutex_unlock(&w.lock)
    wake:=w.address==net.IP4_Any?net.IP4_Loopback:w.address
    if s,e:=net.dial_tcp_from_address_and_port(wake,w.port);e==nil {net.close(s)}
    thread.join(w.accept)
    thread.destroy(w.accept)
    w.accept=nil
    sync.mutex_lock(&w.lock)
    for {
        open:=false
        for c in w.clients {open||=c.open}
        if !open {break}
        sync.cond_wait(&w.ended,&w.lock)
    }
    sync.mutex_unlock(&w.lock)
    net.close(w.listener)
}

@(private)
web_accept_run :: proc(sv:^Server) {
    defer kai.thread_end()
    w:=&sv.web
    for {
        socket,_,e:=net.accept_tcp(w.listener)
        slot:=-1
        sync.mutex_lock(&w.lock)
        stopping:=sync.atomic_load(&w.stopping)
        if !stopping && e==nil {
            for c,k in w.clients {
                if c.open {continue}
                w.clients[k]={socket,true}
                slot=k
                break
            }
        }
        sync.mutex_unlock(&w.lock)
        if stopping {
            if e==nil {net.close(socket)}
            return
        }
        if e!=nil {continue}
        if slot<0 {
            net.close(socket)
            continue
        }
        Job :: struct {sv:^Server,slot:int,socket:net.TCP_Socket}
        job,je:=new(Job)
        started:^thread.Thread
        if je==nil {
            job^={sv,slot,socket}
            started=thread.create_and_start_with_poly_data(job,proc(job:^Job) {
                defer kai.thread_end()
                web_connection(job.sv,job.socket)
                client_end(job.sv,job.slot)
                free(job)
            },server_context(sv),self_cleanup=true)
        }
        if started==nil {
            client_end(sv,slot)
            free(job)
        }
    }
}

// Frees a client's slot and closes its socket, in that order (see web_stop).
@(private)
client_end :: proc(sv:^Server,slot:int) {
    w:=&sv.web
    sync.mutex_lock(&w.lock)
    socket:=w.clients[slot].socket
    w.clients[slot]={}
    sync.cond_broadcast(&w.ended)
    sync.mutex_unlock(&w.lock)
    net.close(socket)
}

// Serves the requests of one connection until it closes or one is refused.
@(private)
web_connection :: proc(sv:^Server,socket:net.TCP_Socket) {
    net.set_option(socket,.Send_Timeout,SEND_SECONDS*time.Second)
    when ODIN_OS==.Darwin {base.socket_option(socket,.No_SIGPIPE_From_EPIPE,1)}
    // The head's bound holds its blank line, so a whole request fits.
    input:[HEAD_MAX+BODY_MAX]u8
    have:=0
    for served:=0;served<REQUESTS_PER_CONNECTION;served+=1 {
        free_all(context.temp_allocator)
        p:Parse
        started:=time.tick_now()
        continued:=false
        for {
            p=request_parse(input[:have])
            if p.state==.Ready || p.state==.Refused {break}
            if have==len(input) {
                parse_overflow(&p)
                break
            }
            if p.state==.Body && p.request.expect_continue && !continued {
                continued=true
                if !send_all(socket,transmute([]u8)string("HTTP/1.1 100 Continue\r\n\r\n")) {return}
            }
            if sync.atomic_load(&sv.web.stopping) {return}
            // One deadline for the whole request, not one per receive, so a
            // client sending a byte now and then does not hold the thread.
            left:=REQUEST_SECONDS*time.Second-time.tick_since(started)
            if left<time.Millisecond {return} // a zero timeout would wait forever
            net.set_option(socket,.Receive_Timeout,min(left,WAKE_SLICE))
            n,e:=net.recv_tcp(socket,input[have:])
            if e==net.TCP_Recv_Error.Timeout || e==net.TCP_Recv_Error.Would_Block {continue}
            if e!=nil || n<=0 {return}
            have+=n
        }
        out:=Out{body=make([dynamic]u8,context.temp_allocator),headers=make([dynamic]u8,context.temp_allocator)}
        if p.state!=.Ready {
            out.status=p.status
            respond(socket,&out,false)
            return
        }
        r:=&p.request
        page(sv,r,&out)
        keep:=r.keep_alive && out.status<400
        if !respond(socket,&out,keep,r.method==.HEAD) || !keep {return}
        copy(input[:],input[r.size:have])
        have-=r.size
    }
}

// What a page answers.
Out :: struct {
    status:int,
    type:string,          // Content-Type
    body:[dynamic]u8,     // in the temp allocator
    headers:[dynamic]u8,  // extra header lines, each ending in CRLF
}

@(private)
respond :: proc(socket:net.TCP_Socket,out:^Out,keep:bool,head_only:=false) -> bool {
    b:=strings.builder_make(context.temp_allocator)
    if out.status==0 {out.status=200}
    fmt.sbprintf(&b,"HTTP/1.1 %d %s\r\n",out.status,reason(out.status))
    strings.write_string(&b,SECURITY_HEADERS)
    if out.type=="" && len(out.body)==0 && out.status>=400 {
        out.type="text/plain; charset=utf-8"
        append(&out.body,..transmute([]u8)reason(out.status))
    }
    if out.type!="" {fmt.sbprintf(&b,"Content-Type: %s\r\n",out.type)}
    fmt.sbprintf(&b,"Content-Length: %d\r\nCache-Control: no-store\r\n",len(out.body))
    strings.write_string(&b,string(out.headers[:]))
    strings.write_string(&b,keep?"\r\n":"Connection: close\r\n\r\n")
    if !head_only {strings.write_bytes(&b,out.body[:])}
    return send_all(socket,b.buf[:])
}

@(private)
send_all :: proc(socket:net.TCP_Socket,bytes:[]u8) -> bool {
    for at:=0;at<len(bytes); {
        n,e:=net.send_tcp(socket,bytes[at:])
        if e!=nil || n<=0 {return false}
        at+=n
    }
    return true
}

Method :: enum u8 {None,GET,HEAD,POST}

Header :: struct {name,value:string}

// A request whose strings point into the input of its connection.
Request :: struct {
    method:Method,
    target:string,
    path:string,
    query:string,
    headers:[HEADERS_MAX]Header,
    header_count:int,
    body:[]u8,
    keep_alive:bool,
    expect_continue:bool,
    size:int, // bytes of the input the request takes, head and body
}

// How far the request at the start of a connection's input is.
Parse_State :: enum u8 {
    Head,    // its head is not whole yet
    Body,    // its head is whole and its body is not: request holds the head
    Ready,   // request is whole
    Refused, // status says why
}

Parse :: struct {
    state:Parse_State,
    status:int, // Refused: the status that refuses it
    request:Request,
}

// The status a parse answers: 200 Ready, the refusing one, 0 while not whole.
parse_status :: proc(p:^Parse) -> int {
    #partial switch p.state {
    case .Ready: return 200
    case .Refused: return p.status
    }
    return 0
}

// Refuses a request the connection's input filled before it was whole: by
// its head when that was not whole, else by its body.
parse_overflow :: proc(p:^Parse) {
    #partial switch p.state {
    case .Head: p.status=431
    case .Body: p.status=413
    case: return
    }
    p.state=.Refused
}

request_header :: proc(r:^Request,name:string) -> (value:string,found:bool) {
    for h in r.headers[:r.header_count] {
        if strings.equal_fold(h.name,name) {return h.value,true}
    }
    return "",false
}

@(private)
token_char :: proc "contextless" (c:u8) -> bool {
    switch c {
    case 'a'..='z','A'..='Z','0'..='9': return true
    case '!','#','$','%','&','\'','*','+','-','.','^','_','`','|','~': return true
    }
    return false
}

// Parses the request at the start of input.
request_parse :: proc(input:[]u8) -> (p:Parse) {
    end:=-1
    limit:=min(len(input),HEAD_MAX)
    for i:=0;i+3<limit;i+=1 {
        if input[i]=='\r' && input[i+1]=='\n' && input[i+2]=='\r' && input[i+3]=='\n' {
            end=i
            break
        }
    }
    if end<0 {
        // A head never holds a bare line break or a control byte: refuse it as soon as it shows.
        for c,i in input[:limit] {
            if c=='\n' && (i==0 || input[i-1]!='\r') {return {state=.Refused,status=400}}
            if c=='\r' && i+1<limit && input[i+1]!='\n' {return {state=.Refused,status=400}}
            if c<0x20 && c!='\r' && c!='\n' && c!='\t' || c==0x7f {return {state=.Refused,status=400}}
        }
        if len(input)>=HEAD_MAX {return {state=.Refused,status=431}}
        return
    }
    head:=string(input[:end])
    for c,i in transmute([]u8)head {
        if c=='\n' && (i==0 || head[i-1]!='\r') {return {state=.Refused,status=400}}
        if c=='\r' && (i+1>=len(head) || head[i+1]!='\n') {return {state=.Refused,status=400}}
        if c<0x20 && c!='\r' && c!='\n' && c!='\t' || c==0x7f {return {state=.Refused,status=400}}
    }
    r:=&p.request
    line_end:=strings.index(head,"\r\n")
    line:=line_end<0?head:head[:line_end]
    rest:=line_end<0?"":head[line_end+2:]
    sp1:=strings.index_byte(line,' ')
    if sp1<=0 {return {state=.Refused,status=400}}
    sp2:=strings.index_byte(line[sp1+1:],' ')
    if sp2<=0 {return {state=.Refused,status=400}}
    method,target,version:=line[:sp1],line[sp1+1:][:sp2],line[sp1+1+sp2+1:]
    switch method {
    case "GET": r.method=.GET
    case "HEAD": r.method=.HEAD
    case "POST": r.method=.POST
    case:
        for c in transmute([]u8)method {
            if !token_char(c) {return {state=.Refused,status=400}}
        }
        return {state=.Refused,status=501}
    }
    keep_alive:bool
    switch version {
    case "HTTP/1.1": keep_alive=true
    case "HTTP/1.0": keep_alive=false
    case:
        if strings.has_prefix(version,"HTTP/") {return {state=.Refused,status=505}}
        return {state=.Refused,status=400}
    }
    if len(target)>TARGET_MAX {return {state=.Refused,status=414}}
    if len(target)==0 || target[0]!='/' {return {state=.Refused,status=400}}
    for c in transmute([]u8)target {
        if c<=0x20 || c>=0x7f || c=='#' {return {state=.Refused,status=400}}
    }
    r.target=target
    r.path=target
    if q:=strings.index_byte(target,'?');q>=0 {r.path,r.query=target[:q],target[q+1:]}
    hosts,lengths:=0,0
    content_length:=-1
    for len(rest)>0 {
        e:=strings.index(rest,"\r\n")
        field:=e<0?rest:rest[:e]
        rest=e<0?"":rest[e+2:]
        if len(field)==0 {return {state=.Refused,status=400}}
        if field[0]==' ' || field[0]=='\t' {return {state=.Refused,status=400}} // obs-fold
        colon:=strings.index_byte(field,':')
        if colon<=0 {return {state=.Refused,status=400}}
        name:=field[:colon]
        for c in transmute([]u8)name {
            if !token_char(c) {return {state=.Refused,status=400}}
        }
        value:=strings.trim(field[colon+1:]," \t")
        if r.header_count>=HEADERS_MAX {return {state=.Refused,status=431}}
        r.headers[r.header_count]={name,value}
        r.header_count+=1
        switch {
        case strings.equal_fold(name,"host"): hosts+=1
        case strings.equal_fold(name,"transfer-encoding"): return {state=.Refused,status=501}
        case strings.equal_fold(name,"content-length"):
            lengths+=1
            if lengths>1 || len(value)==0 || len(value)>10 {return {state=.Refused,status=400}}
            for c in transmute([]u8)value {
                if c<'0' || c>'9' {return {state=.Refused,status=400}}
            }
            n,_:=strconv.parse_int(value,10)
            if n>BODY_MAX {return {state=.Refused,status=413}}
            content_length=n
        case strings.equal_fold(name,"connection"):
            for part in strings.split_iterator(&value,",") {
                option:=strings.trim(part," \t")
                if strings.equal_fold(option,"close") {keep_alive=false}
            }
        case strings.equal_fold(name,"expect"):
            if !strings.equal_fold(value,"100-continue") {return {state=.Refused,status=417}}
            r.expect_continue=true
        }
    }
    if version=="HTTP/1.1" && hosts!=1 {return {state=.Refused,status=400}}
    if hosts>1 {return {state=.Refused,status=400}}
    if r.method!=.POST && content_length>0 {return {state=.Refused,status=400}}
    if r.method==.POST && content_length<0 {return {state=.Refused,status=411}}
    r.keep_alive=keep_alive
    body_at:=end+4
    length:=max(content_length,0)
    if len(input)-body_at<length {
        p.state=.Body
        return
    }
    r.body=input[body_at:][:length]
    r.size=body_at+length
    p.state=.Ready
    return
}

REASONS :: [?]struct{status:int,text:string}{
    {100,"Continue"},{200,"OK"},{201,"Created"},{204,"No Content"},{303,"See Other"},{304,"Not Modified"},
    {400,"Bad Request"},{401,"Unauthorized"},{403,"Forbidden"},{404,"Not Found"},{405,"Method Not Allowed"},
    {408,"Request Timeout"},{409,"Conflict"},{411,"Length Required"},{413,"Content Too Large"},{414,"URI Too Long"},
    {415,"Unsupported Media Type"},{417,"Expectation Failed"},{422,"Unprocessable Content"},{429,"Too Many Requests"},
    {431,"Request Header Fields Too Large"},{500,"Internal Server Error"},{501,"Not Implemented"},
    {503,"Service Unavailable"},{505,"HTTP Version Not Supported"},
}

reason :: proc(status:int) -> string {
    for r in REASONS {
        if r.status==status {return r.text}
    }
    return "Status"
}

// The headers every answer carries: no script, no third party, no framing, no
// sniffing, no referrer.
SECURITY_HEADERS :: "Content-Security-Policy: default-src 'none'; style-src 'self'; img-src 'self'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'\r\n" +
    "X-Content-Type-Options: nosniff\r\n" +
    "X-Frame-Options: DENY\r\n" +
    "Referrer-Policy: no-referrer\r\n" +
    "Cross-Origin-Opener-Policy: same-origin\r\n" +
    "Cross-Origin-Resource-Policy: same-origin\r\n" +
    "Permissions-Policy: camera=(), microphone=(), geolocation=(), payment=(), usb=()\r\n"
