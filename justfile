default:
    @just --list

build:
    mkdir -p build
    odin build apps/cli -out:build/sig -o:speed

[positional-arguments]
run *args: build
    build/sig "$@"

# Rebuild an interactive, isolated preview after source edits.
[positional-arguments]
watch *args:
    python3 -u tools/watch.py "$@"

editor:
    mkdir -p build
    odin build apps/desktop -out:build/sig-editor -o:speed -define:SIG_FONT="$SIG_FONT"

[positional-arguments]
edit project: editor
    build/sig-editor "$1"

# Finder-launchable developer app. Keep the Nix store paths available.
[macos]
app: build editor
    python3 tools/bundle.py build/sig-editor build/Sig.app
    /usr/bin/codesign --force --sign - build/Sig.app
    /usr/bin/codesign --verify --strict build/Sig.app

studio: build editor
    if ! test -e Afterglow.sigproj; then build/sig studio Afterglow; fi
    build/sig-editor Afterglow.sigproj

test: build
    for suite in core files timing audio analysis midi midiin monitor ipc workspace preferences luavm blocks config compressor convolution limiter plugins library routing vst3host; do odin test tests/$suite -out:build/$suite-tests || exit 1; done
    if [ "$(uname -s)" = Darwin ]; then odin test tests/audiounit -out:build/au-tests -define:ODIN_TEST_THREADS=1; fi
    for suite in cli history revision_watch automation loudness templates presets reference loopback tempo meters waveform mcp/test studio interchange arrange audition guide mixer_cli outputs plugin_list query routing stems transport_cli transport_mcp library_cli effect_cli orchestral_racks_cli keys_cli preferences_cli settings_cli config_cli au; do python3 tests/$suite.py build/sig || exit 1; done

check: test editor
    python3 -B tests/watch.py
    odin test apps/desktop -out:build/editor-tests -define:ODIN_TEST_THREADS=1
    python3 tests/pluginhost.py build/sig --desktop
    python3 tests/track_print.py build/sig
    odin check apps/desktop -vet
    odin check apps/cli -vet
    odin check benchmarks -vet
    odin check benchmarks/effects -vet
    odin check benchmarks/spectrum -vet
    odin check benchmarks/recording -vet
    odin check benchmarks/listen -vet
    odin check tests/listen_jitter -vet
    odin check tests/listen_jitter -vet -define:SIG_LISTEN_DEVICE=true
    python3 tools/boundaries.py

# Check the whole first-party tree in the pinned language tooling shell.
[positional-arguments]
quality *languages:
    nix develop .#quality -c python3 tools/quality.py check "$@"

[positional-arguments]
lint *languages:
    nix develop .#quality -c python3 tools/quality.py lint "$@"

[positional-arguments]
fmt-check *languages:
    nix develop .#quality -c python3 tools/quality.py fmt-check "$@"

[positional-arguments]
fmt *languages:
    nix develop .#quality -c python3 tools/quality.py fix "$@"

[positional-arguments]
lsp *languages:
    nix develop .#quality -c python3 tools/lsp.py "$@"

bench:
    mkdir -p build
    uname -smr
    odin version
    odin run benchmarks -o:speed -out:build/sig-bench
    odin run benchmarks/effects -o:speed -out:build/sig-effects
    odin run benchmarks/spectrum -o:speed -out:build/sig-spectrum
    odin test apps/desktop -out:build/frame-bench -o:speed -define:SIG_FRAME_BENCH=true -define:ODIN_TEST_FANCY=false -define:ODIN_TEST_TRACK_MEMORY=false -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_NAMES=main.software_canvas,main.workstation,main.navigation_clipped_rows,main.list_viewports

# Measure cold and warm plan compilation for five- and ten-minute recordings.
bench-recording:
    mkdir -p build
    odin build benchmarks/recording -o:speed -out:build/sig-recording
    build/sig-recording uncached
    build/sig-recording five
    build/sig-recording ten
    build/sig-recording

# Time one durable edit at three history depths on a 10,000-note song.
bench-depth:
    mkdir -p build
    odin run benchmarks -o:speed -out:build/sig-depth -define:SIG_BENCH_DEPTH=true
    odin test apps/desktop -out:build/edit-latency -o:speed -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FANCY=false -define:ODIN_TEST_TRACK_MEMORY=false -define:SIG_EDIT_BENCH=true -define:ODIN_TEST_NAMES=main.editor_publication

# macOS only, with an attached display. Uses a private hidden window.
[macos]
bench-metal:
    mkdir -p build
    odin test apps/desktop -out:build/metal-scroll -o:speed -define:SIG_METAL_BENCH=true -define:ODIN_TEST_INLINE=true -define:ODIN_TEST_FANCY=false -define:ODIN_TEST_TRACK_MEMORY=false -define:ODIN_TEST_NAMES=main.metal_scroll

# Isolate the cost of mixing and track meters on sparse and dense loops.
bench-tiles:
    mkdir -p build
    odin run benchmarks -o:speed -out:build/sig-tiles -define:SIG_BENCH_TILES=true

clean:
    # Build outputs only. The live workspace and other projects survive.
    rm -f build/sig build/sig-editor build/*-tests build/sig-bench build/sig-depth build/edit-latency build/metal-scroll build/sig-tiles build/sig-effects build/sig-spectrum build/sig-recording build/frame-bench
    rm -rf build/Sig.app

# Create a fresh starter bundle and render a short reference signal.
[positional-arguments]
demo project="demo.sigproj": build
    #!/usr/bin/env bash
    set -eu
    [[ "$1" == *.sigproj ]] || { echo "Expected a .sigproj directory name" >&2; exit 2; }
    temp=$(mktemp -d)
    trap 'rm -f "$temp/kick.wav" "$temp/snare.wav" "$temp/hat.wav"; rmdir "$temp"' EXIT
    build/sig new "$1"
    for sound in kick snare hat; do
        build/sig fixture "$temp/$sound.wav" --kind "$sound"
        build/sig --project "$1" sample import "$temp/$sound.wav" --id "$sound"
    done
    build/sig --project "$1" apply examples/starter.json
    build/sig --project "$1" render --output "$1/renders/demo.wav"
