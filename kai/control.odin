package kai

import "base:runtime"
import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"

// The machine's running agent, as the other processes of the machine find it:
// an agent started with Agent_Options.control writes AGENT_FILE in the root of
// its store, naming its process, its TCP port and a port on loopback where it
// answers one line of text, and removes the file as it stops. The line is the
// file's token, a verb and its argument; nothing of the wire (kai/5) changes,
// and a process that cannot read the store cannot name the token. A file whose
// agent ended (a crash) is stale: its port refuses or answers no token, and
// agent_local says so.
//
// Verbs: `ping`, `peers` (agent_peer_status, one line each), `org <org hex>`
// (how many machines of the org are connected) and `changed <org hex>`
// (agent_changed first).

AGENT_FILE :: "agent.json"
CONTROL_LINE_MAX :: 256          // bytes of the line a caller sends
CONTROL_REPLY_MAX :: 1<<20       // bytes of a reply a caller reads
CONTROL_TIMEOUT :: 2*time.Second // a caller or the agent waits this long for the other end

// The running agent of a store, as its AGENT_FILE says.
Agent_Local :: struct {
    pid:int,
    port:int,    // TCP of its peers; 0 when it listens at none
    control:int, // on loopback
    token:[16]u8,
}

// What the agent says of a member it is connected to or dials.
Peer_State :: enum u8 {Live,Dialing}

Peer_Status :: struct {
    key:Key,
    state:Peer_State,
    name,device:string, // as it says; "" while dialing
    address:string,     // host:port; "" while dialing
    dialed:bool,        // this end dialed it
    orgs:string,        // the names of the orgs of this machine it is a member of, comma separated
}

// The connected peers and the members dialed now, into out, their texts in
// allocator: what `mirai kai peers` shows.
agent_peer_status :: proc(a:^Agent,out:^[dynamic]Peer_Status,allocator:=context.allocator) {
    infos:=make([dynamic]Peer_Info,context.temp_allocator)
    agent_peers(a,&infos,context.temp_allocator)
    orgs :: proc(a:^Agent,key:Key) -> string {
        names:=make([dynamic]string,context.temp_allocator)
        for id in team_org_ids(&a.team) {
            if _,member:=agent_role(a,id,key);!member {continue}
            if o,_,e:=team_org(&a.team,id);e==.None {append(&names,o.name)}
        }
        joined,_:=strings.join(names[:],",",context.temp_allocator)
        return joined
    }
    live:=make(map[Key]struct{},context.temp_allocator)
    for x in infos {
        live[x.key]={}
        status_add(out,{key=x.key,state=.Live,name=x.name,device=x.device,address=x.address,dialed=x.dialed,orgs=orgs(a,x.key)},allocator)
    }
    dialing:=make([dynamic]Key,context.temp_allocator)
    sync.mutex_lock(&a.lock)
    for key,d in a.dialing {
        if d.phase==.Running && !(key in live) {append(&dialing,key)}
    }
    sync.mutex_unlock(&a.lock)
    for key in dialing {status_add(out,{key=key,state=.Dialing,dialed=true,orgs=orgs(a,key)},allocator)}
}

// Appends x with its texts copied in allocator, unless memory ran out.
@(private)
status_add :: proc(out:^[dynamic]Peer_Status,x:Peer_Status,allocator:runtime.Allocator) {
    texts:=make([dynamic]string,context.temp_allocator)
    for text in ([4]string{x.name,x.device,x.address,x.orgs}) {text_add(&texts,text,allocator)}
    if len(texts)<4 {
        for text in texts {delete(text,allocator)}
        return
    }
    y:=x
    y.name,y.device,y.address,y.orgs=texts[0],texts[1],texts[2],texts[3]
    append(out,y)
}

// The agent AGENT_FILE in the store at root names, when it answers: stale
// files and those of agents that ended are not.
agent_local :: proc(root:string) -> (local:Agent_Local,ok:bool) {
    local=agent_file_read(root) or_return
    reply:=control_ask(local,"ping",context.temp_allocator) or_return
    return local,reply=="pong"
}

