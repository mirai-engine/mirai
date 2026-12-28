package kai

import "mirai:store"
import "mirai:transport"

// What two machines say on a connection (link.odin): messages of at most
// FRAME_MAX bytes, a kind and its body. Nothing here is trusted: a message
// that does not parse ends the connection. Two that speak different ones find
// it out as they connect (PROTOCOL).

PROTOCOL :: "kai/31"
KAI_PORT :: 7350 // UDP of a server
FRAME_MAX :: 1<<20+64<<10 // a message: a reply of chunks fills up to FRAME_FILL
FRAME_FILL :: 1<<20
WANT_MAX :: 4096 // addresses one request names
MSG_EXTENSION :: 0xc0 // the first of the kinds of what a program adds to its server (hub.Extension); its own are under it

// The kinds of messages, each a byte and its body.
Msg :: enum u8 {
    None,
    Chunks,        // id, count u16 x (address, codec u8, raw u32, stored u32, bytes): chunks.odin
    Lack,          // id, count u16 x address: chunks asked that the server does not hold
    // A server's requests (kai/hub answers them, kai/remote asks them): after
    // the kind, a u32 id its asker chose and the body; Ok or Fail answers that
    // id, after the Chunks and Lack of a Graph or a Get, which carry it too.
    Ok,            // id, then what the request answers
    Fail,          // id, code u8 (Refusal), then why as text
    User_Register, // handle, name, device, operator [32]u8 -> principal id, sized recovery code: shown once, the server keeps its hash
    User_Read,     // -> sized32 User_Public, u16 x team id, u16 x repo id (owned and shared)
    User_Device_Revoke, // device key
    Web_Token,     // -> sized one-use token, sized HTTP public origin
    Pair_Start,    // label, of a device with no account -> sized code XXXX-XXXX, sized approval URL (empty: no web), expires ms i64: an Event (Account) of this id says it was approved, and the connection ends when the code does
    Pair_Poll,     // code, of the device that started it -> Pair_State u8, principal id, handle, name: the last three once Approved
    Pair_Approve,  // code, of a device of the account -> sized label of the device that joined it
    Repo_Create,   // repo, owner (kind, id), visibility, team access, name
    Repo_Read,     // repo -> Repo
    Repo_Update,   // repo, visibility, team access, name
    Repo_Transfer, // repo, owner
    Repo_Delete,   // repo
    Repo_Member_Set,    // repo, user, role
    Repo_Member_Remove, // repo, user
    Repo_List,     // handle (empty for caller) -> u16 x repo id
    Team_Usage,    // team -> Team_Usage
    Team_Create,   // team, handle, name
    Team_Read,     // team -> Team
    Team_Member_Set,    // team, user, role
    Team_Member_Remove, // team, user
    Invite_Make,   // kind, scope id, role, seconds u32, max uses u16, label -> XXXX-XXXX-XXXX
    Invite_Redeem, // code, handle, name, device -> kind, scope id, role
    Invite_Drop,   // kind, scope id, invite id
    Watch_Repo,    // repo -> events scoped to this repo
    Token_Make,    // team, scopes u8, seconds u32, label -> secret [32]u8
    Token_Use,     // team, secret -> scopes u8
    Token_Drop,    // team, hash
    Refs_Read,     // repo -> the repository's refs document: its branches, heads and locks
    Graph,         // repo, want, count u16 x have -> Chunks of every commit and folder want reaches that no have does
    Missing,       // repo, count u16 x address -> room u64, count u16 x address: the bytes the owner's quota and the server's disk leave to write there, and those the repository's store lacks; a zero repo (CACHE) is followed by its team id, here and in Put, Put_End and Get
    Put,           // repo, then a Chunks body: no answer until Put_End
    Put_End,       // repo -> chunks u32, bytes u64 kept since the last Put_End, or the first refusal of a Put
    Get,           // repo, count u16 x address -> Chunks in order, Lack for those not there
    Packed,        // repo, count u16 x address -> count u16 x (URL, offset u32, bytes u32, count u16 x Packed_Part): reads of the server's bucket that have some of them, in the order asked or not
    Head_Set,      // repo, target, count u16 x target, and after a zero target count u16 x target -> missing u32, held: when missing is 0 this device has a head at the first target. Of the others end those the first target reaches a later version of whole, and of all its heads those that a branch or another of them reaches; the rest stay. A zero first target ends the others as they are and adds one at each of the last list, which they or another of its heads reached
    Branch_Move, // repo, expect, next, force u8, name -> missing u32, held: moved when missing is 0 and held is next; Fail(Diverged) when next does not come from expect, or when a zero next would remove a branch main does not reach and force is not set; Fail(Locked) when a lock keeps a path it changes from its mover
    Branch_Protect, // repo, protected u8, name -> Ok: an admin's; a protected branch is not removed, as main takes it in either
    Head_Retire,   // repo, key, count u16 x target -> retired u16: the heads of the device key at them end; another device's, for an admin
    Lock_Set,      // repo, kind u8 (authority.Lock_Kind), min_role u8, force u8, base (the address of the file where the locker stands; zero: none, and of a protected path), path, count u16 x key -> Ok; one that is Taken names its taker alone, Fail(Stale) when main has another version of the file
    Lock_Drop,     // repo, force u8, count u16 x path -> dropped u16
    // Fail(Locked) of a Branch_Move or a Lock_Set names the lock in the way after the code: the key of who stands behind it, and its path.
    Cache_Holds,   // team, toolchain [32]u8 (zero withdraws)
    Cache_Sources, // team, toolchain, wan u8 -> count u8 x Cache_Source, each told to let the asker in
    Cache_Get,     // team, count u16 x key, shader u8 -> count x output address (zero: a miss)
    Cache_Put,     // team, key, output, shader u8 (an admin's or a token's alone) -> the output that stands for key
    Watch,         // team -> Ok, then an Event of this id whenever the team or the refs of a repository of it this device reads move
    Note,          // team, to key, bytes (at most NOTE_MAX) -> how many connections of that member, watching the team, it went to
    Event,         // id, kind u8 (Event_Kind), team, then a repository's id (Refs), nothing (Team), who sent it and its bytes (Note) or a Meeting (Meet)
    Holds,         // repo, revision, on a connection watching the repo or its team: this machine holds the files of revision (zero: of none) and lets in a member it is told of
    Sources,       // repo, revision -> count u8 x Source: members online that hold revision's files, each told to let the asker in
    Audit_Read,    // owner, limit u16 -> the last lines of the owner's log, oldest first (authority.audit_parse reads one): an admin's
    Team_Policy,    // team, cache policy u8 (authority.Cache_Policy) -> Ok: an admin's
    Cache_Purge,   // team, since i64 (ns; 0: ever) -> removed u32: the keys set or asked for since, forgotten; an admin's
    Cache_Stats,   // team -> bytes u64, entries u32: what the team's cache holds
    Obliterate,    // repo, count u16 x object -> added u16: an admin's; the objects leave the server's disk at once, and a Put or a ref that names one again is Fail(Gone)
    Artifact_Set,  // repo, commit, digest, size i64, keep count u16, keep days u16, platform, label -> Ok (authority.Artifact_Record)
    Artifact_List, // repo, commit, platform, label (zero and empty: any) -> an Artifacts document of those there are, oldest first
    Artifact_Drop, // repo, commit, platform, label (empty: any) -> dropped u16
    Sweep_Stats,   // team -> Sweep_Stats: an admin's
    // A live session of the editor (kai/hub/sessions.odin): what the server keeps of it lives as
    // long as the watching connection of its host. The endpoint of each end connects to the server
    // too, as node, and the server introduces the two.
    Session_Open,  // repo, revision, node [32]u8: on a connection watching the repo or its team, this device hosts a session of repo at revision, on node
    Session_Close, // repo: the session this connection hosts ends
    Session_List,  // repo -> count u8 x (repo, host key, revision, node [32]u8): the sessions open where this device has a role of its own
    Session_Join,  // repo, host key, node [32]u8 -> role u8, revision, node [32]u8 of the host: the host is told of the guest (Session_Meet), and the server introduces it from now on
    Presence,      // repo -> count u16 x (key, connections u8): every member with a role of its own in repo but the asker, and how many of its connections watch team now (0: offline); for who has a role of its own there
    Ephemeral_Set,  // repo, revision, seconds u32, name
    Ephemeral_List, // repo, name (empty: all) -> u16 x (name, revision, author, expires ns)
    Ephemeral_Drop, // repo, name
    User_Profile,    // name, device of the authenticated caller
    User_Find,       // handle -> principal id
    Directory,       // scope -> owner handle and active member devices
    Token_Repos,     // team -> readable repo ids for a read token
    // Same bodies as their public counterparts, on the members-only store.
    Private_Graph,
    Private_Missing,
    Private_Put,
    Private_Put_End,
    Private_Get,
    Private_Move,    // repo, expect, next -> lacking u32, held
    // Proposal replies are the resulting document, or a page of sized32
    // documents in number order for List. Continue after the last number.
    Proposal_List,    // repo, after u32
    Proposal_Read,    // repo, number u32
    Proposal_Create,  // repo, title, body, target
    Proposal_Submit,  // repo, number u32, solution u16 (0 creates), head, title
    Proposal_Comment, // repo, number u32, solution u16, path, line u32, body
    Proposal_Review,  // repo, number u32, solution u16, verdict u8, body
    Proposal_Merge,   // repo, number u32, solution u16
    Proposal_Close,   // repo, number u32, solution u16 (0 closes the proposal)
    Proposal_Part,    // id, bytes preceding the final Ok of a large reply
}

