package multiplayer_editor

import "core:crypto"
import "core:encoding/endian"
import "core:fmt"
import "core:log"
import "mirai:asset"
import "mirai:core"
import "mirai:editor"
import "mirai:editor/history"
import "mirai:host"
import wire "mirai:net"
import "mirai:platform"
import "mirai:std/base"
import "mirai:transport"
import "mirai:ui"
import multiplayer "plugins:multiplayer/runtime"

// Play on the network. Each World has its own network session. Play serves
// the game itself (Listen) or joins a server without players (Dedicated).
// Each additional online player is a process of the player that joins it
// (editor/player_processes.odin): once the server listens the editor opens
// one per online player on the library it loaded, with the delay that makes
// the ping asked for, on a copy of the scene as it was when Play was pressed.
// Nothing is built: server and clients run one library. Stop ends them
// with the Play. A guest of a shared session joins the game the host serves
// with a player of its own, on the scene that server runs: the presence of
// the host carries the offer of its game.
//
// The runs of agents play on the network inside the editor: their server and
// their clients are runs, which advance together with play.step.

NET_PLAY_PORTS :: 16               // tried from the default port of the player
NET_PLAY_STEPPED_TIMEOUT :: 600.0 // seconds the runs of a turn wait for each other: they advance when the turn asks
NET_PLAY_OFFER :: 5+wire.INVITE_TEXT_BYTES // bytes of the offer: game, whether the router is still asked, code of the invitation

Net_Play_Phase :: enum u8 {
    Idle,
    Waiting, // the server of Play to listen; a guest: for the copy of the scene of the host, and for its router when it plays from outside its network
    Running,
}

Net_Play_Role :: enum u8 {
    Server, // this editor hosts the game and opens its online players
    Client, // a guest of the session plays the game of the host
}

Net_Play_Server :: enum u8 {None,Listen,Dedicated}

// Who plays on the network besides the local players of Play, as the editor
// keeps them between sessions.
Net_Play_Party :: struct {
    server:Net_Play_Server, // a single player can still play on the network
    online:int `mirai:"min=0,max=3"`, // players besides the local ones, a process each
    ping:int `mirai:"min=0,max=1000"`, // milliseconds of round trip the clients simulate
}

// What one game on the network plays with: the menu (Net_Play_Party and the
// local players of Play) with what play.start asked over it, for that game only.
Net_Play_Setup :: struct {
    server:Net_Play_Server,
    players:int, // that share the screen of this editor; a dedicated server: its first client alone
    online:int,  // a process each
    ping:int,    // ms
}

@(storage)
Net_Play :: struct {
    party:Net_Play_Party, // the menu: only a choice in it writes it
    setup:Net_Play_Setup, // of the game served, while its phase is not Idle
    phase:Net_Play_Phase,
    role:Net_Play_Role,
    server:Dedicated_Server,
    serial:u32,     // of the game: the offer of the host says which one it serves
    port:int,       // of the server
    invite:wire.Invite_Key, // what the code of the invitation of the server carries: its private key is only in the session of the server
    connect:wire.Invitation, // guest: used for the requested scene
    mapping:transport.Port_Mapping, // of the port of the server on the router, while the session is shared
    mapping_on:bool,
    code:[wire.INVITE_TEXT_BYTES]u8, // of the offer, made when the server listens and when the router answers
    code_key:wire.Invite_Key,
    code_external:transport.Address,
    reason:[128]u8, // why the last game ended, when it did not end with Stop
}

@(storage)
Multiplayer_Play :: struct {provider:editor.Play_Provider}

multiplayer_play_default :: proc() -> Multiplayer_Play {
    play:=Multiplayer_Play{provider={
        start=net_play_start,
        menu=net_play_menu,active=net_play_active,stop=net_play_stop,label=net_play_label,poll=net_play_poll,
        play_begin=net_play_begin,play_end=net_play_finished,pump=net_play_pump,input_delay=net_play_input_delay,turn=net_play_turn,
        offer=net_play_offer,game=net_play_game,host_menu=net_play_host_menu,joined=net_play_joined,scene_arrived=net_play_scene_arrived,
    }}
    return play
}

@(storage)
Multiplayer_Preferences :: struct {provider:editor.Preferences_Provider}

multiplayer_preferences_default :: proc() -> Multiplayer_Preferences {
    return {provider={name="Net_Play_Players",info=type_info_of(Net_Play_Party),value=net_play_party,default=proc(dst:rawptr) {(^Net_Play_Party)(dst)^={}}}}
}

