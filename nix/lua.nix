# Odin's Lua binding asks the linker for -llua5.4 on Darwin and Linux ARM.
# nixpkgs exports liblua through the Lua package selected at evaluation time.
{
  runCommand,
  lua5_4,
  stdenv,
}:
let
  ext = stdenv.hostPlatform.extensions.sharedLibrary;
in
runCommand "sig-lua-abi-${lua5_4.version}" { } ''
  mkdir -p "$out/lib"
  ln -s ${lua5_4}/lib/liblua${ext} "$out/lib/liblua5.4${ext}"
''
