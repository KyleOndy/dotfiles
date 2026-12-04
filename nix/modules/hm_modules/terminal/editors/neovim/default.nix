{
  lib,
  pkgs,
  config,
  inputs,
  ...
}:
with lib;
let
  cfg = config.hmFoundry.terminal.editors.neovim;

  # Neovim reads a 'spellfile' entry only from its compiled .spl, which it
  # writes itself on zg. A read-only list gets no zg, so build the .spl here.
  sharedSpell = pkgs.runCommand "nvim-shared-spell" { } ''
    mkdir $out
    cat > $out/shared.en.utf-8.add <<'EOF'
    AWS
    Clojure
    darwin
    fixup
    initramfs
    inline
    inode
    inotify
    MUA
    Neovim
    NixOS
    nixpkgs
    nvme
    pixicore
    pkgs
    plugin
    plugins
    precommit
    ramroot
    rebase
    Reusability
    sd
    Terraform
    todo
    urls
    vim
    zsh
    EOF
    HOME=$TMPDIR ${pkgs.neovim-unwrapped}/bin/nvim --headless -u NONE -i NONE \
      -c "mkspell! $out/shared.en.utf-8.add" -c 'qa!'
    test -s $out/shared.en.utf-8.add.spl
  '';
in
{
  options.hmFoundry.terminal.editors.neovim = {
    enable = mkEnableOption "neovim with nixCats";
  };

  config = mkIf cfg.enable {
    # Enable nixCats nvim package
    # Configuration is in flake.nix, homeModule auto-imported via sharedModules
    # The moduleNamespace in flake.nix is ["nvim"], so options are under nvim.*
    nvim = {
      enable = true;
      # Specify which packageDefinition to use (defined in flake.nix)
      packageNames = [ "nvim" ];
    };

    xdg.configFile."nixCats-nvim/spell" = {
      source = sharedSpell;
      # Per file, so the directory stays writable for zg's personal list.
      recursive = true;
    };
  };
}
