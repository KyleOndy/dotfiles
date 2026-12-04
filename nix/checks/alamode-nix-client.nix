# A file beneath a directory that grants search but not read, the shape srt
# gives a session's ancestors. nix 2.35.2 through 2.35.4 fail it with
# "opening directory ... Permission denied" (NixOS/nix#16770).
{ pkgs }:
pkgs.runCommand "alamode-nix-client-check" { nativeBuildInputs = [ pkgs.alamode-nix-client ]; } ''
  export HOME=$TMPDIR NIX_CONF_DIR=$TMPDIR/conf
  mkdir -p "$NIX_CONF_DIR" locked
  echo '"read through a search-only directory"' > locked/f.nix
  chmod 0311 locked
  nix --extra-experimental-features nix-command eval --store dummy:// --impure \
    --expr "import $PWD/locked/f.nix"
  touch $out
''
