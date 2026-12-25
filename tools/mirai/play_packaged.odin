package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import "mirai:project"
import "mirai:std/subprocess"
import "mirai:transport"

PACKAGED_CLIENTS :: 8 // most clients of a run, each a process of its own

Packaged_Play :: struct {
    folder:string,
    clients,ticks,latency,jitter:int,
    loss:f64,
}

packaged_options :: proc(args:[]string) -> (o:Packaged_Play,problem:string) {
    o={clients=1,ticks=60}
    packaged,loss_given:=false,false
    options:=[?]struct {name:string,field:^int,low,high:int}{
        {"--clients",&o.clients,1,PACKAGED_CLIENTS},{"--ticks",&o.ticks,1,100000},
        {"--latency",&o.latency,0,10000},{"--jitter",&o.jitter,0,10000},
    }
    args_loop: for i:=0;i<len(args);i+=1 {
        if args[i]=="--packaged" && !packaged {packaged=true;continue}
        if positional(args[i]) && o.folder=="" {o.folder=args[i];continue}
        if value,matched,ok:=option_value(args,&i,"--loss");matched {
            loss,valid:=strconv.parse_f64(value)
            if !ok || loss_given || !valid || !(loss>=0 && loss<=100) {
                return {},"give --loss once as 0 to 100 percent"
            }
            o.loss,loss_given=loss,true
            continue
        }
        for &option in options {
            value,matched,ok:=option_value(args,&i,option.name)
            if !matched {continue}
            n,valid:=strconv.parse_int(value,10)
            if !ok || option.field==nil || !valid || n<option.low || n>option.high {
                return {},fmt.tprintf("give %s once as an integer from %d to %d",
                    option.name,option.low,option.high)
            }
            option.field^=n
            option.field=nil
            continue args_loop
        }
        return {},fmt.tprintf("unexpected argument %q for --packaged",args[i])
    }
    if o.folder=="" {o.folder="."}
    return
}

Packaged_Peer :: struct {
    process:subprocess.Process,
    path:string,
    offset:i64,
    open:bool, // it reported its session
    ready:bool,
    tick,from:int,
}

// A client reports joined, while only the server counts connections.
packaged_status :: proc(p:^Packaged_Peer,line:string,clients:int,server:bool) -> bool {
    if strings.has_prefix(line,"problem ") {return false}
    if !strings.has_prefix(line,"status ") {return true}
    tick,connections,joined:=-1,-1,-1
    role,net,problems,refused:="","","",""
    rest:=line
    for field in strings.fields_iterator(&rest) {
        at:=strings.index_byte(field,'=')
        if at<0 {continue}
        name,value:=field[:at],field[at+1:]
        switch name {
        case "tick": tick=strconv.parse_int(value,10) or_return
        case "connections": connections=strconv.parse_int(value,10) or_return
        case "joined": joined=strconv.parse_int(value,10) or_return
        case "role": role=value
        case "net": net=value
        case "problems": problems=value
        case "refused": refused=value
        case "reason": if strings.contains(value,"Protocol") {return false}
        case "left": if value!="0" {return false}
        }
    }
    if role!=(server?"Server":"Client") || problems!="0" || refused!="0" ||
       tick<p.tick || joined<0 || connections<0 {return false}
    p.tick,p.open=tick,true
    if net=="Connecting" {return !server && !p.ready}
    if net!="Connected" || (server && (connections>clients || joined!=connections)) {return false}
    ready:=server?connections==clients:joined==1
    if p.ready && !ready {return false}
    p.ready=ready
    return true
}

// Read only new complete lines. The player may still be appending a block.
packaged_read :: proc(p:^Packaged_Peer,clients:int,server:bool) -> string {
    file,error:=os.open(p.path,{.Read})
    if error==os.General_Error.Not_Exist && p.offset==0 {return ""}
    if error!=nil {return os.error_string(error)}
    defer os.close(file)
    buffer:[65536]u8
    for {
        count,err:=os.read_at(file,buffer[:],p.offset)
        if err!=nil && err!=.EOF {return os.error_string(err)}
        if count<=0 {return ""}
        block:=string(buffer[:count])
        end:=strings.last_index_byte(block,'\n')
        if end<0 {return count==len(buffer)?"oversized status line":""}
        lines:=block[:end]
        for line in strings.split_iterator(&lines,"\n") {
            if !packaged_status(p,line,clients,server) {return strings.clone(line,context.temp_allocator)}
        }
        p.offset+=i64(end+1)
        if count<len(buffer) {return ""}
    }
}