EPHEMERAL_MAX :: 256 // per repository, held until expiry or server shutdown
EPHEMERAL_SECONDS_MAX :: 7*24*60*60

PAIR_SECONDS :: 600 // a device waits this long to be approved

// What Pair_Poll says of the asking device. Approved holds for as long as the
// device is of an account; a code the server does not know is Expired.
Pair_State :: enum u8 {Pending,Approved,Expired}

NOTE_MAX :: 1024 // bytes one member sends another through the server

// What a team holds on its server and may hold there, in bytes. A cache limit
// of zero means the server hosts no build cache.
Team_Usage :: struct #packed {
    repo_bytes,repo_limit,cache_bytes,cache_limit:i64le,
}

// What the last sweep of a team's stores did; at is zero when this run of the
// server swept none yet.
Sweep_Stats :: struct #packed {
    at:i64le,         // ns: when it began
    duration:i64le,   // ns
    live:i64le,       // bytes that stay, of the stores swept
    freed:i64le,      // bytes the disk got back
    stores:u32le,     // swept
    incomplete:u32le, // of those, where a ref reaches an object that is not whole: nothing was reclaimed
    compacted:u32le,  // packs whose live chunks were written again
    heads:u32le,      // of devices, ended
    outputs:u32le,    // of the cache, forgotten
    artifacts:u32le,  // records past their time
    reason:store.Sweep_Incomplete, // the first reason something was left that could have gone
}

