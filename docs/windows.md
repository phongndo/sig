# Windows x64

## Use the portable release

Download `Sig-0.14.0-windows-x64.zip` for Windows 10 or 11 x64. Choose
**Extract All** in File Explorer, open the extracted folder and double-click
**sig-editor.exe**. Keep the entire folder together. The editor starts
without a console. Windows may warn about an unsigned publisher. Verify
the ZIP against the release SHA-256 before running it.

The release includes Inter, SDL3, SDL3_ttf and Lua. It uses the
[Universal C Runtime](https://learn.microsoft.com/en-us/cpp/windows/universal-crt-deployment)
included with Windows and requires no separate Visual C++ Redistributable,
Nix, Python or compiler. For the command line, open a terminal in the
folder and run `./sig.exe --help`. The editor starts `sig-worker.exe`
privately for plug-ins.

## Build the portable ZIP on macOS or Linux

From the pinned development shell at the repository root, build the native
editor to render the app icons. Then use the Windows shell for the release.

```sh
just editor
nix develop .#windows -c python3 tools/release_windows.py
nix develop .#windows -c python3 tests/windows_release.py build/windows-release/Sig-0.14.0-windows-x64.zip
```

The release script reads the API version and writes a ZIP and SHA-256 file
under `build/windows-release`. The pinned flake supplies all dependencies.
The portable build recompiles Lua 5.4 from source with Zig and MinGW-w64
because the compiler distribution's Lua DLL imports `VCRUNTIME140.dll`.
It checks imports of all three executables and three DLLs against bundled
exports and Windows system libraries. The archive includes the Sig license,
third-party notices, font license and runtime credits.

To test the actual ZIP on Windows with Python 3.10 or newer, run

```bat
py -3 tools\release_windows.py --verify build\windows-release\Sig-0.14.0-windows-x64.zip
py -3 tests\windows_desktop.py build\windows-release\Sig-0.14.0-windows-x64.zip
```

The first test extracts to a Unicode temporary path, confirms the version and
the worker's output and exit codes, then runs the hidden smoke checks below.
On x86-64 Linux, use `xvfb-run -a python3 tools/release_windows.py --verify ZIP --wine wine`.
For a local Listen check, append `--fixtures build\windows-x64\fixtures.zip`
to the first command. Only use the test archive you built with `link-fixtures`
below. The download for musicians leaves these test binaries out.

The second test starts the visible editor with no arguments, a temporary
profile and audio output set to `@offline`. The native pass opens a blank
Sketchpad, creates electric keys from the menu and checks Open recent.
It then launches the demo. The remaining checks cover the named pipe,
project writer lock, CLI edits, MCP history, native Undo and
Redo, palette scrolling, keyboard navigation, a fader automation edit and
recall from a separately saved template. The Wine version runs with
`xvfb-run -a python3 tests/windows_desktop.py ZIP --wine wine` and skips the
native Python checks for the directory lock, window and menus.

The manual **Windows release smoke test** workflow downloads this repository's
public asset for the specified release or prerelease tag (such as `v0.14.0`).
For an unpublished candidate provide the ZIP's asset ID as well. Provide
the expected SHA-256 separately in either case. The workflow verifies the
digest before extraction. Only the separate staging job has the access
needed to retrieve a draft. It runs from main and passes an artifact to
the unprivileged Windows runner for one day. Use only release-ready files
here. The workflow does not publish a release. Optionally stage the
standalone `tests/files` executable with its own asset ID and SHA-256 to
exercise NTFS directory handles and writer exclusion on the same machine.
Build that test-only `build/windows-x64/files.exe` separately with
`nix develop .#windows -c python3 tools/windows.py link-files`.
For native plug-in validation, run
`nix develop .#windows -c python3 tools/windows.py link-fixtures` and stage
`build/windows-x64/fixtures.zip` with its own asset ID and SHA-256. The
runner loads both modules in Sig's workers, saves and recalls instrument
state and checks every sample through a 512-frame latency change at startup.
The editor keeps an open [file mapping handle](https://learn.microsoft.com/en-us/windows/win32/api/memoryapi/nf-memoryapi-openfilemappingw)
until the worker signals its first progress. The [object name](https://learn.microsoft.com/en-us/windows-hardware/drivers/kernel/life-cycle-of-an-object)
can disappear when the last handle closes, even with live memory views.
The fixture ZIP also contains a hidden desktop test built from the same
revision. It uses the release's `sig-worker.exe`, Inter font and DLLs to
exercise Track → In mix → Listen, Bypass and Stop at 1× and 2×. It also
records synthetic CLAP and VST3 instruments, checks a stereo WAV and
the accompanying MIDI file, verifies a held voice during the transition
and cancels a count-in. It drives audio callbacks directly without
opening a device. From 0.9 the harness also compares instrument,
full-mix and placed WAV samples with expected values on channel 16.
Starting with 0.10 the check adds a freeze, a note edit, a reprint,
thaw and undo. The desktop and CLI must agree on every reprinted sample.
The same runner replays fractional wheel input, command palette
momentum, keyboard navigation and MIDI controller edits without a
physical device. It checks hit targets on clipped tracks and piano roll
rows at 1× and 2×, including single-pixel motion during momentum at 2×.
[Rehearse the same tests on macOS or Linux](development.md#rehearse-the-hidden-desktop-tests-on-macos-or-linux)
in the pinned shell.

Verify each digest against your local files. Remove both test assets from
the draft before publishing the end-user archives.

## Build locally with MSVC

Build from the repository root in an **x64 Native Tools Command Prompt**.
Use a complete Windows x64 Odin distribution matching the project's
`dev-2026-12` toolchain, Visual Studio Build Tools with Desktop development
with C++ and a Windows SDK, and Python 3.10 or newer. Put `odin.exe` on
PATH. Keep the compiler distribution intact, including its tools, runtime
and vendor directory.

```bat
odin version
odin root
py -3 tools\windows.py build
build\windows-x64\sig.exe studio First
build\windows-x64\sig-editor.exe First.sigproj
```

Use an unused project name. **build** produces optimized `sig.exe` and
`sig-editor.exe` under `build\windows-x64`. Both use `lua54.dll`. The editor
also needs `SDL3.dll` and `SDL3_ttf.dll`. The script copies these from the
compiler distribution. Keep the five files together when moving the build. The default
font is Segoe UI from the build machine's Windows Fonts directory. Set
`SIG_FONT` to an absolute TTF file to override the font when building or
running. The build embeds its fallback path, so supply a runtime override
if the font is elsewhere on another machine.

Use the same tools prompt for a live development build. The watcher builds
both executables into a new folder, copies their runtime DLLs and renders a
hidden snapshot before swapping the running editor. With `--once` the
watcher exits after checking that first frame.

```bat
py -3 tools\watch.py --once
py -3 tools\watch.py First.sigproj
```

## CLI only

Use the same x64 MSVC tools prompt. The CLI needs Lua alongside it.
The audio decoders link statically. The following commands use interactive
`cmd.exe` syntax. Double the percent signs inside a batch file.

```bat
if not exist build\windows-x64 mkdir build\windows-x64
for /f "delims=" %r in ('odin root') do copy "%r\vendor\lua\5.4\windows\lua54.dll" build\windows-x64\
odin build apps/cli -target:windows_amd64 -vet -o:speed -extra-linker-flags:/STACK:16777216 -out:build\windows-x64\sig.exe
build\windows-x64\sig.exe --help
```

## Desktop runtime files

The build script gets the vendor root from `odin root`. The DLL paths are
relative to that root on the left and the Sig checkout on the right.

| Compiler distribution | Beside the editor |
| --- | --- |
| `vendor\lua\5.4\windows\lua54.dll` | `build\windows-x64\lua54.dll` |
| `vendor\sdl3\SDL3.dll` | `build\windows-x64\SDL3.dll` |
| `vendor\sdl3\ttf\SDL3_ttf.dll` | `build\windows-x64\SDL3_ttf.dll` |

## Verify the build

```bat
py -3 tools\windows.py test
```

This rebuilds both apps, runs Odin suites for file operations, named pipes,
the WAV library, MIDI input, preferences, plug-in discovery, VST3 bindings
and the desktop, then exercises settings, CLI and MCP edits in temporary
bundles. Locally compiled CLAP and VST3 fixtures test the CLI and hidden
plug-in editor without loading installed plug-ins or opening audio devices.
The final smoke test creates a project with a Unicode path, renders a WAV
and saves two hidden software-rendered snapshots. Use a local NTFS temp
directory. Symlink tests that need special privileges only run when link
creation succeeds. The suite does not measure physical device latency.

## Dependencies and troubleshooting

- Install the x64 Visual C++ runtime if the vendor DLLs cannot resolve
  `VCRUNTIME140.dll`. Both apps also need the Windows Universal CRT.
- The compiler resolves the SDL import libraries under `vendor/sdl3` and
  `vendor/sdl3/ttf`. Keep the corresponding DLLs from the same distribution.
- The x64 static libraries `vendor/miniaudio/lib/miniaudio.lib` and
  `vendor/portmidi/portmidi_s.lib` depend on Microsoft's C runtime and SDK.
  Missing `LIBCMT.lib`, `uuid.lib` or stack security helpers indicate a
  toolchain or architecture mismatch. Check the x64 tools prompt and
  Windows SDK first. The normal build uses the CRT and Odin's runtime
  support. Do not pass `-no-crt`. There is no separate Sig assembly step.
- Directory operations use native handles. Relative library paths use
  forward slashes. Hidden attributes, reparse points, alternate streams
  and ambiguous Windows filenames are rejected within the library.
- Desktop transport uses local named pipes tied to the project directory
  identity, user SID and Windows session. Open the same directory under the
  same account and desktop session in the editor and CLI.

## Cross-link from macOS or Linux

The pinned Windows development shell supplies Odin, Zig 0.16, LLVM,
Python and the PortMidi sources. Run these commands at the repository root.

```sh
nix develop .#windows -c python3 tools/windows.py check
nix develop .#windows -c python3 tools/windows.py link-pair
```

**check** type-checks both apps and the Windows suites with
`-target:windows_amd64 -vet`. **link-pair** creates five files under
`build/windows-x64/cross/`. Copy `sig.exe`, `sig-editor.exe`, `lua54.dll`, `SDL3.dll`
and `SDL3_ttf.dll` together to Windows. Set `SIG_FONT` if
`C:\Windows\Fonts\segoeui.ttf` is missing on that machine.

Odin emits optimized x64 COFF objects. Zig links them with the MinGW
runtime, the SDL import libraries and Win32 system imports. It builds
miniaudio from the Odin distribution and PortMidi's WinMM backend from
the locked Nix source so both use the same C runtime. The tool checks
PE32+ architecture, a 16 MiB stack reserve on each executable and the
SDL and Lua imports against the exports of the bundled DLLs. The optional
`link-cli` command writes `build/windows-x64/sig-cross.exe` and its Lua DLL.

## Run an existing pair

The standalone smoke check requires Python 3.10 or newer and the five
runtime files. It needs no compiler. In Windows, point it at the folder
containing the executables.

```bat
py -3 tools\windows.py smoke --folder build\windows-x64\cross
```

On x86-64 Linux with Wine, `wineserver` and a display or Xvfb, use the
same script. The Nix Windows development shell sets `SIG_FONT` to Inter.
Outside that shell, pass `--font /path/to/font.ttf` or set `SIG_FONT`
to a readable host TTF or TTC file.

```sh
xvfb-run -a python3 tools/windows.py smoke --folder build/windows-x64/cross --wine wine
```

The test disables audio, checks a settings update across CLI processes,
installs a Lua workspace, creates a template and a reference project,
and checks a PCM round trip. It creates a temporary Hyperhouse project with a Unicode name, verifies
the frame count and format of the rendered stereo WAV, and checks two
distinct 1440 × 900 PNGs for the editor and Audio settings. The Wine
runner creates and removes its own temporary prefix. The project and
configuration files are discarded in both modes.

### Optional plug-in smoke test

Cross-link the two synthetic test modules separately from the application.
Pass the resulting folder explicitly when you want to run them. The
modules contain native code, so use only fixtures you built and trust.

```sh
nix develop .#windows -c python3 tools/windows.py link-fixtures
xvfb-run -a python3 tools/windows.py smoke --wine wine --fixtures build/windows-x64/fixtures
```

Use the same `--fixtures` argument in native Windows without `--wine`.
Keep the directory layout intact when copying the fixtures to another
machine. For each of CLAP and VST3 the check selects an instrument,
saves state, restores it into a fresh instance, renders a note and sends
the resulting WAV through a gain effect. It checks both peak levels
and frame counts. This test exercises the CLI host. The native **test**
command also exercises the desktop plug-in panel.

## Verified scope

The pair and both test modules cross-linked on Apple silicon. Wine 11.0
on x86-64 Linux passed the settings, Unicode project, render, two hidden
snapshots and CLAP and VST3 fixture checks above. The Hyperhouse render
contained 2,119,719 stereo frames. Its reported peak and RMS matched
the macOS render. This check compares summary levels and length only.

Portable ZIPs including 0.3.1, 0.7.0, 0.8.0 and
[0.9.0](https://github.com/phongndo/sig/actions/runs/52554098928) ran
on hosted Windows Server 2025 runners. The native smoke test verified first launch, settings replacement, a Unicode
directory, project locking, the visible editor and menus, named pipes,
CLI and MCP changes and reopening. The hidden snapshots use SDL's
software renderer. The runner uses offline output. Still to verify
are a build with MSVC, consumer Windows 10 and 11 desktops, physical
interfaces and controllers, and third-party plug-in collections.
For a manual check, open the visible editor and invoke File and Edit actions
once each by mouse, Alt mnemonic and keyboard shortcut. Verify a single
history change per edit, and that modal dialogs block unrelated commands.
Check audio and MIDI devices independently.
