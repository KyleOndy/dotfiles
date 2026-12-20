# trex Configuration

Personal darwin (macOS) configuration for trex. Shared darwin plumbing lives in
`nix/modules/darwin_modules/`.

## Manual Setup Required

A few apps have permissions or sandboxed prefs that can't be set declaratively.
Each needs a one-time manual step after first install.

### Shottr Screenshot Tool

Shottr keeps its preferences in a sandboxed container at
`~/Library/Containers/cc.ffitch.shottr/Data/Library/Preferences/cc.ffitch.shottr.plist`.
That directory does not exist until Shottr has launched once, so `defaults write`
before first launch fails silently or writes to the wrong location. Hence the
manual steps.

#### Initial Setup

1. Launch Shottr once to initialize its sandboxed container.
2. Grant **Screen Recording** permission when prompted (System Settings -> Privacy &
   Security -> Screen Recording).
3. Open Shottr Preferences and configure the following settings.

#### Recommended Settings

**General:**

- Default save location: `~/screenshots` (auto-created and added to the Finder
  sidebar by the `finder-sidebar` launchd agent)
- After capture:
  - Copy to clipboard
  - Save to disk
  - Show preview window

**Shortcuts:**

- Fullscreen screenshot: `Cmd+Shift+3`
- Area screenshot: `Cmd+Shift+4`

> macOS's own screenshot shortcuts are disabled via `com.apple.symbolichotkeys` in
> `nix/modules/darwin_modules/base.nix`, so Shottr can claim these key
> combinations.

**Capture:**

- Area capture mode: Preview
- Color format: HEX
- Snapping mode: Smart snapping
- Capture cursor: Auto
- Expandable canvas: On

**Appearance:**

- Window shadow: Transparent
- Always on top: Off

**Thumbnail:**

- Thumbnail closing: Manual
- Copy on Esc: On

#### Verifying Configuration

```bash
defaults read cc.ffitch.shottr
```

### Karabiner-Elements (Kensington Expert Trackball)

The button remapping rules are generated declaratively by home-manager
(`hmFoundry.desktop.input.karabiner.enable = true` in
`nix/profiles/common/desktop.nix`; the trackball
rule is unconditional once the module is on),
but Karabiner-Elements itself needs one-time OS approval after install:

1. Launch Karabiner-Elements.
2. Approve its driver / system extension and grant **Input Monitoring** permission
   in System Settings -> Privacy & Security.
3. Confirm the Kensington Expert Trackball appears under Devices - Karabiner matches
   it by USB vendor/product ID (1149 / 4128), so this works automatically whenever
   the trackball is connected, including hotplug when docking.

Once approved, the trackball's top-right button sends Cmd+Shift+3 (Shottr fullscreen
capture) and the top-left button sends Cmd+Shift+4 (Shottr region capture).

### AltTab

Installed as a cask for app switching. macOS only draws its own switcher when
Cmd+Tab is held, so a quick tap silently swaps to the previous app. After
install, launch it once and grant **Accessibility** and **Screen Recording**
permission in System Settings -> Privacy & Security. Its preferences, the
Option+Tab trigger included, come from `nix/modules/darwin_modules/alt-tab.nix`
and take effect the next time AltTab launches, since it caches them in memory.

### Linear

The CLI keeps its API key in the login keychain, so each Mac logs in once. The
app has its own login.

```bash
pass show linear.app/api/trex | head -n1 | linear auth login
```

### Alacritty Full Disk Access

```
ln: failed to create symbolic link '/Users/kyle/Library/Application Support/Firefox/profiles.ini': Operation not permitted
```

A switch dies like this when the terminal running it has no Full Disk Access.
macOS 27 keeps every app but Firefox out of `~/Library/Application Support/Firefox`,
and home-manager relinks `profiles.ini` there on every switch.

nixpkgs signs Alacritty.app ad hoc, so macOS ties a grant to that exact build and
every rebuild leaves a dead entry behind. `nix/modules/hm_modules/desktop/term/alacritty.nix`
re-signs the app on every switch with a self-signed certificate instead, and the
grant survives that. The certificate lives only in the login keychain, so each Mac
makes its own, once.

#### Initial Setup

Run these from the worktree root.

1. Create the certificate. A finished switch puts `hm-apps-codesign-init` on PATH,
   and before that you can build it straight from the flake. It asks for the
   login password once, so that codesign can use the key without a prompt.

   ```bash
   "$(DOTFILES_WORKTREE=$PWD nix build --impure --no-link --print-out-paths \
     .#darwinConfigurations.trex.config.home-manager.users.kyle.home.path)/bin/hm-apps-codesign-init"
   ```

2. Sign the installed copy by hand, so the grant below only has to happen once.

   ```bash
   codesign --force --sign hm-apps-codesign "$HOME/Applications/Home Manager Apps/Alacritty.app"
   ```

3. Quit Alacritty. In System Settings -> Privacy & Security -> Full Disk Access,
   remove every `alacritty` row, add `~/Applications/Home Manager Apps/Alacritty.app`
   with `+` and switch it on. Relaunch Alacritty.
4. `make deploy-trex`. If a keychain dialog still asks about codesign, choose
   Always Allow. Allow only covers that one signing, and the next switch asks again.

#### Verifying Signing

```bash
codesign -d -r- "$HOME/Applications/Home Manager Apps/Alacritty.app"
```

It should print `designated => identifier "org.alacritty" and certificate leaf = H"..."`.
A `cdhash` requirement means the switch didn't sign it, and the switch's warning
says why.

## tiger's SMB Shares