// Why a server refuses a request: what its asker may act on.
Refusal :: enum u8 {
    None,
    Invalid,      // a body that does not parse or an argument out of its range
    Unauthorized, // the role of the device does not allow it
    Missing,      // no such team, repository, member, invite, token or lock
    Exists,
    Expired,
    Moved,        // a branch is not where its mover saw it
    Locked,       // another member holds the path
    Busy,         // the server is at a bound or its state kept changing: try again
    Full,         // the owner's quota or the server's disk does not hold it
    Failed,       // the server could not read or write its state
    Diverged,     // a branch's new place does not come from where it is
    Stale,        // what the request stands on is behind what the server holds
    Gone,         // the content was removed from the repository for good
}

// Sessions: a repository's id, whose live sessions opened or ended. Session_Meet, to a host:
// repo, guest key, role u8, node [32]u8. Presence: the key of a member whose first connection began
// to watch the team or whose last one ended, to the watchers that know it (Presence says who is
// online now).
Event_Kind :: enum u8 {None,Refs,Team,Note,Meet,Sessions,Session_Meet,Presence,Account}

SOURCES_MAX :: 4 // members one download is introduced to

// A chunk that a read of the bucket holds: which of the addresses asked it is, and
// its frame there, as a store keeps it.
Packed_Part :: struct #packed {
    index:u16le,
    at,stored,raw:u32le,
    codec:u8,
}
PACKED_READ :: 16<<20    // bytes of one read, unless one frame is larger
PACKED_LEAST :: 128<<10  // a shorter one comes sooner from the server
PACKED_ANSWER :: 512<<10 // bytes of an answer past which it says no more

// A member that serves another: its device, and the node of the link it is met at (conn_meet).
Source :: struct #packed {key:Key,node:transport.Key}
Cache_Source :: struct #packed {using source:Source,lan:u8} // lan: the server sees both at one address

// Who a member is told to let in (conn_await), for the files of a revision of repo; or, of CACHE,
// for the outputs of a toolchain, whose hash stands for the revision.
Meeting :: struct #packed {using source:Source,repo:Repo_Id,revision:Revision}

// A server keeps a store for each repository of a team and one for the team's
// cache: where a Missing, a Put or a Get names a repository, zero is the cache.
CACHE :: Repo_Id{}

// The store of what an account publishes: its devices alone send there, and what
// a program adds to its server (hub.Extension) says who reads it. It names no repository.
RELEASES :: Repo_Id{0..<16=0xff}

// A server as a machine names it: host:port, then '#' and its key in hex.
// ok false when the key is not there or not one.
server_parse :: proc(text:string) -> (address:string,key:Key,ok:bool) {
    cut:=-1
    for c,i in transmute([]u8)text {
        if c=='#' {cut=i}
    }
    if cut<=0 || len(text)-cut-1!=2*size_of(Key) {return}
    for k in 0..<size_of(Key) {
        value:u8
        for c in transmute([]u8)text[cut+1+2*k:][:2] {
            switch c {
            case '0'..='9': value=value<<4|(c-'0')
            case 'a'..='f': value=value<<4|(c-'a'+10)
            case: return
            }
        }
        key[k]=value
    }
    return text[:cut],key,true
}

// The text server_parse reads, in allocator; "" when memory ran out.
server_text :: proc(address:string,key:Key,allocator:=context.temp_allocator) -> string {
    k:=key
    buffer:[64]u8
    out,e:=make([]u8,len(address)+1+64,allocator)
    if e!=nil {return ""}
    copy(out,address)
    out[len(address)]='#'
    copy(out[len(address)+1:],hex_text(k[:],buffer[:]))
    return string(out)
}
