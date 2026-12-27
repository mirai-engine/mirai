package editor

import "base:runtime"
import "core:crypto"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:asset"
import "mirai:core"
import "mirai:editor/history"
import scene "mirai:engine/scene"
import "mirai:host"
import vcs "mirai:kai"
import "mirai:kai/remote"
import wire "mirai:net"
import gpu "mirai:render"
import "mirai:std/base"
import mm "mirai:std/math"
import "mirai:std/serial"
import "mirai:store"
import "mirai:transport"
import "mirai:ui"

// Collaboration: several editors share the scene of one of them. The host
// owns the file and orders the edits; a guest receives the whole scene when
// it enters and keeps its own copy in memory. What travels is what the
// journal of the document (journal.odin) says changed since the others were
// told, by component and entity, identified by Id: the fields of every row
// that changed (its Entity fields as Ids), the whole row when it is new to
// the others, whether it turned off or on, and the Ids of the rows that went.
// Whoever receives it writes those fields alone: two ends that change
// different fields of a row both keep theirs. A guest sends what it edited to
// the host, which applies it, and sends it to everybody, the sender included,
// so the ends converge to the order of the host, which decides a field two
// of them changed. Edits made by others do not enter the history of undo.
// Each end also sends its camera and selection at 12 Hz, which the others
// draw as avatars and outlines: selecting holds nothing.
//
// A session is one of a repository of the project's Kai team: its members
// with a role of their own in it see and join it, through the team's server,
// which introduces each guest to the host (collab_project.odin). A guest
// that cannot reach the host over UDP can send its sealed datagrams through
// the same server. A guest builds the host's published
// revision in a separate directory, and files edited in the session
// travel as chunks of the stores (collab_chunks.odin).

COLLAB_PORT :: 7950 // a host's, unless another is asked; taken, the system gives another
COLLAB_VERSION :: 19 // of the messages: an editor of another one has another version of the project
COLLAB_PEERS :: 8
COLLAB_NAME_BYTES :: 32
COLLAB_SELECTION :: 16
COLLAB_PRESENCE_INTERVAL :: 1.0/12
COLLAB_EDIT_INTERVAL :: 1.0/30
COLLAB_PRESENCE_SEEN :: 3.0 // seconds
COLLAB_SCENE_BYTES :: 1<<30   // only the host sends snapshots or a frozen game
COLLAB_EDIT_BYTES :: 64<<20   // a single editor gesture
COLLAB_CONTROL_BYTES :: 16<<10 // roster, presence, markers and short requests
COLLAB_HELLO_BYTES :: 256     // a Hello a host keeps while it waits to admit its sender
COLLAB_HELLO_TIMEOUT :: 10.0
COLLAB_PLAYING :: u8(1) // presence: inside a Play or a Simulate of its own
COLLAB_SERVING :: u8(2) // presence: serves the game of a plugin, whose offer follows
COLLAB_JOINED :: u8(4)  // presence: a guest that plays the game the host serves
COLLAB_OFFER_BYTES :: 104 // what the presence of the host carries of the game it serves (Play_Provider.offer)

Collab_Role :: enum u8 {None,Host,Guest}
// Connecting: a guest asks the team's server for its host. Updating: the host backs up
// its working copy and opens the session, or the guest stands on the host's revision.
Collab_Phase :: enum u8 {Idle,Connecting,Updating,Syncing,Joined,Ended}

Collab_Error :: enum u8 {
    None,
    Busy,        // a session is open
    Agents,
    Playing,
    No_Team,      // the project is no repository of a Kai team
    Transport,   // the port could not be opened
    No_Assets,
    No_Random,   // the system gives no secure random bytes, which the session is sealed with
    No_Store,    // the editor has no store, where the files of the session travel through
    No_Project,  // the editor has no project to share or to join into
    Build,
    Working,     // the working copy could not be recorded
    Conflicts,
    Reopen,
}

collab_error_text :: proc(error:Collab_Error) -> string {
    switch error {
    case .None:      return ""
    case .Busy:      return "a session is open; leave it first"
    case .Agents:    return "Wait for the agents working on this document to finish before hosting or joining"
    case .Playing:   return "a game is playing; stop it first"
    case .No_Team:    return "the project is no repository of a Kai team: publish it to one first (Kai tab)"
    case .Transport: return "the port could not be opened"
    case .No_Assets: return "the project has no assets folder"
    case .No_Random: return "this system gives no secure random bytes to seal the session with"
    case .No_Store:  return "the editor has no store, which the files of the session travel through: start it with --store <folder>"
    case .No_Project: return "the editor has no project: open the repository's"
    case .Working:   return "Save your work and finish any pending operation before joining"
    case .Conflicts: return "Resolve the Kai conflicts before sharing this project"
    case .Build:     return "Build the project before hosting a session"
    case .Reopen:    return "The device, repository or project code changed during the restart"
    }
    return ""
}

@(private)
Collab_Message :: enum u8 {
    Hello=1,Welcome,Snapshot,Ready,Edit,Presence,Roster,
    Play_Scene_Request,Play_Scene,           // the scene of a game of the host on the network (collab_play.odin)
    Agents,                                            // the agents of an editor (collab_agents.odin)
    Ping,                                              // a point of the scene an editor pinged (collab_ping.odin)
    File,                                              // an asset file an editor changed, by its address (collab_files.odin)
    Project,                                           // the revision the host stands on now (collab_project.odin)
    File_Inline,                                       // an asset file of an edit still open, with its bytes (collab_files.odin)
    Proposal,Proposal_Answer,                          // files a guest proposes and the host's answer (collab_proposals.odin)
}

// Set: the whole row, for whoever has none. Fields: runs of bytes of a row,
// each its offset and its size as u16 and then its bytes. Turn: one byte, 1
// when the component is turned off by itself.
@(private)
Collab_Op :: enum u8 {Set=1,Remove,Turn,Fields}

@(private)
Collab_Peer :: struct {
    snapshot:u64, // sequence on this reliable connection; only its last Ready enables editing
    obsolete:bool, // connected to the build being replaced
    behind:bool,   // the host: joined on the previous build of this World layout until its next Hello names the current one
    used,joined:bool,    // used: connected; joined: has the scene
    connection:wire.Connection,
    name:[COLLAB_NAME_BYTES]u8,
    name_length:int,
    client:u64,          // Collab.client of the editor
    key:vcs.Key,         // the host: the device key it proved (collab_authorize), its changes are recorded under
    role:vcs.Role,       // the host: its role in the repository; one that only reads edits nothing
    admitted:bool,       // the host: its key is one the server introduced; until then nothing of it is read
    node:transport.Key,  // the host: its key of the session
    hello:[dynamic]u8,   // the host: its Hello, while it waits to be admitted
    orbit:Orbit,
    has_pose:bool,
    playing:bool,        // is inside a Play or a Simulate of their own
    serving:bool,        // serves the game of a plugin, as its offer says
    in_game:bool,        // plays the game the host serves
    offer:[COLLAB_OFFER_BYTES]u8,
    offer_size:int,
    seen:f64,
    selection:[COLLAB_SELECTION]base.Entity_Id,
    selection_count:int,
    agents:Collab_Agents,
    incoming:[dynamic]u8, // a message it sends, as its pieces arrive (wire.Command.more)
    out:[dynamic][]u8,   // reliable messages not sent yet
    head:int,
    sent:int,            // bytes of out[head] the channel took
    chunks:Collab_Chunk_Peer, // its side of the chunks of files (collab_chunks.odin)
    connected_at:f64,
}

@(private)
collab_editor_peer :: proc(peer:^Collab_Peer) -> bool {
    return peer.used && !peer.obsolete && (peer.joined || peer.client!=0)
}

@(private)
collab_peer_relayed :: proc(st:^Collab_State,peer:^Collab_Peer) -> bool {
    stats,ok:=wire.connection_stats(&st.host,peer.connection)
    return ok && stats.relayed
}

// What a component needs to travel: its size, the fields a scene saves of it, the transient bytes that stay local and its Entity fields.
@(private)
Collab_Table :: struct {
    used:bool,
    size:int,
    hash:u64,
    fields:[][2]int,
    transient:[][2]int,
    entities:[]uintptr,
}

// A row of the document, and what the others were told of it.
@(private)
Collab_Key :: struct {table:i32,entity:core.Entity}
@(private)
Collab_Told :: struct {
    id:base.Entity_Id,
    present,off:bool,
    value:int, // where its bytes as they were told are in told_values, when present
}
// A row by its Id. An entity made again under its Id (an operation of prefabs
// replaces the World) keeps it: the rows of its old handle do not remove it.
@(private)
Collab_Row :: struct {table:i32,id:base.Entity_Id}

@(private)
Collab_Ops :: struct {
    head,body,tail:serial.Writer, // sets of Ids first, then everything else, removals of Ids last
    count:int,
}

