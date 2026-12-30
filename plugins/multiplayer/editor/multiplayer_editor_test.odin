package multiplayer_editor

import "base:runtime"
import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "core:log"
import "core:testing"
import "mirai:asset"
import "mirai:editor"
import "mirai:editor/history"
import "mirai:editor/kit"
import input "mirai:engine/input"
import "mirai:host"
import "mirai:platform"
import "mirai:core"
import "mirai:std/subprocess"
import wire "mirai:net"
import "mirai:std/base"
import "mirai:transport"
import "mirai:ui"
import multiplayer "plugins:multiplayer/runtime"

// The code play.network.status returns is the whole code: it decodes to the invitation of the server.
@(test)
the_code_play_network_status_returns_reads_as_the_invitation :: proc(t:^testing.T) {
    key,made:=wire.invite_key()
    if !testing.expect(t,made) {return}
    invitation:=wire.Invitation{lan=transport.address_ip4(192,168,1,2,27500),public=transport.address_ip4(203,0,113,9,27500),key={public=key.public,secret=key.secret}}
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
        "--attached","--dedicated","--project","/game","--scene","play.scene",
        "--server","27501","--invite","lan",
    }))
    // Every player of a dedicated game is a client: the first in this editor, a process each other.
    for total in 1..=editor.PLAYER_PROCESSES {
        for first in 1..=total {
            setup,refused:=net_play_setup({server=.Dedicated,online=total-first},first,0,-1,-1,false)
            testing.expect(t,refused=="" && setup==Net_Play_Setup{server=.Dedicated,players=1,online=total-1})
        }
    }
}

// play.start sets one game up over the menu: players 0, online and ping -1
// take the menu's; the menu itself is left as it was.
@(test)
play_start_sets_up_one_game_over_the_menu :: proc(t:^testing.T) {
    split:=Net_Play_Party{online=2,ping=40}
    listen:=Net_Play_Party{server=.Listen,online=1,ping=40}
    dedicated:=Net_Play_Party{server=.Dedicated,online=1,ping=40}
    for c in ([]struct{party:Net_Play_Party,menu,players,online,ping:int,hosting:bool,want:Net_Play_Setup,refused:bool}{
        {party=split,menu=2,online=-1,ping=-1,want={players=2,ping=40}},
        {party=split,menu=2,online=-1,ping=-1,hosting=true,want={server=.Listen,players=2,ping=40}},
        {party=listen,menu=1,online=-1,ping=-1,want={server=.Listen,players=1,online=1,ping=40}},
        {party=listen,menu=1,players=2,online=-1,ping=80,want={server=.Listen,players=2,online=1,ping=80}},
        {party=dedicated,menu=1,online=-1,ping=-1,want={server=.Dedicated,players=1,online=1,ping=40}},
        // players replaces the count of a dedicated menu, all of whose players are clients.
        {party=dedicated,menu=1,players=2,online=-1,ping=-1,want={server=.Dedicated,players=1,online=1,ping=40}},
        {party=dedicated,menu=1,players=4,online=-1,ping=-1,want={server=.Dedicated,players=1,online=3,ping=40}},
        // An explicit online serves a Listen game, or none.
        {party=dedicated,menu=1,players=2,online=1,ping=-1,want={server=.Listen,players=2,online=1,ping=40}},
        {party=dedicated,menu=1,online=0,ping=-1,want={players=1,ping=40}},
        // What would not fit is refused, never cut.
        {party={server=.Listen,online=3},menu=1,players=2,online=-1,ping=-1,refused=true},
        {party={server=.Dedicated,online=3},menu=2,online=-1,ping=-1,refused=true},
        {party={server=.Listen,ping=5000},menu=1,online=-1,ping=-1,refused=true},
    }) {
        setup,refused:=net_play_setup(c.party,c.menu,c.players,c.online,c.ping,c.hosting)
        testing.expectf(t,(refused!="")==c.refused,"%v: %s",c,refused)
        if !c.refused {testing.expectf(t,setup==c.want,"%v: %v",c,setup)}
    }
    // Asked again and again, it adds nothing to the menu.
    info:=core.World_Info{storages={{place=.Editor,type=Net_Play}}}
    local:=editor.Play_Players{players=1}
    n:=Net_Play{party=dedicated}
    s:=editor.Session{info=&info,editor_world=&n,play_players=&local}
    for _ in 0..<3 {
        taken,error:=net_play_start(&s,2,-1,-1)
        testing.expect(t,taken && error!="" && n.phase==.Idle,error)
        testing.expect(t,n.party==dedicated && local.players==1)
        testing.expect_value(t,n.setup,Net_Play_Setup{server=.Dedicated,players=1,online=1,ping=40})
    }
    // A live guest mounts its assets from the store: no separate player or server reads them.
    guest:editor.Live_Open
    build:editor.Build_State
    s.has_project,s.live,s.build=true,&guest,&build
    for party in ([]Net_Play_Party{listen,dedicated}) {
        n.party=party
        taken,error:=net_play_start(&s,1,-1,-1)
        testing.expectf(t,taken && error==editor.LIVE_PLAYER_REFUSED && n.phase==.Idle,"%v: %s",party,error)
    }
    s.has_project,s.live,s.build,n.party=false,nil,nil,dedicated
    // Drawn, the menu writes nothing either.
    ctx:ui.Context
    if !testing.expect(t,ui.context_init(&ctx,{})) {return}
    defer ui.context_destroy(&ctx)
    if !testing.expect(t,kit.theme_set(&ctx)) {return}
    gui:=editor.Editor_Ui{ctx=&ctx}
    s.gui=&gui
    for party in ([]Net_Play_Party{split,listen,dedicated}) {
        for players in 1..=2 {
            n.party,local.players=party,players
            for _ in 0..<3 {
                ui.frame_begin(&ctx,{size={800,600},pointer_absent=true})
                if ui.box(&ctx,{width=ui.fixed(215),height=ui.FIT,direction=.Column}) {net_play_menu(&s)}
                ui.frame_end(&ctx)
            }
            testing.expect(t,n.party==party && local.players==players)
        }
    }
}

