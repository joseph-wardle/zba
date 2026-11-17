{
  pkgs ? import <nixpkgs> { },
}:
let
  zig = pkgs.stdenvNoCC.mkDerivation {
    pname = "zig";
    version = "0.17.1";
    src = pkgs.fetchurl {
      url = "https://ziglang.org/download/0.17.1/zig-x86_64-linux-0.17.1.tar.xz";
      sha256 = "3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a";
    };
    dontConfigure = true;
    dontBuild = true;
    dontFixup = true;
    installPhase = ''
      mkdir -p $out/bin
      cp -r zig lib $out/
      ln -s ../zig $out/bin/zig
    '';
  };
in
pkgs.mkShellNoCC { packages = [ zig ]; }
