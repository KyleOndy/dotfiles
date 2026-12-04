{
  lib,
  stdenv,
  fetchurl,
}:

stdenv.mkDerivation rec {
  pname = "linear-cli";
  version = "1.8.1";

  # Hash computed with: nix-prefetch-url <url> (without --unpack)
  src = fetchurl {
    url = "https://github.com/schpet/linear-cli/releases/download/v${version}/linear-aarch64-apple-darwin.tar.xz";
    sha256 = "sha256-7KI2VDG5xnhoW4NJLVnEOaN0ZiB47iExD30r2QMTNdg=";
  };

  installPhase = ''
    install -Dm755 linear $out/bin/linear
  '';

  meta = with lib; {
    description = "Linear CLI - command line interface for Linear";
    homepage = "https://github.com/schpet/linear-cli";
    platforms = [ "aarch64-darwin" ];
    license = licenses.mit;
  };
}
