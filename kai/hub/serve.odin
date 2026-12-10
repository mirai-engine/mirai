package hub

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:time"
import "mirai:kai"
import "mirai:std/base"

SERVE_USAGE :: "kai serve [--root <folder>] [--key <file>] [--host <address>] [--port N] [--public host:port] [--http host:port [--web <address>]] [--open [--open-quota <bytes>]] [--max-orgs N] [--quota <bytes>] [--cache-quota <bytes>] [--cache-ttl <days>] [--reclaim] [--replica-of host:port#key --operator <hex>] | kai serve --verify [--root <folder>]"

// Runs the server until the process is asked to stop (kai.Stop), then stops
// it clean (server_stop) and ends with 0: what `mirai kai serve` and the
// headless mirai-kai run. Its key and its operator's secret are in the file
// --key names, <root>/key with none. It prints the name clients reach it by
// (host:port#key, with --public for the address they dial), the web view's
// address with --http (--web for the address a browser opens it at, which
// its links name) and the operator's secret, which `mirai kai org new
// --operator` takes while the server is not --open. With --verify it starts
// no server: it checks what one left under the root (server_verify), a line
// for each problem, and ends with 1 when there is any; it reads the root and
// nothing a running server is told, so it takes --root alone. With
// --reclaim its sweeps take the bytes of what nothing names off the disk at
// once, but what an earlier process wrote within store.GRACE, and it sweeps
// as it starts: what whoever runs it asks once something big is reached by
// no ref. Without it a sweep rewrites only the packs under half live. With
// --replica-of it follows that server, whose operator's secret --operator
// gives (replica.odin): it serves reads and refuses writes, and started again
// without it takes them.
serve_command :: proc(program:string,args:[]string,store_root:="") -> int {
    options:Server_Options
    public,operator:string
    verify,served:=false,false // served: an argument only a running server reads was given
    usage :: proc(program:string) -> int {
        fmt.eprintfln("Usage: %s %s",program,SERVE_USAGE)
        return 2
    }
    for k:=0;k<len(args);k+=1 {
        if args[k]=="--open" {
            options.open,served=true,true
            continue
        }
        if args[k]=="--verify" {
            verify=true
            continue
        }
        if args[k]=="--reclaim" {
            options.sweep_reclaim,served=true,true
            continue
        }
        if k+1>=len(args) {return usage(program)}
        value:=args[k+1]
        k+=1
        ok:=true
        served||=args[k-1]!="--root"
        switch args[k-1] {
        case "--root": options.root=value
        case "--key": options.key=value
        case "--host": options.host=value
        case "--public": public=value
        case "--http": options.http=value
        case "--web": options.web=value
        case "--replica-of":
            options.replica_of=value
            _,_,ok=kai.server_parse(value)
        case "--operator":
            operator=value
            ok=len(value)==2*len(options.replica_operator) && kai.hex_parse(value,options.replica_operator[:])
        case "--port":
            options.port,ok=strconv.parse_int(value)
            ok&&=options.port>0 && options.port<65536
        case "--max-orgs":
            options.max_orgs,ok=strconv.parse_int(value)
            ok&&=options.max_orgs>0
        case "--quota":
            options.quota,ok=strconv.parse_i64(value)
            ok&&=options.quota>0
        case "--open-quota":
            options.open_quota,ok=strconv.parse_i64(value)
            ok&&=options.open_quota>0
        case "--cache-quota":
            options.cache_quota,ok=strconv.parse_i64(value)
            ok&&=options.cache_quota>0
        case "--cache-ttl":
            days:int
            days,ok=strconv.parse_int(value)
            ok&&=days>0 && days<=36500
            options.cache_ttl=time.Duration(days)*24*time.Hour
        case: ok=false
        }
        if !ok {return usage(program)}
    }
    if options.web!="" && options.http=="" || options.open_quota>0 && !options.open || (options.replica_of=="")!=(operator=="") || options.replica_of!="" && options.sweep_reclaim {return usage(program)}
    if options.root=="" {options.root=store_root!=""?store_root:"kai-server"}
    if verify {
        if served {return usage(program)}
        problems:=server_verify(options.root,os.to_writer(os.stdout))
        fmt.printfln("%s kai serve --verify: %d problem%s under %s",program,problems,problems==1?"":"s",options.root)
        return problems>0?1:0
    }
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
    if options.replica_of!="" {
        fmt.printfln("following %s: it takes every change, this one serves reads",options.replica_of)
    } else if options.open {
        fmt.printfln("anyone who reaches it may make an org (--open): one a device, %d a day from one address, each holding %s",OPEN_PER_ADDRESS_DAY,base.bytes_text(options.open_quota>0?options.open_quota:OPEN_QUOTA))
        fmt.printfln("operator: %s (an org made with it is bounded by --quota alone)",kai.hex_text(sv.operator[:],secret[:]))
    } else {
        fmt.printfln("operator: %s",kai.hex_text(sv.operator[:],secret[:]))
        fmt.println("an org is made with: mirai kai org new <name> --server <server> --operator <operator>")
    }
    for !kai.stop_asked(&stop,time.Hour) {}
    fmt.println("stopping: nobody more is admitted, and what is in flight ends first")
    return 0
}
