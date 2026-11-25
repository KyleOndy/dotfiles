---
name: disk-reclaim
description: Free disk space on the work mac. Runs disk-reclaim quick for the free drops, then works through what needs judgment (merged worktrees, ticket repo clones, old alamode sessions, tart and lima VMs) and asks before each deletion. Use when the disk is full or low, or when asked what is using space.
---

# Reclaiming disk on work-mac

## 1. Free drops, then the survey

Below about 20G free, run `disk-reclaim quick` first. It deletes only what a
rebuild or re-download restores: the Go build cache, golangci-lint and uv
caches, colima's downloaded base images, orphaned envtest servers and their
`$TMPDIR/k8s_test_framework_*` dirs, alamode gcroots outside the current
deployment, then a user `nix-collect-garbage`.

Then `disk-reclaim report`, which changes nothing. Do the areas below
largest first. `du` counts every APFS clone in full, so a worktree or VM
cloned from another frees less than it reads: 13 infra worktrees reading
12G freed 1.8G. Read `df -k /System/Volumes/Data` before and after each
step and report the freed size `df` shows.

Everything past step 1 asks first: list what goes, its size and why it is
safe, then wait for a yes.

## 2. Worktrees with a deleted upstream branch

The report's list is as of the last fetch. Fetch first:
`git -C ~/src/modularml/<repo>/main fetch --prune origin`.

A worktree can go when its PR is merged and it has no local changes:

```bash
gh pr list --repo modularml/<repo> --head <upstream branch> --state all --json number,state
git -C <worktree> status --porcelain
```

Remove with `git worktree remove <path>`, never `--force`, then `rmdir` the
ticket directory above it if it is empty. A closed-unmerged PR, uncommitted
or untracked files, or no PR at all: list them for Kyle, do not remove.
Envtest leaves read-only files under `operator/bin`, so `git worktree
remove` can unregister the worktree and still leave the directory behind;
`chmod -R u+w` it, then `rm -rf`.

## 3. Ticket repo clones

`~/work/tickets/*/repos/<org>/<repo>` is gitignored as re-cloneable
upstream source. Keep the rest of the ticket directory: notes, drafts and
data are the record. A clone can go unless it holds work of its own:

```bash
git -C <clone> log --oneline HEAD --branches --not --remotes   # unpushed commits
git -C <clone> stash list
git -C <clone> status --porcelain | cut -c1-2 | sort | uniq -c
```

A status of only ` D` lines is a checkout cut short, often by a full disk,
and holds nothing. Any other line, `??` included, keeps the clone: git
cannot restore an untracked file. A `pr-<n>` branch is a fetched PR head
only while its tip is what `git ls-remote origin refs/pull/<n>/head`
prints; with commits of its own on top, the clone stays. So does a clone
with a branch of Kyle's own that `git ls-remote origin` does not list.

## 4. Orphaned worktree dirs

A dir whose `.git` file names a missing gitdir. Its `.direnv` still roots
nix store paths, and git cannot show its uncommitted work, so show Kyle the
newest files in it before suggesting `rm -rf`. A nix gc after removing it
frees what it rooted.

## 5. alamode sessions

`~/.local/state/alamode/workspaces/<id>` holds a session's transcript and
private git storage; `records/<id>` is its audit trail. alamode has no
delete command.

Never run git in `<id>/.bare` or `<id>/worktree`, not even `git status`.
The session's agent can write that repository's config, and git would run
what it names (`core.fsmonitor`, a clean filter) as Kyle, outside the
sandbox.

`disk-reclaim sessions` reads the storage as data and changes nothing. It
prints one line per session:

- `clear`: no process holds its lock, every commit its refs, stashes and
  HEADs name is on a branch or tag of its source (or is alamode's launch
  snapshot, or is in the pre-rewrite copy of `~/work`), and its files match
  its HEAD.
- `keep: <reason>`: leave it. To look closer at one that started in a
  checkout, use `alamode sessions peek <id>`, which reads it as data too.

Propose deleting `workspaces/<id>` for `clear` sessions only, then run
`disk-reclaim sessions` again right before the deletion. Check `alamode coord
ls` first: agents it lists as running keep their workspaces. Keep records
unless Kyle says otherwise.

## 6. VMs

- `~/.local/share/alamode-builder/tart`: `builder.json`'s `base_vm` is the
  one in use; its `tart` is the binary to run, under
  `TART_HOME=~/.local/share/alamode-builder/tart`. A `build-<uuid>` VM is a
  build's, kept for inspection and deleted by no one else
  (`nix/pkgs/alamode-builder/README.md`). It stays while `tart list` shows
  it running, and until Kyle has seen its record in `build-<uuid>` under
  `builder.json`'s `record_root`. Other VMs matter only for re-provisioning,
  and so does `tart/cache`. Prune it with
  `tart prune --entries caches --space-budget 0` (without a criterion it
  refuses). They share blocks with `base_vm`: a base VM and an OCI cache that
  `du` put at 62G freed 2.5G.
- `~/.lima/forge-*`: through forge's own commands only; see the forge-debug
  skill. Never `limactl delete` an instance a coordinator agent leases.
- `~/.colima`: `docker image prune -a` frees space inside the VM, not on the
  host. The host file shrinks only when the VM is recreated.

## 7. Needs Kyle

- Old nix system generations need sudo. `make cleanup` drops only those
  older than 7 days; all but the current one is
  `! sudo nix-env -p /nix/var/nix/profiles/system --delete-generations old`,
  then `disk-reclaim quick` for the gc.
- Spotify: leave it alone.