Two shares mount whenever tiger is reachable:

- **~/mounts/tiger-data** - `/mnt/data` on tiger, general files.
- **~/mounts/tiger-photos** - `/mnt/photos` on tiger, the photo dump. Anything
  written by hand into a shoot directory this laptop also holds disappears on
  the next `backup-photos`, which mirrors those directories with `--delete`.
  Shoots the laptop does not hold are never touched. Finder also litters
  `.DS_Store` files here; the sync excludes them rather than propagating them.

They do not appear under Locations or on the Desktop. The mounts are
`-o soft,nobrowse,automounted`, which takes Finder out of the loop: a browsable
hard mount that loses its server produces the "Server connections interrupted"
panel and stalls every app that walks it, which happened on every trip away
from home. `soft` makes file system calls fail in seconds instead of blocking.

Reach them through the **mounts** Favorite in the Finder sidebar. The parent is
pinned rather than the two mountpoints because a sidebar Favorite stores a
bookmark carrying volume identity, not a path. A bookmark recorded while a
share was mounted segfaults `mysides list` once it is unmounted, and vice
versa, which would abort the sidebar agent before it added anything at all:

```
$ mysides add tiger-data "file:///Users/kyle/mounts/tiger-data/"
$ mysides list >/dev/null; echo $?      # mounted
0
$ umount ~/mounts/tiger-data
$ mysides list >/dev/null; echo $?      # unmounted
139
```

No manual setup. The `smb-tiger-mount` launch agent (`home.nix`) runs at login,
every 60 seconds, and whenever `/var/run/resolv.conf` changes, which is
configd's signal for joining a network or bringing up `wg-home`. Each run does
one of two things:

- tiger answers on 445: mount whatever is not mounted.
- tiger does not answer: `umount -f` whatever is still mounted, and do not
  attempt a mount at all.

It logs to `~/Library/Logs/smb-tiger.log` only when it mounts, unmounts, or
fails to. It refuses to mount at all, with a log line, when the sops password
would need percent-encoding in the mount URL.

Three things about it are less obvious than they look:

- **It lives in `home.nix`, not `configuration.nix`.** nix-darwin's
  `launchd.agents` bootstraps into the system domain and runs as root, which
  mounts the shares for the wrong user. home-manager's runs as kyle in
  `gui/501`.
- **It calls `mount_smbfs` with the sops password, not NetFS.** An item written
  by `security add-internet-password` is not in the keychain's `apple:`
  partition, so NetAuthAgent will not read it unattended and every mount
  becomes a login-time password dialog. Repairing that needs the macOS login
  password passed to `security set-internet-password-partition-list -k`, which
  is worse than what it fixes.
- **It probes port 445 before doing anything else.** `mount_smbfs` against an
  unreachable server burns its own connection timeout on every run. The probe
  is wrapped in `timeout` because `nc -z` hangs in `getaddrinfo`, not
  `connect(2)`, and away from home this name resolves only through the UDM.

The mountpoints are under `~/mounts` rather than `/Volumes` because unmounting
deletes a `/Volumes` mountpoint, and `/Volumes` is root-owned, so an agent
running as kyle could not recreate one. The share name still sets the volume
name Finder shows.

tiger is addressed as `tiger.dmz.1ella.com`, not `tiger.local`. trex sits on
10.24.89.0/24 and tiger on 10.25.89.0/24, and mDNS does not cross subnets.
Away from home nothing resolves that name until `wg-home` or `wg-all` is up
(`vpn home` or `vpn all`, `wireguard.nix`).

If a Favorite opens an empty folder, nothing is mounted; check the log.

## Photo Import

trex is the import front door. dino filled that role before it was sold.

```bash
helios import filesystem /Volumes/<CARD>       # -> ~/photos/_provisional/YYYY/YYYY_MM_DD
winnow ~/photos/_provisional/2026/2026_07_30   # cull
backup-photos                                  # mirror to tiger, push helios.db
photos-promote _provisional/2026/2026_07_30 "2026-07 Germany and Finland"
rm -rf ~/photos/_provisional/2026/2026_07_30   # free the laptop
```

tiger's `archive/` is flat and human-named, so the second argument is where a
shoot stops being a date and becomes a thing you can find. It defaults to the
basename of the first, which is what you want only when the local path already
carries the curated name.

Import is by SD card in a USB-C reader. Connecting the camera over USB-C does
not work on macOS and is not a configuration problem; see the macOS section of
`nix/pkgs/helios/README.md` for why.

`~/photos` is deliberately sparse. tiger holds 321G of `_provisional` against
340G free here, so this laptop only ever holds the shoots in flight, and
`backup-photos` mirrors those shoot directories rather than the whole tree.
Two consequences follow from that, and they are not symmetric:

- Deleting files **inside** a shoot the laptop holds propagates. That is how a
  winnow cull reaches tiger, the travel SSD, and S3.
- Deleting the shoot **directory** propagates nowhere, because an absent
  directory is never enumerated. That is what makes it safe to reclaim space
  here without touching the archive. To actually prune tiger's copy after
  promoting, do it there:

  ```bash
  ssh tiger rm -rf /mnt/photos/personal/photos/_provisional/2026/2026_07_30
  ```

The dedup database lives at `~/.local/state/helios/helios.db`, not in the
library. It is the only record of what has already been imported, so a fresh
machine needs it seeded from tiger before the first import:

```bash
mkdir -p ~/.local/state/helios
scp tiger:/mnt/photos/personal/photos/helios.db ~/.local/state/helios/helios.db
```