@(storage)
Multiplayer_Api :: struct {provider:editor.Api_Provider}

MULTIPLAYER_API_DEFAULT :: Multiplayer_Api{provider={register=net_play_api_register}}

@(private)
net_play_of :: proc(s:^editor.Session) -> ^Net_Play {
    if s==nil || s.info==nil || s.editor_world==nil {return nil}
    return core.world_storage_of(core.world_ref(s.editor_world,s.info,.Editor),Net_Play)
}

@(private)
net_play_party :: proc(s:^editor.Session) -> rawptr {
    n:=net_play_of(s)
    return n!=nil?&n.party:nil
}

@(private)
net_play_active :: proc(s:^editor.Session) -> bool {
    n:=net_play_of(s)
    return n!=nil && n.phase!=.Idle
}

// The Play of this editor serves a game on the network.
@(private)
net_play_serving :: proc(n:^Net_Play) -> bool {return n!=nil && n.phase!=.Idle && n.role==.Server}

@(private)
local_players :: proc(s:^editor.Session) -> int {return s.play_players!=nil?s.play_players.players:editor.PLAY_PLAYERS_DEFAULT.players}

@(private)
net_play_start :: proc(s:^editor.Session,players,online,ping:int) -> (taken:bool,error:string) {
    n:=net_play_of(s)
    if n==nil {return}
    if n.phase!=.Idle {return true,"A network game is running; stop it first"}
    setup,refused:=net_play_setup(n.party,local_players(s),players,online,ping,editor.collab_hosting(s))
    if setup.server==.None {return}
    if refused!="" {return true,refused}
    n.setup=setup
    return true,serve(s,n)
}

// Listen counts local seats and extra clients separately. Dedicated has
// one seat per client, so an explicit player count replaces the total.
@(private)
net_play_setup :: proc(party:Net_Play_Party,menu_players,players,online,ping:int,hosting:bool) -> (setup:Net_Play_Setup,refused:string) {
    setup={server=party.server,players=players>0?players:menu_players,online=party.online,ping=ping>=0?ping:party.ping}
    if online>=0 {setup.server,setup.online=online>0?.Listen:.None,online}
    switch setup.server {
    case .None:
        setup.online=0
        if hosting {setup.server=.Listen}
    case .Listen:
    case .Dedicated:
        setup.online=players>0?players-1:menu_players+party.online-1
        setup.players=1
    }
    if setup.server==.None {return}
    total:=setup.players+setup.online
    switch {
    case setup.players<1 || setup.online<0:
        refused=fmt.tprintf("A network game needs a player; the Play menu has %d local and %d online",menu_players,party.online)
    case total>editor.PLAYER_PROCESSES:
        refused=fmt.tprintf("A network game has %d players at most; asked: %d local and %d online",editor.PLAYER_PROCESSES,setup.players,setup.online)
    case setup.ping<0 || setup.ping>1000:
        refused=fmt.tprintf("The ping of a network game is 0 to 1000 ms, not %d",setup.ping)
    }
    return
}

@(private)
network_start_refusal :: proc(s:^editor.Session) -> string {
    switch {
    case s.mode!=.Edit:               return "A network game starts from Edit"
    case !s.has_project:              return "A network game needs a project"
    case s.build.phase==.Running || s.build.reload: return "A build is running; wait for it"
    }
    return ""
}

@(private)
serve :: proc(s:^editor.Session,n:^Net_Play) -> string {
    if why:=network_start_refusal(s);why!="" {return why}
    if editor.live_guest(s) && (n.setup.server==.Dedicated || n.setup.online>0) {return editor.LIVE_PLAYER_REFUSED}
    editor.tools_release(s)
    history.edits_commit(s.edits,editor.edited_world(s),s.selection)
    // Its players read the files.
    editor.files_flush(s,true)
    if error:=editor.document_write(s,editor.play_copy_file(s,editor.PLAY_SCENE),false);error!=.None {
        return fmt.tprintf("The scene could not be copied: %s",editor.document_error_text(error))
    }
    port,refused:=net_play_port(s)
    if port==0 {return refused}
    when !crypto.HAS_RAND_BYTES {return "The game could not start: this system gives no secure random bytes to seal the network with"}
    game:=n.setup
    n.role,n.port,n.serial=.Server,port,u32(platform.clock_ns()>>10)|1
    n.reason={}
    n.phase=game.server==.Dedicated || game.online>0?.Waiting:.Running
    editor.player_processes_reserve(s,game.players,game.online)
    if game.server==.Dedicated {
        if error:=dedicated_start(s,n);error!="" {
            net_play_end(s,n,"")
            return error
        }
    } else if !editor.play_start(s,players=game.players) {
        net_play_end(s,n,"")
        return "The game could not start"
    }
    // Guests of the session reach the server through the router, as the session.
    if editor.collab_hosting(s) {n.mapping_on=transport.mapping_start(&n.mapping,u16(n.port))}
    log.infof("network game: %s server on port %d with %d players",game.server==.Dedicated?"dedicated":"listen",n.port,game.players+game.online)
    return ""
}

