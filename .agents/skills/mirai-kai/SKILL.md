---
name: mirai-kai
description: Kai, the native version control of Mirai and the org server that is its authority -
  `std/diff` (three-way merge), `kai` (changes, trees, conflicts as values, the operation log and
  undo, workspaces, drivers, the Noise connection and the `kai/8` wire), `kai/authority` (orgs,
  members, roles, repositories, invites, tokens, shared bookmarks by compare-and-swap, device
  heads, file locks), `kai/remote` (upload, pull, members as sources, a machine's orgs),
  `kai/cache` (the org's build cache), `kai/hub` (the server `mirai kai serve`, its sweep and web
  view), `cook/kai` (asset driver, commit and backup, publish, pull, switch, undo, resolve,
  locks), `mirai kai` and the `kai.*` methods. Use when versioning or sharing a project, merging
  or resolving a conflict, undoing, making an org, inviting or joining a device, publishing to
  main or pulling, locking a file, sharing derived data through the org's cache, running or
  deploying a Kai server, or diagnosing why a backup, a publish, a pull or an invite is refused
  or slow.
---

# Mirai Kai

Kai is the version control of a Mirai project and how an org shares it: changes and operations
in the machine's [store](../mirai-store/SKILL.md), and an org on its server (`mirai kai serve`),
which is the one authority of who is in it, where each repository's shared bookmarks are and who
holds which file. A commit, an undo, a merge and a pull of what an earlier one brought ask no
server; a commit's backup, a publish, a pull of what is new and every change of the org do. There is
no account and no Git. Kai is optional per project: a project without `.mirai/kai` has no history
until it is [enabled](#start-a-project-on-kai). It is used from the Kai tab and the org repositories
of the launcher's All projects in the [editor](../mirai-editor/references/kai.md#working-copy), from
`mirai kai`, from the `kai.*` methods and, to read a server's repositories, from a browser.

- `std/diff` (layer 0): line diff and three-way merge; imports nothing of Mirai.
- `kai` (layer 4): records, trees, conflicts, operations, workspaces, the device key and
  profile, what a server said last (`Told`), the Noise connection, the wire (`Msg`, `Refusal`),
  chunk messages and the walks of a history (`Span`, `history_lacking`). It imports `std/*`,
  `store`, `net` (its non-blocking connect alone) and `core:` alone.
- `kai/authority` (layer 5): the server's documents (org, refs with their holds, uploads) over a
  `Backing` of three procedures (get, put, list), with no I/O, clock or randomness of its own.
  It imports `kai` and `core:` alone.
- `kai/remote` (layer 6): what a machine asks of a server: one `Session` per connection, the
  upload, the history and the files it brings, the members that bring files (`Peers`), and `Team`,
  what the machine keeps of its orgs. It imports `kai`,
  `kai/authority` and `store`.
- `kai/hub` (layer 6): the server, its sweep, its replicas, its web view's links and its HTTP
  pages. It imports `kai`, `kai/authority`, `kai/remote` (which never imports it), `store`,
  `std/*` and `core:`. `tools/kai` is `mirai-kai`, which imports
  `kai/hub` alone so that it links statically for a Linux server.
- `kai/cache` (layer 7, package `kai_cache`): the client of an org's build cache, over
  `kai/remote`.
- `cook/kai` (layer 7, package `kai_assets`): what Kai knows of Mirai, the asset driver and the
  project filter, and the operations that need a workspace (commit, backup, publish, pull,
  switch, restore, undo and redo, resolve, locks, the shared cache of imports and cooks). `editor`
  and `tools/mirai` call it and `kai/remote` alike.

## Map

- Changes, trees, how records are stored and checked:
  [records](references/model.md#records) and [trees](references/model.md#trees); a repository
  of the org inside a project: [mounts](references/model.md#mounts).
- Conflicts, merging, the drivers and `std/diff`:
  [conflicts](references/model.md#conflicts) and
  [drivers](references/model.md#drivers-and-diff).
- Operations, undo and redo, the readable log, split, bookmarks, the graph, retention and
  `mirai kai workspace prune`: [operations](references/model.md#operations-and-undo).
- The verbs of `mirai kai` and the `kai.*` methods, and what each does in each state of a
  project: [verbs](references/model.md#verbs) and [states](references/model.md#states).
- Working copy, snapshots, checkout, what the editor pushes, sibling workspaces and sandboxes:
  [workspaces](references/model.md#workspaces); who calls what:
  [surfaces](references/model.md#surfaces).
- What a workspace leaves out, `.kaiignore` and its grammar, `status --ignored`:
  [what is not versioned](references/model.md#what-is-not-versioned).
- The device key, the profile, what a machine keeps of its orgs (`Told`, links):
  [machine](references/org.md#the-machine).
- The org's document, its members and repositories, roles:
  [org](references/org.md#the-org) and [roles](references/org.md#roles).
- Shared bookmarks, device heads and `person@device`:
  [bookmarks and heads](references/org.md#shared-bookmarks-and-device-heads); what commit, its
  backup and publish mean: [commit and publish](references/org.md#commit-and-publish).
- Inviting and joining a device, tokens: [invites](references/org.md#invites-and-joins) and
  [tokens](references/org.md#tokens).
- The connection, the frames, the requests and refusals:
  [connection](references/sync.md#the-connection) and
  [requests](references/sync.md#requests-and-refusals).
- The upload of a backup or a publish, publish (compare-and-swap, what refuses it and how the
  working change stays open), pull (into a workspace, into a new folder) and the files a switch
  or a restore brings: [push](references/sync.md#push), [publish](references/sync.md#publish)
  and [pull](references/sync.md#pull).
- Members that bring the files of a large download beside the server (`Holds`, `Sources`, `Meet`):
  [members as sources](references/sync.md#members-as-sources).
- Locks, watching an org and notes between members: [locks](references/sync.md#locks) and
  [watch](references/sync.md#watch-and-notes).
- The org's build cache (derived data of imports and cooks): [cache](references/sync.md#the-cache).
- What works and what says why with the server away:
  [server away](references/sync.md#with-the-server-away).
- The server `mirai kai serve`, its folder, checking it (`--verify`, pauses, the kill harness),
  limits, quotas, sweep, stopping, web view, signing in and deployment:
  [server](references/server.md#the-server), [state](references/server.md#state-on-disk),
  [verify](references/server.md#checking-a-servers-folder),
  [stopping](references/server.md#stopping),
  [limits](references/server.md#limits-and-quotas),
  [sweep](references/server.md#sweep-and-retention),
  [web view](references/server.md#the-web-view), [signing in](references/server.md#signing-in)
  and [deployment](references/server.md#deployment).
- The Kai tab and the editor's part: [editor](../mirai-editor/references/kai.md#working-copy)
  and [team](../mirai-editor/references/kai.md#team); the commands:
  [common commands](../mirai-projects/references/projects.md#common-commands); merging assets:
  [merge](../mirai-assets/references/cli.md#merge).

## Workflow

### Start a project on Kai

1. `mirai new` makes the project a workspace of a repository in the machine's store, unless
   `--no-kai` (the editor's New Project dialog: "Version control (Kai)"). A project that has none
   takes `mirai kai init`, or in the editor the tab's Enable Kai or `kai.init`. The editor opens
   a project with `.mirai/kai` as its workspace and never makes one by itself.
2. Work in the files. A line of `.kaiignore` leaves a file or a folder out of every snapshot
   and on disk (`mirai kai status --ignored` lists what is left out and why). `mirai kai status`
   snapshots and lists what changed and what is in conflict; `diff` shows it by line or by field;
   `commit` closes the working change `@` (`--amend` describes a change again, `--split` splits one
   by files); `undo [N]` and `redo [N]` walk the operations `log --ops` lists; `resolve` lists and
   settles conflicts; `switch <change>` stands the working copy on another change, and with several
   merges them; `restore <change> [path...]` takes files of one. Agents use Kai by default
   (`mirai session start --sandbox` or `mirai kai sandbox start`, which `reset` or `stop` takes back
   in place; `mirai kai workspace add <folder>` for a sibling folder) and never run `publish` unless
   the owner asks.

### Share it with an org

1. `mirai kai org me <name> <device>` names the person and the machine.
2. `mirai kai org new <name> --server host:port#key [--operator hex]` makes an org on a server
   (`MIRAI_KAI_SERVER` names it when `--server` does not), with this device its admin; the
   operator's secret is what that server printed, unless it runs `--open`.
3. `mirai kai publish --org <org> [--access public|org|listed]` lists the project's repository
   in the org, links the workspace to it and publishes main, in one step (the editor's Publish to
   main, `kai.publish` with `org` and `access`). `mirai kai org repo <org> add public|org|listed`
   only lists and links; `org repo <org> access` changes
   [who it is for](references/org.md#who-a-repository-is-for).
4. `mirai kai commit [-m text] [path...]` closes the working change on this machine, then backs
   it up on the org's server as this device's head when the server answers (others see it as
   `person@device`; one made offline goes up with the next commit or publish; `--offline` asks
   the server nothing); `mirai kai publish [bookmark]` uploads and moves main by compare-and-swap.
   A publish that is refused (a file in conflict, main moved past the working copy, a reader's
   role, the server) says what to do and leaves the working change open as it was: behind main,
   `mirai kai pull`, then publish again (`--retry` does both).

### Bring in another device

1. An admin runs `mirai kai org invite <org> [--role none|reader|writer|admin] [--name person]`: one
   `kai8...` text that admits one device, once, within 72 hours.
2. The other machine names itself (`mirai kai org me`), runs `mirai kai join <text>` (the
   editor: Team, Join), then `mirai kai pull <org> <repository> [folder]` (the launcher's All
   projects: Pull) for main's history and files.
3. In a workspace, `mirai kai pull` brings what the server holds and takes main into the working
   copy: local edits and commits stay, and a file both sides changed is a conflict that `mirai kai
   resolve` settles. `mirai kai pull <bookmark|person@device>` takes another shared bookmark or a
   device's head, and `mirai kai switch person@device` stands on it; the files a change lacks
   on this machine come by themselves.

### Run a server

1. `mirai kai serve --root <folder> [--public host:port]` prints `server: host:port#key` and, unless
   `--open`, `operator: <hex>`: whoever makes an org there needs both.
2. On a Linux machine: `mirai build kai --target linux_arm64`, copy `bin/mirai-kai-linux-arm64`
   and follow [deployment](references/server.md#deployment).
3. For the web view, `--http 127.0.0.1:<port> --web https://<host>` behind a TLS proxy; a
   member signs a browser in with the one-use link its machine prints: `mirai kai org web
   [<org>]`.
4. After the server died, or before it starts on a folder that was copied or restored: `mirai kai
   serve --verify --root <folder>` says whether every document decodes and every ref still
   reaches what it names; it writes no chunk.
5. After something big no ref reaches any more (a backup undone, a device gone),
   `mirai kai serve --reclaim` takes what no ref reaches and no upload under way sent off the disk
   at once, as it starts and at every sweep (what an earlier process wrote within `store.GRACE`
   waits for the first sweep past it).
6. A live backup: `mirai kai serve --root <other> --replica-of <server> --operator <hex>` follows
   that server, serves reads and refuses changes; to promote it, start it again without
   `--replica-of` ([replicas](references/server.md#replicas)).

### Change Kai

1. A new kind of record changes the stored layout: raise the kind's line in `VERSIONS`
   (`kai/types.odin`), the one place an object of another version is refused, add its bounds, its
   case in `walk_children` (`kai/reach.odin`) if it names other objects, and its hostile-input
   test; there is no migration. A document of the server is the same with `DOC_VERSIONS`
   (`kai/authority/authority.odin`) and `hostile_documents_are_refused`.
2. A new request is a `Msg` of `kai/wire.odin` with its body, a case of `request` in
   `kai/hub/server.odin` (a body that does not parse whole ends the connection; a role that does
   not allow it is a `Refusal` with a text that says what to do) and its procedure in
   `kai/remote/session.odin`. A change of the messages raises `NOISE_PROLOGUE`
   (`kai/noise.odin`), so ends of two versions refuse each other at the handshake.
3. An operation the CLI and the editor both need goes into `kai/remote` (no workspace) or
   `cook/kai` (a workspace), never into `editor` or `tools/mirai`; it reports through `t.why` what
   failed and how to fix it.
4. Update the reference that owns the topic in the same task.

## Invariants

- `kai` imports nothing of the engine (`core`, `asset`, `project`, `host`, `engine/*`, `cook/*`,
  `editor`): Mirai enters as a `Driver` and the checkouts a workspace leaves out, from
  `cook/kai`.
- A record is one object of the store with its kind and version in its meta; hostile bytes are
  `Corrupt`, another version is refused without migration. A change's signature is checked by the
  server before a ref names it, never on a local read.
- One operation is one store commit and one undo; each workspace writes only its own ref in the
  `kai-local-*` namespaces, and the machine's own state lives under `kai-machine` and
  `kai-server`, which nothing sends anywhere.
- A conflict is a value in a tree, never a state that blocks work; a checkout writes its partial
  result and the next edit of the file resolves it.
- The editor, `mirai kai` and the `kai.*` methods run the same procedures; a refusal says what
  failed and how to fix it.
- The server is the one authority of an org: members, roles, repositories, invites, tokens,
  bookmarks, device heads and holds (locks) are its documents. A machine keeps what it said last
  and
  shows it, but every change is asked of the server and read back.
- A document is written only while it is at the version its writer read, then tried again
  (`UPDATE_TRIES`): two writers never lose each other's change.
- No ref names a history with a hole: before a bookmark or a device's head moves, the server
  checks that it holds whole every object the target reaches beyond what the refs name, and that
  each new change is signed by its author (`history_lacking`).
- A bookmark moves only from where its mover saw it (compare-and-swap) and only to a change that
  comes from there: what is published is never taken back, and going back is a revert, a new
  change with the files of an earlier place. A device's head moves only by that device.
- Removing a file for good writes no history again: it is a tombstone in the refs that every walk
  leaves out, no ref may move to a tree that still names it and no upload brings it back.
- Every write of the authority another member sees leaves a line in the org's log, which is
  documents of the backing and never a file appended in place.
- A member that brings files is a source, never an authority: it serves only chunks of the
  checkout of the revision the server introduced it for, to the key the server named, each
  checked against its address; what no member brings the server does, so a download is whole
  with no member at all.
- A commit, an undo, a merge and a pull of what an earlier one brought never need the server; a
  call that does need it fails at once with `Unreachable` and a `t.why`.
- A publish that is refused leaves the working change as it was: nothing stays closed and no
  empty change is stacked on it, whatever refused it and whenever.
- One verb brings others' work (`pull`), one stands on another change (`switch`); what a command
  needs of a change this machine lacks comes by itself.
- Every connection is TCP under Noise NNhfs with X25519 and ML-KEM-768; each end signs the
  handshake hash with its Ed25519 device key, and a client names the server's key and refuses
  another.
- An invite and a token are kept as the hash of their secret, which travels once, inside the
  sealed connection; an invite admits one device, once, within its time.
- Each org has its own stores on the server, its repositories and its cache apart: no org reads
  another's objects, and evicting the cache never touches history.
- Only the operator's secret reads every org of a server; a replica changes nothing its primary
  did not, and names no ref before it holds what the ref reaches.
- The first output of a cache key stands, and a key names an output only once the server holds it
  whole. Its store refs are all the server keeps of the cache: their times say what retention
  forgets.
- A hold stops a publish on the server: a bookmark moves only when no lock of another and no rule
  keeps a path it changes from its mover. A lock has no clock: it ends when its holder publishes
  that path or drops it, or an admin drops it with `--force`; a rule persists across publishes.
- Each repository of an org has its own store on the server, and a member's role in it is what
  the org and the repository say (`authority.org_repo_role`): a member of role `None` reads no
  repository it was not given, and everything the server answers goes by that role.
- Who reads a public repository as anyone does is given what was published, its bookmarks and
  what they reach: no device's head, hold or journal, and no history but theirs. The server
  introduces to one another only those with a role of their own in a repository.
- A request a server does not serve yet is read whole and refused (`Invalid`, "this server does
  not ... yet"), never dropped or taken for done.
- A sweep of the server never takes what a ref names or reaches by the time it ends, nor what an
  upload under way sent, and reclaims nothing of a repository where a ref reaches an object that
  does not read ([sweep](references/server.md#sweep-and-retention)).
- What clients and browsers send is bounded and refused with a reason, never trusted. The server is
  trusted as a Git host is: it holds the repositories in the clear and its web view decides what
  each account sees by the role of its device.
- Kai is the only version control of a project that has it. Its snapshots track every file but
  what the structural rules leave out (`.mirai`, a `.git`, `.hg`, `.svn` or `.jj` at any depth,
  the checkouts `plugins/<name>` of the plugins from git its manifest names, operating-system
  litter) and what a line of `.kaiignore` names; nothing else decides which files are versioned,
  and each entry is asked in one place (`kai/ignore.odin`). A project without Kai records
  nothing.
- One list, exclusions alone: no negation, no `**`, no list per folder, machine or person. An
  ignored path is out of the tree and on disk, and no checkout writes or removes it.
- Nothing goes up to a public repository, by publish or by backup, that adds a path named like a
  secret: it is refused before the upload, as the server says the repository is now.
- A mount is a repository of the same org at a pinned revision, versioned by that repository
  alone: its edits go to its working change, the parent's tree names only the pin, and a mount
  this device does not read stays absent and kept, never written, dropped or taken for empty. A
  private part of a project is such a mount of a repository the project owns: whoever reads the
  project and not it never receives its bytes.
- An absent entry (a mount this device does not read, a path a partial workspace's list leaves
  out) is one row, `STAT_ABSENT`: no checkout writes it and no snapshot changes it.

## Verification

- `mirai check` of each touched package (`std/diff`, `kai`, `kai/authority`, `kai/remote`,
  `kai/cache`, `kai/hub`, `cook/kai`, `tools/kai`) and `mirai test <package> --no-gpu` of it. A
  change of `tools/mirai/kai*.odin` or of the server also needs `mirai build kai --target
  linux_arm64` once.
- Model: `a_snapshot_rehashes_only_changed_files`, `hostile_kai_records_are_refused`,
  `conflicts_simplify_and_resolve_by_edit`, `every_operation_undoes`,
  `undo_walks_back_and_redo_walks_forward`, `a_working_change_left_empty_goes_from_the_view`,
  `a_prune_drops_old_operations_and_the_sweep_reclaims_what_only_they_reached`,
  `op_heads_of_two_workspaces_merge`, `a_switch_cut_midway_recovers_on_status`,
  `a_change_splits_by_paths_and_undoes_in_one_operation`, `kai_imports_stay_engine_agnostic`,
  `a_checkout_writes_nothing_outside_its_root_or_into_kai`,
  `a_workspace_added_beside_another_is_forgotten_and_pruned`,
  `an_ignored_path_leaves_the_tree_and_stays_on_disk`,
  `a_checkout_over_an_ignored_path_leaves_the_file_untouched`,
  `a_list_matches_names_paths_folders_and_stars`, `hostile_lists_are_refused_by_line` and
  `an_unreadable_device_secret_is_kept`,
  `a_mount_is_the_files_of_what_it_pins_and_its_edits_go_to_its_repository` in `kai`;
  `a_sandbox_takes_the_project_back_where_it_began` and `a_sibling_workspace_is_added_and_removed`
  in `cook/kai`; `histogram_diff_and_merge3_cases` and `diff_and_merge3_survive_hostile_inputs` in
  `std/diff`; `a_scene_merges_by_field_through_the_driver`,
  `a_merge_that_breaks_its_kind_conflicts_as_ours` and
  `a_conflict_shows_in_the_status_and_resolves_by_side_field_or_edit` in `cook/kai`.
- Connection: `noise_pq_handshake_proves_both_keys_and_refuses_tampering`,
  `noise_handshake_refuses_steps_out_of_order`,
  `a_failed_handshake_leaves_the_accepted_socket_to_its_caller`,
  `an_end_of_another_wire_is_a_version_mismatch_at_once`,
  `a_closure_is_whole_only_when_every_chunk_is_here`,
  `an_address_named_as_two_kinds_is_walked_as_each` and `a_machine_key_made_twice_at_once_is_one` in
  `kai`.
- Authority: `only_who_may_changes_an_org`, `an_org_keeps_its_shape`,
  `an_invite_admits_one_device_once_within_its_time`, `a_token_gives_its_scopes_until_it_ends`,
  `a_bookmark_moves_only_from_where_its_mover_saw_it`,
  `the_journal_keeps_the_last_moves_and_why`, `audit_log_records_every_authority_write`,
  `hostile_log_lines_are_refused`, `a_write_that_lost_a_race_is_made_again_on_what_won`,
  `a_role_in_a_repository_is_what_the_org_and_the_repository_say`,
  `a_lock_holds_until_dropped_or_taken_over`, `a_held_path_moves_only_with_its_holder`,
  `write_rule_persists_across_publishes`, `heads_end_by_what_reaches_them_and_who_left`,
  `an_upload_lives_while_renewed_and_no_longer_than_its_days` and
  `hostile_documents_are_refused` in `kai/authority`.
- Server: `an_org_on_a_server_is_made_and_joined_by_who_may`,
  `a_push_a_publish_and_a_pull_go_through_the_server`,
  `a_bookmark_moves_only_forward_on_the_server`, `a_role_given_up_ends_at_once`,
  `members_bring_the_files_they_hold_and_the_server_the_rest`,
  `a_server_keeps_no_head_it_cannot_stand_behind`, `a_connection_is_the_servers_and_asks_or_ends`,
  `a_cache_keeps_the_first_output_of_a_key`, `an_admin_steers_the_cache`,
  `cache_eviction_survives_restart`,
  `open_server_bounds_free_orgs_per_key_and_address_and_caps_quota`,
  `a_lock_stops_another_publish_on_the_server`,
  `a_chunk_of_one_repository_is_not_served_through_another`,
  `a_member_of_no_role_reads_nothing_it_was_not_given`,
  `a_repository_removed_leaves_nothing_behind`, `a_server_reads_its_secrets_from_one_file`,
  `a_sweep_frees_what_no_ref_names`, `sweep_keeps_mounted_pins_alive`,
  `repo_remove_refuses_mounted_repo_without_force`,
  `a_verify_names_what_a_server_lost_and_nothing_of_a_whole_one`,
  `a_verify_reads_an_object_as_the_store_does`, `a_verify_checks_all_a_server_keeps`,
  `a_verify_takes_the_root_alone`, `a_pause_holds_a_server_at_its_point_until_released`,
  `a_server_stops_though_a_thread_waits_at_a_point`,
  `a_server_killed_at_any_moment_keeps_what_its_refs_reach`,
  `a_server_killed_at_a_point_leaves_main_old_or_new`,
  `a_server_swept_while_it_is_written_keeps_what_its_refs_reach`,
  `a_ref_moved_during_the_mark_keeps_what_it_reaches`, `an_upload_longer_than_the_grace_completes`,
  `a_sweep_reclaims_nothing_under_an_unreadable_object`, `an_upload_that_ended_is_reclaimed`,
  `a_cache_key_set_during_a_sweep_names_a_whole_output`,
  `a_web_view_shows_each_one_what_it_may_see`,
  `the_web_view_opens_what_its_links_name_and_refuses_cross_site_posts`,
  `a_web_link_signs_in_once_within_its_time`, `a_web_link_refuses_hostile_bytes`,
  `a_hostile_link_ends_the_session`, `an_unknown_org_makes_nothing_on_a_server`,
  `the_web_view_answers_100_continue_and_stops_with_idle_clients`,
  `a_replica_mirrors_writes_passes_verify_and_promotes_cleanly`,
  `client_connects_over_ipv6_loopback` and `hub_http_refuses_hostile_requests` in `kai/hub`;
  `an_address_of_either_family_crosses_the_wire_as_sixteen_bytes` in `kai`;
  `cache_client_recovers_after_outage` in `kai/cache`; `pipelined_get_fills_high_latency_link`,
  `hostile_answers_end_the_session` and `a_member_ends_a_meeting_at_a_hostile_frame` in
  `kai/remote`.
- Flows: `a_project_publishes_to_main_and_another_machine_pulls_it` (commit, backup, a switch
  that brings files, locks, a stale publish, a pull, and with the server stopped a commit and a
  pull), `a_publish_that_would_drop_main_is_refused`, `a_revert_takes_main_back_in_a_new_change`,
  `an_obliterated_file_leaves_server_and_member_stores_without_rewriting_history`,
  `a_publish_that_is_refused_leaves_the_working_change_as_it_was`,
  `each_verb_acts_or_says_why_in_each_state`,
  `a_workspace_behind_main_pulls_and_keeps_its_work`, `a_pull_of_what_main_holds_is_main`,
  `a_held_file_moves_only_with_its_holder`, `mount_pins_reproduce_history_and_hide_unreadable_repo`,
  `a_private_file_in_a_public_repo_is_invisible_to_outsiders_and_reproducible_at_old_revisions`,
  `sparse_pull_fetches_only_selected_paths_and_commits_preserve_absent_files`,
  `a_workspace_leaves_out_the_checkouts_of_plugins_from_git`,
  `a_project_in_no_org_says_how_to_link_it`, `public_publish_refuses_secret_paths` and
  `a_build_machine_bears_a_token_of_the_orgs_cache` in `cook/kai`;
  `two_machines_of_an_org_share_derived_data_through_its_cache` in `cook/import/sources`.
- Editor: [its focal tests](../mirai-editor/references/kai.md#verification).
- Documentation: `uv run scripts/check_docs.py --fix` (rewraps long lines, then checks).
