{
  lib,
  stdenv,
  rcodesign,
  just,
  python3,
  sox,
  lame,
  sdl3,
  sdl3-ttf,
  inter,
  portmidi,
  callPackage,
}:
stdenv.mkDerivation {
  pname = "sig";
  version = "0.12.0";
  src = ../.;
  nativeBuildInputs = [
    (callPackage ./odin.nix { })
    just
    python3
    sox
    lame
  ];
  buildInputs = [
    sdl3
    sdl3-ttf
    (callPackage ./lua.nix { })
  ]
  ++ lib.optional stdenv.hostPlatform.isLinux portmidi;
  SIG_FONT = "${inter}/share/fonts/truetype/Inter.ttc";
  buildPhase = "just check";
  installPhase = ''
    install -Dm755 build/sig $out/bin/sig
    install -Dm755 build/sig-editor $out/bin/sig-editor
    ${lib.optionalString stdenv.hostPlatform.isDarwin "python3 tools/bundle.py build/sig-editor $out/Applications/Sig.app"}
  '';
  # Sign after the Darwin fixup hooks have finished changing the Mach-O.
  postFixup = lib.optionalString stdenv.hostPlatform.isDarwin ''
    for binary in "$out"/{bin,Applications/Sig.app/Contents/MacOS}/{sig,sig-editor}; do
      if ! grep -aFq 'sig-coreaudio-buffer-readback-v1' "$binary"; then
        echo "Expected the guarded CoreAudio backend in $binary" >&2
        exit 1
      fi
    done
    ${rcodesign}/bin/rcodesign sign "$out/Applications/Sig.app"
  '';
  meta.mainProgram = "sig";
}