// What the running agent of the store at root says of its peers; false when
// none runs.
agent_local_peers :: proc(root:string,out:^[dynamic]Peer_Status,allocator:=context.allocator) -> bool {
    local:=agent_file_read(root) or_return
    reply:=control_ask(local,"peers",context.temp_allocator) or_return
    if !strings.has_prefix(reply,"peers") {return false}
    for line in strings.split_lines(reply,context.temp_allocator)[1:] {
        fields:=strings.split(line,"\t",context.temp_allocator)
        if len(fields)!=7 {continue}
        x:Peer_Status
        if len(fields[0])!=2*size_of(Key) || !hex_parse(fields[0],x.key[:]) {continue}
        x.state=fields[1]=="live"?.Live:.Dialing
        x.dialed=fields[2]=="dialed"
        x.name,x.device,x.address,x.orgs=fields[3],fields[4],fields[5],fields[6]
        status_add(out,x,allocator)
    }
    return true
}

// Tells the running agent of the store at root that another process wrote
// heads of org (a commit), so it tells its peers now: how many machines of
// the org it is connected to. False when none runs.
agent_local_changed :: proc(root:string,org:Org_Id) -> (machines:int,ok:bool) {
    return control_org(root,"changed",org)
}

// How many machines of org the running agent of the store at root is
// connected to; false when none runs.
agent_local_org_peers :: proc(root:string,org:Org_Id) -> (machines:int,ok:bool) {
    return control_org(root,"org",org)
}

@(private)
control_org :: proc(root,verb:string,org:Org_Id) -> (machines:int,ok:bool) {
    local:=agent_file_read(root) or_return
    id:=org
    digits:[32]u8
    reply:=control_ask(local,fmt.tprintf("%s %s",verb,hex_text(id[:],digits[:])),context.temp_allocator) or_return
    if !strings.has_prefix(reply,"ok ") {return 0,false}
    return strconv.parse_int(reply[3:])
}

@(private)
agent_file_path :: proc(root:string) -> string {
    return strings.concatenate({strings.trim_right(root,"/\\"),"/",AGENT_FILE},context.temp_allocator)
}

@(private)
agent_file_read :: proc(root:string) -> (local:Agent_Local,ok:bool) {
    bytes,e:=os.read_entire_file(agent_file_path(root),context.temp_allocator)
    if e!=nil || len(bytes)>4096 {return}
    File :: struct {pid,port,control:int,token:string}
    f:File
    if json.unmarshal(bytes,&f,allocator=context.temp_allocator)!=nil {return}
    if f.control<=0 || f.control>65535 || len(f.token)!=2*size_of(local.token) || !hex_parse(f.token,local.token[:]) {return}
    local.pid,local.port,local.control=f.pid,f.port,f.control
    return local,true
}

// Sends the line to the agent's control port and reads its reply to the end.
@(private)
control_ask :: proc(local:Agent_Local,line:string,allocator:runtime.Allocator) -> (reply:string,ok:bool) {
    socket,e:=net.dial_tcp_from_address_and_port(net.IP4_Loopback,local.control)
    if e!=nil {return}
    defer net.close(socket)
    net.set_option(socket,.Receive_Timeout,CONTROL_TIMEOUT)
    net.set_option(socket,.Send_Timeout,CONTROL_TIMEOUT)
    token:=local.token
    digits:[32]u8
    if !control_send(socket,fmt.tprintf("%s %s\n",hex_text(token[:],digits[:]),line)) {return}
    out:=make([dynamic]u8,allocator)
    buffer:[4096]u8
    for len(out)<CONTROL_REPLY_MAX {
        n,re:=net.recv_tcp(socket,buffer[:])
        if re!=nil {return}
        if n==0 {break}
        append(&out,..buffer[:n])
    }
    return strings.trim_right(string(out[:]),"\n"),true
}

@(private)
control_send :: proc(socket:net.TCP_Socket,text:string) -> bool {
    bytes:=transmute([]u8)text
    for len(bytes)>0 {
        n,e:=net.send_tcp(socket,bytes)
        if e!=nil || n<=0 {return false}
        bytes=bytes[n:]
    }
    return true
}