@(private)
Collab_State :: struct {
    role:Collab_Role,
    phase:Collab_Phase,
    reason:string,
    udp:transport.Udp,
    host:wire.Host,
    mapping:transport.Port_Mapping,
    mapping_on:bool,
    coordinated:bool, // the endpoint was told of the team's server (collab_coordinate)
    port:int,
    pair:transport.Key_Pair, // this end's key of the session
    link:^Collab_Link,   // the thread that speaks with the team's server (collab_project.odin)
    server_key:vcs.Key,
    repo:vcs.Repo_Id,
    revision:vcs.Revision, // what the host hosts at, the guest stands on
    host_key:vcs.Key,    // the host's Kai device, pinned for this session
    role_in_repo:vcs.Role, // a guest: its own role in the repository
    code:store.Hash,     // content digest of the sources of the loaded build
    at:transport.Address, // a guest: the host there too, besides where the server says (a test's network)
    self:u8,
    peers:[COLLAB_PEERS]Collab_Peer,
    layout:u32,
    world:u64,           // core.world_layout_hash of the loaded build
    kept:bool,           // a guest: the host keeps this connection while the guest builds revision
    built_late:bool,     // the host: wait for the previous revision or a settled workspace
    publish_at:time.Tick, // the host: when its last build began to go up
    publish_ms:f64,      // and how long that paused the session's traffic
    tables:[]Collab_Table,
    cursor:u64,                         // in the changes of the journal of the document
    told:map[Collab_Key]Collab_Told,    // the rows of edits not in the journal yet, as the others were told them
    told_values:[dynamic]u8,
    crossed:map[Collab_Row]struct{},    // a guest: the rows other ends wrote while edits of its own were on their way to the host
    by_hash:map[u64]int,
    epoch:u64,            // of the history of the document being shared
    presence_at,edit_at:f64,
    sent_edits,received_edits,sent_ops,received_ops:u64,
    echoed_edits:u64,     // a guest: its Edit messages the host sent back
    figures:[COLLAB_PEERS]Presence, // of the others, by their place in peers
    agent_figures:[COLLAB_PEERS][COLLAB_AGENTS]Presence, // of their agents
    agents_key:u64,  // of the agents of this end as last sent
    agents_at:f64,
    files_out:[dynamic]string, // asset files changed here since the last update, by their paths in the registry
    changed_files:map[string]bool, // the host: touched since the shared revision, true for removals
    applying_file:bool,        // a file of another end is being put: its change is not this end's
    fetches:[dynamic]Collab_Fetch, // files of other ends whose chunks are being fetched
    served:map[store.Hash]struct{}, // the chunks of files this end told of, which it serves
    chunk_ids:u32,     // the last Get this end sent
    virtual:bool,      // on the network of a test, whose clock is now
    now:f64,
    started:f64,
    // The host: what the server said of its guests' roles, and the revisions it offered.
    roles_seen:u64,
    asked:vcs.Revision,
    connect_asked:bool,
    rebound:bool, // guest: already tried a second source port for this handshake
    build_pending:bool,
    live:Live_Proposals, // files guests propose to the host (collab_proposals.odin)
}

@(storage)
Collab :: struct {
    state:^Collab_State,
    pending:^Collab_Link,
    scroll:[2]f32,
    failure:[256]u8,
    // The fields of the Session popup.
    name:[COLLAB_NAME_BYTES]u8,
    name_length:int,
    error:Collab_Error,
    client:u64,   // who this editor is in every session: one that joins again takes its place back
    pings:[COLLAB_PEERS]Collab_Ping, // the last of each editor, by its place in the session; this one alone is 0
    invites:Collab_Invites, // between members of the project's Kai team (collab_invites.odin)
    asked:Collab_Asked,     // what --share or --join asked, until the project's team is known
}

@(private)
collab_of :: proc(s:^Session) -> ^Collab {
    if s.editor_world==nil {return nil}
    return core.world_storage_of(core.world_ref(s.editor_world,s.info,.Editor),Collab)
}

// Who this editor is, the same in every session it shares or joins.
@(private)
collab_client :: proc(c:^Collab) -> u64 {
    when crypto.HAS_RAND_BYTES {
        for c.client==0 {crypto.rand_bytes(mem.ptr_to_bytes(&c.client))}
    }
    return c.client
}

@(private)
collab_state :: proc(s:^Session) -> ^Collab_State {
    c:=collab_of(s)
    return c==nil?nil:c.state
}

// The clock of the session, in seconds.
@(private)
collab_now :: proc(st:^Collab_State) -> f64 {return st.virtual?st.now:wire.host_time(&st.host)}

collab_active :: proc(s:^Session) -> bool {
    st:=collab_state(s)
    return st!=nil && st.role!=.None && st.phase!=.Ended
}

// This editor shares its scene: its Play serves the game for the guests.
collab_hosting :: proc(s:^Session) -> bool {
    st:=collab_state(s)
    return st!=nil && st.role==.Host && st.phase==.Joined
}

// A guest cannot open another scene without leaving the session.
collab_can_open :: proc(s:^Session) -> bool {
    st:=collab_state(s)
    return !live_guest(s) && (st==nil || st.role!=.Guest)
}

// Project structure is fixed for the life of the shared build. Personal
// editor settings do not change that build.
@(private)
collab_can_configure :: proc(s:^Session) -> bool {
    c:=collab_of(s)
    return !live_guest(s) && !collab_active(s) && s.live_next==nil && (c==nil || c.pending==nil)
}

COLLAB_READ_ONLY :: "Only writers can edit the shared project."
COLLAB_NOT_READY :: "Wait for the live session to connect before editing."

@(private)
collab_edit_error :: proc(s:^Session) -> string {
    st:=collab_state(s)
    if st==nil || st.role!=.Guest {return live_guest(s)?COLLAB_NOT_READY:""}
    if st.phase!=.Joined {return COLLAB_NOT_READY}
    return st.role_in_repo<.Writer?COLLAB_READ_ONLY:""
}

collab_summary :: proc(s:^Session) -> string {
    st:=collab_state(s)
    if st==nil || st.role==.None {return "none"}
    switch st.role {
    case .None: return "none"
    case .Host: return "host preparing" if st.phase==.Updating else "host"
    case .Guest:
        switch st.phase {
        case .Idle:       return "guest"
        case .Connecting: return "guest connecting"
        case .Updating:   return "guest updating"
        case .Syncing:    return "guest syncing"
        case .Joined:     return "guest joined"
        case .Ended:      return "ended"
        }
    }
    return "none"
}

// ---------------------------------------------------------------- layout

// What two ends agree on to exchange operations: of each World table its
// name, its layout, whether a scene stores it and the fields it saves.
@(private)
collab_layout_hash :: proc(info:^core.World_Info) -> u32 {
    hash:=base.hash_combine(0x6d63,COLLAB_VERSION)
    for t in info.tables {
        if t.place!=.World {continue}
        hash=base.hash_combine(hash,base.name_hash(t.name))
        hash=base.hash_combine(hash,core.type_layout_hash(t.info))
        hash=base.hash_combine(hash,u64(t.derived))
        for field in history.saved_fields(info,t.info) {
            hash=base.hash_combine(base.hash_combine(hash,u64(field[0])),u64(field[1]))
        }
    }
    return u32(hash)~u32(hash>>32)
}

@(private)
collab_tables_build :: proc(s:^Session,st:^Collab_State) {
    st.tables=make([]Collab_Table,len(s.info.tables))
    st.by_hash=make(map[u64]int)
    st.told=make(map[Collab_Key]Collab_Told)
    st.crossed=make(map[Collab_Row]struct{})
    for &t,i in s.info.tables {
        if t.place!=.World || i>=len(s.edits.saved) || !s.edits.saved[i] {continue}
        size:=t.info.size
        ranges:=history.transient_ranges(s.info,t.info,context.allocator)
        offsets:=entity_offsets(t.info,context.allocator)
        st.tables[i]={used=true,size=size,hash=base.name_hash(t.name),fields=history.saved_fields(s.info,t.info,context.allocator),transient=ranges,entities=offsets}
        st.by_hash[st.tables[i].hash]=i
    }
}

@(private)
collab_tables_free :: proc(st:^Collab_State) {
    for &t in st.tables {
        delete(t.fields);delete(t.transient);delete(t.entities)
    }
    delete(st.tables)
    delete(st.by_hash)
    delete(st.told)
    delete(st.told_values)
    delete(st.crossed)
    st.tables,st.by_hash,st.told,st.told_values,st.crossed=nil,nil,nil,nil,nil
}

// ---------------------------------------------------------------- start and end

@(private)
collab_name_set :: proc(s:^Session,name:string) {
    c:=collab_of(s)
    text:=strings.trim_space(name)
    if text=="" && c.name_length!=0 {return}
    if text=="" && s.kai!=nil && s.kai.team!=nil {text=strings.trim_space(s.kai.team.machine.name)}
    if text=="" {text="Editor"}
    c.name_length=kai_text_put(c.name[:COLLAB_NAME_BYTES-1],text)
    c.name[c.name_length]=0
}

@(private)
// link: the team and repository of the session. network: one of a test, on
// its clock (Collab_State.now); none: UDP on port.
collab_start :: proc(s:^Session,role:Collab_Role,port:int,name:string,link:remote.Link,network:=transport.Transport{}) -> (st:^Collab_State,error:Collab_Error) {
    c:=collab_of(s)
    if c.state!=nil && c.state.role!=.None && c.state.phase!=.Ended {return nil,.Busy}
    if !s.has_project {return nil,.No_Project}
    if s.app.assets==nil {return nil,.No_Assets}
    if s.store.root=="" {return nil,.No_Store}
    if s.mode!=.Edit {return nil,.Playing}
    if c.state!=nil {collab_destroy(s)}
    c.failure={}
    collab_name_set(s,name)
    st=new(Collab_State)
    st.role=role
    _,st.server_key,_=vcs.server_parse(link.server)
    st.repo=link.repo
    st.layout,st.world=collab_layout_hash(s.info),core.world_layout_hash(s.info)
    when !crypto.HAS_RAND_BYTES {
        free(st)
        return nil,.No_Random
    }
    st.pair=transport.key_pair()
    st.virtual=network.send!=nil
    udp:=&st.udp
    if role==.Guest && s.live!=nil {udp=&s.live.udp}
    if !st.virtual && !udp.open && !transport.udp_open(udp,transport.address_any6(role==.Host?port:0)) {
        free(st)
        return nil,.Transport
    }
    st.link=new(Collab_Link)
    // The server introduces the ends to each other, so they speak its protocol.
    desc:=wire.Host_Desc{
        mode=.Server if role==.Host else .Client,network=network if st.virtual else transport.udp_transport(udp),
        max_connections=COLLAB_PEERS-1,application=vcs.PROTOCOL,protocol_id=COLLAB_PROTOCOL,version=COLLAB_VERSION,
        channels=COLLAB_CHANNELS,identity=st.pair,
    }
    if role==.Host {desc.authorize={st.link,collab_authorize}}
    // Its network half runs on a thread of its own: an editor busy for a while
    // (generating the world of a game) keeps answering, and the session lives.
    if wire.host_init(&st.host,desc)!=.None || !st.virtual && !wire.worker_start(&st.host,udp) {
        wire.host_destroy(&st.host)
        if !st.virtual {transport.udp_close(&st.udp)}
        free(st.link)
        free(st)
        return nil,.Transport
    }
    collab_tables_build(s,st)
    st.epoch=s.edits.epoch
    st.port=int(udp.address.port)
    st.started=collab_now(st)
    c.state=st
    return st,.None
}

