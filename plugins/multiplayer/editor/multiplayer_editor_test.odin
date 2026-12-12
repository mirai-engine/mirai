package multiplayer_editor

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "core:testing"
import "mirai:core"
import "mirai:editor"
import input "mirai:engine/input"
import "mirai:host"
import "mirai:std/subprocess"
import wire "mirai:net"
import "mirai:std/base"
import multiplayer "plugins:multiplayer/runtime"

// The code play.network.status returns is the whole code: it decodes to the invitation of the server.
@(test)
the_code_play_network_status_returns_reads_as_the_invitation :: proc(t:^testing.T) {
    key,made:=wire.invite_key()
    if !testing.expect(t,made) {return}
    invitation:=wire.Invitation{lan=wire.address_ip4(192,168,1,2,27500),public=wire.address_ip4(203,0,113,9,27500),key={public=key.public,secret=key.secret}}
    r:Api_Network_Result
    testing.expect(t,base.text_set(r.invite[:],wire.invite_encode(invitation,context.temp_allocator)))
    got,refused:=wire.invite_decode(base.text_get(r.invite[:]))
    testing.expect(t,refused==.None && got==invitation)
}

// play.network.status reads the session of the run of the call: none plays locally, a server
// shows no prediction, and a client its counters and its newest corrections first, a component
// by its name.
@(test)
play_network_status_says_how_the_run_predicts_and_corrects :: proc(t:^testing.T) {
    info:=core.World_Info{tables=[]core.Table_Info{{name="Transform"},{name="Health"}}}
    w:=core.World_Ref{info=&info}
    Case :: struct {session:bool,status:multiplayer.Status,mode:wire.Mode,notes:int,role:Api_Network_Role,fields:[]string}
    cases:=[]Case{
        {role=.Local},
        {session=true,role=.Local},
        {session=true,status=.Connected,mode=.Server,role=.Server},
        {session=true,status=.Connected,mode=.Client,notes=2,role=.Client,fields={"Health","Position"}},
        {session=true,status=.Disconnected,mode=.Client,notes=multiplayer.CORRECTIONS_KEPT+3,role=.Client},
    }
    for c,index in cases {
        session:=new(multiplayer.Net_Session)
        defer free(session)
        session.status,session.mode=c.status,c.mode
        session.stats.corrected,session.stats.resimulated,session.stats.largest_resimulation=u64(min(c.notes,1)),u64(3*min(c.notes,1)),3*min(c.notes,1)
        d:=&session.diagnostics
        for k in 0..<c.notes {
            component:=k%2==1
            d.corrections[k%multiplayer.CORRECTIONS_KEPT]={tick=u32(40+k),entity=core.Entity(7),field=component?.Component:.Position,table=component?1:-1,magnitude=0.25}
            d.correction_count+=1
        }
        if c.notes>0 {
            d.resimulations[0]={from=41,to=43,ticks=3}
            d.resimulation_count=1
        }
        r:Api_Network_Run
        api_network_run(&r,w,c.session?session:nil,context.temp_allocator)
        testing.expectf(t,r.role==c.role && r.status==(c.session?c.status:.Offline),"case %d: %v %v",index,r.role,r.status)
        testing.expectf(t,len(r.links)==0,"case %d: %d links without a host",index,len(r.links))
        testing.expectf(t,r.corrections==u64(c.notes) && len(r.recent_corrections)==min(c.notes,multiplayer.CORRECTIONS_KEPT),"case %d: %d corrections, %d recent",index,r.corrections,len(r.recent_corrections))
        testing.expectf(t,r.rollbacks==u64(min(c.notes,1)) && len(r.recent_resimulations)==min(c.notes,1),"case %d: %d rollbacks",index,r.rollbacks)
        if len(r.recent_corrections)>0 {
            newest:=r.recent_corrections[0]
            testing.expectf(t,newest.tick==u32(40+c.notes-1) && newest.entity==core.Entity(7) && newest.magnitude==0.25,"case %d: %v",index,newest)
        }
        for field,k in c.fields {testing.expectf(t,r.recent_corrections[k].field==field,"case %d: field %d is %s",index,k,r.recent_corrections[k].field)}
        if len(r.recent_resimulations)>0 {testing.expect(t,r.recent_resimulations[0]==Api_Network_Resimulation{from=41,to=43,ticks=3})}
    }
}

@(test)
a_dedicated_game_gives_each_player_one_tile_and_the_server_none :: proc(t:^testing.T) {
    local:editor.Play_Players
    s:=editor.Session{play_players=&local,program="/engine/mirai-editor",project_root="/game"}
    s.store.root="/store"
    command:=dedicated_command(&s,"play.scene",27501)
    testing.expect(t,slice.equal(command[1:],[]string{
        "--attached","--dedicated","--store","/store","--project","/game","--scene","play.scene",
        "--server","27501","--invite","lan",
    }))
    for total in 1..=editor.PLAYER_PROCESSES {
        for first in 1..=total {
            local.players=first
            n:=Net_Play{party={server=.Dedicated,online=total-first}}
            testing.expect_value(t,net_play_players(&s,&n),1)
            testing.expect(t,local.players==1 && n.party.online==total-1)
            testing.expect_value(t,net_play_players(&s,&n),1)
            testing.expect_value(t,n.party.online,total-1)
        }
    }
    local.players=2
    listen:=Net_Play{party={server=.Listen,online=2}}
    testing.expect(t,net_play_players(&s,&listen)==2 && listen.party.online==2)
}

