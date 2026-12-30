# Installs every file in scripts/ as a command: scripts/jf-pull.sh becomes jf-pull.
#
#   home.packages = [ (import ../../lib/scripts.nix { inherit pkgs; }) ];
#
# The scripts stay plain bash. Each one runs with the tools below first on its
# PATH, so they work without anything else installed. A script that needs
# another tool adds it here.
{ pkgs }:

let
  runtimeTools = with pkgs; [
    bash
    coreutils
    curl
    gnugrep
    gnused
    hostname
    jq
    util-linux
  ];
in
pkgs.runCommand "scripts"
  {
    src = ../scripts;
    nativeBuildInputs = [ pkgs.makeWrapper ];
  }
  ''
    mkdir -p $out/bin
    for f in $src/*; do
      name=$(basename "$f" .sh)
      install -m 755 "$f" "$out/bin/$name"
      patchShebangs "$out/bin/$name"
      wrapProgram "$out/bin/$name" --prefix PATH : ${pkgs.lib.makeBinPath runtimeTools}
    done
  ''
