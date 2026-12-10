package hub

import "core:fmt"
import "core:strconv"
import "core:time"
import "mirai:kai"

SERVE_USAGE :: "kai serve [--root <folder>] [--key <file>] [--host <IPv4>] [--port N] [--public host:port] [--http host:port [--web <address>]] [--open] [--max-orgs N] [--quota <bytes>] [--cache-quota <bytes>]"

// Runs the server until the process is asked to stop (kai.Stop), then stops
// it clean (server_stop) and ends with 0: what `mirai kai serve` and the
// headless mirai-kai run. Its key and its operator's secret are in the file
// --key names, <root>/key with none. It prints the name clients reach it by
// (host:port#key, with --public for the address they dial), the web view's
// with --http (--web for the address a browser opens it at, which its links
// name) and the operator's secret, which `mirai kai org new
// --operator` takes while the server is not --open.
serve_command :: proc(program:string,args:[]string,store_root:="") -> int {
    options:Server_Options
    public:string
    usage :: proc(program:string) -> int {
        fmt.eprintfln("Usage: %s %s",program,SERVE_USAGE)
        return 2
    }
    for k:=0;k<len(args);k+=1 {
        if args[k]=="--open" {
            options.open=true
            continue
        }
        if k+1>=len(args) {return usage(program)}
        value:=args[k+1]
        k+=1
        ok:=true
        switch args[k-1] {
        case "--root": options.root=value
        case "--key": options.key=value
        case "--host": options.host=value
        case "--public": public=value
        case "--http": options.http=value
        case "--web": options.web=value
        case "--port":
            options.port,ok=strconv.parse_int(value)
            ok&&=options.port>0 && options.port<65536
        case "--max-orgs":
            options.max_orgs,ok=strconv.parse_int(value)
            ok&&=options.max_orgs>0
        case "--quota":
            options.quota,ok=strconv.parse_i64(value)
            ok&&=options.quota>0
        case "--cache-quota":
            options.cache_quota,ok=strconv.parse_i64(value)
            ok&&=options.cache_quota>0
        case: ok=false
        }
        if !ok {return usage(program)}
    }
    if options.web!="" && options.http=="" {return usage(program)}
    if options.root=="" {options.root=store_root!=""?store_root:"kai-server"}
    options.sweeps=true
    // Before any thread starts, so each leaves the stop to the one that waits for it.
    stop:kai.Stop
    if !kai.stop_listen(&stop) {
        fmt.eprintfln("%s kai serve: the system gives no way to hear a stop: nothing was started",program)
        return 1
    }
    sv:=new(Server)
    why,ok:=server_start(sv,options)
    if !ok {
        fmt.eprintfln("%s kai serve: %s",program,why)
        return 1
    }
    defer server_stop(sv)
    if public=="" {public=fmt.tprintf("%s:%d",options.host!=""?options.host:"<this machine's address>",sv.port)}
    secret:[64]u8
    fmt.printfln("Kai server on TCP %d, its state under %s",sv.port,options.root)
    fmt.printfln("server: %s",server_name(sv,public))
    if options.http!="" {
        fmt.printfln("web view on TCP %d, opened at %s (put a TLS reverse proxy before it)",sv.web.port,sv.web.address_text)
    }
    if options.open {
        fmt.println("anyone who reaches it may make an org (--open)")
    } else {
        fmt.printfln("operator: %s",kai.hex_text(sv.operator[:],secret[:]))
        fmt.println("an org is made with: mirai kai org new <name> --server <server> --operator <operator>")
    }
    for !kai.stop_asked(&stop,time.Hour) {}
    fmt.println("stopping: nobody more is admitted, and what is in flight ends first")
    return 0
}
