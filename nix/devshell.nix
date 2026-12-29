{
  mkShell,
  ols,
  git,
  jujutsu,
  llvmPackages,
  just,
  hyperfine,
  jq,
  python3,
  sox,
  lame,
  lib,
  stdenv,
  lldb,
  sdl3,
  sdl3-ttf,
  inter,
  portmidi,
  callPackage,
  lua5_4,
}:
mkShell {
  buildInputs = [
    sdl3
    sdl3-ttf
    (callPackage ./lua.nix { })
  ]
  ++ lib.optional stdenv.hostPlatform.isLinux portmidi;
  SIG_FONT = "${inter}/share/fonts/truetype/Inter.ttc";
  packages = [
    (callPackage ./odin.nix { })
    ols
    git
    jujutsu
    llvmPackages.llvm
    just
    hyperfine
    jq
    python3
    sox
    lame
    lua5_4
  ]
  ++ lib.optional (lib.meta.availableOn stdenv.hostPlatform lldb) lldb;
}
