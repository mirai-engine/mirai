# Plan: Kai, what is pending

What of Kai, Mirai's version control, is still to build. What is built, its decisions and what was
rejected are the [mirai-kai skill](../.agents/skills/mirai-kai/SKILL.md)'s. The rollout of the
official service is [PLAN_MIRAI_ONLINE.md](PLAN_MIRAI_ONLINE.md).

Nothing below is built, except where it says so. Records and store layouts of v1.0 stay readable
([KAI_FORMAT.md](KAI_FORMAT.md)); versions do not coexist on the wire.

## 1. Repositories on a bucket

**Goal.** Everything durable of the server lives in object storage, so a machine that disappears is
replaced by one pointed at the same bucket.

**Built.** The S3 client, release artifacts on R2 and the MPAK helpers (`kai/hub/packs.odin`: seal,
rebuild an index from trailers, ranged reads, compaction), with a mock S3. The server does not use
the helpers: repositories, cache and authority documents are still on its disk.

**Decisions.**

- Two seams: small documents with a conditional write on one key (`authority.Backing`), and
  immutable blobs. The arbiter of a compare-and-swap is the bucket's conditional write, never the
  memory of the process, so two servers over one bucket lose nothing. A throttled write waits; it is
  not a conflict.
- Never one remote object per chunk: a blob is a sealed pack of up to 64 MiB named by its content.
  Commits and folders go in packs apart from file chunks, so a clone without contents touches few.
  The map from chunk to pack is derived from trailers, never the truth.
- `Head_Set`, `Branch_Move` and `Cache_Put` answer only once every pack they depend on is durable.
- Each team has its own packs, and its cache has packs apart from its repositories'.
- The folder on disk stays for whoever hosts their own server.

**First,** two short trials on the real bucket: concurrent conditional writes, and throughput
between the machine and the bucket.

**Accepted when** a server started with an empty disk over the bucket of a stopped one serves every
ref and object; a `Head_Set` is never answered before its packs are durable; two servers over one
bucket lose no write; and a pack sent many times is put once.

## 2. General code and the engine itself

- Published binaries of the standalone `kai`, which mirai-engine/kai builds.
- POSIX symlink tracking: a snapshot skips links and special files. Taking a path back in under
  a folder the list leaves out (`!`), `**` and lists per folder or per machine: `.kaiignore`
  only excludes.
- A power-user terminal CLI: a revset query language, interactive split by hunk (`commit --split`
  takes whole files), `bisect`, `absorb`, terminal `blame`, a pager and shell completions.
- Moving the Mirai engine repository, `cook/workspace` worktrees and the `cook/install` plugin
  catalog off Git, with any `kai git import/export` bridge that needs.
- Overlapping the checkout with the download of a cold pull. Today they run in sequence, bounded by
  the file system and by the store's one open pack.

## 3. Team features that need a design over the server

Each is to be designed on the server's documents and checks
([the team](../.agents/skills/mirai-kai/references/team.md#the-team)), not on records each machine
replicates.

- **Reviews.** A proposal to move a shared branch, with comments anchored to lines or to
  fields of an asset (re-anchored across rewrites by `std/diff` and the asset driver), verdicts,
  checks a build machine reports, and a policy a branch move must meet.
- **Private files in public repositories.** Paths a team marks private travel and are kept
  encrypted, so a public repository shows no byte or name of them, with a key per scope that
  rotates when a member who could read it leaves.
- **Cache for tools that speak HTTP** (sccache, Bazel): a proxy on the developer's loopback that
  speaks Noise to the server, because without TLS a bearer token must not cross a network in the
  clear.

## Open decision

- Retention of old versions of binaries, the one lever on the storage bill at scale. Default: none,
  nothing a branch reaches is dropped until the bill asks for it.
