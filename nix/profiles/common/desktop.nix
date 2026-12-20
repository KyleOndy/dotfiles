# What both macs share on top of server.nix: the GUI layer and their
# macOS-only settings. Only trex and work-mac reach this, and both are Darwin.

{ pkgs, ... }:
{
  hmFoundry.desktop = {
    browsers.firefox.enable = true;
    term.alacritty.enable = true;

    # Kensington trackball remapping, the darwin-side mechanism.
    #
    # The module remaps trackball buttons only. OS-wide keys stay mac-native
    # apart from caps lock below, which also keeps physical Ctrl free for
    # winnow's Ctrl+h/j/k/l/0/r bindings (see AA_MacDontSwapCtrlAndMeta in
    # winnow's app.py) without needing a per-app Karabiner exclusion.
    input.karabiner = {
      enable = true;

      # Caps lock is push to talk for a domestique ride: held, it creates
      # ~/.local/state/domestique/listening and domestique-listen opens the
      # microphone. The rule carries no application condition, so caps lock
      # stops toggling case everywhere and not only during a ride. That is the
      # trade the module documents, and the key has to be one pi's TUI never
      # reads.
      #
      # It stays bound alongside the pad because the pad is a thing that can
      # be left in a bag, and a ride without one still needs a way to talk.
      pushToTalk = {
        enable = true;
        pad.enable = true;
      };
    };
  };

  hmFoundry.dev = {
    claude-code.enable = true;
    # The trainer desk's shotgun, so the AirPods stay on A2DP. See
    # docs/domestique-microphone.md.
    domestique.inputDevice = "Shure MVX2U GEN 2";
    docker.service.enable = true;
  };

  # Add Homebrew to PATH for all managed shells (including Claude Code).
  # Also add uv's tool install dir (~/.local/bin) since `uv tool update-shell`
  # can't write the home-manager managed .zshenv symlink.
  home.sessionPath = [
    "/opt/homebrew/bin"
    "$HOME/.local/bin"
  ];

  home.packages = with pkgs; [
    deploy-rs # nixos deployment
    linear-cli
  ];
}