// A guest can only export a tree without conflict entries.
@(private)
collab_revision :: proc(s:^Session) -> (revision:vcs.Revision,error:Collab_Error) {
    w,message:=kai_prepare(s)
    if w==nil {
        notify(s,message)
        return {},.Working
    }
    if len(w.state.conflicts)!=0 {return {},.Conflicts}
    return vcs.repo_working(&w.repo),.None
}

// Hosts a session of the project's repository at the revision its working
// copy stands on, which goes up to the team's server first (as a backup: main
// stays where it is). port: 0 for COLLAB_PORT.
collab_host :: proc(s:^Session,port:int,name:string,network:=transport.Transport{},reopen:=Live_Reopen{}) -> Collab_Error {
    if ai_working_count(s)>0 {return .Agents}
    if collab_active(s) || live_guest(s) || collab_of(s).pending!=nil ||
       plugins_git_busy(s) || s.settings_project.unsaved || s.settings_unsaved && s.settings_layer==.Project {return .Busy}
    link,linked:=collab_link(s)
    if !linked {return .No_Team}
    if s.build==nil || build_busy(s.build) || s.build.reload || code_changed(s) {return .Build}
    code,ok:=live_code_hash(s.project_root)
    if !ok {return .Build}
    if reopen.device!={} && !live_reopen_matches(reopen,link,s.kai.team.machine.identity.key,code) {return .Reopen}
    revision,problem:=collab_revision(s)
    if problem!=.None {return problem}
    st,error:=collab_start(s,.Host,port>0?port:COLLAB_PORT,name,link,network)
    if error!=.None {return error}
    st.revision,st.asked,st.code=revision,revision,code
    st.host_key=s.kai.team.machine.identity.key
    if !live_reopen_restore(s,st,reopen.proposals) {
        collab_destroy(s)
        return .Reopen
    }
    st.phase=.Updating
    st.mapping_on=!st.virtual && transport.mapping_start(&st.mapping,u16(st.port))
    return .None
}

@(private)
collab_host_ready :: proc(s:^Session,st:^Collab_State) {
    st.phase=.Joined
    st.self=0
    c:=collab_of(s)
    st.peers[0]={used=true,joined=true}
    st.peers[0].name_length=copy(st.peers[0].name[:],string(c.name[:c.name_length]))
    st.peers[0].orbit=s.viewport.orbit
    collab_journal_reset(s,st)
}

// Download and build before changing the open project.
collab_join :: proc(s:^Session,host,name:string,at:=transport.Address{},network:=transport.Transport{}) -> Collab_Error {
    link,linked:=collab_link(s)
    if !linked || len(host)>len(Collab_Link{}.who) {return .No_Team}
    return collab_join_link(s,link,host,name,same_project=true,at=at,network=network)
}

// Joins a live session of link (same project or another team repository). When
// clone_folder is non-empty, pulls the repository locally there first, reusing
// all objects already in s.store.
collab_join_link :: proc(
    s:^Session,link:remote.Link,host,name:string,
    local_root:="",clone_folder:="",same_project:=false,
    at:=transport.Address{},network:=transport.Transport{},
) -> Collab_Error {
    if link.repo=={} || len(host)>len(Collab_Link{}.who) {return .No_Team}
    if collab_active(s) || live_guest(s) {return .Busy}
    if collab_state(s)!=nil {collab_destroy(s)}
    return live_prepare(s,link,host,name,at,network,local_root=local_root,clone_folder=clone_folder,same_project=same_project)
}

// A guest returns to the personal project after this frame.
collab_leave :: proc(s:^Session) {
    live_dispose(s.live_next)
    s.live_next=nil
    if c:=collab_of(s);c!=nil {
        live_cancel(c)
        c.asked={}
        c.failure={}
    }
    if live_guest(s) {s.live_return=true}
    st:=collab_state(s)
    if st==nil || st.role==.None {return}
    // End the guest's game before releasing the session assets it reads.
    if st.role==.Guest && collab_in_game(s) {play_plugin_stop(s)}
    collab_destroy(s)
}

// A guest that is out of its session forgets the files the session gave it:
// its own keep what they had.
@(private)
collab_guest_forget :: proc(s:^Session) {
    r:=files_registry(s)
    if r==nil {return}
    for path in assets_held(s) {
        if dropped,_:=asset.registry_memory_drop(r,path);dropped {host.app_asset_changed(s.app,path)}
    }
}

@(private)
collab_destroy :: proc(s:^Session,reason:=wire.Disconnect_Reason.Closed) {
    c:=collab_of(s)
    st:=c.state
    if st==nil {return}
    if st.mapping_on {transport.mapping_close(&st.mapping)}
    // Its authorize reads st.link, and it says goodbye through UDP.
    wire.host_destroy(&st.host,reason)
    if st.link!=nil {
        if st.link.thread!=nil {collab_link_free(st.link)} else {free(st.link)}
        st.link=nil
    }
    if !st.virtual {transport.udp_close(&st.udp)}
    for &peer in st.peers {collab_peer_free(&peer)}
    collab_files_free(st)
    for &f in st.fetches {collab_fetch_free(&f)}
    delete(st.fetches)
    delete(st.served)
    delete(st.reason,runtime.heap_allocator())
    collab_tables_free(st)
    live_proposals_free(&st.live)
    history.journal_reading(s.edits,false)
    for &tab in s.documents {history.journal_reading(&tab.edits,false)}
    guest:=st.role==.Guest
    free(st)
    c.state=nil
    if guest {collab_guest_forget(s)}
}

@(private)
collab_end :: proc(st:^Collab_State,reason:string) {
    if st.phase==.Ended {return}
    st.phase=.Ended
    st.reason=strings.clone(reason,runtime.heap_allocator())
    if st.link!=nil {sync.atomic_store(&st.link.stop,true)}
}

// The close of the editor.
@(private)
collab_close :: proc(s:^Session) {
    collab_leave(s)
    collab_destroy(s)
}

// A message of the session on a channel of a connection (wire.message_send).
@(private)
collab_send :: proc(st:^Collab_State,connection:wire.Connection,channel:int,data:[]u8,sent:^int=nil) -> wire.Error {
    return wire.message_send(&st.host,connection,channel,data,sent)
}

@(private)
collab_disconnect :: proc(st:^Collab_State,connection:wire.Connection,reason:wire.Disconnect_Reason) {
    wire.host_disconnect(&st.host,connection,reason)
}

// ---------------------------------------------------------------- writing messages

@(private)
collab_begin :: proc(w:^serial.Writer,kind:Collab_Message,capacity:=256) {
    serial.writer_init(w,capacity,context.temp_allocator)
    serial.write_scalar(w,u8(kind))
}

// A reliable message for a peer, in order after the ones before it.
@(private)
collab_queue :: proc(peer:^Collab_Peer,bytes:[]u8) {
    copy_bytes,_:=make([]u8,len(bytes))
    copy(copy_bytes,bytes)
    append(&peer.out,copy_bytes)
}

@(private)
collab_peer_free :: proc(peer:^Collab_Peer) {
    for message in peer.out[peer.head:] {delete(message)}
    delete(peer.out)
    delete(peer.incoming)
    delete(peer.hello)
    collab_chunk_peer_free(&peer.chunks)
    peer^={}
}

// The channel streams each message as its queue drains.
@(private)
collab_flush :: proc(st:^Collab_State,peer:^Collab_Peer) {
    for peer.head<len(peer.out) {
        message:=peer.out[peer.head]
        if collab_send(st,peer.connection,CONTROL_CHANNEL,message,&peer.sent)!=.None || peer.sent<len(message) {break}
        delete(message)
        peer.head+=1
        peer.sent=0
    }
    if peer.head>0 && peer.head==len(peer.out) {
        clear(&peer.out)
        peer.head=0
    }
}

// Sends to the host (a guest) or to every peer that has the scene or is getting it (the host).
@(private)
collab_broadcast :: proc(st:^Collab_State,bytes:[]u8,except:int=-1) {
    if st.role==.Guest {
        collab_queue(&st.peers[0],bytes)
        return
    }
    for &peer,i in st.peers {
        if i==0 || i==except || !collab_editor_peer(&peer) {continue}
        collab_queue(&peer,bytes)
    }
}