@(test)
only_the_complete_invitation_of_the_selected_port_opens_the_first_client :: proc(t:^testing.T) {
    key,made:=wire.invite_key()
    if !testing.expect(t,made) {return}
    port:=27501
    code:=wire.invite_encode({lan=transport.address_ip4(192,168,0,1,port),key=key},context.temp_allocator)
    text:=fmt.tprintf("%s%s\r\n",multiplayer.INVITATION_PREFIX,code)
    for cut in 0..<len(text) {
        n:=Net_Play{port=port}
        testing.expect(t,dedicated_take(&n,transmute([]u8)text[:cut])=="" && n.invite.secret==0)
        testing.expect(t,dedicated_take(&n,transmute([]u8)text[cut:])=="")
        testing.expect(t,n.invite.public==key.public && n.invite.secret==key.secret && n.invite.private=={})
    }
    n:=Net_Play{port=port+1}
    testing.expect(t,dedicated_take(&n,transmute([]u8)text)!="" && n.invite.secret==0)
    n.port=port
    bad:=multiplayer.INVITATION_PREFIX+"invalid\n"
    testing.expect(t,dedicated_take(&n,transmute([]u8)bad)!="" && n.invite.secret==0)
    testing.expect(t,dedicated_take(&n,transmute([]u8)text)=="")
    n.phase,n.role,n.setup.ping=.Waiting,.Server,63
    info,described:=test_info(t,Play_World)
    if !described {return}
    defer test_info_destroy(&info)
    shared:Play_Shared
    defer core.world_destroy(&info,.Shared,&shared)
    app:=host.App{info=&info,shared=&shared,allocator=context.allocator}
    defer delete(app.worlds)
    tools:=new(Play_Editor);defer free(tools)
    s:=editor.Session{info=&info,editor_world=tools,app=&app}
    n.server.handle.pid=1
    tools.play=n
    r:=editor.Run{world=host.app_world_create(&app)}
    defer host.app_world_free(&app,r.world)
    if !testing.expect(t,net_play_begin(&s,&r)) {return}
    world:=cast(^Play_World)r.world
    open:=world.request.open
    invite,error:=wire.invite_decode(base.text_get(open.connect[:]))
    testing.expect(t,!open.server && open.new_player && open.latency==0.0315)
    testing.expect(t,error==.None && invite.key==n.invite && invite.lan==transport.address_ip4(127,0,0,1,port))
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
slow_start_waits_until_stop_or_server_exit :: proc(t:^testing.T) {
    exe,_:=os.get_executable_path(context.temp_allocator)
    info:=core.World_Info{storages={{place=.Editor,type=Net_Play}}}
    app:host.App
    processes:editor.Player_Processes
    for action in ([]string{"stop","slow","exit","client"}) {
        n:=Net_Play{phase=.Waiting,role=.Server,port=27501,serial=1}
        s:=editor.Session{app=&app,info=&info,editor_world=&n,processes=&processes}
        editor.player_processes_reserve(&s,1,3)
        child,error:=subprocess.start({command={exe,"mirai-test-dedicated"}},pipes=.Merged)
        if !testing.expect(t,error==nil) {return}
        n.server.handle=child
        defer dedicated_close(&n.server)
        if action=="stop" || action=="slow" {
            if action=="slow" {
                net_play_poll(&s)
                testing.expect(t,n.phase==.Waiting && n.server.handle.pid==child.pid && n.reason[0]==0)
            }
            net_play_stop(&s)
        } else {
            if action=="exit" {
                n.phase=.Running
                subprocess.stdin_close(&n.server.handle)
                state,_:=subprocess.wait(&n.server.handle,5*time.Second)
                if !testing.expect(t,state.exited) {return}
            }
            if action=="client" {
                // Like Listen, the game goes on without a player of another process.
                n.phase,n.invite.secret=.Running,1
                processes.opened=true
                processes.processes[0].handle={pid=-1,state={exited=true,exit_code=5}}
                net_play_poll(&s)
                testing.expect(t,n.phase==.Running && n.reason[0]==0 && n.server.handle.pid==child.pid && processes.processes[0].handle.pid==0)
                net_play_stop(&s)
                testing.expect(t,n.reason[0]==0)
            } else {
                net_play_poll(&s)
                testing.expect(t,strings.contains(base.text_get(n.reason[:]),"code 5"))
            }
        }
        testing.expect(t,n.phase==.Idle && n.port==0 && n.serial==0 && n.invite=={})
        testing.expect(t,n.server.handle.pid==0 && !subprocess.process_alive(child.pid))
        testing.expect(t,processes.first==0 && processes.count==0)
        net_play_stop(&s)
    }
}

@(private)
@(test_world,shared="Play_Shared",editor="Play_Editor")
Play_World :: struct {
    using world:Test_World,
    ids:core.Table(core.Id),
    names:core.Table(core.Name),
    transforms:core.Table(core.Transform),
    parents:core.Table(core.Parent),
    hierarchy:core.Hierarchy,
    id:core.World_Id,
    seats:input.Run_Players,
    request:multiplayer.Session_Request,
}

@(private) Play_Shared :: struct {sessions:core.By_World(multiplayer.Net_Session)}
@(private) Play_Editor :: struct {play:Net_Play,provider:Multiplayer_Play,collab:editor.Collab}

// The guest and a turn use the same editor and library. Stopping one game
// must leave the other with its own World, network request and clock.
@(test)
a_guest_joins_in_play_beside_the_stepped_clients_of_a_turn :: proc(t:^testing.T) {
    info,described:=test_info(t,Play_World)
    if !described {return}
    defer test_info_destroy(&info)
    p,error:=platform.create({headless=true,fixed_dt=0.1,pacing=platform.Frame_Pacing{}})
    if !testing.expect(t,error==.None && p!=nil) {return}
    defer platform.destroy(p)
    shared:Play_Shared
    defer core.world_destroy(&info,.Shared,&shared)
    tools:=new(Play_Editor);defer free(tools)
    app:=host.App{info=&info,shared=&shared,platform=p,allocator=context.allocator,tick_dt=1.0/60}
    defer host.app_content_destroy(&app)
    defer delete(app.worlds)
    data:=host.app_world_create(&app)
    defer host.app_world_free(&app,data)
    edits:history.Edits
    defer history.edits_free(&edits)
    selection:history.Selection
    defer delete(selection.entities)
    viewport:=editor.Viewport{orbit=editor.ORBIT_DEFAULT}
    gui:=new(editor.Editor_Ui);defer free(gui)
    document:editor.Document
    build:=new(editor.Build_State);defer free(build)
    players:=editor.Play_Players{players=3}
    s:=new(editor.Session);defer free(s)
    s^={app=&app,info=&info,edit_world=data,editor_world=tools,edits=&edits,selection=&selection,
        viewport=&viewport,gui=gui,document=&document,build=build,play_players=&players}
    history.edits_rebase(&edits,editor.edited_world(s))
    defer delete(s.edit_selection.entities)
    defer editor.runs_stop(s)
    n:=&tools.play
    n.party={online=1,ping=32}
    if !testing.expect_value(t,editor.play_begin(s,7,2,1,80),"") {return}
    server,client:=editor.run_find(s,7),editor.run_player(s,7,1)
    if !testing.expect(t,server!=nil && client!=nil && n.phase==.Idle && s.mode==.Edit) {return}
    a,b:=cast(^Play_World)server.world,cast(^Play_World)client.world
    testing.expect(t,a.seats.count==2 && b.seats.count==1 && a.request.open.server)
    testing.expect(t,a.request.open.timeout==NET_PLAY_STEPPED_TIMEOUT && b.request.open.timeout==NET_PLAY_STEPPED_TIMEOUT)
    testing.expect(t,a.request.open.stepped && b.request.open.stepped,"a turn counts the time of its ticks")
    testing.expect(t,b.request.open.new_player && b.request.open.latency==0.04 && b.request.open.connect[0]!=0)
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=base.test_folder(t,"guest-play"),capacity=8})) {return}
    defer host.assets_destroy(&assets)
    app.assets=&assets
    copy:asset.Scene
    asset.scene_init(&copy,&assets.types,{4,5})
    defer asset.scene_destroy(&copy)
    asset.scene_entity_add(&copy,12,0,"Host")
    bytes,encoded:=asset.scene_bytes(&copy,context.temp_allocator)
    snapshot:asset.Asset
    if !testing.expect(t,encoded==.None && asset.asset_open(&snapshot,bytes)==.None) {return}
    defer asset.asset_close(&snapshot)
    code:=base.text_get(b.request.open.connect[:])
    invitation,refused:=wire.invite_decode(code)
    if !testing.expect(t,refused==.None) {return}
    s.has_project=true
    build.reload=true
    testing.expect_value(t,join(s,n),"A build is running; wait for it")
    testing.expect_value(t,n.phase,Net_Play_Phase.Idle)
    build.reload=false
    st:=new(type_of(tools.collab.state^));defer free(st)
    tools.collab.state=st
    st.role,st.phase,st.virtual=.Guest,.Joined,true
    peer:=&st.peers[0]
    defer {
        for message in peer.out {delete(message)}
        delete(peer.out)
    }
    peer.used,peer.has_pose,peer.serving=true,true,true
    n.role,n.serial,n.phase,n.port,n.invite=.Server,42,.Running,int(invitation.lan.port),invitation.key
    testing.expect_value(t,net_play_label(s),"Listen server running")
    st.role=.Host
    testing.expect_value(t,net_play_label(s),"Serving the session")
    st.role=.Guest
    peer.offer_size=net_play_offer(s,peer.offer[:])
    net_play_end(s,n,"")
    offered:=wire.Invitation{lan=transport.address_ip4(192,168,1,2,27500),public=transport.address_ip4(8,8,8,8,48123),key={public=invitation.key.public,secret=invitation.key.secret}}
    peer.offer_size=net_play_test_offer(peer.offer[:],42,offered)
    for end in 0..<5 {
        if !testing.expect_value(t,join(s,n),"") {return}
        net_play_poll(s)
        net_play_poll(s)
        testing.expect(t,len(peer.out)==end+1 && n.connect==offered)

        net_play_scene_arrived(s,41,&snapshot)
        testing.expect(t,n.phase==.Waiting && editor.run_find(s,0)==nil)
        if end==0 {
            net_play_stop(s)
            net_play_scene_arrived(s,42,&snapshot)
        } else if end==1 {
            net_play_scene_arrived(s,42,nil)
        } else {
            if !testing.expect(t,history.edits_begin(&edits,&selection,"Pending gesture")) {return}
            net_play_scene_arrived(s,42,&snapshot)
            guest:=editor.run_find(s,0)
            if !testing.expect(t,guest!=nil && s.mode==.Play && n.phase==.Running) {return}
            testing.expect(t,!edits.open,"entering a snapshot closes the document gesture")
            w:=cast(^Play_World)guest.world
            testing.expect(t,core.entity_of(&w.entities,12)!=core.NONE && w.seats.count==1)
            session:=host.app_world_storage(&app,w,multiplayer.Net_Session)
            testing.expect(t,!w.request.open.new_player && !w.request.open.stepped && w.request.open.timeout==0)
            testing.expect(t,session.invite==invitation.key && session.targets=={0=offered.lan,1=offered.public})
            testing.expect(t,players.players==3 && n.party==Net_Play_Party{online=1,ping=32} && editor.player_processes_alive(s)==0)
            if end==2 {
                editor.play_stop(s)
            } else {
                if end==3 {
                    // Open through the same paused-game pump as the manual editor.
                    session.invite={}
                    logger:=context.logger
                    context.logger=log.nil_logger()
                    net_play_pump(editor.run_ref(s,guest),&app)
                    context.logger=logger
                    testing.expect(t,session.mode==.Client && session.status==.Disconnected && session.reason_text!="")
                } else {st.phase=.Ended}
                net_play_poll(s)
                testing.expect(t,n.reason[0]!=0)
            }
        }
        testing.expect(t,s.mode==.Edit && n.phase==.Idle && n.connect=={} && n.serial==0)
        testing.expect(t,editor.run_find(s,0)==nil && s.replay.world==nil && host.app_world_count(&app)==3)
        testing.expect(t,editor.run_find(s,7)==server && editor.run_player(s,7,1)==client)
    }
    editor.run_stop(s,7)
    testing.expect(t,host.app_world_count(&app)==1 && !editor.running(s))
}