// Opens the control port and writes AGENT_FILE (agent_start with control).
@(private)
control_start :: proc(a:^Agent) -> Error {
    if a.team.store==nil || a.team.store.root=="" {return .Invalid_Argument}
    socket,e:=net.listen_tcp({net.IP4_Loopback,0})
    if e!=nil {return .Io}
    bound,be:=net.bound_endpoint(socket)
    if be!=nil {
        net.close(socket)
        return .Io
    }
    socket_cloexec(socket)
    crypto.rand_bytes(a.control_token[:])
    a.control,a.control_port,a.controlling=socket,bound.port,true
    digits:[32]u8
    text:=fmt.tprintf("{{\"pid\": %d, \"port\": %d, \"control\": %d, \"token\": \"%s\"}}\n",os.get_pid(),a.port,a.control_port,hex_text(a.control_token[:],digits[:]))
    if file_replace(agent_file_path(a.team.store.root),transmute([]u8)text,false)!=.None {
        net.close(socket)
        a.controlling=false
        return .Io
    }
    agent_thread(a,control_run)
    return .None
}

// Wakes the control thread to end and removes AGENT_FILE when it is still
// this agent's: a later agent of the store may have written its own.
@(private)
control_stop_wake :: proc(a:^Agent) {
    if !a.controlling {return}
    if s,e:=net.dial_tcp_from_address_and_port(net.IP4_Loopback,a.control_port);e==nil {net.close(s)}
}

@(private)
control_stop_close :: proc(a:^Agent) {
    if !a.controlling {return}
    net.close(a.control)
    a.controlling=false
    if local,ok:=agent_file_read(a.team.store.root);ok && local.token==a.control_token {os.remove(agent_file_path(a.team.store.root))}
}

@(private)
control_run :: proc(a:^Agent) {
    defer thread_end()
    for {
        socket,_,e:=net.accept_tcp(a.control)
        if sync.atomic_load(&a.stopping) {
            if e==nil {net.close(socket)}
            return
        }
        if e!=nil {
            time.sleep(100*time.Millisecond)
            continue
        }
        control_answer(a,socket)
        net.close(socket)
        free_all(context.temp_allocator)
    }
}

// Reads one line and answers it; a line without the token is answered with
// nothing.
@(private)
control_answer :: proc(a:^Agent,socket:net.TCP_Socket) {
    net.set_option(socket,.Receive_Timeout,CONTROL_TIMEOUT)
    net.set_option(socket,.Send_Timeout,CONTROL_TIMEOUT)
    line:[CONTROL_LINE_MAX]u8
    n:=0
    for n<len(line) {
        got,e:=net.recv_tcp(socket,line[n:])
        if e!=nil || got==0 {return}
        n+=got
        if strings.index_byte(string(line[:n]),'\n')>=0 {break}
    }
    text:=string(line[:n])
    cut:=strings.index_byte(text,'\n')
    if cut<0 {return}
    fields:=strings.fields(text[:cut],context.temp_allocator)
    token:[16]u8
    if len(fields)<2 || len(fields[0])!=2*len(token) || !hex_parse(fields[0],token[:]) || token!=a.control_token {return}
    switch fields[1] {
    case "ping": control_send(socket,"pong\n")
    case "peers":
        list:=make([dynamic]Peer_Status,context.temp_allocator)
        agent_peer_status(a,&list,context.temp_allocator)
        out:=strings.builder_make(context.temp_allocator)
        strings.write_string(&out,"peers\n")
        for x in list {
            key:=x.key
            digits:[64]u8
            fmt.sbprintf(&out,"%s\t%s\t%s\t%s\t%s\t%s\t%s\n",hex_text(key[:],digits[:]),x.state==.Live?"live":"dialing",x.dialed?"dialed":"accepted",
                control_field(x.name),control_field(x.device),control_field(x.address),control_field(x.orgs))
        }
        control_send(socket,strings.to_string(out))
    case "changed","org":
        org:Org_Id
        if len(fields)!=3 || len(fields[2])!=2*size_of(Org_Id) || !hex_parse(fields[2],org[:]) {return}
        if fields[1]=="changed" {agent_changed(a)}
        control_send(socket,fmt.tprintf("ok %d\n",agent_org_peers(a,org)))
    }
}

// A text as one field of a line: no tab or line break.
@(private)
control_field :: proc(text:string) -> string {
    out,_:=strings.replace_all(text,"\t"," ",context.temp_allocator)
    out,_=strings.replace_all(out,"\n"," ",context.temp_allocator)
    return out
}