// The operations as a message of a kind: the kind, the author, the count and the operations.
@(private)
collab_ops_pack :: proc(ops:^Collab_Ops,kind:Collab_Message,author:u8) -> []u8 {
    m:serial.Writer
    collab_begin(&m,kind,16+ops.head.count+ops.body.count+ops.tail.count)
    serial.write_scalar(&m,author)
    serial.write_scalar(&m,u32(ops.count))
    serial.write_bytes(&m,serial.writer_bytes(&ops.head))
    serial.write_bytes(&m,serial.writer_bytes(&ops.body))
    serial.write_bytes(&m,serial.writer_bytes(&ops.tail))
    return serial.writer_bytes(&m)
}

// The name an editor of the session gave.
collab_peer_name :: proc(s:^Session,id:int) -> string {
    st:=collab_state(s)
    if st==nil || id<0 || id>=COLLAB_PEERS {return ""}
    peer:=&st.peers[id]
    return string(peer.name[:peer.name_length])
}

// ---------------------------------------------------------------- the loop

// Called every frame between frames, after the editor: network, edits, presence.
@(private)
collab_update :: proc(s:^Session) {
    // Only a session its host keeps goes on while the next build is prepared.
    if s.live_return || s.live_next!=nil && !collab_active(s) {return}
    collab_invites_poll(s)
    if c:=collab_of(s);c!=nil {
        collab_asked_poll(s,c)
        if c.pending!=nil {
            live_prepare_poll(s,c)
            if !collab_active(s) {return}
        }
    }
    if live_guest(s) && !collab_active(s) {s.live_return=true;return}
    st:=collab_state(s)
    if st==nil || st.role==.None {return}
    // The worker can still acknowledge edits after a failed host stops polling.
    // Release the transport once the last command has returned its buffers.
    defer if st.role==.Host && st.phase==.Ended {
        base.text_set(collab_of(s).failure[:],st.reason)
        notify(s,st.reason)
        collab_destroy(s)
    }
    if st.phase==.Ended {return}
    now:=collab_now(st)
    if st.role==.Host {collab_host_poll(s,st)} else {collab_guest_poll(s,st,now)}
    if st.phase!=.Ended {collab_coordinate(st)}
    // While a build is being published, the host has new code and still
    // advertises the previous revision. Compare Hellos only after both match.
    if st.phase==.Ended || st.role==.Host && st.phase==.Updating {return}
    if st.role==.Host && st.phase==.Joined {live_validation_poll(s,st)}
    live_drafts_poll(&st.live)
    for command in wire.host_poll(&st.host) {
        collab_command(s,st,command,now)
        if st.phase==.Ended {return}
    }
    // The scene of the document was replaced: the host shares the new one.
    if st.epoch!=s.edits.epoch {
        st.epoch=s.edits.epoch
        if st.role==.Host {
            collab_journal_reset(s,st)
            for &peer,i in st.peers {
                if i!=0 && collab_editor_peer(&peer) {collab_snapshot_send(s,st,&peer)}
            }
        } else if st.phase==.Joined && !collab_snapshot_loading(st) {
            collab_end(st,"the scene was replaced")
            return
        }
    }
    if st.phase==.Joined && now-st.edit_at>=COLLAB_EDIT_INTERVAL {
        st.edit_at=now
        collab_edits_send(s,st)
        collab_files_send(s,st)
    }
    if st.phase==.Joined {collab_files_poll(s,st)}
    collab_chunks_update(s,st)
    if st.phase==.Joined && now-st.presence_at>=COLLAB_PRESENCE_INTERVAL {
        st.presence_at=now
        collab_presence_send(s,st)
        collab_agents_send(s,st,now)
    }
    if st.role==.Guest && st.phase==.Syncing && now-st.peers[0].connected_at>COLLAB_HELLO_TIMEOUT {
        collab_end(st,"the host did not answer")
        return
    }
    for &peer,i in st.peers {
        // A connection the server never introduced is let go.
        if st.role==.Host && i>0 && peer.used && !peer.admitted && now-peer.connected_at>COLLAB_HELLO_TIMEOUT {
            collab_disconnect(st,peer.connection,.Unauthorized)
            collab_peer_free(&peer)
            continue
        }
        if peer.used && peer.connection!=0 || st.role==.Guest {collab_flush(st,&peer)}
    }
}

@(private)
collab_snapshot_loading :: proc(st:^Collab_State) -> bool {
    incoming:=st.peers[0].incoming[:]
    return st.role==.Guest && len(incoming)>0 && incoming[0]==u8(Collab_Message.Snapshot)
}

@(private)
collab_command :: proc(s:^Session,st:^Collab_State,command:wire.Command,now:f64) {
    switch command.kind {
    case .Connected:
        if st.role==.Guest {
            st.peers[0].used=true
            st.peers[0].connection=command.connection
            collab_hello(s,st)
        } else {
            slot:=-1
            for &peer,i in st.peers {
                if i>0 && !peer.used {slot=i;break}
            }
            if slot<0 {
                collab_disconnect(st,command.connection,.Denied_Full)
                return
            }
            st.peers[slot]={used=true,connection=command.connection,connected_at=now}
            collab_admit(s,st,slot,command.data,command.authorization,now)
        }
    case .Authorized:
        for &peer,i in st.peers {
            if i>0 && peer.used && peer.connection==command.connection {collab_admit(s,st,i,nil,command.authorization,now)}
        }
    case .Disconnected:
        if st.role==.Guest {
            reason:="the host left"
            #partial switch command.reason {
            case .Restart:
                if live_guest(s) && (st.phase==.Joined || st.phase==.Syncing) &&
                   command.connection!=0 && command.connection==st.peers[0].connection &&
                   s.live.host!={} && s.live.host==st.host_key && s.live.session!={} {
                    live_rejoin(s,st,{})
                    return
                }
            case .Denied_Version: reason="the project revision, code or World layout differs from the host. Join again with the same engine version"
            case .Denied_Full:    reason="the session is full"
            case .Timeout:        reason="the host stopped answering"
            case .Reliable_Overflow: reason="the connection could not keep up with what the session sends"
            case .Connect_Timeout:
                if collab_guest_rebind(s,st) {return}
                reason=COLLAB_UNREACHABLE
            case .Revoked:        reason="your role in the repository was taken away: the host let you go"
            case .Kicked:         reason="You now have read access. Join again to view the shared scene."
            case .Unauthorized:   reason="the host did not admit this device: it is a member with no role of its own in the repository"
            }
            if st.phase==.Joined || st.phase==.Syncing {live_disconnected(s,st)}
            collab_end(st,reason)
            return
        }
        for &peer,i in st.peers {
            if i>0 && peer.used && peer.connection==command.connection {
                collab_peer_free(&peer)
                collab_roster_send(st)
            }
        }
    case .Message:
        from:=-1
        if st.role==.Host {
            for &peer,i in st.peers {
                if i>0 && peer.used && peer.connection==command.connection {from=i;break}
            }
            if from<0 {return}
            // A guest's Hello may come before the server introduced it: kept, and read once it is admitted.
            if peer:=&st.peers[from];!peer.admitted {
                if int(command.channel)==CONTROL_CHANNEL && !command.more && len(peer.hello)==0 && len(command.data)>0 && len(command.data)<=COLLAB_HELLO_BYTES && command.data[0]==u8(Collab_Message.Hello) {
                    append(&peer.hello,..command.data)
                }
                return
            }
        }
        sender:=&st.peers[max(from,0)]
        if sender.obsolete {return}
        // Unreliable presence can arrive between two fragments of one reliable message.
        if int(command.channel)==PRESENCE_CHANNEL {
            if !command.more && len(command.data)>0 && command.data[0]==u8(Collab_Message.Presence) {
                collab_receive(s,st,from,command.data,now)
            }
            return
        }
        if int(command.channel)==CHUNK_CHANNEL {
            collab_chunk_message(s,st,from,command)
            return
        }
        message,whole:=collab_incoming(st,sender,command)
        if !whole {return}
        collab_receive(s,st,from,message,now)
        if st.phase!=.Ended {
            if cap(sender.incoming)>COLLAB_INLINE_MAX {delete(sender.incoming);sender.incoming=nil}
            else {clear(&sender.incoming)}
        }
    case .Object_Created,.Object_Updated,.Object_Destroyed,.Role_Changed,.Event,.Input,.Authority_Requested,.Authority_Changed:
    }
}

// The host admits a connection as authorize said of it: identity, the key
// of the session it proved (the data of Connected), or none to keep it.
@(private)
collab_admit :: proc(s:^Session,st:^Collab_State,from:int,identity:[]u8,authorization:wire.Authorization,now:f64) {
    peer:=&st.peers[from]
    peer.admitted=authorization.verdict==.Accept
    if identity!=nil {peer.node={};copy(peer.node[:],identity)}
    if key,role,found:=collab_guest_of(st.link,peer.node);found {peer.key,peer.role=key,role}
    if peer.admitted && len(peer.hello)>0 {
        hello:=peer.hello
        peer.hello=nil
        defer delete(hello)
        collab_receive(s,st,from,hello[:],now)
    }
}


// Check the first byte of the whole message, including on subsequent pieces.
@(private)
collab_message_limit :: proc(st:^Collab_State,peer:^Collab_Peer,kind:Collab_Message) -> int {
    if st.role==.Host && !collab_writes(peer) {return COLLAB_CONTROL_BYTES}
    #partial switch kind {
    case .Snapshot,.Play_Scene: if st.role==.Guest {return COLLAB_SCENE_BYTES}
    case .Edit: return COLLAB_EDIT_BYTES
    case .File_Inline: return COLLAB_INLINE_MAX+COLLAB_CONTROL_BYTES
    case .Proposal: if st.role==.Host {return LIVE_MESSAGE_BYTES}
    }
    return COLLAB_CONTROL_BYTES
}

