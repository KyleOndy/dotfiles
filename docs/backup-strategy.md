# Backup strategy

Three copies, two places, one offsite. tiger holds the live primary, pika
pulls a second local copy, and S3 Glacier Deep Archive holds the offsite
one.

This document is the design, the reasoning, and what is actually running.
Anything not yet built is under [What is left](#what-is-left).

State as measured 2026-08-04, with pool capacity and `storage/photos`
re-measured 2026-09-01. The numbers go stale; the shape does not.

## Scope

In scope, and the only things in scope:

- `storage/photos`, 513G used, 327G referenced. The curated photo library
  plus `_provisional`.
- `storage/backups`, 650G used, 319G referenced. `kristen`,
  `kristen-data`, `kyle`, `videos`, `apps`.
- `storage/projects`, working video projects. The Resolve trees under
  `~/resolve` on trex plus the Resolve project library, pushed by
  `backup-resolve-projects`. Tiers 1 and 2 here; its offsite copy comes from
  a different bucket by a different route, below.

That is ~1.12 TB on pika once tiger's snapshot history comes along, and
637 GB of current files across 157,301 objects for the S3 tier.

`storage/photos` was 513G used and 327G referenced on 2026-08-04. It is 963G
and 749G now, which is most of why the pool moved from 80% to 85% in a month
and is the number to watch before adding anything else here.

### The archive tier is not universal

`storage/projects` never reaches the archive bucket. It gets an offsite copy
anyway, from a different source, to a different bucket, on a different
lifecycle. Worth being precise about, because "backed up offsite" is true of
it and "tier 3" is not.

Tier 3 is built to keep family photos and documents forever, on a credential
that cannot delete, with permanent removal reserved to a lifecycle rule.
Video wants the opposite: a holding pen you empty on purpose when a project
ships. Putting the two in one bucket would mean a delete verb on the
credential that also reaches the photos, and `tf/video-scratch.tf` says why
that boundary is a bucket rather than a prefix:

> a bucket boundary is much harder to get wrong than a prefix-scoped policy
> when the thing being deleted is irreversible.

So the shape is:

```
trex ~/resolve --sync--> ondy-video-scratch-*   project/  Standard-IA
                                                footage/  Deep Archive
```

Pushed from trex by `backup-resolve-projects --s3`, not from pika. The
replica is not the source: pika holds a copy for restoring after a mistake,
and the laptop holds the working tree the offsite copy is taken from. Two
paths from one project, which is a real difference from photos, where every
offsite byte comes off the replica.

The mechanism is still absence, not a filter. `s3-archive-push` units are
declared per dataset in `pika/configuration.nix`, so a dataset nobody
declares never enters the archive tier, and there is no exclusion list to
keep in sync.

Out of scope, deliberately:

- **`storage/media`** (4.34T). Re-acquirable. Not worth the drives.
- **`storage/immich`** (339G). Immich's own library: 63,816 photos and
  videos (233G) uploaded from a Google Photos Takeout export in April 2026,
  plus thumbnails, transcodes and Immich's nightly database dumps. No
  External Library is configured, so none of it comes from the curated
  archive, and in a sample of 40 uploads, 24 had no copy there. Losing the
  dataset loses that library, and we accept that.
- **tiger's root disk.** jellyfin, navidrome, sabnzbd, prowlarr, the
  \*arrs, and the monitoring stack are all rebuildable from the flake.
  Jellyfin's watch history is the exception, since no flake rebuilds who
  watched what, so it gets copied into `apps/` (below).
- **`storage/scratch-big`, `scratch/scratch`, `storage/data`.** Scratch is
  scratch. `storage/data` holds a disposable 111G copy of an old home
  directory, and anything saved through the `tiger-data` share lands there
  with no second copy.
- **Ingest.** Google Photos handles phone capture. Camera cards reach the
  library through `backup-photos` and `photos-promote`, run by hand.

### The one rule that makes this work

The backup boundary is the dataset. Nothing gets backed up because it is
important. It gets backed up because it lives in `storage/photos`,
`storage/backups` or `storage/projects`.

Anything new that matters has to be made to land in one of those three
datasets. That is a deliberate constraint, not a limitation. It means the
question "is this backed up?" has a one-word answer you can check with
`zfs list`, instead of an audit.

The dataset now answers a second question the same way. It sets not just
whether a thing is backed up but how far it travels, because the tier 3
push is declared per dataset. "How many copies does this have?" is still
`zfs list` plus one glance at the push units, never a per-directory audit.

### Writers into storage/backups

Kristen's Windows laptop mirrors her profile, less `AppData` and temp
files, into `/mnt/backups/kristen-data` with Syncthing, whenever it is at
home and awake. See [windows-backup.md](windows-backup.md).

Its freshness alert works differently from the others. Every other writer
here runs on a timer on a host we control and reports its own success
(the git bundles, histdb, mail, the UDM pull and the Jellyfin copy through
node_exporter's textfile collector),
so absence is measurable from the inside. The laptop is not, so tiger asks
its own Syncthing every 15 minutes whether the laptop is connected and fully
synced, stamps a file when it is, and alerts on the stamp's age. Any future
writer that lives off-fleet needs the same treatment.

`/mnt/backups/kyle` holds the git bundles below, the dotfiles git-crypt
key, shell history and mail, and `/mnt/backups/apps` holds \*arr backup zips that
carry API keys, the UDM's backups and Jellyfin's watch history. tmpfiles holds them at 0700, `kyle` and `root` respectively,
because nothing but those accounts reads them on tiger and pika reads through
`zfs send`. They are `d` rules rather than `z`: `/mnt/backups` is owned by
kyle, and `z` rejects the step to root-owned `apps/` as an unsafe path
transition.

trex pushes `backup-git-repos` into `/mnt/backups/kyle/git` four times a
day: one git bundle per repo under `~/src`, plus the git-crypt key of any
repo that has one. Most of those repos have no remote, so this is their
only second copy. A bundle is one file written whole, so the archive tier
holds one object per repo rather than every loose object and superseded
pack, and a copy can never catch git mid-write.

tiger pulls kyle@ondy.org and kyle@ondy.me from MXRoute, and
kyleondy@gmail.com from Gmail, into `/mnt/backups/kyle/mail` every hour.
It's mbsync with `Sync Pull`, so it never writes to the server. Deletions
are mirrored, and the undo for a deleted message is a snapshot. For
ondy.org that covers INBOX, Archive and Sent; Deleted Messages and Junk stay
on the server. ondy.me is being retired, so every folder is kept. Gmail
keeps INBOX and All Mail, which holds every label except Spam and Trash.

trex keeps its own maildir for notmuch, but that one syncs both ways, so a
mistake there reaches the server and it doesn't count. The cost of this one
is that tiger holds each account's full password
(`shared-tiger-trex.yaml`), which can also delete mail and send as that
address.

tiger pulls the UDM Pro's newest Network autobackup and Protect config zip
into `/mnt/backups/apps/udm` at 03:00, as `network.unf` and `protect.zip`.
The names are fixed, so each pull replaces the last. sanoid's tiers decide
how many copies we keep, and the archive tier holds one version a day until
the noncurrent expiry drops it.

The Network app backs up settings only (`autobackup_days` 0), about 140 KB,
every day at 00:00 UTC (`autobackup_cron_expr` `0 0 * * *`). The default
carries 30 days of stats at about 20 MB, and unpoller already has those in
VictoriaMetrics. A console's UI has no control for either, so both were set
through the API, and a firmware update could quietly put them back. A
`network.unf` near 20 MB means the stats came back; one that stops changing
means the schedule did.

The stored schedule was `0 0 * * 1` (Mondays). The app ran nightly anyway
until a save through the API on 2026-10-14 made it follow that value, and
the next night had no backup. The console's "System Backups: Auto (Weekly)"
checkbox is the UniFi OS backup below, not this one.

A `.unf` holds the Wi-Fi keys and VPN keys, which is why it lives under the
0700 `apps/`. The UniFi OS console backup (admins, console settings) is not
pulled. The UDM uploads that one to the UI account itself.

tiger never gets a shell on the gateway. Its key, sops key
`udm_backup_ssh_key`, can only stream a tar of the two newest files, and the
UDM's sshd takes keys only. UniFi policy `tiger ssh to unifi console` lets
tiger's two MACs reach the Gateway zone on tcp/22, beside
`tiger to unifi console` for unpoller's 443. The line lives in the UDM's
`/root/.ssh/authorized_keys`, which survives firmware updates but not a
reset or a replacement. To put it back, from trex:

```
command="tar -cf - -C /data/unifi/data/backup/autobackup $(cd /data/unifi/data/backup/autobackup && ls -t autobackup_*.unf | head -n1) -C /etc/unifi-protect/backups $(cd /etc/unifi-protect/backups && ls -t unifi_protect_backup.*.zip | head -n1)",from="10.25.89.6",restrict ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIONZv0SzLf8x0vPshePkMirOWZKnDCo4iHDTnc19mO/6 udm-backup@tiger
```

A new UDM also brings a new host key, which `udm-backup` pins.

`jellyfin-history-backup` copies Jellyfin's watch history into
`/mnt/backups/apps/jellyfin/watch-history.db` at 03:30. It's one SQLite file,
about 2 MB: each user's played state and resume points (`UserData`), the
activity log, and the Playback Reporting plugin's history, plus each watched
item's name and path so it reads without Jellyfin. Usernames go in. Password
hashes, API keys and device tokens stay out.

Jellyfin's own nightly backup doesn't cover this. It's a 3 GB zip, mostly
metadata, on the same root disk, and it skips the plugin's database.

Putting played state back into a rebuilt Jellyfin means writing `UserData`
rows with Jellyfin stopped. Item IDs are a hash of type and path
([LibraryManager.cs](https://github.com/jellyfin/jellyfin/blob/4b4b4cd94d8d3fe20b2b2b576edbc5cfa933fe07/Emby.Server.Implementations/Library/LibraryManager.cs#L631-L650)),
so they carry over as long as the library paths do. User IDs don't, so match
users by `Username`. Nobody has tried it yet.

### Writers into storage/projects

One, `backup-resolve-projects` on trex, run by hand. It mirrors two trees:
`~/resolve` to `/mnt/projects/resolve`, and Resolve's project library to
`/mnt/projects/resolve-project-library`.

Both, together, or neither is worth having. `~/resolve` holds the footage
and the shot lists; the library holds the timelines, grades and bin
structure that reference them, and Resolve keeps it under Application
Support rather than in the project folder. Backing up the project folder
alone loses every edit decision ever made, and nothing about the on-disk
layout hints at that. Hence one command rather than two rsync invocations
someone has to remember to pair.

It mirrors with `--delete`, so cleaning up a finished project locally
removes it from tiger on the next run, after which it ages out on the
retention under [Tier 1](#tier-1-tiger): recoverable for 30 days to two
months on tiger and 60 days to three months on pika, then gone. That is the
intended lifecycle for a dataset on a pool near the 80% where ZFS
allocation slows, and it is why the script refuses to run against a
missing or empty source. `--delete` from an empty tree is a one-command
wipe of the copy that exists to survive exactly that class of mistake.

It also skips the library, loudly and with a non-zero exit, while Resolve is
running. The library is a live SQLite database, and a copy taken with it
open restores as a corrupt project, which is worse than no copy because it
still looks like a backup. The footage tree is plain files and syncs either
way, so a run with Resolve open is a partial success reported as a failure,
never a silent one.

`--s3` pushes the same two trees to the video scratch bucket instead, split
by storage class: `01_Footage` to `footage/` in Deep Archive, everything else
plus the library to `project/` in Standard-IA. The two modes are independent.
tiger is the copy you restore from after a mistake; the bucket answers "the
house is gone" and nothing else.

The first footage push is roughly 31 hours against a 24.6 Mbps uplink and
uncapped, since awscli only exposes `max_bandwidth` as a config file key and
setting it would throttle every other use of the profile. Run it when nobody
needs the line. Afterwards it is a directory walk, because camera footage
stops changing the day the trip ends.

Being run by hand makes it the second writer here whose absence is not
measurable from the inside, in both modes. It has no freshness alert yet, for
the reason in [What is left](#what-is-left).

## Architecture

```
tiger (DMZ)                  pika (LAN)                  AWS
-----------                  ----------                  ---
storage/photos    --send-->  tank/photos     --sync-->   Deep Archive
storage/backups   --send-->  tank/backups    --sync-->   Deep Archive
storage/projects  --send-->  tank/projects        x       (see below)

trex ~/resolve ------------------------------- --sync-->   video scratch

raidz1, 3x 4TB SMR           mirror, 2x 6TB SATA         versioned
sanoid, snapshots            sanoid, prune only          put-only IAM
75% full                     NVMe root, on UPS           no --delete
```

Read the arrows as trust, not just data. tiger starts none of them. pika
pulls from tiger and pushes to S3, and trex pushes its own.

tiger holds no credential for pika and none for any backup bucket. If
tiger is compromised, the blast radius is tiger. Its only AWS keys are
Route53's, for DDNS and ACME.

That property is the reason the topology is worth the second host at all,
and it is the thing to check first when changing anything here.

## Tier 1: tiger

tiger does not get restructured. You do not rebuild the only writable copy
of the data.

Sanoid (`services.sanoid` in `tiger/configuration.nix`) covers `storage/backups`
(hourly 4, daily 31, monthly 3, yearly 1), `storage/photos` (daily 8,
monthly 3, yearly 1) and `storage/projects` (hourly 24, daily 30, monthly
2, no yearly). `autoScrub` is on, and `autoSnapshot` stays at its default,
off.

`storage/projects` is the only one without a yearly tier, and the asymmetry
is deliberate. A video project is finite: it ships, the footage gets
deleted, and a yearly snapshot would pin those blocks for a year. Its
retention is sized to survive an accident, not to archive. Hourly is there
for the few hundred KB of edit decisions that change every session, and
costs almost nothing for the footage beside them, since unchanged blocks
are shared between snapshots rather than copied.

Long history is pika's job, not tiger's. tiger keeps enough to undo a
mistake without touching the replica, and its monthly and yearly tiers
exist to create the snapshots pika keeps. sanoid on pika prunes and never
creates, so a tier tiger sets to 0 is a tier pika cannot keep, while a
count of 1 still creates one per period. Replication runs nightly, so each
one reaches pika long before tiger replaces it.

The cost of that split: anything older than three months exists on pika
and nowhere else. Before it, tiger's yearly tiers pinned blocks of long
deleted files on an 85% pool; the 2023 yearly on `storage/backups` alone
held 112G that pika already had.

sanoid prunes only its own `autosnap_*` names. A snapshot taken by hand,
like `storage/photos@pre-trip-fold`, stays on tiger until someone destroys
it.

The unsnapshotted datasets are a decision, recorded here so it reads as
one: `storage/media` and `storage/scratch-big` are replaceable,
`storage/data` holds nothing worth a copy, `scratch/scratch` is scratch,
and losing `storage/immich` is a risk we accept.

The pools were created by hand and are not declared in Nix. The `disko`
input was removed in `e94efb4e`, so this stays manual, and any new dataset
needs the same treatment.

A new dataset also needs its root chowned once. The `systemd.tmpfiles` rule
that owns the mountpoint runs before the mount on the activation that first
introduces it, so it lands on the directory the mount then covers and the
dataset root stays `root:root`. Boot orders it correctly, so it happens once
per dataset. `systemd-tmpfiles --create --prefix=<mountpoint>` settles it
without a reboot.

What is recorded is partial: the `zfs create` for `storage/projects` and
`storage/immich`, and the `acltype=posixacl` that `storage/photos` needs,
as comments beside their `fileSystems` entries in `tiger/configuration.nix`. The
`zpool create` that made `storage` itself is written down nowhere.
Rebuilding tiger means reconstructing it from `zpool history` on a pool
that, in the scenario where you need this, no longer exists. Worth fixing
before it is needed.

### Delegating send to pika

Pull needs no write permission on tiger at all:

```bash
zfs unallow -u svc.syncoid storage
zfs allow -u svc.syncoid send,hold,release storage/photos
zfs allow -u svc.syncoid send,hold,release storage/backups
zfs allow -u svc.syncoid send,hold,release storage/projects
```

That runs as the `zfs-delegate-syncoid` unit in `tiger/configuration.nix`
rather than by hand, because `zfs allow` lives in dataset properties and a
recreated dataset would silently drop it. It is idempotent, so it reapplies on every
activation.

The `unallow` comes first because an older grant on the pool carried
`destroy`, `mount` and `snapshot` down to every dataset. A narrower grant
on a child does not revoke a wider one above it.

Snapshot creation stays with sanoid on tiger, so syncoid runs with
`--no-sync-snap` and never needs the `snapshot` verb.

`hold,release` is for `--use-hold`. After each pull syncoid holds the
snapshot it just landed, on both ends, and releases the previous one.
tiger keeps 4 hourlies and pika pulls daily, so without the hold the newest
snapshot pika has would be gone from tiger by the next pull, and the only
way to land an incremental from an older common snapshot is to roll pika
back to it. The cost is log noise: tiger's sanoid fails to prune the held
snapshot on every run until the next pull moves the hold, logs it, and
carries on with exit 0.

## Tier 2: pika

An ODROID-H2 on the LAN. Quad-core Celeron J4105, 32GB of DDR4, a 500GB
NVMe root, and two SATA3 ports fed from the board's own 15V supply. One of
three boards that ran as `w1`, `w2` and `w3` until `58aed155` retired them,
which means an identical spare sits on the shelf and a dead backup host is
a ten minute swap rather than a project.

The pool is a mirror of two shucked WDC WD60EDAZ-11U78B0, 6TB 5400rpm.
1.12T used of 5.3T. Board and both drives are on a UPS: brownout during a
write is the cleanest way to fault a pool, and one 15V brick carries all of
it, so there is exactly one thing to protect.

The J4105 has no ECC support. Neither did the Pi this plan replaced, and
ZFS on non-ECC memory is no worse off than any other filesystem would be.
Recorded rather than solved.

Provisioning is not in Nix. The full sequence, from the nixos-anywhere
kexec through partitioning to `zpool create`, is recorded in the comment at
the foot of `pika/configuration.nix`.

### Isolation comes from the router

tiger sits in the DMZ. pika sits on the LAN. The DMZ cannot initiate
connections to the LAN.

That is a stronger guarantee than an SSH forced-command, because it is
enforced by a device that is not the one we are defending against. pika
opens every connection: syncoid pulls from tiger, vmagent and alloy push
metrics and logs to tiger, `histdb-backup` rsyncs shell history into one
write-only directory on tiger, and the S3 sync goes straight out.

pika also takes nothing from tiger as a binary substituter.
`deployment_target.nix` hands every NixOS node
`trusted-substituters = [ "ssh://svc.deploy@tiger.dmz.1ella.com" ]`, and
pika's `trusted-substituters = lib.mkForce [ ]` empties that list. pika is
the host that insures against tiger, so it accepts no store paths from it. That covers its
own system too: trex hands x86_64-linux builds to tiger, so pika's deploy-rs
node sets `remoteBuild = true` and pika builds its closure itself.

### Two flags that would undo all of it

**Never `zfs recv -F`. Never `syncoid --force-delete`.**

Both make the receiving side roll back or destroy datasets to match the
source. A compromised tiger cannot reach pika, but it can absolutely answer
a request pika made. Those two flags turn that answer into a wipe of the
second copy.

`--force-delete` is opt-in. `-F` is not: syncoid 2.3.0 appends it to every
`zfs receive` unless it is given `--no-rollback`
([syncoid#L911-L913](https://github.com/jimsalterjrs/sanoid/blob/v2.3.0/syncoid#L911-L913)).
Without `--no-rollback`, every nightly pull of `tank/backups` runs `-F` and
destroys the previous day's hourlies on pika, because tiger has already
pruned the snapshot they follow. The same flag lets a tiger that destroys
its own snapshots roll pika back past them.

So it is closed twice. `pika/configuration.nix` passes `--no-rollback`, and
delegates `receive:append` rather than `receive`. OpenZFS refuses a forced
receive to a holder of `receive:append`
([zfs_ioctl.c](https://github.com/openzfs/zfs/blob/zfs-2.4.4/module/zfs/zfs_ioctl.c#L963-L987)),
so losing the flag in some later edit fails the pull instead of rolling
pika back. Resumable receives (`-s`) and the first full receive into a
new dataset do not need `-F` and still work. A pull that would need a
rollback now fails, `BackupReplicaStale` fires 36 hours later, and the
rollback becomes a decision someone makes by hand.

The `--use-hold` described under
[Delegating send to pika](#delegating-send-to-pika) is what keeps the
normal case from needing one.

### Received datasets are readonly

`recvOptions = "o readonly=on"` on all three legs, set on receive rather
than by hand afterwards, so it is true from the first stream rather than
from whenever someone remembered.

This one has a trap worth recording. A property named in `recvOptions` must
also appear in `localTargetAllow`, or `zfs recv` logs a permission error per
stream, skips the property, and still exits 0. The receive succeeds, the
dataset is writable, and nothing reports it. `localTargetAllow` is trimmed
to `create,mount,readonly,receive:append,hold,release`: the module default
also grants `change-key`, `compression`, `mountpoint`, `receive` and
`rollback`, and nothing here sends raw encrypted or raw compressed streams
or rolls back. The module grants these at the start of each run and revokes
them at the end, so `zfs allow tank/photos` between runs shows nothing.

Verify with `zfs get readonly tank/photos tank/backups tank/projects`, not
by reading the config.

### Retention must be longer on pika than on tiger

The invariant: pika retention >= tiger retention, always.

```
              tiger                       pika
tank/backups  hourly 4, daily 31,         hourly 4, daily 60,
              monthly 3, yearly 1         monthly 36, yearly 15
tank/photos   daily 8, monthly 3,         daily 30, monthly 24,
              yearly 1                    yearly 10
tank/projects hourly 24, daily 30,        hourly 24, daily 60,
              monthly 2, no yearly        monthly 3, no yearly
```

`tank/projects` holds no yearly tier because tiger creates none, and a tier
tiger does not produce is a tier pika cannot keep.

sanoid on pika has `autosnap = false`. It prunes and never creates. If it
ever prunes faster than tiger does, tiger dropping an old snapshot cascades
into the backup and the second copy quietly becomes a mirror of the first
rather than a longer history of it.

### A received dataset does not mount itself

`zfs recv` leaves a newly created dataset unmounted even with `canmount=on`
and a mountpoint set. It mounts on the next boot, or when someone runs
`zfs mount`.

That matters because `aws s3 sync` against an empty mountpoint is
indistinguishable from a healthy run that had nothing to do. Both push and
reconcile check `zfs get mounted` first and exit non-zero, which turns the
silent case into a failed unit and a firing alert.

Seen once for real, on the first receive of `tank/backups`.

## Tier 3: Glacier Deep Archive

Bucket `ondy-archive-resolved-pug`, two prefixes, `photos/` and
`backups/`. Defined in `tf/archive-backup.tf`.

Plain files, `aws s3 sync`, no restic. Symlinks are skipped
(`--no-follow-symlinks`): `s3-archive-reconcile` lists regular files only, so
a followed link is an object the weekly prune delete-marks and the next
push uploads again, a new Deep Archive version per link per week. The 14
in-tree links under `_provisional` carry such stacks, which age out on the
noncurrent clock below. Their targets sit beside them in the tree and are
pushed under their own keys.

That is a deliberate trade. restic would give us client-side encryption,
dedup, append-only snapshots, and real integrity verification. What it
takes away is the thing that matters most for family photos: anyone with
the bucket credentials and a browser can get them out. An encrypted repo
needs the tool plus a password that has to outlive me.

For irreplaceable photos, recoverable-by-a-non-technical-person wins. Same
reasoning drives SSE-S3 over client-side or SSE-C: a key that must survive
the event this bucket exists for is the same problem twice.

One bucket rather than two. The prefixes have identical policy, get
restored together, and share a credential. Two buckets with identical
policy is two things to drift.

### Storage class is set on the PUT

`s3-archive-push` passes `--storage-class DEEP_ARCHIVE`. There are no
lifecycle transition rules anywhere in `tf/archive-backup.tf`.

Transitions have refused to move objects under 128 KB since September 2024
([lifecycle transition constraints](https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-transition-general-considerations.html#lifecycle-configuration-constraints)).
Under a transition-based rule every sidecar and small JPEG would sit in
Standard forever at 23x the price, and nothing would report it. Setting the
class at PUT time also avoids a transition request per object.

### Two credentials, split on one verb

A simple DELETE against a versioned bucket cannot destroy anything. It
inserts a delete marker and the data survives as a noncurrent version.
Permanent removal requires DELETE with a `versionId`, gated by
`s3:DeleteObjectVersion`
([deleting object versions](https://docs.aws.amazon.com/AmazonS3/latest/userguide/DeletingObjectVersions.html#delete-request-use-cases)).

So no host in the fleet holds `s3:DeleteObjectVersion`.

| Credential          | Verbs                                              | Used by                        |
| ------------------- | -------------------------------------------------- | ------------------------------ |
| `svc.archive-push`  | ListBucket, GetObject, GetObjectVersion, PutObject | daily push                     |
| `svc.archive-prune` | ListBucket, DeleteObject                           | weekly prune, manual reconcile |

Neither holds `s3:RestoreObject`, and nothing else in `tf/` does either, so
no service credential can bring a Deep Archive object back. See
[tiger and pika are both gone](#tiger-and-pika-are-both-gone).

A fully compromised pika can write 157,301 delete markers and destroy zero
bytes. Permanent removal is exclusively the lifecycle rule, running as S3
rather than as anything holding a key.

The account is the remaining hole: the terraform admin key can delete any
version. `tf/archive-backup.tf` therefore sets S3 Object Lock with a
default retention of 365 days in GOVERNANCE mode, which puts every new
version beyond the admin key's ordinary deletes, and beyond the lifecycle
rule, for a year from its PUT. GOVERNANCE can still be lifted by a principal
holding `s3:BypassGovernanceRetention`, which neither service credential
does. COMPLIANCE would remove that escape for everyone including root, and
Object Lock can never be switched off once on, so the mode is a deliberate
choice, not a default to tighten later without thinking.

It is a standalone `aws_s3_bucket_object_lock_configuration`, not
`object_lock_enabled = true` on the bucket, because that argument is
`ForceNew` in hashicorp/aws 5.x
([bucket.go#L381-L387](https://github.com/hashicorp/terraform-provider-aws/blob/v5.100.0/internal/service/s3/bucket.go#L381-L387))
and plans a replacement of the bucket.

MFA Delete would give a similar property and was considered. It is
incompatible with having any lifecycle configuration at all
([lifecycle configuration constraints](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lifecycle-mgmt.html)),
and the noncurrent expiry below is what keeps this affordable, so the IAM
split does the job instead.

### Pruning

`noncurrent_version_expiration` at 365 days, plus
`expired_object_delete_marker` and a 7 day
`abort_incomplete_multipart_upload`.

Never under 180, because Deep Archive bills a 180-day minimum and charges
a prorated early-deletion fee for anything removed sooner
([Glacier pricing considerations](https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-transition-general-considerations.html#glacier-pricing-considerations)),
so a shorter window saves nothing. 365 rather than 180 because a mistake or
an encrypted tree can sit unnoticed for longer than six months, and it
matches the Object Lock retention, so neither clock outlives the other.

The push never passes `--delete`. Orphan removal is a separate weekly job,
`s3-archive-reconcile --prune`, with the prune credential and a safety
threshold: if orphans exceed 5% of the objects under that prefix it
refuses, sets `s3_reconcile_prune_blocked`, and exits non-zero so the unit
fails.

A large orphan set almost never means you deleted a lot. It means the
source listing is wrong, and acting on it would propagate that to the one
copy that survives the house.

The prune runs on pika, not by hand. A manual reconciliation is a
reconciliation that never happens, and this repo already has the receipt
for that: `photos-fanout.sh` skipped its external HDD leg on every run for
months, exit code 0 each time, because best effort with no alerting is
indistinguishable from not trying.

### Bandwidth

The uplink measures 24.6 Mbps, but for minutes to an hour at a time its
capacity falls to about 11 Mbps (seen on 2026-10-14 and 2026-10-15). A push
sending more than the line carries fills the modem's buffer, and every
offsite path, the public aliases included, sees seconds of latency. So the
push is capped under the dips, at 1 MB/s (about 9 Mbps on the wire) with two
concurrent requests, in `/etc/aws/s3-archive-push.conf`. awscli says to lower
`max_concurrent_requests` along with `max_bandwidth`, since many requests
sharing a low cap time out.

It is a config file rather than a unit environment variable because awscli
has no env var for `max_bandwidth`. Measured at a 2 MB/s cap, a concurrent
speed test dropped from 2.94 MB/s to 2.30 MB/s.

The seed is therefore slow on purpose. 637 GB at 1 MB/s is about seven
days.
Steady-state daily deltas are minutes.

### Schedule

| Unit                       | When           |
| -------------------------- | -------------- |
| `syncoid-storage-*`        | daily, 00:00   |
| `s3-archive-push-photos`   | daily, 04:00   |
| `s3-archive-push-backups`  | daily, 06:00   |
| `s3-archive-prune-photos`  | Sundays, 12:00 |
| `s3-archive-prune-backups` | Mondays, 14:00 |

Fixed offsets rather than `After=` ordering on syncoid. A stuck pull should
delay the push, not cancel it. Two hours between the pushes so the two
directory walks do not contend for the uplink.

Each prune lands hours after its prefix's push, because a file still
uploading reads as missing. If the push is still running anyway, the
reconcile skips that run rather than score it.

### Cost

637 GB of current files across 157,301 objects. Sizes here are binary GB,
which is how S3 measures storage.

|                     | Deep Archive                         |
| ------------------- | ------------------------------------ |
| Storage             | ~$0.67/month                         |
| Full restore        | ~$54                                 |
| Minimum retention   | 180 days                             |
| Per-object overhead | 40 KB (8 KB of it at Standard rates) |

Storage breaks down as $0.63 for the data, $0.03 for the 8 KB of
Standard-rate metadata per object, and half a cent for the rest. Restore is
$1.59 of bulk retrieval, $3.93 of retrieval requests across 157,301
objects, and ~$48 of egress after the first 100 GB. The egress dominates,
which is worth knowing before designing anything around partial
restores.

Sources: [AWS S3 pricing](https://aws.amazon.com/s3/pricing/) for the
180-day minimum and the 40 KB metadata charge,
[Deep Archive rates](https://www.usage.ai/blogs/aws/storage-cost/glacier-deep-archive-pricing/)
for $0.00099/GB-month storage and $0.0025/GB bulk retrieval.

At $0.67/month, cost is not what constrains this tier. Recoverability is.

## Verification

Four layers. The first three are alert groups in
`monitoring-stack/vmalert.nix`; the fourth is the drills.

### Why none of it watches an exit code

`SystemdServiceFailed` looks like coverage and is not. A `oneshot` that
never runs never enters `failed`. A disabled timer, a misfire, a host that
was down at the trigger: all invisible.

Every backup alert here is absence-based. It alerts on the lack of a fresh
success, not on the presence of an error.

That also fixes the ordering within each group. Absence rules come before
staleness rules, because a missing dataset or an empty one deletes the
timestamp series outright, and `time() - <nothing>` matches nothing at all
rather than firing.

### 1. Replication freshness, group `backup_replication`

| Rule                           | Fires when                                  |
| ------------------------------ | ------------------------------------------- |
| `BackupReplicaDatasetMissing`  | no snapshot metrics for a pika dataset, 1h  |
| `BackupReplicaEmpty`           | dataset exists, zero snapshots, 2h          |
| `BackupReplicaStale`           | newest snapshot older than 36h              |
| `BackupReplicaCriticallyStale` | newest snapshot older than 72h              |
| `BackupSourceSnapshotsStale`   | tiger's own snapshots older than 36h        |
| `BackupSnapshotsMassLoss`      | count under half its 3-day high, either end |
| `BackupDatasetShrank`          | `used` under 80% of its 3-day high          |
| `BackupSnapshotInFuture`       | newest snapshot dated over 1h ahead         |

Freshness is measured the same way on both ends, so the pair says which end
broke. Stale on pika alone is replication. Stale on both is sanoid on
tiger.

Metrics come from `zfs-snapshot-exporter` in
`deployment_target.nix`, through the node_exporter textfile collector,
except `BackupDatasetShrank`, which reads `zfs_dataset_used_bytes` from
zfs_exporter and so keys on `name` rather than `dataset`.

The last three watch history being taken away while the chain still runs,
which no freshness rule can see. `used` counts snapshot space, so it drops
when snapshots are destroyed, not when files are deleted.
`storage/projects` is left out of the shrink rule because emptying it is its
lifecycle. A snapshot dated in the future pins the freshness timestamp
ahead of now, which silences both staleness rules for that dataset.

### 2. Pool health and scrub age, group `zfs_storage`

`ZpoolNotOnline`, `ZpoolScrubStale` (45 days), `ZpoolNeverScrubbed`, and
`ZpoolScrubMetricMissing`.

That last one is the absence check on the absence check: a host reporting
`zfs_pool_health` but no `zfs_pool_scrub_end_timestamp_seconds` has lost
`ZpoolScrubStale` without anyone noticing.

Note the metric rename recorded in `DASHBOARD_CONVENTIONS.md:531`:
`zfs_zpool_*` became `zfs_pool_*`, and the `poolname` label became `pool`.
Easy to write a rule that silently matches nothing.

### 3. Offsite freshness and reconciliation, group `offsite_archive`

| Rule                           | Fires when                                    |
| ------------------------------ | --------------------------------------------- |
| `S3ArchivePushNeverSucceeded`  | a prefix has no success timestamp at all, 24h |
| `S3ArchivePushStale`           | last clean sync older than 36h                |
| `S3ArchivePushCriticallyStale` | last clean sync older than 96h                |
| `S3ArchivePushMassUpload`      | one run uploaded over 5% of the prefix        |
| `S3ArchiveObjectsMissing`      | source files with no object in the bucket, 6h |
| `S3ArchivePruneBlocked`        | orphan threshold refused a prune              |
| `S3ReconcileStale`             | no comparison in 14 days                      |
| `S3ReconcileNeverRan`          | a prefix has no comparison at all, 8d         |

`S3ArchivePushMassUpload` reads `s3_archive_push_uploaded_objects`, the
count of `upload:` lines from the last completed run, retries included. A
normal day rewrites a sliver. A run that rewrites a large share is a bulk
import or the source being rewritten under it, and every overwrite pushes
the good version onto the noncurrent clock.

`S3ArchiveObjectsMissing` is the one that earns the tier. It is the failure
where the sync believes it is current and the offsite copy is not, which is
exactly what went unnoticed for a year under the old fanout arrangement.

These rules go quiet during an initial seed, which legitimately runs for
days before recording a first success. Silence them, do not retune them.

### 4. Drills

**Quarterly:** pick a random directory, restore it from pika, checksum it
against tiger. Record that it happened.

**Annually:** `aws s3api restore-object` with the bulk tier on about five
random objects, then verify checksums. Costs pennies. The point is to learn
that the archive tier works before the day it has to. It needs the
terraform admin key, for the reason under
[tiger and pika are both gone](#tiger-and-pika-are-both-gone).

Bulk retrieval is 48 hours. That is a bad thing to discover mid-disaster.

Neither drill has been run yet. Until one has, everything above is a
hypothesis.

## Restore runbook

None of these procedures has been run end to end. They are read off the
config, so treat each one as a plan until a drill has exercised it.

### A file or directory got deleted

Recover from a tiger snapshot. `storage/photos` keeps daily 8, monthly 3,
yearly 1. `storage/backups` keeps hourly 4, daily 31, monthly 3, yearly 1,
and `storage/projects` hourly 24, daily 30, monthly 2.

```bash
ls /mnt/photos/.zfs/snapshot/
cp -a /mnt/photos/.zfs/snapshot/autosnap_2026-07-24_00:00:03_daily/personal/photos/archive/<dir> \
      /mnt/photos/personal/photos/archive/
```

Older than tiger's retention, pika holds it: daily 30, monthly 24, yearly
10 for `tank/photos`, against tiger's 8, 3 and 1. Browse it the same way
under `/tank/photos/.zfs/snapshot/`. The other two datasets are in the
table under [Tier 2](#retention-must-be-longer-on-pika-than-on-tiger).

Older than pika's retention, only S3 has it, and only if the file survived
long enough to be pushed at all. The offsite tier keeps deleted objects for
365 days after they go noncurrent, which is a different clock from either
snapshot policy.

### A dataset got corrupted on tiger

Send from pika back to tiger, into a new dataset name, verify, then swap.
Do not receive over the live dataset.

pika has to start the connection, because tiger cannot reach the LAN. And
`svc.syncoid` on tiger can only send, so it needs a temporary grant to
receive. As root on tiger:

```bash
zfs allow -u svc.syncoid create,mount,receive storage
```

Then as root on pika. This carries the newest snapshot, not the history:

```bash
DS=photos
SNAP=$(zfs list -H -o name -t snapshot -S creation -d 1 "tank/$DS" | head -1)
zfs send "$SNAP" | ssh -p 2332 -i /run/secrets/pika_syncoid_ssh_key \
  svc.syncoid@tiger.dmz.1ella.com zfs receive -u "storage/$DS-restore"
```

Verify it on tiger, then swap the names with `zfs rename`. tiger mounts
these by dataset name (the `fileSystems` entries in `tiger/configuration.nix`), so the restored
one needs `mountpoint=legacy` before it takes the old name. Finish with
`systemctl start zfs-delegate-syncoid`: it revokes the grant above and
gives the new dataset its send rights.

`readonly=on` on pika does not get in the way: it blocks writes to the
filesystem, not `zfs send`. What it does mean is that pika can never be
made the writable primary in place. Restoring is always a send back to
tiger, never a promotion of pika.

### tiger is gone

Rebuild tiger from the flake with a host key prepared first, create the
pool by hand, then send from pika the same way as above, into
`storage/$DS` rather than a `-restore` name. The `zpool create` is not
recorded anywhere; see tier 1 above for what that costs you here.

The host key comes first because two things are keyed to the old one. sops
on tiger decrypts with the age key derived from it, the `&tiger` recipient
as `&tiger` in `.sops.yaml`, so a new key decrypts no secret. pika pins it in
`programs.ssh.knownHosts` in `pika/configuration.nix`, so pika will not
connect to a new one. The root disk is out of scope, so the old key is gone
with it. Do what pika's install did (the `&pika` entry in `.sops.yaml`):
generate the host key on trex,
enroll its age key and re-key the secrets, update pika's pin and deploy
pika, then install tiger with the key through nixos-anywhere
`--extra-files`.

~1.12 TB over GbE. The seed in the other direction sustained 103 MB/s, so
budget around three hours. The network is the constraint, not the drives.

### tiger and pika are both gone

Deep Archive. Restore requests first, then wait, then download.

No service credential can make the requests. Neither `svc.archive-push`
nor `svc.archive-prune` holds `s3:RestoreObject`
([RestoreObject](https://docs.aws.amazon.com/AmazonS3/latest/API/API_RestoreObject.html)),
so use the terraform admin key, read from `pass` the way `tf/Makefile:2-3`
does. Set this up in every shell below:

```bash
BUCKET=ondy-archive-resolved-pug
export AWS_DEFAULT_REGION=us-east-1
admin=$(pass show aws.amazon.com/ondy-org/iam_users/admin)
export AWS_ACCESS_KEY_ID=$(echo "$admin" | grep AWS_ACCESS_KEY_ID | cut -d= -f2)
export AWS_SECRET_ACCESS_KEY=$(echo "$admin" | grep AWS_SECRET_ACCESS_KEY | cut -d= -f2)
```

Request both prefixes:

```bash
for prefix in photos backups; do
  aws s3api list-objects-v2 --bucket "$BUCKET" --prefix "$prefix/" \
    --query 'Contents[].Key' --output json | jq -r '.[]?'
done > keys.txt

while IFS= read -r k; do
  aws s3api restore-object --bucket "$BUCKET" --key "$k" \
    --restore-request '{"Days":14,"GlacierJobParameters":{"Tier":"Bulk"}}'
done < keys.txt
```

48 hours for bulk. Then download:

```bash
for prefix in photos backups; do
  aws s3 sync "s3://$BUCKET/$prefix/" "$prefix/" --force-glacier-transfer
done
```

`--force-glacier-transfer` is not optional. A restored object keeps its
Deep Archive storage class, and awscli skips every object in that class
with a warning unless the flag is set. That is awscli behaviour, not S3's
([s3 sync](https://awscli.amazonaws.com/v2/documentation/api/latest/reference/s3/sync.html)).

Budget ~$54 for the full 637 GB.

This is still a shell snippet in a document rather than a script in the
repo. Write it before we need it, not during.

## Risks

**tiger's pool is the weakest link, not the strongest.** All three drives
in `storage` are `WDC_WD40EFAX`. The EFAX code at 2-6TB is WD Red DM-SMR. A
resilver is sustained-write, which is precisely the workload where DM-SMR
throughput collapses, and raidz1 carries zero redundancy for the whole
window. The pool was at 85% on 2026-09-01, past the 80% where ZFS
allocation starts to suffer, with 967G free, and is at 75% on 2026-10-07.

`storage/projects` was added on top of that, knowingly. 222G of it is one
trip, which takes the pool to roughly 87%. The dataset carries no yearly
tier and a two-month monthly tier specifically so that deleting a finished
project returns the space on the timescale of weeks rather than years, but
that is mitigation, not a fix. Video is now competing with the photo library
for the last terabyte of a pool that should not be resilvered, and the CMR
replacements below stop being a long-term item at the point where the next
trip does not fit.

That inverts the obvious reading of this architecture. pika is not a
nice-to-have second tier. It is insurance against a primary that is more
fragile than it looks, which is also why tiger does not get restructured.
Long-term fix is CMR replacements.

Sources:
[WD Red SMR model codes](https://david.gardiner.net.au/2021/07/ws-red-nas-hdd),
[TrueNAS notice on WD SMR with ZFS](https://www.truenas.com/docs/hardware/notices/wdsmr/).

**pika's drives are unconfirmed.** `WDC WD60EDAZ-11U78B0`, shucked from WD
externals. The EDAZ suffix is not on WD's SMR disclosure list, but it has
not been positively confirmed as CMR either. The 650G seed sustained 103
MB/s of sequential write with no collapse, which is encouraging and not
conclusive: sequential write is SMR's good case. Confirm against WD's
current list before treating the mirror as a resilver-safe tier.

**No client-side encryption in S3.** SSE-S3 means AWS holds the keys. That
is a fine trade for photos and a thinner one for
`/mnt/backups/{kristen,kyle}`, which is personal documents rather than
family snapshots. If it ever needs revisiting, the narrow fix is an
age-encrypted tarball for just that subset, leaving the photos in plain
files where a family member can reach them.

**Google Photos is a service, not a backup.** Phone photos for both of us
live there and nowhere else. An account lockout, a policy change, or a
lapsed card takes them. A periodic Google Takeout export landing in
`_provisional` would inherit every tier of this design for free. Out of
scope, recorded so it is a known gap rather than an assumption.

**`cp -rn` never prunes.** `arr.nix`'s backup units copy each \*arr's own
`Backups/` directory with `cp -rn` and nothing ever removes anything.
`/mnt/backups/apps/nzbhydra2` has reached 21G. It inflates the pool, pika,
and the S3 bill.

**One offsite copy, one region.** The archive bucket is in a single AWS
region under a single account. An account-level event takes the whole tier.
Accepted: the second local copy covers the failure modes that are actually
likely, and a second cloud provider is more moving parts than the risk
justifies.

**Snapshots pin deleted blocks.** Deleting 216G from `storage/backups`
moved `USED` not at all, because every snapshot holding those blocks still
references them. Space comes back as those snapshots age out, up to 31 days
later for daily and years for yearly. Plan reclamation on that timescale,
not on the timescale of the `rm`.

## What is left

**Write the S3 restore script.** The runbook section above is a snippet.

**Restore rights.** Two restores in the runbook need authority nothing
holds today. `svc.syncoid` on tiger can only send, so a send back into
tiger needs the temporary `zfs allow` described there. No service
credential holds `s3:RestoreObject`, so a Deep Archive restore needs the
terraform admin key. A rebuilt tiger also needs a new host key enrolled in
`.sops.yaml` and pinned on pika before pika can send to it.

**Run the first drill.** Both kinds. Until then this document describes a
design, not a demonstrated capability.

**Freshness for `backup-resolve-projects`.** It is run by hand, so its
absence is not measurable from the inside, which is the same hole the
Windows laptop has. The Windows fix does not port directly: that laptop
syncs whenever it is home and awake, so two weeks without a sync is a fault.
This one legitimately does not run for weeks between projects, so a naive
staleness alert would fire through every gap and get silenced, which is
worse than no alert.

The existing replication rules do not cover it either. sanoid keeps
snapshotting `storage/projects` whether or not anything new lands in it, so
`BackupReplicaStale` stays quiet while the laptop copy drifts arbitrarily
far ahead. Nothing currently reports "you have been editing for a week and
never pushed."

The shape that probably works is a heartbeat on the trex side, compared
against the mtime of the newest file in `~/resolve`, alerting only when the
laptop holds work the backup does not. That measures the thing that matters
instead of the clock. Recorded rather than built, and worth doing before the
next trip.

The `--s3` mode has the same hole and one more: nothing reconciles the video
scratch bucket against the source the way `s3-archive-reconcile` does for the
archive prefixes. `S3ArchiveObjectsMissing` is the rule that earns tier 3,
and the video bucket has no equivalent. A push that believes it is current
while the bucket is not would go unnoticed, which is the exact failure the
old fanout arrangement hid for a year.

**A rotating offline drive.** A mirror covers a drive dying. It does not
cover the board's PSU, a mistyped `zfs destroy`, or a fire. The answer is a
third drive that gets synced, detached, and stored elsewhere. Two SATA
ports means it attaches over USB3 and sits outside the pool at rest, which
is fine for a monthly job.

When it arrives it needs its own staleness alert. "Offline copy older than
N days" has to page, or the rotation quietly stops happening and we will
not find out.

**`mbuffer` on tiger.** syncoid inserts `mbuffer` on whichever side has it.
pika has it, tiger does not, so the send side runs unbuffered. Compression
was measured and dropped from scope: `compressratio` on these datasets is
1.00x.
