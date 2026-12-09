package main

import "core:bufio"
import "core:fmt"
import "core:os"
import "core:strings"
import "mirai:kai"
import "mirai:kai/remote"
import "mirai:store"

KAI_WEB_USAGE :: "kai org web-login <server host:port#key | org name> <name> [--store S]"

// mirai kai org web-login: sets the name and password this device signs in with
// on a server's web view, named by the server or by an org of this machine on
// it. The password comes from KAI_PASSWORD, else a line of stdin.
kai_web_login :: proc(store_root:string,args:[]string) -> int {
    if len(args)!=2 {
        fmt.eprintfln("Usage: mirai %s",KAI_WEB_USAGE)
        return 2
    }
    root:=store_root!=""?store_root:store.default_root(context.temp_allocator)
    s,se:=store.open(root)
    if se!=.None {
        fmt.eprintfln("mirai kai org web-login: the store at %s does not open (%v): give another with --store",root,se)
        return 1
    }
    defer store.close(&s)
    t:remote.Team
    if remote.team_open(&t,&s)!=.None {
        fmt.eprintfln("mirai kai org web-login: %s",t.why)
        return 1
    }
    defer remote.team_close(&t)
    password,found:=os.lookup_env("KAI_PASSWORD",context.temp_allocator)
    if !found {
        fmt.print("Password: ")
        r:bufio.Reader
        bufio.reader_init(&r,os.to_stream(os.stdin),allocator=context.temp_allocator)
        line,_:=bufio.reader_read_string(&r,'\n',context.temp_allocator)
        password=strings.trim_right(line,"\r\n")
    }
    l:remote.Session
    defer remote.session_close(&l)
    if _,_,named:=kai.server_parse(args[0]);named {
        if e:=remote.session_open(&l,args[0],t.identity);e!=.None {
            fmt.eprintfln("mirai kai org web-login: %s",remote.session_why(&l,e))
            return 1
        }
    } else {
        org:kai.Org_Id
        matches:=0
        for id in remote.team_org_ids(&t) {
            if o,_,e:=remote.team_org(&t,id);e==.None && o.name==args[0] {
                org=id
                matches+=1
            }
        }
        if matches!=1 {
            fmt.eprintfln("mirai kai org web-login: %s org of this machine is named %s: name the server as host:port#key",matches==0?"no":"more than one",args[0])
            return 1
        }
        if remote.team_connect(&t,org,&l)!=.None {
            fmt.eprintfln("mirai kai org web-login: %s",t.why)
            return 1
        }
    }
    if e:=remote.web_login(&l,args[1],password);e!=.None {
        fmt.eprintfln("mirai kai org web-login: %s",remote.session_why(&l,e))
        return 1
    }
    fmt.printfln("%s signs in on the server's web view, seeing what this machine's role in each org there lets it see.",args[1])
    return 0
}