@(private)
collab_incoming :: proc(st:^Collab_State,sender:^Collab_Peer,command:wire.Command) -> (message:[]u8,whole:bool) {
    if len(command.data)==0 && len(sender.incoming)==0 {return}
    first:=sender.incoming[0] if len(sender.incoming)>0 else command.data[0]
    limit:=collab_message_limit(st,sender,Collab_Message(first))
    if len(command.data)<=limit-len(sender.incoming) {
        if len(sender.incoming)==0 && !command.more {return command.data,true}
        if _,e:=append(&sender.incoming,..command.data);e==nil {
            if st.phase==.Syncing && len(command.data)>0 && collab_snapshot_loading(st) {sender.connected_at=collab_now(st)}
            return sender.incoming[:],!command.more
        }
    }
    if st.role==.Guest {collab_end(st,"The session message is too large or could not be received");return}
    collab_disconnect(st,command.connection,.Protocol_Error)
    collab_peer_free(sender)
    collab_roster_send(st)
    return
}

@(private)
collab_receive :: proc(s:^Session,st:^Collab_State,from:int,data:[]u8,now:f64) {
    if len(data)==0 {return}
    r:=serial.reader_init(data)
    kind:=Collab_Message(serial.read_u8(&r))
    switch kind {
    case .Hello:
        if st.role!=.Host || from<=0 || from>=COLLAB_PEERS {return}
        sender:=&st.peers[from]
        if !sender.admitted || sender.key=={} || sender.role<.Reader || sender.client!=0 && !sender.behind {return}
        layout:=serial.read_u32(&r)
        revision:=serial.read_bytes(&r,len(st.revision))
        code:=serial.read_bytes(&r,len(st.code))
        name:=serial.read_string(&r)
        client:=serial.read_u64(&r)
        if r.failed || client==0 {return}
        if sender.behind {
            // A kept guest loaded a build. An earlier one than this stays behind:
            // the revision it was told since is on its way.
            if client!=sender.client || st.phase!=.Joined || string(revision)!=string(st.revision[:]) {return}
            if layout!=st.layout || string(code)!=string(st.code[:]) {
                collab_disconnect(st,sender.connection,.Denied_Version)
                collab_peer_free(sender)
                collab_roster_send(st)
                return
            }
            sender.behind=false
            return
        }
        if st.revision!={} && string(revision)!=string(st.revision[:]) {
            // The host advanced between the server introduction and Hello.
            // The guest must rebuild before it may receive the scene.
            sender.obsolete=true
            collab_project_send(sender,st.revision)
            return
        }
        if layout!=st.layout || string(revision)!=string(st.revision[:]) || string(code)!=string(st.code[:]) || st.phase!=.Joined {
            collab_disconnect(st,st.peers[from].connection,.Denied_Version)
            return
        }
        // An editor that joins again takes its place back, with its color:
        // the connection it left behind goes, and with it what it selected.
        from:=from
        for &other,i in st.peers {
            if i==0 || i==from || !other.used || other.client!=client {continue}
            if other.key!=sender.key {
                sender.obsolete=true
                collab_disconnect(st,sender.connection,.Unauthorized)
                return
            }
            collab_disconnect(st,other.connection,.Replaced)
            collab_peer_free(&other)
            other=st.peers[from]
            st.peers[from]={}
            from=i
            break
        }
        peer:=&st.peers[from]
        peer.client=client
        inv:=&collab_of(s).invites
        for &offer,i in inv.invited[:inv.invited_count] {
            if offer.key!=peer.key {continue}
            inv.invited_count-=1
            offer=inv.invited[inv.invited_count]
            break
        }
        peer.name_length=copy(peer.name[:COLLAB_NAME_BYTES-1],name)
        collab_welcome(peer,from)
        if collab_snapshot_send(s,st,peer) {collab_files_join(s,st,peer)}
    case .Welcome:
        if st.role!=.Guest {return}
        id:=serial.read_u8(&r)
        role:=serial.read_u8(&r)
        if r.failed || id==0 || id>=COLLAB_PEERS || role<u8(vcs.Role.Reader) ||
           role>u8(max(vcs.Role)) || st.phase==.Joined && id!=st.self {
            collab_end(st,"The host sent an invalid session identity")
            return
        }
        st.self,st.role_in_repo=id,vcs.Role(role)
    case .Snapshot:
        if st.role!=.Guest {return}
        sequence:=serial.read_u64(&r)
        if r.failed || !collab_snapshot_load(s,st,data[9:]) {
            collab_end(st,"the scene of the host could not be opened")
            return
        }
        st.phase=.Joined
        if l:=s.live;l!=nil && l.timing.total_ms==0 {
            t:=&l.timing
            t.sync_ms=live_stage_ms(l)
            t.total_ms=time.duration_milliseconds(time.tick_diff(l.started,l.stage))
            // A session kept through the build ended only at the switch.
            t.interrupted_ms=l.kept?t.switch_ms+t.sync_ms:t.total_ms
        }
        reply:serial.Writer
        collab_begin(&reply,.Ready,9)
        serial.write_scalar(&reply,sequence)
        collab_queue(&st.peers[0],serial.writer_bytes(&reply))
    case .Ready:
        if st.role!=.Host || from<0 || st.peers[from].client==0 {return}
        sequence:=serial.read_u64(&r)
        if r.failed || sequence!=st.peers[from].snapshot || st.phase!=.Joined || st.peers[from].obsolete {return}
        st.peers[from].joined=true
        live_reopen_confirm(st,from)
        collab_roster_send(st)
    case .Edit:
        if len(data)<6 || data[1]>=COLLAB_PEERS {return}
        if st.role==.Host {
            if from<=0 || int(data[1])!=from || !collab_writes(&st.peers[from]) {return}
        }
        if st.role==.Guest && st.phase!=.Joined {return}
        own:=st.role==.Guest && data[1]==st.self
        if own {st.echoed_edits+=1}
        // What this end edited goes before what it applies, so the edits of the others are not taken for its own.
        collab_edits_send(s,st)
        collab_edit_apply(s,st,data,own)
        // The host sends what a guest edited to everybody, the sender included, and records who changed it.
        if st.role==.Host {
            collab_broadcast(st,data)
            kai_coauthor(s,st.peers[from].key)
        }
        st.received_edits+=1
    case .Presence:
        id:=int(serial.read_u8(&r))
        orbit:Orbit
        orbit.target.x=serial.read_f32(&r);orbit.target.y=serial.read_f32(&r);orbit.target.z=serial.read_f32(&r)
        orbit.yaw=serial.read_f32(&r);orbit.pitch=serial.read_f32(&r);orbit.distance=serial.read_f32(&r)
        count:=int(serial.read_u8(&r))
        if r.failed || id>=COLLAB_PEERS || id==int(st.self) || count>COLLAB_SELECTION {return}
        if st.role==.Host && id!=from {return}
        peer:=&st.peers[id]
        orbit_sanitize(&orbit)
        peer.orbit,peer.has_pose,peer.seen=orbit,true,now
        peer.selection_count=0
        for _ in 0..<count {
            value:=base.Entity_Id(serial.read_u64(&r))
            if r.failed {break}
            peer.selection[peer.selection_count]=value
            peer.selection_count+=1
        }
        state:=serial.read_u8(&r)
        peer.playing=!r.failed && state&COLLAB_PLAYING!=0
        peer.serving=!r.failed && state&COLLAB_SERVING!=0
        peer.in_game=!r.failed && state&COLLAB_JOINED!=0
        peer.offer_size=0
        if peer.serving {
            size:=int(serial.read_u8(&r))
            for i in 0..<min(size,COLLAB_OFFER_BYTES) {peer.offer[i]=serial.read_u8(&r)}
            peer.offer_size=min(size,COLLAB_OFFER_BYTES)
            peer.serving=!r.failed && size<=COLLAB_OFFER_BYTES
        }
        if st.role==.Host {
            for &other,i in st.peers {
                if i!=0 && i!=from && other.used && other.joined {
                    collab_send(st,other.connection,PRESENCE_CHANNEL,data)
                }
            }
        }
    case .Roster:
        if st.role!=.Guest {return}
        count:=int(serial.read_u8(&r))
        for i in 1..<COLLAB_PEERS {
            st.peers[i].used=false
            // Who is not on the list selects nothing any more.
            st.peers[i].has_pose,st.peers[i].selection_count,st.peers[i].agents.count=false,0,0
        }
        st.peers[0].used=true
        for _ in 0..<count {
            id:=int(serial.read_u8(&r))
            name:=serial.read_string(&r)
            if r.failed || id>=COLLAB_PEERS {break}
            peer:=&st.peers[id]
            peer.used,peer.joined=true,true
            peer.name_length=copy(peer.name[:COLLAB_NAME_BYTES-1],name)
        }
    case .Play_Scene_Request:
        if st.role!=.Host || from<0 || !st.peers[from].joined {return}
        game:=serial.read_u32(&r)
        // The game runs the current build: a guest behind it gets the empty reply.
        if !r.failed {collab_play_scene_send(s,&st.peers[from],st.peers[from].behind?0:game)}
    case .Play_Scene:
        if st.role==.Guest && st.phase==.Joined {collab_play_scene_take(s,&r)}
    case .Agents:
        if st.phase==.Joined && (st.role==.Guest || from>=0 && st.peers[from].joined) {collab_agents_receive(st,from,data)}
    case .Ping:
        if st.phase==.Joined && (st.role==.Guest || from>=0 && st.peers[from].joined) {collab_ping_receive(s,st,from,data)}
    case .File,.File_Inline:
        collab_file_receive(s,st,from,kind,data,&r)
    case .Project:
        revision:vcs.Revision
        copy(revision[:],serial.read_bytes(&r,len(revision)))
        keep:=serial.read_u8(&r)==1
        if st.role==.Guest && !r.failed && revision!={} {live_rejoin(s,st,revision,keep)}
    case .Proposal,.Proposal_Answer:
        live_receive(s,st,from,kind,data,&r)
    }
}

