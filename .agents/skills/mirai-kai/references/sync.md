# Sync: the handshake, the wire and the agent

How the machines of an org reach each other and pull what they lack (`kai/noise.odin`,
`kai/wire.odin`, `kai/agent.odin`, `kai/ddc.odin`, `cook/kai/mesh.odin`), and why. Everything is
Odin on `core:crypto` and `core:net`: no C library, no HTTP and no UDP transport of `mirai:net` in
a sync; `mirai:net` gives only the
[port mapping](../../mirai-networking/references/port-mapping.md).

## The handshake

- Noise NNhfs (the KEM extension for hybrid forward secrecy) with X25519 and ML-KEM-768,
  ChaChaPoly and SHA-256 (`NOISE_PROTOCOL`), prologue `kai/5` (raised with each change of the
  messages, so machines of two versions refuse each other at the handshake):
  `-> e, e1`; `<- e, ee, ekem1` with the responder's key and its signature of the handshake hash;
  `->` the initiator's key, its signature and an invite proof (zero when it joins by none).
- The session keys come from both the X25519 and the ML-KEM secret, so a recording of the stream
  stays closed unless both break. Each end proves its Ed25519 device key by signing the hash at
  that point: a man in the middle holds two hashes and no signature of either side over its own.
- The dialing end names the key it expects (`conn_dial`'s `expect`): a member's, or an invite's
  inviter; another key ends the connection. The answering end learns the initiator's key and
  decides by the org records what it may read.
- Why not TLS or a Noise pattern with static DH keys: the device key is the Ed25519 key that signs
  every record, so one key per device suffices and no certificate authority is involved; NN with a
  signature over the hash gives mutual authentication with that key alone.

## The wire

- One TCP stream per pair of machines, the same on a LAN and to a server, on `KAI_PORT` (7350;
  any free port when it is taken), so the kernel's congestion control runs at the link's speed.
  `socket_tune` sets no delay, large buffers and `SEND_SECONDS`: a peer that takes nothing for
  that long ends its connection. A dial gives up after `DIAL_SECONDS` or when the agent stops; the
  handshake, after `HANDSHAKE_SECONDS`. Its keys live on the stack of `conn_dial` and
  `conn_accept` and are zeroed before they return; a connection keeps only its session ciphers
  and the invite proof. A failed handshake leaves the accepted socket to its caller. A
  `Handshake` takes each message once, in its order and on its side (`Handshake_Phase`): a
  repeated, early or wrong-side step fails it for good, and only a `Done` one gives the session.
- The three handshake messages have fixed sizes, so neither end reads a length it did not
  authenticate. Every frame after them is a u32 little-endian length and one ChaChaPoly-sealed
  message of at most `FRAME_MAX`, its `Msg` kind first. A length past its bound, a frame that does
  not open or a message that does not parse ends the connection.
- Messages: `Hello` (names, listening port, the agent's `instance` and the heads this end holds;
  each end's first, the dialing end's sent before it reads the other's), `Tell` (heads that
  moved: an org record, a verified offline admission, a repository's `Repo_Refs`, a writer's
  newest commit of a repository, told by `commit_tell_id`, or a derived data set), `Want` (up to
  `WANT_MAX` chunk addresses of an org), `Chunks` (the chunks asked, in order, as the store keeps
  them, up to `FRAME_FILL`), `Lack`, `Ddc_Ask`, `Join` (with optional signed `Invite_Claim`) and
  `Welcome` (org head and optional `Admission` address, [invites](org.md#invites)), first-message
  control RPCs (`Web_Login`, `Server_Info`, `Org_Register`, `Invite_Grant`), `Peers` (up to
  `GOSSIP_MAX` fixed `Gossip_Entry`s: a member's key, IPv4 address and port;
  [gossip](#how-machines-reach-each-other)), `Share` ([session invitations](#session-invitations))
  and `Bye` with why. A `Peers` whose length is not exactly its count's, past `GOSSIP_MAX` or naming
  port zero ends the connection (`gossip_parse`). A peer that keeps more than `REQUESTS_BYTES_MAX`
  of wants and asks waiting, or tells of more than `TOLD_MAX` heads, ends its connection.
- A connection is kept per agent, its key and the random `instance` of its `Hello`: two agents
  of one device key (the Launcher's and the one `peers_open` starts in `mirai-import`) keep one
  connection each to a server, and neither ends the other's. Of two connections between the
  same two agents, both ends keep the one whose dialing end has the lower key, then instance
  (`peer_unique`, run once both `Hello`s are in); the choice is made under the agent's lock, so
  two members that dial each other at once keep one
  (`two_agents_of_one_key_keep_a_connection_each`).
- A peer is `Connecting` (an accepted one runs its handshake there, and the `Hello`s cross),
  `Hello` once kept to its agent, `Live` only once its server and puller run, and `Ended`
  (`Peer_Phase`, changed under its lock and broadcast on its cond, which a join waits on). A peer
  that proved an invite may send one `Join`; a second ends its connection, as does a `Welcome` to
  an end that did not dial.

## The agent

- One agent per machine, in the process that holds the store: the editor (once the machine is in
  an org), `mirai kai agent`, or `mirai kai serve`. `mirai kai join`, `pull` and `web-login` start
  one for their run that listens nowhere. The editor reads its peers, pulls and events under its
  lock, never over a socket, and reads them again only when `agent_generation` moved.
- Every thread of the agent reads its team, so nothing writes the team's `why`: `agent_join`,
  `agent_server_attach`, `agent_invite` and `agent_web_login` say why they failed in their `why`
  parameter, in the caller's temp allocator, and `agent_start` in the `why` of the team given.
- It listens on TCP, says on the LAN where (`agent_beacon_run`), and dials every member of its
  orgs it knows an address of (`agent_dial_members`): one thread per member tries its addresses
  in turn, never two at once, at most every `REDIAL_SECONDS` (`Dial_Entry`: running, then
  cooling); a peer of the options goes by its address.
  `agent_stop` waits for every dial, and a caller that holds a peer (a join, an ask) holds it
  against the reaper (`peer_pin`).
- Each connection has three threads: the reader takes every message and stores the chunks a fetch
  asked, checked against their address before the store keeps them; the server answers `Want`s;
  the puller fetches what the other end told it holds.
- The puller takes, in order: newer org records (back to one held, [org record](org.md)), newer
  shared bookmarks and commits ([commit and publish](org.md#commit-and-publish)), then every chunk
  that what they reach lacks here, for the repositories this machine keeps: those a workspace
  links, or all of them on a node. A node takes a record of bookmarks or of a commit only once all
  it names is here (`peer_refs_whole`), so the head it tells back says it holds it whole: what a
  publish waits for. A pull walks a level of the
  trees at a time (`walk_missing`) with up to `FETCH_WINDOW` chunks in flight; a fetch with nothing
  answered for `FETCH_SECONDS` gives up on that peer.
- Many sources: every peer that told of a repository's shared bookmarks (a server and members,
  `agent_sources`) pulls it at once, and the agent's `claims` (under its lock) keep which fetch
  asked each chunk, so no chunk is asked of two peers. A fetch leaves a chunk another claimed to
  it and takes it back, from the store or by asking it, once the claim goes: when that chunk
  arrives, is lacked (`Lack`), or that fetch fails, times out or its peer leaves. Each fetch
  claims at most its share (`ceil(queue / sources)`) per round, so a level of few chunks splits
  among the peers and a faster one takes what is left. A test proves both serve, no chunk comes
  twice, and what one lacks the other brings
  (`a_pull_splits_among_peers_and_takes_what_one_lacks_from_another`).
- A pull is whole only when every chunk of every object it reaches is here (`object_whole`, with
  `whole` in the walk of `kai/reach.odin`), never when a root alone is: a pull cut midway never
  reads as complete (`a_closure_is_whole_only_when_every_chunk_is_here`).
- A head this process wrote reaches the peers at once (`agent_changed`), which also wakes dials
  for newly discovered members; one another process of the machine wrote reaches them within
  `LOOK_SECONDS`. The look thread's first turn dials at once. `agent_sync_now` drops the
  cooldown of every dial that ended (a running one stays the only one) and forces an immediate
  sync pass.
  `agent_join` and `agent_admit` save the peer's dialed or listening address (`team_peer_seen`)
  after membership holds so peers reconnect across restarts without beacons. When an org's
  record or admissions move, each peer is told every head it reads (a peer a record lists only
  now was told nothing of that org at its `Hello`). Nothing else polls.
- The machine's agent (the editor's, `mirai kai agent`: `Agent_Options.control`) writes
  `<store>/agent.json` (process, TCP port, a port on loopback and a random token) and removes it
  as it stops (`kai/control.odin`). The machine's other processes send it one line on that port,
  the token first: `ping`, `peers` (`agent_local_peers`: each live or dialed member with its
  name, address, who dialed and its orgs), `org <org hex>` and `changed <org hex>` (how many
  machines of the org it reaches, `agent_changed` first). Nothing of the wire changes (`kai/5`); a
  file whose agent ended (a crash) answers nothing, so it is stale and ignored. `mirai kai peers`
  shows the running agent's peers, else what an agent of its own reaches within `PEERS_WAIT`;
  `peers_open` does not wait when the running agent reaches none of the org.
  `the_machines_agent_answers_its_other_processes`.

## Who reads what

- A peer is served the heads of the orgs whose member its key is (`agent_heads`) and the chunks of
  those orgs, asked by address in the org's store. A `Want` from a member of another org for one
  it is no member of ends the connection; one from a device no record here lists yet is answered
  `Lack` (it may bring the record that lists it, and reads nothing until then).
- On a server each org has its own store ([server](server.md#the-server)), so an address of
  another org is never there to serve.
- A peer takes from another only what that one's role lets it sign: org versions by the rules of
  [the record](org.md#the-org-record), shared bookmarks and derived data from writers.

## Session invitations

- `kai/share.odin`: an editor hosting a collaboration session of a repository's project offers its
  invitation code to a connected member with one `Share` message (`Offer`, a random `id` and the
  code, up to `SHARE_CODE_MAX` bytes); the member answers `Decline` naming that `id`, or joins.
  The code travels sealed by the members' Noise connection and the sender is the key its
  handshake proved.
- Both ends check the org record they hold (`share_allowed`): sender and receiver are members of
  the org who read the repository (any role but `Node`) and the org lists it. `agent_share_send`
  refuses with `Unauthorized` before anything travels and `Unreachable` when the member is not
  connected; a receiver drops a message that fails the check, and a body that does not parse
  (`share_decode`: a known kind, an offer with a code, a decline without one, nothing after the
  code) ends the connection.
- What arrives waits in the agent's fixed inbox of `SHARE_NOTES_MAX` notes (the oldest goes
  past it), named by the receiver's own record, until the editor takes it (`agent_share_take`,
  no lock while empty). `agent_share_peers` lists the connected members a host may offer to.
- Tests: `share_allowed_takes_members_who_read_the_repository`, `share_bodies_parse_only_whole`
  and `members_offer_and_decline_live_sessions_of_a_repository` in `kai`.

## How machines reach each other

- On a LAN: the beacon, a plain UDP datagram (`BEACON_MAGIC`, the key and the port) every
  `BEACON_SECONDS` on the broadcast of each IPv4 network, also on `KAI_PORT`. A beacon proves
  nothing: whoever it names proves its key in the handshake.
- Across networks: the addresses a peer was last reached at, the address the org lists for a
  member (a server's), and the `peers` of `Agent_Options`. The editor and `mirai kai agent` (without
  `--public`) ask the router to forward their TCP port with PCP, NAT-PMP or UPnP (`net`'s
  `Port_Mapping` with `.TCP`); `agent_addresses` then lists the router's address first, which an
  invite carries. A UPnP mapping the router already forwards to this machine serves and is never
  deleted. `agent_reach` says Local, Connecting or Online; an invite made while the router has not
  answered waits for it up to 1.5 s (`agent_reach_wait`), and the views move when it does.
- Gossip (`Peers`): when a peer connects or first sends `Peers`, when an org's members move and
  when the router answers, each agent tells every peer where it listens (`agent_addresses`, an
  IPv4 `--public`) and where its other connected peers that share an org with that one listen,
  as each said and as this end sees it (address and `Hello` port). Never in answer to every
  `Peers`, so it ends. The receiver keeps the last `DIAL_ADDRESSES` of each member (`heard`, at
  most `HEARD_MAX` members) and wakes `agent_dial_members`: two members connected to a server
  connect to each other and pull from both (`members_that_know_only_the_server_meet_through_it`).
  An address proves nothing: the dial expects the member's key and the handshake proves it. A
  loopback address holds only from a peer on this machine, and a loopback agent (tests,
  `mesh_loopback`) keeps no other.
- Without a router that maps and without a server, a machine on another network is reached only
  at a host:port someone forwarded (`--at` of an invite). A central server (`DEFAULT_SERVER`,
  overridden or disabled with `MIRAI_KAI_SERVER=""`) is the usual way.

## Pulls

- Measured on loopback, dev build: 113 MB in 1000 files pulled in 0.627 s, about 180 MB/s
  (`a_pull_over_loopback_runs_at_tcp_speed` with `KAI_BENCH_MB=113`), where the UDP mesh it
  replaced moved about 1.5 MB/s.
- `agent_pulls` and zero-alloc `agent_pull_of` give per repository the chunks and bytes that
  arrived from every peer, those left in every fetch of it and whether it is whole: true only when
  a pass finds every chunk of every object here, false from a pass only when no chunk arrived
  from another peer meanwhile (`agent_pull_end`). What `mirai kai pull`, the launcher and
  `kai.peers` show; `mirai kai pull` prints it to stderr every 2 s (MB, objects, left, MB/s).
- Once the files are written, `mirai kai pull` takes the builds the project pins from the org's
  derived data (`cook/kai` `pull_ddc`, by manifest and by import key, as a publish shared them), so
  a machine without the importer's tools opens it, and says how many were here, taken and missing.

## Derived data

- A writer publishes what an import or a cook built as a signed `DDC_Record` under
  `kai-ddc-<org hex>/<key hex>`: the key is the hash of the cache ref, and the record names a
  `DDC_Output` that lists every object the result consists of, the cache ref's first. Kai moves,
  keeps and serves a result whole without reading what it is. Two records of one key with
  different outputs are both kept: the build is not deterministic.
- `ddc_accept` keeps only records signed by a writer of the org now. A node keeps every set a
  writer tells it (`agent_ddc_published`) and drops the oldest past `--ddc-quota`
  (`ddc_quota`).
- `cook/kai`'s `peers_open` is what a project's imports and cooks take (`cache.Peers_Open`): when
  the project is a workspace of an org's repository, an agent of the process, over the caller's
  `^store.Store` (borrowed, so what it takes is read at once), dials the org's members and waits
  for every node of the org (or, with none, one member) at most `PEERS_WAIT`, less once its first
  dials ended unconnected (`agent_org_wait`). A miss asks the connected members
  (`agent_ddc_ask`, a `Ddc_Answer`) and takes the output whole: `Missing` only when every member
  asked answered none (or the org has no other), `Failed` when none was connected, one did not
  answer or left, or the transfer was cut, which a refresh reports as such and never imports the
  source here for (`cache.Fetch_Status`). What the cache keeps is published and told to the
  org's nodes. A record whose output
  the asking store already holds whole under the ref is passed over (the caller asked because
  that result did not serve it), and with none left the connected machines are asked. A build
  found here that the org has no record of is published too, so the builds a project came with
  reach the machines that pull it. Before it stops, an agent that published waits until its
  peers ask it nothing for `DRAIN_IDLE` (at most `DRAIN_MAX`, `agent_drain`), so a node takes
  what it was told.
- Publishing a project (`cook/kai` `publish`, so `kai.publish`, the Launcher and
  `mirai kai publish`) also publishes the builds of the packages it pins that the store holds
  whole, under `asset.REF_BUILDS`/<select> and `asset.REF_IMPORTS[_FAST]`/<key>
  (`project_ddc_publish`): a project imported before it was the org's reaches whoever pulls it
  without a source. A running agent tells its nodes of the new sets within `LOOK_SECONDS`. A
  pinned package with no whole build here is counted (`Ddc_Published.missing`): `mirai kai
  publish` warns, the editor and the Launcher notify, and `kai.publish` gives `missing_builds`,
  since the machines that pull build it themselves.
- A refresh that lacks a pinned build re-imports it only as `Import_Options.exact`: an import
  that makes another manifest (content the source reads, such as Unreal's `/Engine`, differs on
  that machine) fails by package and names, pins and shares nothing.

## Transfers

- `agent_transfers` lists what moves with each peer (download or upload; project, DDC or the
  org's records), with bytes, chunks, what a download has left and the speed over the last two
  seconds, from a fixed table of the agent (`kai/transfer.odin`); one quiet for `TRANSFER_KEEP`
  leaves it. A want names no repository: the heads a pull starts from (`agent_roots`) say what
  an upload is for, a peer's later wants follow it until it goes quiet, else the org's one
  repository, else its records. `kai.peers` gives them, and the Team views and the Kai tab
  show them.
