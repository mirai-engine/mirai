# Kai formats and compatibility

What Kai v1.0 writes, and what every later version owes to it. The
[mirai-kai](../.agents/skills/mirai-kai/SKILL.md) and
[mirai-store](../.agents/skills/mirai-store/SKILL.md) skills say how Kai works; the code is `kai/`
and `store/`.

## The contract

| What | From v1.0 on |
| --- | --- |
| Records and store layout | A newer Kai **always reads** every older record and layout, from v1.0. |
| Wire | Strict: both ends speak the same version, or the connection is refused saying so. |
| Workspace state and server documents | Not covered: neither is signed or shared as history. |

- **Records are never migrated in place.** A commit's signature covers its bytes, and its address
  covers them too: rewriting one breaks the signature, its revision and every commit after it. So
  old records stay as they are, and the reader is what grows.
- **Reading is one way.** An older Kai refuses a record or a layout newer than itself. It never
  guesses, and never writes over what it does not read.
- **Formats before v1.0 are not covered**: other versions of a kind and layouts other than 6 are
  refused.
- `kai/format_v1_test.odin` and `store/format_v1_test.odin` hold v1.0 as literal bytes, with their
  addresses and a signature. When one fails, the change broke the contract: fix the change, not
  the vector.

### Change a format

1. Give the kind its next number in `VERSIONS` (`kai/types.odin`) and write only that one.
2. Keep the reader of every number since v1.0, chosen by the version in the meta. What an old record
   lacks gets a value its reader states.
3. Add vectors of the new version in a file of their own. Of the old ones only the half that writes
   goes.
4. A change of the store's layout moves `LAYOUT_VERSION`, and `store.open` goes on reading the old
   ones. The cuts, the node and BLAKE3 are what addresses rest on: changing them for new objects
   leaves old objects readable, but the same file then has two addresses.

Today there is one version of each, so the readers compare for equality; the first change adds the
choice.

## Store layout 6

Integers are little endian and structures have no padding. The root's file `LAYOUT` holds
`mirai store 6` and a line feed.

- **Address:** BLAKE3, 32 bytes, of the uncompressed bytes of a chunk. An object's is that of its
  root node.
- **Cuts:** FastCDC 2020, normalized level 1, over chunks of 32 KiB at least, 64 KiB as the target
  and 256 KiB at most. The gear table is splitmix64 from the seed `0x6d69726169`; the masks are
  `0x924924a492490000` before the target and `0x9124489224890000` after it.
- **Node** (24 bytes): `MNOD`, version 2, level, 2 zero bytes, entries `u32`, groups `u16`, meta
  bytes `u16`, total `u64`. Then its entries (address, size `u64`) and, in the root, its groups (32
  bytes each) and its meta.
- **Pack:** `packs/<writer hex>-<number hex>.pack`. A head (`MIRPACK3`, writer, time made), frames,
  and once sealed a trailer and a footer.
- **Frame:** a head of 48 bytes (kind, codec, log2 of the alignment, a zero, stored `u32`, raw
  `u32`, address, CRC-32 of the 44 bytes before it), then its data, aligned. Kinds: 1 chunk, 2 ref,
  3 touch, 4 tombstone, 5 commit. Codecs: 0 as it is, 6 MDC3. Only what a commit frame closes is
  read.
- **Trailer:** the addresses in order, their locations (30 bytes each), 256 counts by first byte,
  the other frames, and a footer of 48 bytes that ends in `MIRSEAL3`.
- **Index:** `index/` holds the generation a sweep last folded the sealed packs into.

No address covers how MDC3 packs a chunk, so its encoder may change. Its decoder reads every frame
ever written.

## Records

Each is one object. Its root's meta is `KAI1`, the kind `u8`, a zero byte and the version `u16`; a
folder adds its totals (files `u32`, conflicts `u32`, bytes `u64`). Reserved bytes are zero, and
bytes that break a rule are `Corrupt`.