// Whether a guest of the host writes in the repository: one that reads
// alone sees the scene and moves in it, and what it edits is dropped.
@(private)
collab_writes :: proc(peer:^Collab_Peer) -> bool {
    return peer.used && peer.admitted && peer.joined && !peer.obsolete && peer.role>=.Writer
}

@(private)
collab_welcome :: proc(peer:^Collab_Peer,id:int) {
    w:serial.Writer
    collab_begin(&w,.Welcome,3)
    serial.write_scalar(&w,u8(id))
    serial.write_scalar(&w,u8(peer.role))
    collab_queue(peer,serial.writer_bytes(&w))
}

// A guest that stands on the host's revision asks for the scene.
@(private)
collab_hello :: proc(s:^Session,st:^Collab_State) {
    st.phase=.Syncing
    collab_hello_send(s,st,st.revision)
    st.peers[0].connected_at=collab_now(st)
}

// The build this guest runs: its World layout, the revision and its sources.
@(private)
collab_hello_send :: proc(s:^Session,st:^Collab_State,revision:vcs.Revision) {
    c:=collab_of(s)
    revision:=revision
    w:serial.Writer
    collab_begin(&w,.Hello)
    serial.write_scalar(&w,st.layout)
    serial.write_bytes(&w,revision[:])
    serial.write_bytes(&w,st.code[:])
    serial.write_string(&w,string(c.name[:c.name_length]))
    serial.write_scalar(&w,collab_client(c))
    collab_queue(&st.peers[0],serial.writer_bytes(&w))
}

@(private)
collab_roster_send :: proc(st:^Collab_State) {
    if st.role!=.Host {return}
    w:serial.Writer
    collab_begin(&w,.Roster)
    count:=0
    for &peer,i in st.peers {
        if peer.used && (i==0 || peer.joined) {count+=1}
    }
    serial.write_scalar(&w,u8(count))
    for &peer,i in st.peers {
        if !(peer.used && (i==0 || peer.joined)) {continue}
        serial.write_scalar(&w,u8(i))
        serial.write_string(&w,string(peer.name[:peer.name_length]))
    }
    for &peer,i in st.peers {
        if i!=0 && collab_editor_peer(&peer) {collab_queue(&peer,serial.writer_bytes(&w))}
    }
}

// ---------------------------------------------------------------- the scene

@(private)
collab_snapshot_send :: proc(s:^Session,st:^Collab_State,peer:^Collab_Peer) -> bool {
    a:=s.app.assets
    w:=edited_world(s)
    core.world_settle(w)
    d:=s.document
    cap:asset.Scene
    if _,error:=scene.capture(w,&cap,&a.types,{previous=d.previous,id=d.id});error!=.None {collab_snapshot_refused(s,st,peer,error);return false}
    defer asset.scene_destroy(&cap)
    cap.doc.kind=asset.KIND_PREFAB if d.prefab else asset.KIND_SCENE
    // An asset is built from the start of its own buffer: the message is its kind and those bytes.
    bytes,error:=asset.scene_bytes(&cap,context.temp_allocator)
    if error!=.None {collab_snapshot_refused(s,st,peer,error);return false}
    out:serial.Writer
    peer.snapshot+=1
    peer.joined=false
    collab_begin(&out,.Snapshot,len(bytes)+9)
    serial.write_scalar(&out,peer.snapshot)
    serial.write_bytes(&out,bytes)
    collab_queue(peer,serial.writer_bytes(&out))
    return true
}

// A guest the scene could not be sent to does not wait for it: it is let go, and the host says why.
@(private)
collab_snapshot_refused :: proc(s:^Session,st:^Collab_State,peer:^Collab_Peer,error:any) {
    notify(s,fmt.tprintf("The scene could not be shared with %s: %v",string(peer.name[:peer.name_length]),error))
    if peer.connection!=0 {collab_disconnect(st,peer.connection,.Closed)}
    collab_peer_free(peer)
    collab_roster_send(st)
}

// Both the editable scene and the Play scene arrive as untrusted assets.
@(private)
collab_snapshot_open :: proc(s:^Session,source:^asset.Asset,data:[]u8) -> bool {
    a:=s.app.assets
    if a==nil || asset.asset_open(source,data)!=.None {return false}
    view,error:=asset.scene_view(source,&a.types)
    return error==.None && asset.scene_view_check(view,context.temp_allocator)==.None
}

// Replaces the World by the scene of the host, all of it or nothing.
@(private)
collab_snapshot_load :: proc(s:^Session,st:^Collab_State,data:[]u8) -> bool {
    a:=s.app.assets
    source:asset.Asset
    defer asset.asset_close(&source)
    if !collab_snapshot_open(s,&source,data) {return false}
    runs_stop(s)
    tools_release(s)
    if _,error:=scene.replace(edited_world(s),s.app,&source,&a.types);error!=.None {return false}
    records:=new(asset.Scene)
    own:=make([]u8,len(data))
    copy(own,data)
    defer delete(own)
    d:=s.document
    document_previous_free(d)
    if asset.scene_read(records,&a.types,own)==.None {d.previous=records} else {free(records)}
    d.id={}
    d.prefab=asset.asset_prefab(&source)
    document_name(d,"","")
    document_opened(s)
    st.epoch=s.edits.epoch
    collab_journal_reset(s,st)
    return true
}

// ---------------------------------------------------------------- differences

@(private)
collab_ops_begin :: proc(ops:^Collab_Ops) {
    serial.writer_init(&ops.head,0,context.temp_allocator)
    serial.writer_init(&ops.body,0,context.temp_allocator)
    serial.writer_init(&ops.tail,0,context.temp_allocator)
    ops.count=0
}

@(private)
collab_op_write :: proc(ops:^Collab_Ops,into:^serial.Writer,kind:Collab_Op,hash:u64,id:base.Entity_Id,bytes:[]u8) {
    if ops==nil {return}
    serial.write_scalar(into,u8(kind))
    serial.write_scalar(into,hash)
    serial.write_scalar(into,u64(id))
    serial.write_scalar(into,u16(len(bytes)))
    serial.write_bytes(into,bytes)
    ops.count+=1
}

// The bytes of a row as they travel: transient bytes zero, Entity fields as Ids.
@(private)
collab_normalize :: proc(w:core.World_Ref,t:^Collab_Table,value:rawptr,out:[]u8) {
    if t.size>0 {mem.copy(raw_data(out),value,t.size)}
    for range in t.transient {
        if range[1]>0 {mem.zero(&out[range[0]],range[1])}
    }
    for offset in t.entities {
        field:=cast(^u64)&out[offset]
        field^=u64(api_entity_id(w,core.Entity(field^)))
    }
}

// The fields of a row that differ from what it was, as the runs of a Fields
// operation out of its bytes as they travel; fields that touch are one run.
@(private)
collab_fields_write :: proc(t:^Collab_Table,before:[]u8,value:rawptr,travels:[]u8,into:^serial.Writer) {
    start,end:=0,0
    for field in t.fields {
        if mem.compare_ptrs(&before[field[0]],rawptr(uintptr(value)+uintptr(field[0])),field[1])==0 {continue}
        if end>start && field[0]==end {
            end+=field[1]
            continue
        }
        collab_run_write(travels,start,end,into)
        start,end=field[0],field[0]+field[1]
    }
    collab_run_write(travels,start,end,into)
}

@(private)
collab_run_write :: proc(travels:[]u8,start,end:int,into:^serial.Writer) {
    if end<=start {return}
    serial.write_scalar(into,u16(start))
    serial.write_scalar(into,u16(end-start))
    serial.write_bytes(into,travels[start:end])
}

// The others have the World as it is: what changes from now on is what they are told.
@(private)
collab_journal_reset :: proc(s:^Session,st:^Collab_State) {
    st.cursor=history.journal_reading(s.edits,true)
    clear(&st.told)
    clear(&st.told_values)
    clear(&st.crossed)
}

// A row as the others have it: what they were told of it last.
@(private)
Collab_Before :: struct {
    id:base.Entity_Id,
    present,off:bool,
    value:[]u8, // its bytes then; nil when they were not kept
}

