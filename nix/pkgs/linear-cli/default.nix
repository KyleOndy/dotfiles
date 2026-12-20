{
  lib,
  stdenv,
  fetchurl,
  installShellFiles,
}:

stdenv.mkDerivation rec {
  pname = "linear-cli";
  version = "4.2.2";

  # Hash computed with: nix-prefetch-url <url> (without --unpack)
  src = fetchurl {
    url = "https://github.com/schpet/linear-cli/releases/download/v${version}/linear-aarch64-apple-darwin.tar.xz";
    sha256 = "sha256-zeUio42jUWrsF0GEzzFgA9U+6y2/BzN+Bp1avebBjBc=";
  };

  nativeBuildInputs = [ installShellFiles ];

  # The generated script only registers its completer, so autoloaded it leaves
  # the first Tab empty. The last line runs the completer for that Tab too.
  installPhase = ''
    install -Dm755 linear $out/bin/linear
    installShellCompletion --cmd linear --zsh <(
      $out/bin/linear completions zsh
      echo '_clap_dynamic_completer_linear "$@"'
    )
  '';

  meta = with lib; {
    description = "Linear CLI - command line interface for Linear";
    homepage = "https://github.com/schpet/linear-cli";
    platforms = [ "aarch64-darwin" ];
    license = licenses.isc;
  };
}
