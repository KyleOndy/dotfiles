# ~/.codex/config.toml stays a writable file: Codex writes trust decisions and
# /model choices there, which fails through a symlink into the store.
# mutableSettings merges `settings` into it on every switch, and the declared
# keys win.

{
  lib,
  pkgs,
  config,
  inputs,
  ...
}:
let
  cfg = config.hmFoundry.dev.codex;
in
{
  options.hmFoundry.dev.codex.enable = lib.mkEnableOption "OpenAI's Codex CLI";

  config = lib.mkIf cfg.enable {
    programs.codex = {
      enable = true;
      # Not the overlay's pkgs.llm-agents.codex: that builds against our
      # nixpkgs, which cache.numtide.com never has, so it compiles from source.
      package = inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.codex;
      mutableSettings = true;
      settings = {
        # Per directory, only where no AGENTS.md exists.
        project_doc_fallback_filenames = [ "CLAUDE.md" ];
        # Instead of a plaintext ~/.codex/auth.json.
        cli_auth_credentials_store = "keyring";
        # Rows per wheel event; codex defaults to 1.
        tui.mouse_scroll_speed = 3.0;
      };
      context =
        builtins.readFile ../agent-context/instructions.md
        + "\n"
        + builtins.readFile ../agent-context/style.md;
      skills = lib.listToAttrs (
        map (skill: lib.nameValuePair skill.name skill.source) (config.lib.agentContext.skillsFor "codex")
      );
    };
  };
}