// What changed since the others were told, as messages for them: the rows
// the journal took since this end read it, the rows the World and the
// journal disagree on (edits not committed yet), and those the others were
// told of while they disagreed, each as it is now against what the others
// have of it: the journal kept what it held before it took it, and this end
// what it told of a row not committed yet. Of a row the others have, the
// fields that differ go; of one they do not, all of it. A row turns when its
// off state is not the one the others have.
@(private)
collab_edits_send :: proc(s:^Session,st:^Collab_State) {
    if st.role==.Guest && st.role_in_repo<.Writer {return}
    w:=edited_world(s)
    edits:=s.edits
    if w.data!=edits.world || core.world_table_of(w,core.Id)==nil {return}
    core.world_settle(w)
    if !history.journal_ranges(edits,w) {return}
    edits.reading=true
    keys:=make(map[Collab_Key]Collab_Before,context.temp_allocator)
    told:=slice.clone(st.told_values[:],context.temp_allocator)
    for key,was in st.told {
        before:=Collab_Before{id=was.id,present=was.present,off=was.off}
        if size:=st.tables[key.table].size;was.present && was.value+size<=len(told) {before.value=told[was.value:][:size]}
        keys[key]=before
    }
    for change in history.journal_read(edits,&st.cursor) {
        key:=Collab_Key{change.table,change.entity}
        if key in keys {continue}
        before:=Collab_Before{id=change.id,present=change.present,off=change.off}
        if value,kept:=history.journal_change_value(edits,change,st.tables[change.table].size);kept {before.value=value}
        keys[key]=before
    }
    clear(&st.told)
    clear(&st.told_values)
    authors,only_authors:=history.history_authors(edits,w)
    id_table:=history.journal_id_table(w)
    for &info,i in w.info.tables {
        if !st.tables[i].used || i>=len(edits.image) {continue}
        table:=core.world_table_at(w,&info)
        image:=&edits.image[i]
        if !history.journal_moved(table,image) {continue}
        size:=info.info.size
        d:=history.journal_diff(table,image,size,edits.ranges[i].ranges,authors,only_authors && i!=id_table)
        for r in history.journal_diff_next(&d) {
            key:=Collab_Key{i32(i),r.entity}
            if key not_in keys {
                before:=Collab_Before{id=history.journal_id(edits,w,id_table,r.entity),present=r.image_row>=0,off=r.image_row>=0 && image.off[r.image_row]}
                if before.present {before.value=([^]u8)(history.journal_value(image,size,r.image_row))[:size]}
                keys[key]=before
            }
            st.told[key]={}
        }
    }
    present:=make(map[Collab_Row]bool,len(keys),context.temp_allocator)
    for key,before in keys {
        id:=history.journal_id(edits,w,id_table,key.entity)
        if id==0 {id=before.id}
        if core.raw_row(core.world_table_at(w,&w.info.tables[key.table]),key.entity)>=0 {present[{key.table,id}]=true}
    }
    ops:Collab_Ops
    collab_ops_begin(&ops)
    for key,before in keys {
        info:=&w.info.tables[key.table]
        t:=&st.tables[key.table]
        table:=core.world_table_at(w,info)
        id:=history.journal_id(edits,w,id_table,key.entity)
        if id==0 {id=before.id}
        if id==0 {continue}
        is_ids:=info.type==core.Id
        row:=core.raw_row(table,key.entity)
        now:=Collab_Told{id=id,present=row>=0,off=row>=0 && core.raw_off(table,row)}
        if row>=0 {
            value:=core.raw_value(table,info.info,row)
            current:=make([]u8,max(t.size,1),context.temp_allocator)
            collab_normalize(w,t,value,current)
            if is_ids || !before.present || len(before.value)!=t.size || t.size>int(max(u16)) {
                collab_op_write(&ops,is_ids?&ops.head:&ops.body,.Set,t.hash,id,current[:t.size])
            } else {
                runs:serial.Writer
                serial.writer_init(&runs,0,context.temp_allocator)
                collab_fields_write(t,before.value,value,current,&runs)
                if changed:=serial.writer_bytes(&runs);len(changed)>0 {collab_op_write(&ops,&ops.body,.Fields,t.hash,id,changed)}
            }
            if now.off!=(before.present && before.off) {
                turn:=[1]u8{u8(now.off)}
                collab_op_write(&ops,&ops.body,.Turn,t.hash,id,turn[:])
            }
            if key in st.told {
                now.value=len(st.told_values)
                append(&st.told_values,..([^]u8)(value)[:t.size])
            }
        } else if before.present && !present[{key.table,id}] {
            collab_op_write(&ops,is_ids?&ops.tail:&ops.body,.Remove,t.hash,id,nil)
        }
        if key in st.told {st.told[key]=now}
    }
    history.journal_read_done(edits,st.cursor)
    if ops.count==0 {return}
    collab_broadcast(st,collab_ops_pack(&ops,.Edit,st.self))
    st.sent_edits+=1
    st.sent_ops+=u64(ops.count)
}

// What an operation of another end wrote of a row: all of it, a run of its
// bytes, or whether it is turned off.
@(private)
Collab_Touch :: struct {
    table:int,
    entity:core.Entity,
    id:base.Entity_Id,
    kind:Collab_Op,
    offset,size:int, // Fields: the run
}

// Writes a run of bytes as they travel into a row: its Entity fields become
// the entities of this World and its transient bytes stay. False when the
// run is not of the row or cuts an Entity field.
@(private)
collab_run_put :: proc(es:^core.Entities,t:^Collab_Table,row:rawptr,offset:int,bytes:[]u8) -> bool {
    end:=offset+len(bytes)
    if end>t.size {return false}
    for at in t.entities {
        if int(at)<end && int(at)+size_of(core.Entity)>offset && (int(at)<offset || int(at)+size_of(core.Entity)>end) {return false}
    }
    value:=make([]u8,max(len(bytes),1),context.temp_allocator)
    copy(value,bytes)
    for at in t.entities {
        if int(at)<offset || int(at)>=end {continue}
        field:=cast(^u64)&value[int(at)-offset]
        field^=u64(core.entity_of(es,base.Entity_Id(field^)))
    }
    for range in t.transient {
        from,to:=max(range[0],offset),min(range[0]+range[1],end)
        if to>from {mem.copy(&value[from-offset],rawptr(uintptr(row)+uintptr(from)),to-from)}
    }
    if len(bytes)>0 {mem.copy(rawptr(uintptr(row)+uintptr(offset)),raw_data(value),len(bytes))}
    return true
}

// Whether this end has an edit of its own in a run of a row: its World and
// its journal disagree there.
@(private)
collab_run_edited :: proc(edits:^history.Edits,w:core.World_Ref,table:int,e:core.Entity,row:rawptr,offset,size,width:int) -> bool {
    if w.data!=edits.world || table>=len(edits.image) || offset+size>width {return false}
    image:=&edits.image[table]
    image_row:=history.journal_row(image,e)
    if image_row<0 {return true}
    return mem.compare_ptrs(rawptr(uintptr(row)+uintptr(offset)),rawptr(uintptr(history.journal_value(image,width,image_row))+uintptr(offset)),size)!=0
}

// Applies the operations of an Edit message to the World, without a step of
// undo: a Fields writes its runs and leaves the rest of the row as it is here.
// own: a message of this end, back from the host. This end has what it says
// or something newer, except in the rows another end wrote while it was on
// its way: there the host put it after theirs, so it is written again, but
// for the runs this end is editing now.
@(private)
collab_edit_apply :: proc(s:^Session,st:^Collab_State,data:[]u8,own:=false) {
    r:=serial.reader_init(data)
    serial.read_u8(&r)
    serial.read_u8(&r)
    count:=int(serial.read_u32(&r))
    w:=edited_world(s)
    es:=core.world_entities(w)
    touched:=make([dynamic]Collab_Touch,context.temp_allocator)
    // The sets of Id come first: the entities they make are found by Id once they settle.
    created:=false
    for _ in 0..<count {
        kind:=Collab_Op(serial.read_u8(&r))
        hash:=serial.read_u64(&r)
        id:=base.Entity_Id(serial.read_u64(&r))
        size:=int(serial.read_u16(&r))
        bytes:=serial.read_bytes(&r,size)
        if r.failed {break}
        i,known:=st.by_hash[hash]
        if !known || id==0 {continue}
        info:=&s.info.tables[i]
        t:=&st.tables[i]
        table:=core.world_table_at(w,info)
        if created && (kind!=.Set || info.type!=core.Id) {
            core.world_settle(w)
            created=false
        }
        if kind==.Set && info.type==core.Id {
            identity:=core.Id{id}
            if string(bytes)!=string(mem.ptr_to_bytes(&identity)) {continue}
        }
        e:=core.entity_of(es,id)
        // Destroying an entity crosses every row, even across a new generation.
        key,whole:=Collab_Row{i32(i),id},Collab_Row{-1,id}
        if own && key not_in st.crossed && whole not_in st.crossed {continue}
        if !own && st.role==.Guest && st.sent_edits!=st.echoed_edits {
            if info.type==core.Id && kind==.Remove {key=whole}
            st.crossed[key]={}
        }
        switch kind {
        case .Set:
            if size!=t.size {continue}
            if info.type==core.Id {
                if e==core.NONE {
                    e=core.create(es)
                    created=true
                    core.raw_add(table,info.info,e,raw_data(bytes))
                    append(&touched,Collab_Touch{table=i,entity=e,id=id,kind=.Set})
                }
                continue
            }
            if e==core.NONE {continue}
            value:=make([]u8,max(size,1),context.temp_allocator)
            if current:=core.raw_find(table,info.info,e);current!=nil && size>0 {mem.copy(raw_data(value),current,size)}
            if !collab_run_put(es,t,raw_data(value),0,bytes) {continue}
            core.raw_add(table,info.info,e,raw_data(value))
            append(&touched,Collab_Touch{table=i,entity=e,id=id,kind=.Set})
        case .Fields:
            if e==core.NONE || info.type==core.Id {continue}
            row:=core.raw_staged(table,info.info,e)
            if row==nil {continue}
            runs:=serial.reader_init(bytes)
            for serial.reader_remaining(&runs)>0 {
                offset:=int(serial.read_u16(&runs))
                run:=serial.read_bytes(&runs,int(serial.read_u16(&runs)))
                if runs.failed {break}
                if own && collab_run_edited(s.edits,w,i,e,row,offset,len(run),t.size) {continue}
                if !collab_run_put(es,t,row,offset,run) {break}
                append(&touched,Collab_Touch{table=i,entity=e,id=id,kind=.Fields,offset=offset,size=len(run)})
            }
        case .Remove:
            if e==core.NONE {continue}
            if info.type==core.Id {
                core.destroy(es,e)
            } else {
                core.raw_remove(table,e)
            }
            append(&touched,Collab_Touch{table=i,entity=e,id=id,kind=.Remove})
        case .Turn:
            if e==core.NONE || size!=1 || info.type==core.Id {continue}
            if bytes[0]!=0 {core.raw_disable(table,e)} else {core.raw_enable(table,e)}
            append(&touched,Collab_Touch{table=i,entity=e,id=id,kind=.Turn})
        }
        st.received_ops+=1
    }
    core.world_settle(w)
    if st.sent_edits==st.echoed_edits {clear(&st.crossed)}
    // What was applied is what both ends agree on, and not an edit of this one:
    // the journal takes it without a step, and the others were told it. Of a
    // row this end is editing it takes those bytes alone: the rest is still
    // an edit of this end.
    edits:=s.edits
    if w.data==edits.world {
        id_table:=history.journal_id_table(w)
        for touch in touched {
            switch {
            case touch.table==id_table:
                for i in 0..<len(edits.image) {history.journal_take(edits,w,i,touch.entity)}
                history.journal_take_entity(edits,w,touch.entity)
            case touch.kind==.Fields: history.journal_take_field(edits,w,touch.table,touch.entity,touch.offset,touch.size)
            case touch.kind==.Turn:   history.journal_take_off(edits,w,touch.table,touch.entity)
            case:                     history.journal_take(edits,w,touch.table,touch.entity)
            }
            collab_told_take(st,w,touch)
        }
    }
    // What the others changed is no step of this history: the overrides derived before it are of before it.
    if s.editor_world!=nil && len(touched)>0 {prefabs_changed(s)}
    history.selection_prune(s.selection,w)
    // What the others changed is no step: the host writes it with its next flush.
    if st.role==.Host {s.document.stale=true}
}

