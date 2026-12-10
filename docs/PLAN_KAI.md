# Plan: Kai, what is pending

What of Kai, Mirai's version control, is still to build outside the org server. What is built is
the [mirai-kai skill](../.agents/skills/mirai-kai/SKILL.md)'s: the local model (changes, trees,
conflicts as values, operations and undo, workspaces, drivers) and the org on its server. The
server, its protocol, its increments and where they stand are
[PLAN_KAI_PLATFORM.md](PLAN_KAI_PLATFORM.md).

**Status.** Nothing below is built. Kai is optional per project: `mirai new --no-kai`, or a
project opened without `.mirai/kai`, has no workspace until `kai.init`.

---

## 1. General code and the engine itself

- A standalone `kai` binary distributed independently of `mirai`.
- POSIX symlink tracking: a snapshot skips links and special files. Taking a path back in under
  a folder the list leaves out (`!`), `**` and lists per folder or per machine: `.kaiignore`
  only excludes.
- A power-user terminal CLI: a revset query language, interactive split by hunk (`commit --split`
  takes whole files), `bisect`, `absorb`, terminal `blame`, a pager and shell completions.
- Moving the Mirai engine repository, `cook/workspace` worktrees and the `cook/install` plugin
  catalog off Git, with any `kai git import/export` bridge that needs.

## 2. Org features that need a design over the server

Each is to be designed on the server's documents and checks ([PLAN_KAI_PLATFORM.md, section
3](PLAN_KAI_PLATFORM.md#3-server-state-and-storage)), not on records each machine replicates.

- **Reviews.** A proposal to move a shared bookmark, with comments anchored to lines or to
  fields of an asset (re-anchored across rewrites by `std/diff` and the asset driver), verdicts,
  checks a build machine reports, and a policy a bookmark move must meet.
- **Private files in public repositories.** Paths an org marks private travel and are kept
  encrypted, so a public repository shows no byte or name of them, with a key per scope that
  rotates when a member who could read it leaves.
