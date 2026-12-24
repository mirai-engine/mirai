package hub

import "core:fmt"
import "core:log"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import "mirai:kai"
import "mirai:std/base"

SERVE_USAGE :: kai.PROGRAM+" serve [--root <folder>] [--key <file>] [--host <address>] [--port N] "+
               "[--public host:port] [--open] [--max-teams N] "+
               "[--r2-endpoint URL --r2-bucket NAME [--r2-region REGION] [--r2-prefix PATH] [--r2-chunks]] "+
               "[--quota <bytes>] [--cache-quota <bytes>] [--cache-ttl <days>] "+
               "[--disk-reserve <bytes>] [--relay-rate <bytes/s>] "+
               "[--reclaim] | "+kai.PROGRAM+" serve --verify [--root <folder>] | "+
               kai.PROGRAM+" serve --migrate [--root <folder>]"

// Runs the server until the process is asked to stop (kai.Stop), then stops
// it clean (server_stop) and ends with 0: what `kai serve` runs, and with the
// extension of its services a program that has more to serve. Its key and its operator's secret are in the file
// --key names, <root>/key with none. It prints the name clients reach it by
// (host:port#key, with --public for the address they dial) and the operator's
// secret, which `kai team new --operator` takes while the server is not
// --open. With --verify it starts no server: it checks what one left under
// the root (server_verify), a line for each problem, and ends with 1 when
// there is any. It takes --root and the same storage options as the server.
// With --migrate it takes the folder of a server of the version before to
// this one's formats, once (server_migrate).
// With --r2-chunks what repositories publish is in the bucket too, and large
// downloads read it from there (pack_mirror.odin).
// With --reclaim its sweeps take the bytes of what
// nothing names off the disk at once, but what an earlier process wrote
// within store.GRACE, and it sweeps as it starts: what whoever runs it asks
// once something big is reached by no ref. Without it a sweep rewrites only
// the packs under half live.
serve_command :: proc(args:[]string,store_root:="",extension:=Extension{}) -> int {
    options:=Server_Options{extension=extension,cache_quota=CACHE_QUOTA,disk_reserve=DISK_RESERVE,relay_rate=RELAY_TOTAL}
    cfg:=&options.s3
    cfg.endpoint,_=os.lookup_env(kai.ENV+"R2_ENDPOINT",context.temp_allocator)
    cfg.bucket,_=os.lookup_env(kai.ENV+"R2_BUCKET",context.temp_allocator)
    cfg.region,_=os.lookup_env(kai.ENV+"R2_REGION",context.temp_allocator)
    cfg.prefix,_=os.lookup_env(kai.ENV+"R2_PREFIX",context.temp_allocator)
    public:string
    verify,migrate,served:=false,false,false // served: an argument only a running server reads was given
    usage :: proc(extension:Extension) -> int {
        fmt.eprintfln("Usage: %s%s%s",SERVE_USAGE,extension.usage!=""?"; and to serve ":"",extension.usage)
        return 2
    }
    for k:=0;k<len(args);k+=1 {
        if args[k]=="--open" {
            options.open,served=true,true
            continue
        }
        if args[k]=="--r2-chunks" {
            options.r2_chunks,served=true,true
            continue
        }
        if args[k]=="--verify" {
            verify=true
            continue
        }
        if args[k]=="--migrate" {
            migrate=true
            continue
        }
        if args[k]=="--reclaim" {
            options.sweep_reclaim,served=true,true
            continue
        }
        if extension.flag!=nil {
            taken,reads:=extension.flag(extension.data,args[k],k+1<len(args)?args[k+1]:"")
            if !reads {return usage(extension)}
            if taken>0 {
                k+=taken-1
                served=true
                continue
            }
        }
        if k+1>=len(args) {return usage(extension)}
        value:=args[k+1]
        k+=1
        ok:=true
        if strings.has_prefix(args[k-1],"--r2-") && value=="" {return usage(extension)}
        served||=args[k-1]!="--root" && !strings.has_prefix(args[k-1],"--r2-")
        switch args[k-1] {
        case "--r2-endpoint": cfg.endpoint=value
        case "--r2-bucket": cfg.bucket=value
        case "--r2-region": cfg.region=value
        case "--r2-prefix": cfg.prefix=value
        case "--root": options.root=value
        case "--key": options.key=value
        case "--host": options.host=value
        case "--public": public=value
        case "--port":
            options.port,ok=strconv.parse_int(value)
            ok&&=options.port>0 && options.port<65536
        case "--max-teams":
            options.max_teams,ok=strconv.parse_int(value)
            ok&&=options.max_teams>0
        case "--max-orgs":
            fmt.eprintln(kai.PROGRAM+" serve: --max-orgs is --max-teams now")
            return 2
        case "--quota":
            options.quota,ok=strconv.parse_i64(value)
            ok&&=options.quota>0
        case "--cache-quota":
            options.cache_quota,ok=strconv.parse_i64(value)
            ok&&=options.cache_quota>=0
        case "--disk-reserve":
            options.disk_reserve,ok=strconv.parse_i64(value)
            ok&&=options.disk_reserve>=0
        case "--relay-rate":
            options.relay_rate,ok=strconv.parse_i64(value)
            ok&&=options.relay_rate>=0
        case "--cache-ttl":
            days:int
            days,ok=strconv.parse_int(value)
            ok&&=days>0 && days<=36500
            options.cache_ttl=time.Duration(days)*24*time.Hour
        case: ok=false
        }
        if !ok {return usage(extension)}
    }
    if cfg^!={} {
        cfg.access_key,_=os.lookup_env(kai.ENV+"R2_ACCESS_KEY_ID",context.temp_allocator)
        cfg.secret_key,_=os.lookup_env(kai.ENV+"R2_SECRET_ACCESS_KEY",context.temp_allocator)
        client:S3_Client
        if !s3_init(&client,cfg^) {
            fmt.eprintln("Invalid R2 endpoint, bucket, region, prefix or missing "+
                         kai.ENV+"R2_ACCESS_KEY_ID / "+kai.ENV+"R2_SECRET_ACCESS_KEY")
            return 2
        }
    }
    if options.root=="" {options.root=store_root!=""?store_root:"kai-server"}
    if migrate {
        if served || verify {return usage(extension)}
        if why:=server_migrate(options.root,extension);why!="" {
            fmt.eprintfln("%s serve --migrate: %s",kai.PROGRAM,why)
            return 1
        }
        fmt.printfln("%s has the formats of this version",options.root)
        return 0
    }
    if verify {
        if served {return usage(extension)}
        problems:=server_verify(options.root,os.to_writer(os.stdout),cfg^,extension)
        fmt.printfln("%s serve --verify: %d problem%s under %s",kai.PROGRAM,problems,problems==1?"":"s",options.root)
        return problems>0?1:0
    }
    options.sweeps=true
    // Before any thread starts, so each leaves the stop to the one that waits for it.
    stop:kai.Stop
    if !kai.stop_listen(&stop) {
        fmt.eprintln(kai.PROGRAM+" serve: the system gives no way to hear a stop: nothing was started")
        return 1
    }
    context.logger=log.create_console_logger(opt={.Level})
    defer log.destroy_console_logger(context.logger)
    sv:=new(Server)
    why,ok:=server_start(sv,options)
    if !ok {
        fmt.eprintfln("%s serve: %s",kai.PROGRAM,why)
        return 1
    }
    defer server_stop(sv)
    if public=="" {public=fmt.tprintf("%s:%d",options.host!=""?options.host:"<this machine's address>",sv.port)}
    secret:[64]u8
    fmt.printfln("Kai server on TCP and UDP %d, its state under %s",sv.port,options.root)
    fmt.printfln("server: %s",server_name(sv,public))
    if extension.said!=nil {extension.said(extension.data,sv)}
    if options.open {
        fmt.printfln("Open registration allows one team per device and %d per address daily. "+
                     "Each team stores up to %s.",OPEN_PER_ADDRESS_DAY,base.bytes_text(sv.options.quota))
    }
    fmt.printfln("operator: %s",kai.hex_text(sv.operator[:],secret[:]))
    if !options.open {
        fmt.println(kai.PROGRAM+" team new <name> --server <server> --operator <operator>")
    }
    for !kai.stop_asked(&stop,time.Hour) {}
    fmt.println("stopping: nobody more is admitted, and what is in flight ends first")
    return 0
}