| Kind | Number | Version | Bytes |
| --- | --- | --- | --- |
| Folder | 1 | 3 | Entries by name: kind, name length `u8`, name, address, size `u64`, files `u32`, conflicts `u32`, `File_Id`. |
| Conflict | 2 | 3 | Head, then side, base, side...: address, size `u64`, kind, path length `u16`, path. |
| Commit | 3 | 2 | Head, parents, coauthors, attachments, description, signature. |
| View | 4 | 2 | Head, heads, workspaces, branches (a flag says `protected`), their terms, names. |
| Operation | 5 | 3 | Head, parents, rewrites, description. |
| Stat index | 6 | 1 | Head, a row per file by path, paths. |
| Note | 7 | 1 | A count `u8`, then texts, each after its length `u8`. |
| Told | 8 | 1 | A count `u32`, revisions, and a document of the server as it came. |

- **`File_Id`** is 16 bytes, zero only for a folder.
- **Names:** no entry is called `.git`, `git~1`, `.kai`, `.kai-part`, `.hg`, `.svn` or `.jj`, in any
  case: written to a disk it would change what another program runs there (`part_valid`).
- **Signature:** Ed25519 (RFC 8032) of the author's key over every byte of the commit before it. The
  meta is not signed, but the address covers it.
- The fields of each head are the `#packed` structures of `kai/`, in their order.
- **Attachments** of a commit are a type (four ASCII letters as a `u32`) and an object. These two
  mean something to Kai, and so does any other whose object is a folder or a conflict: what it names
  is checked, sent and kept with it. The object of the rest is bytes.

  | Type | Object |
  | --- | --- |
  | `NXAS` | The code of a Nexus change: a folder with a folder for each module. A commit has one. |
  | `KWIP` | The bytes `kai-1/wip` and a line feed: the commit is a working copy nobody committed. |

## Keys of derived data