// A guest joins the game the host serves. Returns why it could not.
@(private)
join :: proc(s:^editor.Session,n:^Net_Play) -> string {
    if n.phase!=.Idle {return "A network game is running; stop it first"}
    if why:=network_start_refusal(s);why!="" {return why}
    _,game,serves,_:=host_game(s)
    if !serves {return "The host does not serve a game"}
    n.role,n.serial=.Client,game
    n.reason={}
    n.phase=.Waiting
    return ""
}

@(private)
host_game :: proc(s:^editor.Session) -> (invite:wire.Invitation,game:u32,ok,reachable:bool) {
    offer,at,offered:=editor.collab_host_offer(s)
    if !offered {return}
    return net_play_offer_read(offer,at)
}

// The game of an offer, by the addresses the host gave and the one where this
// guest reaches it, at the port of the game: none while Kai carries the session.
@(private)
net_play_offer_read :: proc(offer:[]u8,at:transport.Address) -> (invite:wire.Invitation,game:u32,ok,reachable:bool) {
    if len(offer)<NET_PLAY_OFFER {return}
    game,_=endian.get_u32(offer[0:4],.Little)
    if game==0 {return}
    reachable=offer[4]==0
    error:wire.Invite_Error
    invite,error=wire.invite_decode(string(offer[5:NET_PLAY_OFFER]))
    if error!=.None {return {},game,false,reachable}
    at:=at
    at.port=max(invite.lan.port,invite.ipv6.port)
    switch {
    case at.kind==.None || at.port==0:
    case at.kind==.IP6: invite.ipv6=at
    case !transport.address_global(at): invite.lan=at
    case invite.public.kind==.None: invite.public=at
    }
    return invite,game,true,reachable
}

// Missing presence can mean a busy host. Only a changed offer or the end
// of the session says its game is gone.
@(private)
host_still_serving :: proc(s:^editor.Session,n:^Net_Play) -> bool {
    joined,heard:=editor.collab_host_heard(s)
    if !heard {return joined}
    offer,_,offered:=editor.collab_host_offer(s)
    if !offered || len(offer)<NET_PLAY_OFFER {return false}
    game,_:=endian.get_u32(offer[0:4],.Little)
    return game==n.serial
}

// What the session tells its guests of the game this editor serves.
@(private)
net_play_offer :: proc(s:^editor.Session,out:[]u8) -> int {
    n:=net_play_of(s)
    if !net_play_serving(n) || n.invite.secret==0 || len(out)<NET_PLAY_OFFER {return 0}
    status:transport.Port_Mapping_Status
    if n.mapping_on {status=transport.mapping_poll(&n.mapping)}
    if n.code_key!=n.invite || n.code_external!=status.external {
        n.code_key,n.code_external=n.invite,status.external
        copy(n.code[:],net_play_invite(n))
    }
    endian.put_u32(out[0:4],.Little,n.serial)
    out[4]=u8(status.phase==.Pending)
    copy(out[5:NET_PLAY_OFFER],n.code[:])
    return NET_PLAY_OFFER
}

@(private)
net_play_joined :: proc(s:^editor.Session) -> bool {
    n:=net_play_of(s)
    return n!=nil && n.phase!=.Idle && n.role==.Client
}

@(private)
net_play_game :: proc(s:^editor.Session) -> u32 {
    n:=net_play_of(s)
    return net_play_serving(n)?n.serial:0
}

// The scene is borrowed from the collaboration message for this call only.
@(private)
net_play_scene_arrived :: proc(s:^editor.Session,game:u32,snapshot:^asset.Asset) {
    n:=net_play_of(s)
    if n==nil || n.phase!=.Waiting || n.role!=.Client || n.serial!=game || n.connect=={} {return}
    if !host_still_serving(s,n) {
        net_play_end(s,n,"The host ended its game")
        return
    }
    if why:=network_start_refusal(s);why!="" {net_play_end(s,n,why);return}
    if snapshot==nil || !editor.play_start(s,players=1,snapshot=snapshot) {
        net_play_end(s,n,"The host's Play scene could not be opened")
        return
    }
    n.phase=.Running
}