@(test)
only_the_complete_invitation_of_the_selected_port_opens_the_first_client :: proc(t:^testing.T) {
    key,made:=wire.invite_key()
    if !testing.expect(t,made) {return}
    port:=27501
    code:=wire.invite_encode({lan=wire.address_ip4(192,168,0,1,port),key=key},context.temp_allocator)
    text:=fmt.tprintf("%s%s\r\n",multiplayer.INVITATION_PREFIX,code)
    for cut in 0..<len(text) {
        n:=Net_Play{port=port}
        testing.expect(t,dedicated_output(&n,transmute([]u8)text[:cut])=="" && n.invite.secret==0)
        testing.expect(t,dedicated_output(&n,transmute([]u8)text[cut:])=="")
        testing.expect(t,n.invite.public==key.public && n.invite.secret==key.secret && n.invite.private=={})
    }
    n:=Net_Play{port=port+1}
    testing.expect(t,dedicated_output(&n,transmute([]u8)text)!="" && n.invite.secret==0)
    n.port=port
    bad:=multiplayer.INVITATION_PREFIX+"invalid\n"
    testing.expect(t,dedicated_output(&n,transmute([]u8)bad)!="" && n.invite.secret==0)
    testing.expect(t,dedicated_output(&n,transmute([]u8)text)=="")
    n.phase,n.role,n.party.ping=.Waiting,.Server,63
    World :: struct {request:multiplayer.Session_Request,players:input.Run_Players,revisions:[3]u64}
    info:=core.World_Info{revisions=offset_of(World,revisions),storages={
        {place=.Editor,type=Net_Play},{place=.World,type=multiplayer.Session_Request},
        {place=.World,type=input.Run_Players,offset=offset_of(World,players)},
    }}
    world:World
    s:=editor.Session{info=&info,editor_world=&n}
    r:=editor.Run{world=&world}
    n.server.handle.pid=1
    net_play_begin(&s,&r)
    request:=world.request.open
    invite,error:=wire.invite_decode(base.text_get(request.connect[:]))
    testing.expect(t,world.players.count==1 && !request.server && request.new_player && request.latency==0.0315)
    testing.expect(t,error==.None && invite.key==n.invite && invite.lan==wire.address_loopback(port))
}

// Like an attached server, stay alive until the editor releases stdin.
@(init)
dedicated_probe :: proc "contextless" () {
    if len(os.args)!=2 || os.args[1]!="mirai-test-dedicated" {return}
    context=runtime.default_context()
    buffer:[1]u8
    _,_=os.read(os.stdin,buffer[:])
    os.exit(5)
}

@(test)
stop_timeout_and_server_exit_release_the_dedicated_game :: proc(t:^testing.T) {
    exe,_:=os.get_executable_path(context.temp_allocator)
    info:=core.World_Info{storages={{place=.Editor,type=Net_Play}}}
    app:host.App
    processes:editor.Player_Processes
    for action in ([]string{"stop","timeout","exit","client"}) {
        n:=Net_Play{phase=.Waiting,role=.Server,port=27501,serial=1}
        s:=editor.Session{app=&app,info=&info,editor_world=&n,processes=&processes}
        editor.player_processes_reserve(&s,1,3)
        child,error:=subprocess.start({command={exe,"mirai-test-dedicated"}},pipes=.Merged)
        if !testing.expect(t,error==nil) {return}
        n.server.handle=child
        defer dedicated_close(&n.server)
        if action=="stop" {
            net_play_stop(&s)
        } else {
            if action=="exit" {
                n.phase=.Running
                subprocess.stdin_close(&n.server.handle)
                state,_:=subprocess.wait(&n.server.handle,5*time.Second)
                if !testing.expect(t,state.exited) {return}
            }
            if action=="client" {
                n.phase,n.invite.secret=.Running,1
                processes.opened=true
                processes.processes[0].handle={pid=child.pid,state={exited=true,exit_code=5}}
            }
            net_play_poll(&s)
            testing.expect(t,strings.contains(base.text_get(n.reason[:]),action=="timeout"?"30 seconds":"code 5"))
        }
        testing.expect(t,n.phase==.Idle && n.port==0 && n.serial==0 && n.invite=={})
        testing.expect(t,n.server.handle.pid==0 && !subprocess.process_alive(child.pid))
        testing.expect(t,processes.first==0 && processes.count==0)
        net_play_stop(&s)
    }
}
