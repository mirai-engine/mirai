package hub

import "core:fmt"
import "core:log"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import "kai:kai"
import "kai:std/base"

SERVE_USAGE :: "kai serve [--root <folder>] [--key <file>] [--host <address>] [--port N] "+
               "[--public host:port] [--http address:port] [--http-public url] [--open] [--max-teams N] "+
               "[--s3-endpoint URL --s3-bucket NAME [--s3-region REGION] [--s3-prefix PATH]] "+
               "[--quota <bytes>] [--cache-quota <bytes>] [--cache-ttl <days>] "+
               "[--disk-reserve <bytes>] [--relay-rate <bytes/s>] "+
               "[--reclaim] | kai serve --verify [--root <folder>]"

// Runs the server until the process is asked to stop (kai.Stop), then stops
// it clean (server_stop) and ends with 0: what `kai serve` runs, and with the
// extension of its services a program that has more to serve. Its key and its operator's secret are in the file
// --key names, <root>/key with none. It prints the name clients reach it by
// (host:port#key, with --public for the address they dial) and the operator's
// secret, which `kai signup --operator` takes while the server is not
// --open. program: what runs it, for its messages (kai.named). With --verify it starts no server: it checks what one left under
// the root (server_verify), a line for each problem, and ends with 1 when
// there is any. It takes --root and the same storage options as the server.
// With a bucket what repositories and releases hold is kept there, and large
// downloads read it from there (pool.odin).
// With --reclaim its sweeps take the bytes of what
// nothing names off the disk at once, but what an earlier process wrote
// within store.GRACE, and it sweeps as it starts: what whoever runs it asks
// once something big is reached by no ref. Without it a sweep rewrites only
// the packs under half live.
serve_command :: proc(args:[]string,store_root:="",extension:=Extension{},program:="") -> int {
    say :: proc(program:string,out:^os.File,format:string,args:..any) {
        fmt.fprintln(out,kai.named(program,fmt.tprintf(format,..args)))
    }
    options:=Server_Options{extension=extension,cache_quota=CACHE_QUOTA,disk_reserve=DISK_RESERVE,relay_rate=RELAY_TOTAL}
    cfg:=&options.s3
    cfg.endpoint,_=os.lookup_env(kai.ENV+"S3_ENDPOINT",context.temp_allocator)
    cfg.bucket,_=os.lookup_env(kai.ENV+"S3_BUCKET",context.temp_allocator)
    cfg.region,_=os.lookup_env(kai.ENV+"S3_REGION",context.temp_allocator)
    cfg.prefix,_=os.lookup_env(kai.ENV+"S3_PREFIX",context.temp_allocator)
    public:string
    verify,served:=false,false // served: an argument only a running server reads was given
    usage :: proc(program:string,extension:Extension) -> int {
        say(program,os.stderr,"Usage: %s%s%s",SERVE_USAGE,extension.usage!=""?"; and to serve ":"",extension.usage)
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
        if extension.flag!=nil {
            taken,reads:=extension.flag(extension.data,args[k],k+1<len(args)?args[k+1]:"")
            if !reads {return usage(program,extension)}
            if taken>0 {
                k+=taken-1
                served=true
                continue
            }
        }
        if k+1>=len(args) {return usage(program,extension)}
        value:=args[k+1]
        k+=1
        ok:=true
        if strings.has_prefix(args[k-1],"--s3-") && value=="" {return usage(program,extension)}
        served||=args[k-1]!="--root" && !strings.has_prefix(args[k-1],"--s3-")
        switch args[k-1] {
        case "--s3-endpoint": cfg.endpoint=value
        case "--s3-bucket": cfg.bucket=value
        case "--s3-region": cfg.region=value
        case "--s3-prefix": cfg.prefix=value
        case "--root": options.root=value
        case "--key": options.key=value
        case "--http": options.http=value
        case "--http-public": options.http_public=strings.trim_suffix(value,"/")
        case "--host": options.host=value
        case "--public": public=value
        case "--port":
            options.port,ok=strconv.parse_int(value)
            ok&&=options.port>0 && options.port<65536
        case "--max-teams":
            options.max_teams,ok=strconv.parse_int(value)
            ok&&=options.max_teams>0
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
        if !ok {return usage(program,extension)}
    }
    if cfg^!={} {
        cfg.access_key,_=os.lookup_env(kai.ENV+"S3_ACCESS_KEY_ID",context.temp_allocator)
        cfg.secret_key,_=os.lookup_env(kai.ENV+"S3_SECRET_ACCESS_KEY",context.temp_allocator)
        client:S3_Client
        if !s3_init(&client,cfg^) {
            fmt.eprintln("Invalid S3 endpoint, bucket, region, prefix or missing "+
                         kai.ENV+"S3_ACCESS_KEY_ID / "+kai.ENV+"S3_SECRET_ACCESS_KEY")
            return 2
        }
    }
    if options.root=="" {options.root=store_root!=""?store_root:"kai-server"}
    if verify {
        if served {return usage(program,extension)}
        problems:=server_verify(options.root,os.to_writer(os.stdout),cfg^,extension)
        say(program,os.stdout,"kai serve --verify: %d problem%s under %s",problems,problems==1?"":"s",options.root)
        return problems>0?1:0
    }
    options.google_client_id,_=os.lookup_env("KAI_GOOGLE_CLIENT_ID",context.temp_allocator)
    options.google_client_secret,_=os.lookup_env("KAI_GOOGLE_CLIENT_SECRET",context.temp_allocator)
    if (options.google_client_id=="")!=(options.google_client_secret=="") {
        fmt.eprintln("Warning: Google sign-in disabled. Set both KAI_GOOGLE_CLIENT_ID and KAI_GOOGLE_CLIENT_SECRET.")
    }
    if options.http_public=="" && (options.google_client_id!="" || options.google_client_secret!="") {
        fmt.eprintln("Warning: Google sign-in disabled. Google credentials require --http-public.")
    }
    options.sweeps=true
    // Before any thread starts, so each leaves the stop to the one that waits for it.
    stop:kai.Stop
    if !kai.stop_listen(&stop) {
        say(program,os.stderr,"kai serve: the system gives no way to hear a stop: nothing was started")
        return 1
    }
    context.logger=log.create_console_logger(opt={.Level})
    defer log.destroy_console_logger(context.logger)
    sv:=new(Server)
    why,ok:=server_start(sv,options)
    if !ok {
        say(program,os.stderr,"kai serve: %s",why)
        return 1
    }
    defer server_stop(sv)
    if public=="" {public=fmt.tprintf("%s:%d",options.host!=""?options.host:"<this machine's address>",sv.port)}
    secret:[64]u8
    if options.http!="" {fmt.printfln("Kai HTTP on TCP %d",sv.http_port)}
    fmt.printfln("Kai server on UDP %d, its state under %s",sv.port,options.root)
    fmt.printfln("server: %s",server_name(sv,public))
    if extension.said!=nil {extension.said(extension.data,sv)}
    if options.open {
        fmt.printfln("Open registration allows %d accounts per address daily. "+
                     "Each owner stores up to %s.",OPEN_PER_ADDRESS_DAY,base.bytes_text(sv.options.quota))
    }
    fmt.printfln("operator: %s",kai.hex_text(sv.operator[:],secret[:]))
    if !options.open {
        say(program,os.stdout,"kai signup --handle <name> --server <server> --operator <operator>")
    }
    for !kai.stop_asked(&stop,time.Hour) {}
    fmt.println("stopping: nobody more is admitted, and what is in flight ends first")
    return 0
}