A result of the cache has the key
`BLAKE3("kai-1/ddc-cache" || toolchain || namespace || 0 || name)`, `toolchain` being 32 bytes. In a
namespace whose results run on one system (`space_of`, `kai/cache/space.odin`) that key goes with
its target into another. The namespaces that leave a machine are a closed list
([spaces](../.agents/skills/mirai-kai/references/sync.md#the-cache)):

```text
text(s) = u32le(bytes of s) || s
BLAKE3(text("kai-1/ddc-target") || key || text(arch) || text(os) || text(abi)
       || u32le(count of flags) || text(flag)...)
```

For the toolchain `00..1f`, the namespace `cache-native-tools` and the name `n`, the first key is
`e547697b99022ad9ff89fe7d0b3e7e2dda4e4dec1ec902183e67b08e72189599`, and with a target:

| Target | Key |
| --- | --- |
| `amd64`, `linux`, `gnu`, `-O2` `-g` | `95515a0654ce0de2390c1378cfb09cea85afb5cae3aa1de10f78606affea92ea` |
| `amd64`, `linux`, `gnu`, no flags | `51d31b2fe1b40d01249a77dca60464a734545ae1ca1030c4a5b03eb209eea838` |
| `arm64`, `darwin`, no ABI, no flags | `a95ec527241625cfa6f16906e1689e4a35d2dcf4f10ba77f81aaffe7130b23a7` |

## Authority v2

The standalone backing lives under `<root>/state/`. A backing implements get, prefix
list and compare-and-swap put. A zero expected version creates a document. An empty
write deletes it. The version is an opaque 32-byte value. Complete a pending catalog
write before serving a read. The optional `Accounts` resolver and `hub.Extension`
are host hooks. Extension document kinds start at 16.

Documents start with `KAU2 | kind:u8 | 0:u8 | version:u16le`. User and catalog
writers use version 2 and accept version 1 on read. Other kinds use version 1.
Fields follow in order, packed, little endian. IDs are 16 bytes, keys
(Ed25519), hashes and revisions are 32 bytes. Paths use lowercase hex IDs. Times
are signed Unix nanoseconds (`i64`), strings are UTF-8 prefixed by their byte count
(`u16`), lists have a `u16` count unless marked otherwise, flags and enums are bytes.
Owner is `kind (user=0, team=1), id`. Roles in order are none, reader, writer, admin.

| Kind and key | Body |
| --- | --- |
| 1 · `user/<id>` | id, handle, name, devices[(key, name, added, revoked)], recovery_hash, passkeys[(credential_id, public_key, sign_count:u32, name, added_at)] |
| 2 · `team/<id>` | id, handle, name, maker ID, cache policy, members[(user ID, role)], departed[(user ID, left)], invites[], tokens[(hash, scopes, issuer ID, expiry, label)] |
| 3 · `repo/<id>` | id, owner, name, visibility (private=0, public=1), team access (inherit=0, explicit only=1), members[(user ID, role)], invites[] |
| 4 · `catalog` | generation:u64, five u32-counted indexes, pending kind and optional redo data |
| 5 · `refs/<repo_id>` | Five u16 counts followed by branches, device backups, locks, moves and obliterated objects in [encoder order](../kai/authority/refs.odin). A nonzero private overlay revision, when present, occupies the last 32 bytes. |
| 6, 7 · `uploads/<repo_id>`, `artifacts/<repo_id>` | [Upload leases](../kai/authority/uploads.odin) and [artifact records](../kai/authority/artifacts.odin) |
| 8 · `proposal/<repo_id>/<num>` | repo ID, number:u32, status, author ID, title, body, target branch, winner:u16, created, updated, solutions[], comments[] |

`Team.cache_policy` is a byte with `Writers=0` and `Tokens_Only=1`.
`Token.scopes` is a one-byte bitmask with `Read=1<<0`, `Cache_Read=1<<1` and
`Cache_Write=1<<2`. A refs move contains the branch name, from revision, to
revision, device key, time and `Move_Why` byte, in that order. The valid reasons
are `Publish=0`, `Create=1`, `Obliterate=2` and `Merge=3`.

Audit segments use `audit/<owner_id>/<u32be_hex>`. The owner ID is 32 lowercase
hex digits. Encode the segment number as four **big-endian** bytes rendered as
eight lowercase hex digits, starting at `00000000`. Each segment holds plain
text without a `KAU2` header. Each line is
`<unix_ns> <device_key_hex> <repo_id_hex_or_-> <message>\n`, with `-` for an
owner-wide event. Browser actions without a device use a zero key and prefix
the message with `user <principal_id_hex>`. Start the next segment when a line would take a nonempty
segment past 256 KiB.

The catalog indexes are (lowercase handle, owner), (owner, lowercase repo name, repo ID),
(device key, user ID), (code hash, scope kind, scope ID) and (credential ID, user ID).
The fifth index is absent in version 1. A pending kind of zero
ends the record. Otherwise read the target ID, expected version and remaining document
bytes, apply the conditional write idempotently, then clear the pending kind by CAS.
Handle and per-owner name lookups are case-insensitive. Read the canonical handle
from the owner document. Transfers require admin rights on both the current
and destination owners. Revocation retains the device binding and must leave
at least one active credential across both devices and passkeys.

A user has up to 256 devices and 32 passkeys. Each credential ID (1–256 bytes)
and raw COSE public key (up to 2,048 bytes) has a u16 byte length. Credential IDs
are globally unique. The 32-byte recovery hash is zero when unset. Version 1
ends after devices. UDP `kai/29` `User_Read` still emits that device-only layout
and excludes recovery and WebAuthn data. An HTTP principal can own repositories
without an Ed25519 key. Browser merges use the server key in the legacy refs
journal when there is no source device. Device-specific locks still check the
actual device key.

A persistent invite is (invite ID, hash, role, issuer ID, expiry, max uses:u16,
uses:u16, label). Scope kind is repo=0 or team=1. Issue 12 random symbols from
`23456789ABCDEFGHJKLMNPQRSTUVWXYZ` in three groups of four. Hash the uppercase
symbols without separators, padded with zeros to 32 bytes, using SHA-256. Return
the code once. Redemption grants the role and increments uses in one update.
Reject a repository redemption by an existing or inherited member before
consuming a use. Public read access alone does not count as membership.
Zero maximum means unlimited. Remove exhausted or revoked grants and their index entries.

Proposal numbers start at 1, allocated by conditional creation. In
`proposal/<repo_id>/<num>`, encode `<num>` as unpadded decimal ASCII. The
document body stores the same number as `u32le`. Solution numbers are one-based
within a proposal. Status order is open, merged, closed.

- Solution = number:u16, status, author ID, title, head, base, commit ID, created,
  updated, reviews[], checks[].
- Review = author ID, verdict (comment, approve, request_changes), revision, body, time.
  Check = name, status (pending, passed, failed), summary, time.
- Comment = id:u32, author ID, solution:u16 (0 for general discussion), path, line:u32,
  revision, body, time.

## Branch selection and public history

A plain branch name resolves locally first. The CLI suffix `@remote` selects
the server tip explicitly in `diff`, `merge`, `restore` and `switch`. Branch
mutations use a bare name with `kai branch <name> --remote --remove [--force]`,
`kai branch <name> --remote --protect` or `kai branch <name> --remote --unprotect`.
The text listing combines matching names. The JSON report keeps separate
`branches`, `shared` and `other_devices` fields.

Before a private repository becomes public, the server scans history reachable
from branches and open solutions over both UDP and HTTP. A later deletion still
leaves the original file in history. Permanently obliterated objects are excluded.
There is no `kai access --force` override. The client also checks history before
uploading a push, backup or proposal to a public repository.

The [15 filename patterns](../kai/secrets.odin) use case-insensitive ASCII glob
matching. Only the exact basenames `.env.example`, `.env.sample`, `.env.template`
and `.env.dist` are exempt from `.env.*`. Matching parent directories remain
blocked. Workspace ignore rules are independent of this check.

## Storage boundaries

The repository store is `<root>/repos/<repo_id>/`. Branches, device backups and
open solutions retain history there. Readers see branches and open solutions.
Closing a solution releases its root. A winning solution stays reachable through
its branch. Transferring ownership changes quota accounting and leaves the path intact.

The isolated store `<root>/repos/<repo_id>/private/` contains ordinary signed commits
with one shared tip across branches. Only its own sweep follows the overlay root.
Public history, packs, proposal diffs and commit diffs never follow it. Only actual
members can read its tip and objects. Anonymous access, a public read grant and
build tokens confer no overlay access. Private writes require writer access.

Workspace state lives under `.kai/`, outside every tree. The local store defaults
to `~/.kai/store`. Set `KAI_HOME` to relocate the parent directory. A Told record tracks overlay
synchronization, rules and conflicts. The tracked `.kaiprivate` patterns themselves are public.

## Wire · kai/29

The [UDP transport](../transport/README.md) authenticates the device with an
Ed25519 identity claim bound to its transport key and the exact protocol string.
Reject protocol mismatch. The default UDP port is 7350. Each frame is a u32 length
followed by a kind byte and payload, at most 1 MiB + 64 KiB including kind.
[Msg](../kai/wire.odin) defines the byte numbers in declaration order and the
complete payloads. Extension messages start at 0xc0.

RPCs carry a u32 request ID after the kind. Replies echo it in Ok or Fail
(refusal byte and detail). Chunk and continuation frames also carry this ID.
Use the same little-endian integers, IDs and keys as above. `sized(s)` means a
`u16le` byte length followed by the UTF-8 bytes of `s`. Reply layouts below
exclude the kind and request ID.

- User registration and pairing bind device keys to principals. Pair codes expire
  after ten minutes. Repository RPCs name a repo ID. Resolve the current owner
  and grants on the server. Watch_Repo scopes events to a repository.
- `Pair_Make` returns 9 raw ASCII bytes (`XXXX-XXXX`). `Invite_Make` returns
  14 raw ASCII bytes (`XXXX-XXXX-XXXX`). Neither code has a length prefix.
- `Repo_Read`, `Team_Read` and `Refs_Read` each return one raw `KAU2` document
  including its header, with no outer length prefix.
- `Directory` returns `sized(owner_handle)` followed by uncounted member records
  until EOF. Each record has the following layout.

  ```text
  id:[16]u8, role:u8, sized(handle), sized(name),
  (key:[32]u8, sized(device_name))*, zero_key:[32]u8
  ```

  Only active devices appear. The 32 zero bytes end that member's device list
  and have no device name. Public readers without membership receive just the
  owner handle.
- Private_Graph, Private_Missing, Private_Put, Private_Put_End and Private_Get use
  the ordinary transfer bodies and the isolated store. Private_Move takes repo,
  expected revision and next revision. It returns missing count:u32 and held revision.
- Proposal_List takes repo and after:u32. It returns u32-sized documents in
  ascending order. Other proposal calls return one document. Large replies send
  one or more `Proposal_Part` frames before the final `Ok`; each `Proposal_Part`
  payload after the request ID MUST hold between 1 and `FRAME_FILL` (1,048,576)
  bytes, and the total concatenated size is bounded by `DOCUMENT_MAX` (4 MiB).
  Concatenate the parts and the final `Ok` payload in order before decoding.
  Create takes title, body and target after repo. Read adds number:u32 to repo.
  Submit, Comment, Review, Merge and
  Close add solution:u16 after number. Submit adds head and title (0 creates a
  solution), Comment adds path, line:u32 and body, Review adds verdict and body.
  Close with 0 closes the proposal.
- `Web_Token` has no request body. A registered active device receives
  `sized(one_time_token), sized(http_public_origin)`. Each string has its own
  `u16le` length. An unset origin still contributes a zero length.
  The server derives both user ID and device key from the authenticated connection.

## HTTP API v1

`--http IP:port` enables a separate plain HTTP listener. Terminate TLS at a proxy.
One request per connection, 16 KiB header limit, 1 MiB JSON body limit, Content-Length
framing. API responses use `Cache-Control: no-store`. JSON IDs are lowercase hex,
times are Unix milliseconds and enum values lowercase. Errors are `{"error":"…"}`.
Use 400 for malformed input, 401 for invalid sessions or missing login, 403 for
forbidden actions, 404 for missing or invisible resources and 409 for conflicts.
Every mutating API request, including token redemption, requires `X-Kai-Requested: 1`.

A `Web_Token` is 32 random bytes in lowercase hex, single-use and valid for
60 seconds. The CLI prints `<origin>/#token=<token>`. The app immediately clears
the fragment with `history.replaceState` and posts the token to `/api/v1/auth/redeem`.
The app asks before replacing a signed-in session. Query-string login is removed.

The server holds at most 4,096 tokens and 8,192 seven-day sessions in RAM.
Each user can have 32 sessions. Creating another evicts that user's oldest session.
Each session has an independent 32-byte secret, principal ID, creation time,
expiry and source (device, passkey or approved browser). Approved browsers
retain the approving device key or passkey ID. Verify the user and credential
on each authenticated request and SSE tick. Revocation invalidates matching
sessions, including those approved by the revoked credential. Recovery invalidates every session
for the user. Restart discards all ephemeral state. Set `kai_session` with
`HttpOnly; SameSite=Lax; Path=/; Max-Age=604800`, adding `Secure` for an HTTPS
external origin or forwarded HTTPS.

### WebAuthn and pairing

Use unpadded base64url for WebAuthn binary values, including credential IDs.
Creation requires discoverable credentials and user verification. Request
attestation `none`, accept any format and validate `authData` without trusting
the attestation statement. Store the registration counter unchanged on login.
The supported algorithms are ES256 (P-256), EdDSA (Ed25519)
and RS256 (PKCS#1 v1.5 with SHA-256). The RP ID is the hostname of
`--http-public`. Origins must match exactly. Use a lowercase hostname and omit
default ports. For local passkeys use HTTP on localhost with the bound port.
Challenges are 32 random bytes, single-use, bound to the requested operation
and valid for five minutes. At most 1,024 challenges can be pending, with 16
per IP. Auth requests have a 64 KiB limit.

Rate limits, pending entries and open signup use the TCP peer address (IPv6 /64).
With `--http-public` and a peer of `127.0.0.1` or `::1`, use the single bare
address in `X-Real-IP` instead. The proxy must overwrite this header. Missing,
duplicate or malformed headers fall back to the peer.
A 60-second window allows 60 auth requests, 180 polls in a separate budget
and up to eight recovery starts. Rate limits return 429.

For signup, send `handle` and optional `name`. Closed servers require a valid
`invite_code` or hex `operator` secret. Invite signup also redeems the invitation.
Open signup shares UDP's three-account daily IP budget. Adding a passkey
requires the same session for start and finish. Both steps, device approval,
credential deletion and recovery code rotation require a direct passkey or
device login at most ten minutes old. Stale and QR-approved sessions receive
403 `{"error":"reauth_required"}`. Sign in directly and restart the action.

Recovery requires `handle` and `recovery_code`. Generate 16 random bytes and
encode as unpadded Base32 in groups of four (last group of two). Store only
SHA-256 of uppercase ASCII without spaces or hyphens. Recovery rechecks this
digest inside the catalog CAS, rotates it and replaces all passkeys while
retaining native keys.
The code is disclosed once in the successful signup, recovery or rotation response.
Signup and invitation redemption write separate documents. If membership
cannot be written after signup, the response includes `invite_error`. Save
the recovery code and retry redemption with the authenticated account.

Start pairing without a username. Keep the 256-bit hex poll secret private.
Share only the approval URL (`/pair/:code`) or code (`XXXX-XXXX`). Up to 500
requests live for ten minutes, with five per IP. For native clients, sign the UTF-8 text
`kai-device-pair:<code>:<proof_challenge>` using the device's Ed25519 key,
including the hyphen and lowercase hex challenge exactly as returned. Send
the hex signature on the first poll. Approval and verified possession may
arrive in either order. The second step attaches the key. Successful polling
consumes the request once. Unknown, expired or consumed requests return 404.

### Routes

Routes below are relative to `/api/v1`. `R` denotes `/repos/:owner/:name` and
`P` denotes `R/proposals/:number`. URL-encode components and query values.

| Method and path | Contract |
| --- | --- |
| GET /health | ok, protocol |
| POST /auth/redeem · POST /auth/logout | {token} → {user} and cookie · delete session, clear cookie with Max-Age=0 → {ok} |
| POST /auth/recovery/rotate | {} → {recovery_code}. Generate the first code or replace the previous one. |
| POST /auth/sessions/revoke-others | {} → {revoked}. Any authenticated session can close the same user's other sessions. |
| POST /auth/register/start | {intent: signup, add_passkey or recover, passkey_name?, …} → {challenge_id, publicKey} |
| POST /auth/register/finish | {challenge_id, response: {clientDataJSON, attestationObject}, passkey_name?} → signup 201 or recovery 200 {user, recovery_code} with cookie, or addition 201 {passkey} |
| POST /auth/login/start | {} → {challenge_id, publicKey} for discoverable credentials |
| POST /auth/login/finish | {challenge_id, credential_id, response: {clientDataJSON, authenticatorData, signature, userHandle?}} → {user} with cookie |
| DELETE /auth/passkeys/:id · DELETE /auth/devices/:key | Base64url credential ID or hex device key → {ok}. Removing the last credential returns 409. |
| POST /auth/device/start | {kind: web or native, label?, device_key?} → {code, poll_secret, approve_url, expires_ms, proof_challenge?}. Native requires a 32-byte hex key. |
| GET /auth/device/:code · POST /auth/device/approve | Signed-in preview → {kind, label, code, expires_ms}. Approve {code} → {ok}. |
| POST /auth/device/poll | {poll_secret, signature?} → {status: pending}, {status: approved, user} with cookie, or {status: approved, user_id, handle, name, server} for native |
| GET /me · GET /repos | authenticated, has_recovery_code, sessions_count, optional user (id, handle, name, devices[{key, name, revoked}], passkeys[{id, name, added_at}]), teams[], repos[] · {repos[]} only. Guests see public repos and no teams. |
| POST /repos | Authenticated {name, owner?, visibility?} → 201 {repo_id, owner, name, visibility, personal, clone_cmd}. Owner defaults to personal. Team creation requires team admin. Visibility defaults to private or can be public. |
| GET R | repo_id, owner, name, visibility, personal, role, default_branch, branches[{name, head}], locks_count, open_proposals_count, private_files_count, readme. List rows use numeric branches and open_proposals. |
| GET R/tree?ref=&path= | ref, rev, path, entries[{name, path, kind, size, private}]. Ref defaults to main. Accept branch or reachable full revision. Only members on named main see merged overlay entries. |
| GET R/blob?ref=&path= · GET R/raw?ref=&path= | path, size, private, binary, mime, raw_url, optional UTF-8 content up to 512 KiB · bytes with MIME, nosniff and sandbox CSP |
| GET R/commits?ref=&limit=&before= | ref, commits[{id, short_id, parents, author_handle, author_name, device, timestamp_ms, message, tips}]. Default 50, maximum 200. Exclusive revision cursor. Tips are exact branch matches. |
| GET R/commits/:rev | Commit plus files[] against first parent, or empty tree for a root |
| GET R/proposals?status= · POST R/proposals | {proposals[]} filtered by all/open/merged/closed · {title, body, target_branch} → proposal |
| GET P · GET P/diff | Proposal with solutions, reviews, checks and comments · {files[]} for ?solution=k against its base or ?compare=a,b between two solution revisions |
| POST P/comments · POST P/reviews | {solution, path, line, body} · {solution, verdict, body}. Reviews require membership. |
| POST P/merge · POST P/close | {solution} → updated proposal. Merge requires writer, exclusive repository gate, complete history, fast-forward and lock checks. Advance target by CAS, mark winner, close competitors, notify. |
| GET R/locks · DELETE R/locks?path=&force= | {locks[{path, holder_handle, device, branch, since_ms, own}]} · holding account or admin with force=1 |
| GET R/access · PATCH R/access | Member grants and admin-only invites · admin sets {visibility} or {transfer} (team handle or personal). Opening access always scans history. Blocked paths return 409. A force field returns 400. |
| POST R/members · DELETE R/members/:handle | Admin sets {handle, role} or removes a direct grant |
| POST R/invites · DELETE R/invites/:id | Admin creates {role, days, max_uses, label} → {id, code, url} or revokes by ID |
| GET /invites/:code · POST /invites/:code/redeem | Public valid, kind, role, label, expires_ms, uses, max_uses without repository identity · authenticated redemption → {ok, role} |
| GET /events?repo=owner/name | Server-sent events for one visible repository |

`POST /api/v1/repos` accepts a valid repository folder name of up to 64 UTF-8
bytes. For a team owner, pass its handle. An unknown team returns 404, a
non-admin gets 403 and a duplicate name under that owner returns 409. The
response uses the canonical owner handle. Before the first push, the default
branch is `main` and the branch, root tree and commit lists are empty.

A repo role is `guest` for a public reader without a grant. A personal owner and
owning team admins have admin rights. Direct grants take precedence over inherited
roles for other users. Access returns visibility, owner, personal, role and
members[{handle, name, role, source}]. Only admins receive invites[{id, role,
label, expires_ms, uses, max_uses}].

Proposal summaries include number, title, body, author_handle, target_branch,
status, created_ms, updated_ms, winner (0 until merged), solutions_count,
comments_count, approved_count and changes_requested_count. Count the latest
non-comment verdict per reviewer and current solution head. Detail adds
solutions[{number, title, author_handle, head, base, status, created_ms, updated_ms,
reviews, checks}] and comments[{id, author_handle, solution, path, line, body,
revision, created_ms}]. Every write to a proposal returns the updated detail.

Diff files carry path, status (added, modified, deleted), binary, old_size, new_size,
additions, deletions, hunks[{lines[{kind, old, new, text}]}] and raw URLs for
existing sides. A zero line number means that side has no line. Bound text work
to 512 KiB per side, 4 MiB and 30,000 lines per response. `truncated` marks omitted previews.

SSE uses `text/event-stream`. Send a blank line after every event or keepalive.
Keep idle streams alive every 15 seconds. Kinds are `refs`, `locks` and `proposals`. Updates from
both transports may coalesce. Recheck visibility and login before delivery. Consumers refresh the
affected view and reconnect after a disconnect. There is no replay cursor.

```text
event: update
data: {"kind":"refs","repo_id":"0123456789abcdef0123456789abcdef"}

: keepalive

```
