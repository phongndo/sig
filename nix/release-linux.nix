# An archive for glibc desktops. The ordinary Nix package keeps its store paths.
{
  lib,
  stdenv,
  odin,
  python3,
  patchelf,
  writeText,
  sdl3,
  sdl3-ttf,
  portmidi,
  inter,
  alsa-lib,
  freetype,
  harfbuzz,
}:
assert stdenv.hostPlatform.system == "x86_64-linux";
let
  # Keep upstream dlopen names for the host's audio and graphics drivers.
  # nixpkgs normally hard-codes paths to its own Vulkan and Zenity builds.
  sdl = sdl3.overrideAttrs (old: {
    postPatch = "";
    # Use glibc's original x86_64 ABI instead of new libm symbols
    # introduced by glibc 2.43 on the build host.
    env.NIX_CFLAGS_COMPILE = "-include ${writeText "sig-sdl-math.h" ''
      __asm__(".symver log10f, log10f@GLIBC_2.2.5");
      __asm__(".symver atan2f, atan2f@GLIBC_2.2.5");
      __asm__(".symver asinf, asinf@GLIBC_2.2.5");
      __asm__(".symver acosf, acosf@GLIBC_2.2.5");
      __asm__(".symver sqrtf, sqrtf@GLIBC_2.2.5");
    ''}";
    doCheck = false;
    cmakeFlags = old.cmakeFlags ++ [
      "-DSDL_DEPS_SHARED=ON"
      "-DSDL_TESTS=OFF"
      "-DSDL_INSTALL_TESTS=OFF"
      "-DSDL_TEST_LIBRARY=OFF"
    ];
    postInstall = ''mkdir -p "$installedTests"'';
  });
  ttf = (sdl3-ttf.override { sdl3 = sdl; }).overrideAttrs (old: {
    # Inter does not require an SVG rasterizer.
    cmakeFlags = old.cmakeFlags ++ [ "-DSDLTTF_PLUTOSVG=OFF" ];
  });
in
stdenv.mkDerivation (final: {
  pname = "sig-linux-release";
  version = "0.13.0";
  src = ../.;
  nativeBuildInputs = [
    odin
    python3
    patchelf
  ];
  buildInputs = [
    sdl
    ttf
    portmidi
  ];
  dontFixup = true;

  buildPhase = ''
    mkdir build
    # Odin's prebuilt Lua also imports functions re-versioned in glibc 2.44.
    $CC -O2 -fPIC -c -x c -o build/math.o - <<'EOF'
    __asm__(".symver old_sinh, sinh@GLIBC_2.2.5");
    __asm__(".symver old_cosh, cosh@GLIBC_2.2.5");
    extern double old_sinh(double), old_cosh(double);
    double __wrap_sinh(double x) { return old_sinh(x); }
    double __wrap_cosh(double x) { return old_cosh(x); }
    EOF
    flags=(
      -o:speed
      -extra-linker-flags:"build/math.o -Wl,--wrap=sinh,--wrap=cosh"
      -path-prefix-map:"$(odin root)"=odin/
      -path-prefix-map:"$PWD"=.
    )
    odin build apps/cli -out:build/sig "''${flags[@]}"
    odin build apps/desktop -out:build/sig-editor "''${flags[@]}"
  '';

  installPhase = ''
    mkdir "$out"
    name=Sig-${final.version}-linux-x64
    mkdir -p "$name/lib" "$name/licenses"
    install -m755 build/sig build/sig-editor "$name/"
    install -m644 LICENSE THIRD_PARTY.md docs/linux.md ${inter}/share/fonts/truetype/Inter.ttc "$name/"
    install -m644 ${sdl.src}/LICENSE.txt "$name/licenses/SDL3.txt"
    install -m644 ${ttf.src}/LICENSE.txt "$name/licenses/SDL3_ttf.txt"
    install -m644 ${portmidi.src}/license.txt "$name/licenses/PortMidi.txt"
    install -m644 ${inter.src}/LICENSE.txt "$name/licenses/Inter.txt"
    install -m644 "$(odin root)/vendor/lua/LICENSE" "$name/licenses/Lua.txt"
    install -m644 src/vst3host/LICENSE.txt "$name/licenses/VST3.txt"
    for file in ${lib.getLib sdl}/lib/libSDL3.so ${lib.getLib ttf}/lib/libSDL3_ttf.so ${lib.getLib portmidi}/lib/libportmidi.so; do
      dest="$name/lib/$(patchelf --print-soname "$file")"
      install -m755 "$file" "$dest"
      patchelf --set-rpath '$ORIGIN' "$dest"
    done
    for app in "$name"/sig{,-editor}; do
      strip --strip-unneeded "$app"
      patchelf --set-interpreter /lib64/ld-linux-x86-64.so.2 --set-rpath '$ORIGIN/lib' "$app"
    done
    tar --sort=name --mtime=@1 --owner=0 --group=0 --numeric-owner -cf - "$name" | gzip -n > "$out/$name.tar.gz"
    python3 tests/linux_release.py "$out/$name.tar.gz" ${stdenv.cc.libc}/lib/ld-linux-x86-64.so.2 ${
      lib.makeLibraryPath [
        alsa-lib
        freetype
        harfbuzz
        stdenv.cc.cc
      ]
    }
  '';
})
