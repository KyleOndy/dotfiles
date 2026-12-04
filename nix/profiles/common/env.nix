# Shared environment variables used across profiles

{ config, ... }:
{
  home.sessionVariables = {
    DOTFILES = "${config.home.homeDirectory}/src/dotfiles/main";
    SRC = "${config.home.homeDirectory}/src";
    EDITOR = "nvim";
    VISUAL = "nvim";
    MANPAGER = "nvim +Man! -- ";

    # TODO: even if we aren't using GPG, we need this set before trying to
    #       use the GPG module. Race condition I need to fix later.
    GNUPGHOME = "${config.home.homeDirectory}/.gnupg";
  };
}
