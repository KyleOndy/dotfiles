{
  lib,
  pkgs,
  config,
  ...
}:
with lib;
let
  cfg = config.hmFoundry.terminal.gpg;
in
{
  options.hmFoundry.terminal.gpg = {
    enable = mkEnableOption "gpg";
  };

  config = mkIf cfg.enable {
    programs.gpg = {
      enable = true;
      settings = {
        # Disable inclusion of the version string in ASCII armored output
        no-emit-version = true;
        # Disable comment string in clear text signatures and ASCII armored messages
        no-comments = true;
        # Display long key IDs
        keyid-format = "0xlong";
        # List all keys (or the specified ones) along with their fingerprints
        with-fingerprint = true;
        # Display the calculated validity of user IDs during key listings
        list-options = "show-uid-validity";
        verify-options = "show-uid-validity";
      };
      scdaemonSettings = {
        verbose = true;
        debug-level = "basic";
        log-file = "~/.gnupg/scdaemon.log";
        disable-ccid = true;
      };
    };

    services.gpg-agent = {
      enable = true;
      defaultCacheTtl = 28800; # GPG keys: 8 hours
      defaultCacheTtlSsh = 28800; # SSH keys: 8 hours (resets on use)
      maxCacheTtl = 28800; # GPG keys max: 8 hours
      maxCacheTtlSsh = 28800; # SSH keys max: 8 hours
      pinentry.package = pkgs.pinentry-curses;
    };
  };
}
