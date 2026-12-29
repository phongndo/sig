# Development

The flake locks a nixpkgs snapshot with Odin dev-2026-12, OLS and odinfmt,
Clang, LLVM, LLDB where available, jj, Git, just, jq, Python, SoX and hyperfine.
The editor uses miniaudio, PortMidi, SDL3, SDL3_ttf and Inter. The flake
also supplies a [pinned Lua runtime](../nix/lua.nix) for user profiles and
LAME for generating test inputs. Production code is Odin. Python is used for
process tests, independent PCM checks, packaging and a dependency lint.

On Darwin use the [flake's Odin wrapper](../nix/odin.nix) for **all**
editor builds. The upstream miniaudio archive in this compiler tries to
write a shared CoreAudio buffer size even if the requested period is zero.
The wrapper selects a private vendor tree with a read-only buffer query.
It rebuilds only the universal miniaudio object from the pinned sources
and keeps the original Windows libraries. No system SDK or shared store
files are modified. If updating Odin, review both the initial and reroute
paths before accepting a new header hash. Package tests check the marker in
the CLI and editor. A stock Odin build lacks this safeguard.

| Command in the shell | Result |
| --- | --- |
| `just build` | Optimized `build/sig` |
| `just run --version` | Build and run the CLI with forwarded arguments |
| `just editor` | Optimized `build/sig-editor` with pinned font path |
| `just app` | Build and ad hoc sign the local macOS app |
| `just studio` | Open the eight-bar example in the checkout |
| `just watch [PROJECT.sigproj]` | Run the native editor with rebuilds after source changes |
| `just demo` and `just edit demo.sigproj` | Generate and open a disposable starter |
| `just test` | Odin tests and CLI, WAV and MCP integration |
| `just check` | Also build and test the editor, vet both apps and check package imports |
| `just fmt` or `just fmt odin` | Format all supported languages or only Odin |
| `just quality` and `just lsp` | Run the [linters, format checks and language server probes](toolchain.md) |
| `just bench` | Optimized engine, editing, storage and offscreen UI benchmarks |
| `just bench-depth` and `just bench-tiles` | Compare history costs and mixer workloads |
| `just bench-recording` | Compare shared and cold WAV plan builds on five- and ten-minute takes |
| `just clean` | Remove standard binaries, test programs and the developer app. Projects and live settings survive |

Enter with `nix develop` or review and allow `.envrc` for direnv. Use
`direnv exec . just check` in approved agent shells. The fallback
`nix develop -c just check` works without shell hooks. The tools under
`build/` can be invoked directly between builds. For a shell with the
packaged binaries use `nix build` and `export PATH="$PWD/result/bin:$PATH"`.
Use absolute paths in MCP host configurations.

This repository uses colocated jj and Git. Nix takes the Git-visible
source. Run `jj status` before flake operations and verify new files with
`git ls-files` if a build only fails in Nix. After a reviewed change use
`jj commit -m '...'` or `jj describe -m '...'` followed by `jj new`.
Re-run `nix build` and `nix flake check` on the final source. The checked
derivation runs `just check` and installs both binaries. On Darwin it also
installs an ad hoc signed `Applications/Sig.app` using pinned rcodesign. No source download
is required inside the build.

## Rehearse the hidden desktop tests on macOS or Linux

In the pinned shell, run the same test selection as the
[Windows fixture runner](windows.md) with a native CLI. No display,
audio device or installed plug-ins are needed.

```sh
just build
python3 -B tests/windows_listen.py build/sig
```

The harness builds synthetic CLAP and VST3 instruments in a temporary
folder and uses the CLI as the worker. It checks monitoring, takes and
channel 16 expression, compares the printed audio, and verifies that the
original Listen project stays unchanged. The software renderer also checks
palette momentum, clipped track and pitch rows, and controller edits.
Run the Windows release checks separately to exercise the packaged DLLs
and worker on Windows.

## Check native scroll input on macOS

From the pinned shell in a graphical login session, run
`bash tests/native_wheel/check.sh`. The test opens a hidden window and sends
synthetic contact and momentum events inside its own AppKit process. It
checks the actual SDL queue for lost or duplicate deltas, stops a wheel
animation on contact, interrupts queued motion with a stationary touch
and checks 60, 120 and 240 Hz input spacing after batch delivery. Physical trackpad behavior and display latency still need
separate measurements.

## Check playback handoffs on Linux x64

ThreadSanitizer can print a race even when the Odin test runner reports
success. Set `halt_on_error` so the first race stops the run with status
66. This focused check covers worker wakeup, retirement, seeks, rolling
edits, live monitoring, end of playback, count-in and the background
meter. It uses synthetic audio and no physical devices.

```sh
(
  set -eu
  mkdir -p build
  export TSAN_OPTIONS=halt_on_error=1:exitcode=66
  tests=main.primed_transport,main.primed_roll,main.primed_live,main.primed_retirement
  tests=$tests,main.primed_once,main.primed_count_boundary,main.primed_wake
  tests=$tests,main.count_in_clock,main.count_in_cancel,main.count_in_placement
  tests=$tests,main.count_in_pending_tempo,main.measurement_workflow
  odin test apps/desktop -debug -vet -sanitize:thread -thread-count:4 \
    -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_NAMES="$tests" \
    -keep-executable -out:build/handoff-tests
  for i in $(seq 2 20); do build/handoff-tests; done
)
```

For a separate AddressSanitizer run use `-sanitize:address` and set
`ASAN_OPTIONS` in place of `TSAN_OPTIONS`. Run the optimized
[handoff benchmark](audio-effects.md#desktop-handoff) separately for timing.

## Watch changes

Use `just watch` for the development project under `build/live/`, or
`just watch MySong.sigproj` for an existing song. **Edits save to that
project.** A separate `build/live/settings` profile isolates preferences.
The launcher builds one version at a time and verifies a hidden first frame
before switching. A failed build leaves the last running version available.
The editor hands off the open project and view when it can safely close.
Closing the preview normally stops the launcher. Use `just watch --once`
for a build and hidden frame only. To try different layouts without
recompiling, edit a [Lua profile](configuration.md) instead.

## Distribution

Build a portable package using the platform instructions for
[Apple silicon](macos.md), [Linux x64](linux.md) or [Windows x64](windows.md).
Keep the libraries and license files with the executable. Publish the macOS
source companion alongside the app archive. Use the portable builds when
testing on a machine without a Nix store.

## Verification matrix

- Apple Silicon macOS is the primary build. The packaged binaries, tests,
  software surface and null device have run locally. See [measurements](performance.md)
  for the separate CoreAudio and Metal probe.
- On x86-64 Linux the native `just check`, `nix build` and `nix flake check`
  have run successfully. This covers software snapshots and simulated audio.
  The CLI and editor type-check for ARM Linux with
  `odin check <package> -target:linux_arm64 -vet` on the Linux host.
  Use the native Linux shell for that check. The Darwin distribution
  lacks the Linux miniaudio archive required by both applications.
  No ARM Linux executable has been tested.
- Both apps type-check for `-target:darwin_amd64`. The pinned nixpkgs
  rejects x86_64-darwin, so no Intel Mac flake output is advertised.
- Both Windows x64 apps cross-link on Apple silicon with the pinned
  `nix develop .#windows` shell. Wine on x86-64 Linux exercised project
  creation, a stereo WAV render and hidden editor snapshots. The hosted
  Windows Server 2025 runner tested the portable pair with offline audio,
  including settings, the visible editor, menus and named pipes. Native
  MSVC builds and physical devices still need verification.
  See [Windows builds and checks](windows.md).