// What the others were told of a row this end is editing takes what another
// end wrote of it.
@(private)
collab_told_take :: proc(st:^Collab_State,w:core.World_Ref,touch:Collab_Touch) {
    key:=Collab_Key{i32(touch.table),touch.entity}
    told,telling:=&st.told[key]
    if !telling {return}
    info:=&w.info.tables[touch.table]
    table:=core.world_table_at(w,info)
    size:=info.info.size
    row:=core.raw_row(table,touch.entity)
    had:=told.present
    told.id,told.present,told.off=touch.id,row>=0,row>=0 && core.raw_off(table,row)
    if row<0 {return}
    value:=([^]u8)(core.raw_value(table,info.info,row))
    switch {
    case !had:
        told.value=len(st.told_values)
        append(&st.told_values,..value[:size])
    case touch.kind==.Fields:
        copy(st.told_values[told.value+touch.offset:][:touch.size],value[touch.offset:][:touch.size])
    case touch.kind==.Set:
        copy(st.told_values[told.value:][:size],value[:size])
    case touch.kind==.Remove,touch.kind==.Turn:
    }
}

// ---------------------------------------------------------------- presence

@(private)
collab_presence_send :: proc(s:^Session,st:^Collab_State) {
    w:serial.Writer
    collab_begin(&w,.Presence,256)
    serial.write_scalar(&w,st.self)
    orbit:=s.viewport.orbit
    serial.write_scalar(&w,orbit.target.x);serial.write_scalar(&w,orbit.target.y);serial.write_scalar(&w,orbit.target.z)
    serial.write_scalar(&w,orbit.yaw);serial.write_scalar(&w,orbit.pitch);serial.write_scalar(&w,orbit.distance)
    world:=edited_world(s)
    ids:[COLLAB_SELECTION]base.Entity_Id
    count:=0
    for e in s.selection.entities {
        if count>=COLLAB_SELECTION || s.mode!=.Edit {break}
        if id:=api_entity_id(world,e);id!=0 {
            ids[count]=id
            count+=1
        }
    }
    serial.write_scalar(&w,u8(count))
    for id in ids[:count] {serial.write_scalar(&w,u64(id))}
    // Playing is part of the presence: a camera that stops moving because its
    // editor is inside a game does not look like one that was left alone. A
    // game a plugin serves says how guests join it.
    state:=u8(0)
    if run_find(s,0)!=nil {state|=COLLAB_PLAYING}
    offer:[COLLAB_OFFER_BYTES]u8
    offered:=collab_offer(s,offer[:])
    if offered>0 {state|=COLLAB_SERVING}
    if collab_in_game(s) {state|=COLLAB_JOINED}
    serial.write_scalar(&w,state)
    if offered>0 {
        serial.write_scalar(&w,u8(offered))
        for b in offer[:offered] {serial.write_scalar(&w,b)}
    }
    bytes:=serial.writer_bytes(&w)
    if st.role==.Guest {
        collab_send(st,0,PRESENCE_CHANNEL,bytes)
        return
    }
    for &peer,i in st.peers {
        if i!=0 && peer.used && peer.joined {
            collab_send(st,peer.connection,PRESENCE_CHANNEL,bytes)
        }
    }
}

collab_color :: proc "contextless" (id:int) -> ui.Color {return agent_color(id)}

// This guest plays the game the host serves, with a player of a plugin.
collab_in_game :: proc(s:^Session) -> bool {
    p:=providers(s)
    return p.plays && p.play.joined!=nil && p.play.joined(s)
}

// The others as the figure of the agents, its eyes where their camera is and
// turned to where it looks, under their initial and their name; what they
// select is outlined (collab_highlights). Whoever is playing has a ring under
// it and no selection.
collab_draw :: proc(s:^Session) {
    st:=collab_state(s)
    if st==nil || st.role==.None || st.phase!=.Joined || !presence_in_scene(s) {return}
    now:=collab_now(st)
    lines:=&s.viewport.lines
    w:=edited_world(s)
    _,low,high,loaded:=presence_mesh(s.app.assets)
    presence_style(s)
    for &peer,i in st.peers {
        if i==int(st.self) || !peer.used || !peer.has_pose || now-peer.seen>COLLAB_PRESENCE_SEEN {continue}
        color:=collab_color(i)
        rgba:=[4]f32{f32(color[0])/255,f32(color[1])/255,f32(color[2])/255,1}
        eyes:=orbit_position(peer.orbit)
        forward,_,_:=orbit_basis(peer.orbit)
        yaw:=presence_yaw(forward)
        name:=string(peer.name[:peer.name_length])
        if loaded {
            if presence_prepare(s,&st.figures[i],eyes,yaw,color,agent_level(i),u64(COLLAB_PEERS+i)) {host.extras_instance_add(&s.app.extras,st.figures[i].instance)}
            if rect,shown:=presence_glyph_rect(s,presence_shown(&st.figures[i],eyes)+{0,high.y,0},s.viewport.view_projection);shown {
                presence_initial_draw(s,rect,name,color)
                presence_name_draw(s,rect,name,color)
            }
        }
        if (peer.playing || peer.in_game) && loaded {
            // In the game of the host the ring takes its color: where it plays.
            if peer.in_game {
                host:=collab_color(0)
                rgba.xyz={f32(host[0])/255,f32(host[1])/255,f32(host[2])/255}
            }
            rotation:=mm.quat_axis_angle({0,1,0},yaw)
            center:=eyes+mm.quat_rotate(rotation,[3]f32{(low.x+high.x)*0.5,low.y,(low.z+high.z)*0.5})
            gpu.debug_circle(lines,center,{0,1,0},max(high.x-low.x,high.z-low.z)*0.6,{rgba.x,rgba.y,rgba.z,0.65},32)
        }
    }
    collab_agents_draw(s,st,w,now)
    host.assets_commit(s.app.assets)
}


// Another editor that is in the session now and edits the document.
@(private)
collab_peer_live :: proc(st:^Collab_State,i:int,now:f64) -> bool {
    peer:=&st.peers[i]
    return i!=int(st.self) && peer.used && peer.has_pose && !peer.playing && now-peer.seen<=COLLAB_PRESENCE_SEEN
}

// The selections of the others, outlined in their colors: who works on what.
// It holds nothing: what another editor selected is edited like the rest.
@(private)
collab_highlights :: proc(s:^Session,w:core.World_Ref,levels:[]u8) {
    st:=collab_state(s)
    if st==nil || st.phase!=.Joined || w.data!=s.edit_world || s.mode!=.Edit {return}
    es:=core.world_entities(w)
    now:=collab_now(st)
    for &peer,i in st.peers {
        if !collab_peer_live(st,i,now) {continue}
        for id in peer.selection[:peer.selection_count] {
            e:=api_entity(w,id)
            if e==core.NONE || !core.alive(es,e) {continue}
            // Their color shows over the selection of this end too: both work on it.
            if at:=core.entity_index(e);at<len(levels) && (levels[at]==0 || levels[at]==HIGHLIGHT_SELECTED || levels[at]==HIGHLIGHT_DESCENDANT) {levels[at]=agent_level(i)}
        }
    }
    collab_agents_highlights(s,st,w,levels,now)
}

// What the outlines of the others depend on: who is in and what they select.
@(private)
collab_highlights_key :: proc(s:^Session) -> u64 {
    st:=collab_state(s)
    if st==nil || st.phase!=.Joined {return 0}
    now:=collab_now(st)
    key:=u64(1)
    for &peer,i in st.peers {
        if !collab_peer_live(st,i,now) {continue}
        key=base.hash_combine(key,u64(i+1))
        for id in peer.selection[:peer.selection_count] {key=base.hash_combine(key,u64(id))}
    }
    return base.hash_combine(key,collab_agents_key(s,st,now))
}
