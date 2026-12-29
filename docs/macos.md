# Sig for macOS

Download `Sig-0.14.1-macos-arm64.zip` on an Apple Silicon Mac with macOS 14
or later. Unzip the archive and move the whole **Sig.app** to Applications.
The app has an ad hoc signature. It has no Developer ID or notarization, so
macOS may block a downloaded copy. Check the release checksum and origin
before opening it. Building from source is also supported.

The editor includes its fonts, audio and MIDI runtime and command line tools.
The `sig` executable also runs isolated plug-in jobs. Keep it beside
`sig-editor` inside the app. These commands create and open a fresh project in the current directory.

```sh
sig=/Applications/Sig.app/Contents/MacOS/sig
"$sig" --version
"$sig" studio Afterglow
/Applications/Sig.app/Contents/MacOS/sig-editor Afterglow.sigproj
```

## Audio settings

Choose the engine block in **Settings → Audio**. The driver buffer is a
separate readout. Sig's pinned CoreAudio build reads the active device
buffer without changing its size, including after a device switch. The
engine runs at 48 kHz and converts as needed, leaving the hardware sample
rate alone. See [how to measure the callback](performance.md#silent-device-probe).

## Building the release

From a clean checkout with Nix, the pinned shell and Apple's command line tools, run the release script.

```sh
direnv exec . python3 -B tools/release_macos.py
```

The two archives land in `build/macos-release/`. Publish them together. The
script tests a relocated copy with a fresh home directory before replacing
either file. To repeat the binary and source checks independently, run

```sh
python3 tests/macos_release.py build/macos-release/Sig-0.14.1-macos-arm64{,-sources}.zip
```

The development command `just app` still depends on the local Nix store.
The release build packages Inter and the editor's dynamic dependencies,
uses the system iconv and rewrites load paths relative to each binary.
The GLib, gettext and Lua fallback directories use the system prefix
`/usr`. Each library, helper and the app are signed in that order.

## Source and licenses

In Finder, choose **Show Package Contents**. `Contents/Resources` holds
`LICENSE`, `THIRD_PARTY.md` and `licenses/`. See `licenses/sources.txt` for
the library versions and upstream source URLs.
This software is based in part on the work of the FreeType Team (<https://freetype.org/>).

`Sig-0.14.1-macos-arm64-sources.zip` contains the original GLib and gettext
(libintl) sources, pinned Nixpkgs recipes and patches, and the relocation
scripts. These are separate dynamically linked libraries in
`Contents/Frameworks`. To rebuild them from the corresponding Sig source
checkout, run this command using the revision pinned by `flake.lock`.

```sh
nix build --impure --no-link --print-out-paths --expr '
  let pkgs = (builtins.getFlake (toString ./.)).inputs.nixpkgs.legacyPackages.aarch64-darwin;
  in [ pkgs.glib.out pkgs.gettext.out ]'
```

To test a modified library, replace the corresponding dylib in a copy of
the app, retaining its filename and relative load paths. Sign the replacement
with `codesign --force --sign -` followed by its path, then sign the app
the same way. The app uses no library validation or Developer ID identity.