// While a guest waits for the host it has no World yet.
@(private)
net_play_stop :: proc(s:^editor.Session) {
    n:=net_play_of(s)
    if n==nil || n.phase==.Idle {return}
    if editor.run_find(s,0)!=nil {editor.play_stop(s,true)} else {net_play_end(s,n,"")}
}

@(private)
net_play_finished :: proc(s:^editor.Session) {
    if n:=net_play_of(s);n!=nil && n.phase!=.Idle {net_play_end(s,n,"")}
}

@(private)
net_play_begin :: proc(s:^editor.Session,r:^editor.Run) -> bool {
    n:=net_play_of(s)
    if n==nil || n.phase==.Idle {return true}
    if n.role==.Client {
        if n.connect=={} || !session_open(s,r,{}) {return false}
        session:=host.app_world_storage(s.app,r.world,multiplayer.Net_Session)
        multiplayer.invite_give(session,n.connect)
        return true
    }
    if n.server.handle.pid!=0 {return client_open(s,r,net_play_loopback(n),n.setup.ping,new_player=true)}
    n.invite=serve_invited(s,r,n.port)
    return n.invite!={}
}

@(private)
net_play_poll :: proc(s:^editor.Session) {
    n:=net_play_of(s)
    if n==nil || n.phase==.Idle {return}
    if n.server.handle.pid!=0 && !dedicated_update(s,n) {return}
    if n.role==.Client {
        if !host_still_serving(s,n) {
            net_play_stop(s)
            net_play_reason(s,n,"The host ended its game")
            return
        }
        if n.phase==.Waiting {
            if n.connect!={} {return}
            invite,game,ok,reachable:=host_game(s)
            if reachable {
                if !ok || !editor.collab_play_scene(s,game) {
                    net_play_end(s,n,"The host's Play scene could not be requested")
                } else {n.connect=invite}
            }
            return
        }
    }
    r:=editor.run_find(s,0)
    if r!=nil {
        if why,failed:=session_failure(editor.run_ref(s,r),s.app);failed {
            what:=n.role==.Client?"The connection to the host ended":"The server could not open the network"
            if n.server.handle.pid!=0 {what="The first player disconnected"}
            reason:=why!=""?fmt.tprintf("%s: %s",what,why):what
            editor.play_stop(s,true)
            net_play_reason(s,n,reason)
            return
        }
    }
    if n.role==.Client {return}
    switch n.phase {
    case .Idle:
    case .Waiting:
        if r==nil {return}
        session:=host.app_world_storage(s.app,r.world,multiplayer.Net_Session)
        if session!=nil && session.status==.Connected {launch(s,n)}
    case .Running:
        // The game goes on without a player of another process; it ends with its server or P1.
        exits,count:=editor.player_processes_poll(s)
        for code in exits[:count] {
            if code==multiplayer.PLAYER_NET {editor.notify(s,"An online player could not join the server")}
        }
    }
}

@(private)
net_play_loopback :: proc(n:^Net_Play) -> string {
    return wire.invite_encode({lan=transport.address_ip4(127,0,0,1,n.port),key=n.invite},context.temp_allocator)
}

// Only extra interactive players need processes.
@(private)
launch :: proc(s:^editor.Session,n:^Net_Play) {
    file:=editor.play_copy_file(s,editor.PLAY_SCENE)
    args:=make([dynamic]string,context.temp_allocator)
    append(&args,"--project",s.project_root,"--scene",file,"--connect",net_play_loopback(n),"--players","1","--new-player")
    if n.setup.ping>0 {append(&args,"--latency",fmt.tprintf("%.1f",f64(n.setup.ping)/2))}
    if error:=editor.player_processes_open(s,args[:]);error!="" {
        editor.play_stop(s,true)
        net_play_reason(s,n,error)
        return
    }
    n.phase=.Running
}

@(private)
net_play_end :: proc(s:^editor.Session,n:^Net_Play,reason:string) {
    if n.role==.Server {editor.player_processes_close(s)}
    dedicated_close(&n.server)
    if n.mapping_on {transport.mapping_close(&n.mapping)}
    n.mapping_on=false
    n.phase,n.connect,n.serial,n.port=.Idle,{},0,0
    n.invite={}
    if reason!="" {net_play_reason(s,n,reason)}
}

