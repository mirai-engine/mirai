// Mirai's own services inside a Kai server: friends of its users, the releases
// games are published and installed as, and the matches of those games over
// UDP and HTTP. It is the extension (hub.Extension) that `mirai kai serve`
// gives the server; the requests are those of package online.
package service

import "core:fmt"
import "core:net"
import "core:strconv"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/hub"
import wire "mirai:net"
import "mirai:online"
import "mirai:store"

Options :: struct {
    http_addr,web_root:string,
    public_play:string,
    play_port:int, // UDP; 0: disabled, -1: one the system chooses
    trusted_proxy:kai.Ip,
    release_account_quota:i64, // bytes one account publishes; 0: RELEASE_ACCOUNT_QUOTA
    release_quota:i64, // sealed and staging bytes together; 0: RELEASE_QUOTA
}

RELEASE_ACCOUNT_QUOTA :: 500<<20
RELEASE_QUOTA :: 32<<30

// The services of one server, which own nothing before open and after close.
Service :: struct {
    using server:^hub.Server,
    config:Options, // borrowed
    accounts:Accounts,
    matches:Match_Service,
    play_http:Play_Http,
    play:Play_Network,
    commit_lock:sync.Mutex, // what accounts publish against their quota; taken before release_lock
    release_lock:sync.Mutex, // staging files and release_used
    sealing:map[Object_Key]bool,
    staged:map[kai.Principal_Id]Stage_Usage,
    release_used:i64, // -1 until measured
    reclaimed:time.Tick, // when a full server last freed what nothing names
}

USAGE :: "[--play-port N] [--http-addr <host:port>] [--web-root <dir>] "+
         "[--public-play <host:port>] [--trusted-proxy <ip>] "+
         "[--release-account-quota <bytes>] [--release-quota <bytes>]"

// What to give a server so that it runs v, which stays where it is until the
// server stopped.
extension :: proc(v:^Service) -> hub.Extension {
    return {
        data=v,usage=USAGE,flag=service_flag,open=service_open,start=service_begin,said=service_said,
        stop=service_end,close=service_close,request=service_request,leave=service_leave,
        sweep=service_sweep,verify=service_verify,
        checkpoint=service_checkpoint,
    }
}

@(private)
service_flag :: proc(data:rawptr,name,value:string) -> (taken:int,ok:bool) {
    c:=&(^Service)(data).config
    ok=value!=""
    switch name {
    case "--public-play": c.public_play=value;ok=wire.play_service_valid(value)
    case "--trusted-proxy":
        c.trusted_proxy=kai.ip_of(net.parse_address(value))
        ok=c.trusted_proxy!={}
    case "--http-addr": c.http_addr=value
    case "--web-root": c.web_root=value
    case "--play-port":
        c.play_port,ok=strconv.parse_int(value)
        ok&&=c.play_port>=-1 && c.play_port<65536
    case "--release-account-quota":
        c.release_account_quota,ok=strconv.parse_i64(value)
        ok&&=c.release_account_quota>0
    case "--release-quota":
        c.release_quota,ok=strconv.parse_i64(value)
        ok&&=c.release_quota>0
    case: return 0,true
    }
    return 2,ok
}

@(private)
service_open :: proc(data:rawptr,sv:^hub.Server) -> (why:string) {
    v:=(^Service)(data)
    c:=&v.config
    if c.play_port < -1 || c.play_port>65535 || c.public_play!="" && !wire.play_service_valid(c.public_play) {
        return "invalid --play-port or --public-play address"
    }
    if c.release_account_quota<0 || c.release_quota<0 {return "invalid release byte limit"}
    if c.release_account_quota==0 {c.release_account_quota=RELEASE_ACCOUNT_QUOTA}
    if c.release_quota==0 {c.release_quota=RELEASE_QUOTA}
    v.server,v.release_used=sv,-1
    if why=accounts_open(&v.accounts,sv.root);why!="" {return}
    sv.options.accounts=true // the launcher of each user watches its account
    v.sealing=make(map[Object_Key]bool,sv.allocator)
    v.staged=make(map[kai.Principal_Id]Stage_Usage,sv.allocator)
    live,e:=make([]Match_Live,1024,sv.allocator)
    if e!=nil {return "memory ran out"}
    v.matches.live=live
    return ""
}

@(private)
service_begin :: proc(data:rawptr,sv:^hub.Server,address:net.Address) -> (why:string) {
    v:=(^Service)(data)
    if v.config.play_port!=0 && !play_start(v,address,max(0,v.config.play_port)) {return "cannot bind --play-port"}
    if v.config.http_addr!="" && !http_start(v) {return "cannot bind --http-addr or open --web-root"}
    return ""
}

@(private)
service_said :: proc(data:rawptr,sv:^hub.Server) {
    v:=(^Service)(data)
    if v.play.port!=0 {fmt.printfln("Play on UDP %d",v.play.port)}
    if v.play_http.accept!=nil {fmt.printfln("Play HTTP on TCP %d",v.play_http.port)}
}

@(private)
service_end :: proc(data:rawptr,sv:^hub.Server) {
    v:=(^Service)(data)
    http_stop(v)
    play_stop(v)
}

@(private)
service_close :: proc(data:rawptr,sv:^hub.Server) {
    v:=(^Service)(data)
    accounts_close(&v.accounts)
    delete(v.sealing)
    delete(v.staged)
    delete(v.matches.live,sv.allocator)
    v^={config=v.config}
}

// What a connection uploads and reads of releases, made as it first asks for one.
@(private)
Release_Caller :: struct {
    using caller:^hub.Caller,
    service:^Service,
    release:Release_Upload,
    release_access:Release_Access,
    over:bool, // the last Full is of the account's quota, not the server's
}

@(private)
service_request :: proc(data:rawptr,se:^hub.Caller,kind:kai.Msg,id:u32,r:^kai.Reader) -> bool {
    v:=(^Service)(data)
    if u8(kind)>u8(max(online.Msg)) {return false}
    what:=online.Msg(kind)
    if what>.Release_Remove {return request_account(v,se,what,id,r)}
    if se.extension==nil {
        x,e:=new(Release_Caller,v.allocator)
        if e!=nil {return hub.settle(se,id,.Out_Of_Memory)}
        x.caller,x.service=se,v
        se.extension=x
    }
    return request_release((^Release_Caller)(se.extension),what,id,r)
}

@(private)
service_leave :: proc(data:rawptr,se:^hub.Caller) {
    watch_leave((^Service)(data),se)
    free(se.extension,(^Service)(data).allocator)
    se.extension=nil
}

@(private)
service_checkpoint :: proc(data:rawptr,sv:^hub.Server,dest:string) -> authority.Error {
    a:=&(^Service)(data).accounts
    sync.mutex_lock(&a.lock)
    defer sync.mutex_unlock(&a.lock)
    return sql_run(a.db,"VACUUM INTO ?",dest)
}