@(private="file")
net_play_test_offer :: proc(out:[]u8,game:u32,invite:wire.Invitation) -> int {
    endian.put_u32(out[0:4],.Little,game)
    out[4]=0
    return 5+copy(out[5:],wire.invite_encode(invite,context.temp_allocator))
}

// A guest looks for the game of its host where the host says, and where it already reaches the host:
// there the game is at its own port, unless the router maps another.
@(test)
a_guest_looks_for_the_game_where_it_reaches_its_host :: proc(t:^testing.T) {
    key,made:=wire.invite_key()
    if !testing.expect(t,made) {return}
    key.private={}
    lan,near:=transport.address_ip4(192,168,1,2,27500),transport.address_ip4(10,0,0,7,39461)
    seen,mapped:=transport.address_ip4(8,8,8,8,44444),transport.address_ip4(8,8,8,8,48123)
    ipv6:=transport.Address{kind=.IP6,ip={0=0x20,1=0x01,2=0x48,3=0x60,15=1},port=39461}
    game :: proc(address:transport.Address) -> transport.Address {
        address:=address
        address.port=27500
        return address
    }
    for c in ([]struct {offered:wire.Invitation,at:transport.Address,want:wire.Invitation}{
        {{lan=lan,public=mapped},{},{lan=lan,public=mapped}},
        {{lan=lan,public=mapped},seen,{lan=lan,public=mapped}},
        {{lan=lan},seen,{lan=lan,public=game(seen)}},
        {{lan=lan},near,{lan=game(near)}},
        {{lan=lan},ipv6,{lan=lan,ipv6=game(ipv6)}},
        {{public=mapped},near,{public=mapped}},
    }) {
        offered,want:=c.offered,c.want
        offered.key,want.key=key,key
        offer:[NET_PLAY_OFFER]u8
        size:=net_play_test_offer(offer[:],42,offered)
        found,serial,ok,ready:=net_play_offer_read(offer[:size],c.at)
        testing.expect(t,ok && ready && serial==42)
        testing.expect_value(t,found,want)
    }
}