@(private)
net_play_reason :: proc(s:^editor.Session,n:^Net_Play,reason:string) {
    base.text_set(n.reason[:],reason)
    log.warn(reason)
    editor.notify(s,reason)
}

// The phase as the bar says it.
@(private)
net_play_label :: proc(s:^editor.Session) -> string {
    n:=net_play_of(s)
    if n==nil {return ""}
    switch n.phase {
    case .Idle:     return ""
    case .Waiting:
        if n.server.handle.pid!=0 {return "Starting dedicated server..."}
        if n.role==.Server {return "Serving; opening the network..."}
        return n.connect=={}?"Waiting for the router of the host...":"Waiting for the scene..."
    case .Running:
        if n.role==.Client {return "Playing on the network"}
        if n.server.handle.pid!=0 {return "Playing on dedicated server"}
        if n.setup.online==0 {return editor.collab_hosting(s)?"Serving the session":"Listen server running"}
        return fmt.tprintf("Serving %d online %s",n.setup.online,n.setup.online==1?"player":"players")
    }
    return ""
}

// The players of Play and how they share it: the screen of this editor, or
// the network, where this editor has one and each other is a process that
// joins its game with the ping it simulates. Only a choice writes them.
@(private)
net_play_menu :: proc(s:^editor.Session) {
    n:=net_play_of(s)
    ctx:=s.gui.ctx
    if n==nil || ctx==nil || s.play_players==nil {return}
    network:=n.party.server!=.None
    total:=local_players(s)+(network?n.party.online:0)
    labels:=[editor.PLAYER_PROCESSES]string{"1","2","3","4"}
    if chosen:=editor.menu_choices(s,ui.id(ctx,"multiplayer.run_players"),"Players",labels[:],clamp(total,1,len(labels))-1);chosen>=0 {
        if network {s.play_players.players,n.party.online=1,chosen} else {s.play_players.players=chosen+1}
    }
    shares:=[2]string{"Split screen","Network"}
    if chosen:=editor.menu_choices(s,ui.id(ctx,"multiplayer.run_share"),"Players share",shares[:],network?1:0);chosen>=0 && (chosen==1)!=network {
        if chosen==1 {
            s.play_players.players,n.party.online,n.party.server=1,total-1,.Listen
        } else {
            s.play_players.players,n.party.online,n.party.server=total,0,.None
        }
    }
    if network {
        servers:=[2]string{"Listen","Dedicated"}
        if chosen:=editor.menu_choices(s,ui.id(ctx,"multiplayer.run_server"),"Server",servers[:],n.party.server==.Dedicated?1:0);chosen>=0 {
            n.party.server=chosen==1?.Dedicated:.Listen
        }
    }
    ping:=f64(n.party.ping)
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(30),padding={6,2,6,2},gap=8,align_y=.Center}) {
        ui.label(ctx,"Ping ms",ui.metric(ctx,"font_small"),network?ui.tone(ctx,"text"):ui.tone(ctx,"text_faint"),0)
        if ui.number_field(ctx,ui.id(ctx,"multiplayer.run_ping"),&ping,{width=ui.fixed(98),min=0,max=1000,has_min=true,has_max=true,decimals=0,speed=1,disabled=!network}).changed {n.party.ping=int(ping)}
    }
    editor.play_devices_menu(s,total)
}

// A guest: join the game the host offers, or leave the one it plays.
@(private)
net_play_host_menu :: proc(s:^editor.Session,offered:bool) {
    n:=net_play_of(s)
    ctx:=s.gui.ctx
    if n==nil || ctx==nil {return}
    if n.phase!=.Idle && n.role==.Client {
        if ui.menu_item(ctx,ui.id(ctx,"leave"),"Leave game",{icon=.Stop}) {editor.command_run(s,"stop")}
    } else if ui.menu_item(ctx,ui.id(ctx,"join"),"Join game",{icon=ui.icon_user(u8(editor.User_Icon.Connection)),disabled=!offered || n.phase!=.Idle}) {
        editor.command_call(s,"play.join","{}")
    }
}

// A run whose game is paused keeps its connections.
@(private)
net_play_pump :: proc(w:core.World_Ref,app:^host.App) {
    if session:=host.app_world_storage(app,w.data,multiplayer.Net_Session);session!=nil {multiplayer.pump(session,w,app)}
}

