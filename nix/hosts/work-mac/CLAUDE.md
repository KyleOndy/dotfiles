# Work Config Split

A private work repo (`/Users/kondy/work`) layers sensitive config on top of this
public repo via a flake input. The split principle: keep everything public except
items that leak internal company details.

## What lives where

- **This repo (public)**: all packages, tools, env vars, aliases, shell config,
  non-sensitive skills and commands. Anything that isn't company-confidential
  belongs in this repo; settings only work-mac wants go in `nix/hosts/work-mac/`.
  work-mac is the only host that installs `forge` (`nix/pkgs/forge/README.md`).
- **Work repo (private)**: only sensitive items: git work email, internal
  CLAUDE.md (cluster names, AWS profiles) and alamode `AGENTS.md`, alamode's
  Keychain key resolvers, the internal gateway and loopback provider names it
  adds to `trustedProviders`, and the linear, helm, gh and forge-phase commands
  (internal workflow details).
- **`nix/secrets/work-mac.yaml` (sops)**: alamode's `models.json` and seats.
  Model ids go there or in the work repo, never in plaintext here, pins and
  comment examples alike: the org can have access to a model before its
  public release.
- **`nix/work-config-stub/flake.nix`**: no-op default; documents the required
  flake interface (`darwinModule`, `homeManagerModule`).

## Building and deploying

`deploy`, `boot`, `apply` and the `*-mac` targets accept `WORK_CONFIG=` to
activate work config; `build`, `check` and the trex targets ignore it. The
value is the work config flake directory, which is the work repo's `nix/`
subdirectory:

```bash
make build-mac-dry WORK_CONFIG=/Users/kondy/work/nix   # dry run
make deploy HOST=work-mac WORK_CONFIG=/Users/kondy/work/nix
make deploy-mac WORK_CONFIG=/Users/kondy/work/nix       # same thing
```

Without `WORK_CONFIG`, builds use the stub and produce a personal/CI-safe
configuration with no work-specific modules included.

The `HOST=work-mac` override can go away entirely once the work config's
home module exports `DOTFILES_HOST=work-mac`: the public Makefile reads it,
so this machine's real (company) hostname never has to appear there.

## Manual setup

Shottr is installed here too. Its one-time manual setup is in
`nix/hosts/trex/README.md`, which covers the same install.

So is Alacritty's Full Disk Access signing setup, in the same README. Its build
command works here unchanged, and the switch is
`make deploy-mac WORK_CONFIG=/Users/kondy/work/nix`.

`linear` needs two logins here, `linear auth login` once for each workspace.
The first one becomes the default, so log in to work first. `.linear.toml` at
this repo's root picks the personal workspace. An exported `LINEAR_API_KEY`
beats all of that, so keep it out of the shell.
