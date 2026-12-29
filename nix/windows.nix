{
  mkShell,
  runCommand,
  odin,
  python3,
  zig_0_16,
  lua5_4,
  portmidi,
  llvmPackages,
  inter,
}:
mkShell {
  packages = [
    odin
    python3
    zig_0_16
    llvmPackages.llvm
  ];
  SIG_FONT = "${inter}/share/fonts/truetype/Inter.ttc";
  # Rebuild the Windows audio/MIDI dependencies with the same MinGW CRT
  # as the executable. The Odin-distributed .lib archives target MSVC.
  SIG_PORTMIDI_SRC = portmidi.src;
  SIG_LUA_SRC = runCommand "sig-lua-${lua5_4.version}-source" { } ''
    mkdir -p "$out"
    tar -xf ${lua5_4.src} --strip-components=2 -C "$out" lua-${lua5_4.version}/src
  '';
  SIG_INTER_SRC = inter.src;
  SIG_MINGW_NOTICE = "${zig_0_16}/lib/zig/libc/mingw/COPYING";
  SIG_ZIG_NOTICE = "${zig_0_16.src}/LICENSE";
}