// A client acts on its input as late as the server will.
@(private)
net_play_input_delay :: proc(w:core.World_Ref,app:^host.App) -> int {
    session:=host.app_world_storage(app,w.data,multiplayer.Net_Session)
    if session==nil || !session.host_ready || session.mode!=.Client {return 0}
    return int(wire.clock_state(&session.host).input_delay)
}

// A turn plays on the network inside the editor: its run serves the game and
// a run per online player joins it, each a World with its own session, which
// advance together with play.step. They wait long for each other: a turn
// advances them only when it asks.
@(private)
net_play_turn :: proc(s:^editor.Session,r:^editor.Run,online,ping:int) -> string {
    port,refused:=net_play_port(s)
    if port==0 {return refused}
    when !crypto.HAS_RAND_BYTES {return "The game could not start: this system gives no secure random bytes to seal the network with"}
    key:=serve_invited(s,r,port)
    if key=={} {return "The server invitation could not be created"}
    code:=wire.invite_encode({lan=transport.address_ip4(127,0,0,1,port),key=key},context.temp_allocator)
    for player in 1..=online {
        client:=editor.run_create(s,r.owner,player,1)
        if client==nil {return "There is no room for another run"}
        if !client_open(s,client,code,ping,new_player=true) {return "The client could not join the server"}
    }
    log.infof("network game of an agent: a run serves on port %d with %d online",port,online)
    return ""
}

// The server of run r serves with the key of an invitation made here, which goes
// straight to its session, never to a storage of a World; what its code carries.
@(private)
serve_invited :: proc(s:^editor.Session,r:^editor.Run,port:int) -> (carried:wire.Invite_Key) {
    key,made:=wire.invite_key()
    defer crypto.zero_explicit(&key,size_of(key))
    session:=host.app_world_storage(s.app,r.world,multiplayer.Net_Session)
    if !made || session==nil || !session_open(s,r,{server=true,port=port,invite=true}) {return}
    multiplayer.invite_give(session,{key=key})
    return {public=key.public,secret=key.secret}
}

// Additional loopback clients each need a unique player.
@(private)
client_open :: proc(s:^editor.Session,r:^editor.Run,code:string,ping:int,new_player:=false) -> bool {
    request:=multiplayer.Open_Request{latency=f64(ping)/2000,new_player=new_player}
    if code=="" || !base.text_set(request.connect[:],code) {return false}
    return session_open(s,r,request)
}

@(private)
session_open :: proc(s:^editor.Session,r:^editor.Run,request:multiplayer.Open_Request) -> bool {
    wanted:=core.world_storage_of(editor.run_ref(s,r),multiplayer.Session_Request)
    if wanted==nil || host.app_world_storage(s.app,r.world,multiplayer.Net_Session)==nil {return false}
    wanted^={open=request}
    if r.owner!=0 {wanted.open.stepped,wanted.open.timeout=true,NET_PLAY_STEPPED_TIMEOUT}
    return true
}

// The session of a run ended or did not open, and why.
@(private)
session_failure :: proc(w:core.World_Ref,app:^host.App) -> (reason:string,failed:bool) {
    session:=host.app_world_storage(app,w.data,multiplayer.Net_Session)
    if session==nil || session.status!=.Disconnected {return}
    return session.reason_text,true
}

// The first port, from that of the game (Net_Settings.port), that nothing
// holds; 0 and why without one.
@(private)
net_play_port :: proc(s:^editor.Session) -> (port:int,refused:string) {
    settings:multiplayer.Net_Settings
    if s.edit_world!=nil {
        if stored:=core.world_storage_of(core.world_ref(s.edit_world,s.info),multiplayer.Net_Settings);stored!=nil {settings=stored^}
    }
    first,valid:=multiplayer.settings_port(settings)
    if !valid {return 0,fmt.tprintf("Net_Settings.port %d is not a UDP port; give it one from 1 to 65535, or 0 for %d",settings.port,multiplayer.DEFAULT_PORT)}
    for candidate in first..<min(first+NET_PLAY_PORTS,65536) {
        u:transport.Udp
        if transport.udp_open_any(&u,candidate) {
            transport.udp_close(&u)
            return candidate,""
        }
    }
    return 0,"No port is free for the server"
}

// The code players outside the editor join the game this editor serves with.
@(private)
net_play_invite :: proc(n:^Net_Play) -> string {
    return wire.invite_encode(wire.invite_make(n.invite,n.port,n.mapping_on?&n.mapping:nil),context.temp_allocator)
}