packaged_launch :: proc(p:^Packaged_Peer,program:string,args:[]string) -> os.Error {
    // --attached watches stdin for EOF. Inherit stderr so a failed join names its reason.
    input,control,error:=os.pipe()
    if error!=nil {return error}
    defer os.close(input)
    command:=make([dynamic]string,context.temp_allocator)
    append(&command,program,"--attached","--status",p.path,"--status-ticks","10")
    append(&command,..args)
    p.process,error=subprocess.start({command=command[:],working_dir=os.dir(program),
        stdin=input,stderr=os.stderr})
    if error!=nil {os.close(control);return error}
    p.process.stdin=control
    return nil
}

packaged_run :: proc(o:Packaged_Play,server,game:string,seconds:int) -> (problem:string) {
    temp,error:=os.make_directory_temp("","mirai-play-*",context.temp_allocator)
    if error!=nil {return os.error_string(error)}
    defer os.remove_all(temp)
    socket:transport.Udp
    if !transport.udp_open(&socket,transport.address_any6(0)) {return "cannot select a UDP port"}
    port:=socket.address.port
    transport.udp_close(&socket)
    if port==0 {return "no UDP port available"}
    storage:[PACKAGED_CLIENTS+1]Packaged_Peer
    peers:=storage[:o.clients+1]
    defer {
        for &p in peers {subprocess.stdin_close(&p.process)}
        for &p,i in peers {
            if p.process.pid==0 {continue}
            state,wait_error:=subprocess.wait(&p.process,5*time.Second)
            subprocess.release(&p.process)
            if problem!="" {continue}
            if wait_error!=nil || state.exit_code!=0 {
                problem=fmt.tprintf("peer %d shutdown: exit %d (%v)",i,state.exit_code,wait_error)
            } else if why:=packaged_read(&p,o.clients,i==0);why!="" {
                problem=fmt.tprintf("peer %d: %s",i,why)
            }
        }
    }
    // The clients start once the server serves: it opens its port with its world loaded, and a client gives up
    // on a port nobody answers.
    packaged_start :: proc(o:Packaged_Play,peers:[]Packaged_Peer,i:int,server,game:string,port:u16) -> string {
        p:=&peers[i]
        error:os.Error
        if i==0 {
            error=packaged_launch(p,server,{"--dedicated","--server",fmt.tprint(port)})
        } else {
            error=packaged_launch(p,game,{"--no-gpu","--new-player","--connect",
                fmt.tprintf("127.0.0.1:%d",port),"--latency",fmt.tprint(o.latency),
                "--jitter",fmt.tprint(o.jitter),"--loss",fmt.tprint(o.loss)})
        }
        return error==nil?"":fmt.tprintf("cannot start peer %d: %v",i,error)
    }
    for &p,i in peers {p.path=project.path(temp,fmt.tprintf("%d.status",i),allocator=context.temp_allocator)}
    if why:=packaged_start(o,peers,0,server,game,port);why!="" {return why}
    started:=1
    start:=time.tick_now()
    joined:=false
    for {
        waiting:=-1
        for ;peers[0].open && started<len(peers);started+=1 {
            if why:=packaged_start(o,peers,started,server,game,port);why!="" {return why}
        }
        for &p,i in peers[:started] {
            if state,err:=subprocess.wait(&p.process,0);err!=os.General_Error.Timeout {
                return fmt.tprintf("peer %d exited early: %d (%v)",i,state.exit_code,err)
            }
            if why:=packaged_read(&p,o.clients,i==0);why!="" {
                return fmt.tprintf("peer %d: %s",i,why)
            }
            if !p.ready || joined && p.tick-p.from<o.ticks {waiting=i}
        }
        if waiting<0 {
            if joined {return ""}
            joined=true
            for &p in peers {p.from=p.tick}
        } else if time.tick_since(start)>=time.Duration(seconds)*time.Second {
            return fmt.tprintf("timeout after %ds waiting for peer %d at tick %d (%s)",
                seconds,waiting,peers[waiting].tick,joined?"advancing":"connecting")
        }
        time.sleep(25*time.Millisecond)
    }
}

play_packaged :: proc(root:string,args:[]string,mode:Build_Mode,store_root:string,seconds:int) -> int {
    o,problem:=packaged_options(args)
    if problem!="" {fmt.eprintfln("mirai play test: %s",problem);return 2}
    programs:[2]string
    for &program,i in programs {
        code,path,failed:=build_project(root,.Game,{o.folder},mode,server=i==0,store_root=store_root)
        if code!=0 || failed {return 2}
        program=path
    }
    if why:=packaged_run(o,programs[0],programs[1],seconds);why!="" {
        fmt.eprintfln("FAIL packaged: %s",why)
        return 1
    }
    fmt.printfln("PASS packaged: dedicated server, %d clients, %d ticks",o.clients,o.ticks)
    return 0
}
