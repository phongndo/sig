# Reference measurements

Run `just bench` in the pinned shell. Numbers below are a local baseline on
an Apple M4 Max with 64 GiB, macOS 27.2.1, Odin dev-2026-12, arm64,
`-o:speed`. Times are wall-clock durations from a monotonic clock on one
thread. No CPU pinning. Re-run before drawing conclusions on other systems.

| Workload | Median | p95 | p99 | Max |
| --- | ---: | ---: | ---: | ---: |
| Insert 1 into 100 notes | 6.50 µs | 7.63 µs | 7.67 µs | 7.67 µs |
| Insert 1 into 1,000 | 56.5 µs | 62.6 µs | 69.4 µs | 69.4 µs |
| Insert 1 into 10,000 | 483 µs | 556 µs | 571 µs | 571 µs |
| Insert 1,000 into 10,000 | 511 µs | 554 µs | 603 µs | 603 µs |
| Save 10,000 with sync | 6.15 ms | 6.39 ms | 6.64 ms | 6.64 ms |
| Load and validate 10,000 | 7.31 ms | 7.53 ms | 7.54 ms | 7.54 ms |
| Compile 10,000 with sample load | 256 µs | 272 µs | 303 µs | 303 µs |
| Mix 64 frames | 0.709 µs | 0.917 µs | 0.958 µs | 7.83 µs |
| Mix 128 frames | 1.50 µs | 1.88 µs | 1.96 µs | 7.21 µs |
| Mix 256 frames | 2.96 µs | 3.71 µs | 3.83 µs | 13.46 µs |

The first seven rows use 51 observations after five warmups. Nearest rank
p99 is the maximum at that sample size. Insertion includes validation,
copying and recording an undo step, excluding JSON and persistence.
Storage uses the same local path, warm caches, one track and no history.
Loading and saving already cost more than the 8.33 ms frame budget combined.
Measure the whole edit including history before optimizing individual kernels.

The last three rows use 10,000 calls each after 200 warmups. Sixteen
simultaneous mono 50 ms bursts play continuously at unity speed through
a stereo master at 48 kHz. No block exceeded its nominal duration. This
isolates the scalar mixer, excluding the OS, driver, plan swaps, competing
work and physical I/O. A single 1,500,000-frame export including compilation,
metering, PCM conversion and file publication took 27 ms. No comparative
DAW speedup is claimed. See [desktop](desktop.md) for the software frame test.

## Workstation measurements, 28 December 2026

Same host and release flags. These are separate workloads from the table
above. The software renderer drew a 1440 × 900 window with one track,
four sample rows, seven hits and a moving playhead. The 1,000 timed frames
after 20 warmups include SDL software presentation. Median 0.388 ms, p95
0.423 ms, p99 0.450 ms and maximum 0.503 ms. This excludes input waiting,
audio, physical display, GPU and composition.

The desktop transaction benchmark toggles one hit, synchronously saves,
compiles and publishes a replacement plan. It uses the eight-sound example
after an edit sequence and 10 warmups to fill the history. Each run has
50 timed iterations on a local filesystem, with no active device or
rendering. The original implementation parsed the saved manifest again.
Reusing the validated commit view removes that read. The test is in
`apps/desktop/workstation_test.odin` and runs via `just bench`.

| Path | Median | p95 | Maximum |
| --- | ---: | ---: | ---: |
| Reload after save | 8.68 ms | 9.11 ms | 9.28 ms |
| Retain committed snapshot | 6.05 ms | 6.26 ms | 6.31 ms |

With the metering integration, a later run measured 6.16 ms median,
6.37 ms p95 and 6.50 ms maximum on the same editing workload.

This is still a substantial fraction of an 8.33 ms frame, without any
time for a busy input queue or a large sample set. The next experiment
should measure gesture-to-audio latency with 10,000 notes and deep history.
Do not infer hardware playback performance from these results.

## Controller lane rendering

```sh
odin test apps/desktop -o:speed -out:build/controller-bench \
  -define:SIG_CONTROLLER_PROBE=true -define:SIG_FONT="$SIG_FONT" \
  -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_TRACK_MEMORY=false \
  -define:ODIN_TEST_NAMES=main.controller_lane_pixels
```

The M4 Max ran Odin dev-2026-12 on macOS with dummy SDL video,
one test thread and the software renderer at 1,440 × 900. A synthetic
3/4 piano roll holds one note and 4,096 pitch-bend events, stored in
reverse order. The pointer sweeps across the controller lane. Each of
the 360 samples after 20 warmups covers the full draw and renderer flush.
This excludes index construction, disk writes, playback and presentation.

| View | p50 ms | p95 ms | p99 ms | Max ms |
| --- | ---: | ---: | ---: | ---: |
| Velocity 1× | 0.385 | 0.417 | 0.441 | 0.451 |
| Bend 1× | 0.706 | 0.745 | 0.773 | 0.800 |
| Velocity 2× | 1.164 | 1.233 | 1.287 | 1.385 |
| Bend 2× | 1.615 | 1.733 | 1.832 | 1.952 |

The lane sorts on grid or controller changes. At dense zoom levels one
screen column represents the extremes and final held value of multiple
events. Hit testing still considers every individual event.

## Workspace drawing with a live mix

Run the following in the pinned shell. The test generates a temporary
24-bar Sugar Voltage demo, uses SDL dummy video and software rendering,
and removes the project on exit. It opens no audio device.

```sh
odin test apps/desktop -o:speed -out:build/draw-bench \
  -define:SIG_DRAW_PROBE=true -define:SIG_FONT="$SIG_FONT" \
  -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_TRACK_MEMORY=false \
  -define:ODIN_TEST_NAMES=main.software_canvas
```

The M4 Max ran 20 warmups and 240 measured frames per layout and scale
at 1,440 × 900 logical points. The session had eight tracks, 19 patterns,
417 notes, 50 clips and three inserts. Each frame advances the playhead
in whole 256-frame audio blocks to the next simulated 120 Hz refresh.
The pointer crosses the editor, or drags a channel fader in Mix. Studio
and Mix each ran one spectrum transform per frame. The last row omits
the spectrum panel contents while leaving its layout and capture intact.

Times include `draw` and the SDL software flush. The change removes
redundant fills behind the workspace and spectrum. Deterministic captures
matched byte for byte in all four layouts at 1×, 2× and 3×.

| Workspace | 1× median before | 1× median after | 2× median before | 2× median after | 2× p99 after |
| --- | ---: | ---: | ---: | ---: | ---: |
| Studio | 0.840 ms | 0.664 ms | 2.380 ms | 1.774 ms | 2.141 ms |
| Compose | 0.674 ms | 0.466 ms | 2.026 ms | 1.481 ms | 1.857 ms |
| Mix | 1.071 ms | 0.839 ms | 3.051 ms | 2.654 ms | 3.106 ms |
| Arrange | 0.738 ms | 0.523 ms | 2.100 ms | 1.803 ms | 2.423 ms |
| Mix with plot hidden | 0.766 ms | 0.560 ms | 2.048 ms | 1.818 ms | 2.271 ms |

Separately, arranging the panel tree took 75–139 ns median across these
cases, measured in batches of 32. Audio generation, gesture dispatch,
project creation, presentation and the independent layout and fill probes
are outside the draw interval. The test runs serially and excludes native
driver timing, GPU, compositor and physical display latency.

## Dense arrangement previews

The arrangement draws notes as short solid marks inside clips. The editor
now groups marks by pitch or sample and combines overlapping intervals in
each row. Repeated clips share those intervals. A binary search skips marks
to the left of the viewport. Moving, selecting and muting a clip still use
the live position and color. Each project replacement invalidates the
geometry, including undo and external reloads.

The editor keeps three widths per pattern to accommodate rounding at the
viewport edges. On a 64-bit build the two arrays together use at most
1.62 MiB across all 128 patterns and 32,768 notes. Resizing reuses them.

```sh
odin test apps/desktop -o:speed -out:build/marks-bench \
  -define:SIG_MARK_BENCH=true -define:SIG_FONT="$SIG_FONT" \
  -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_TRACK_MEMORY=false \
  -define:ODIN_TEST_NAMES=main.software_canvas
```

On the same M4 Max, the hidden 1,440 × 900 software renderer timed
arrangement drawing and SDL flush with a moving pointer and playhead.
The first case shows eight tracks over 32 bars. Each track repeats a
512-note, four-bar drum pattern eight times, giving 32,768 visible events.
The second case shows two bars of a 256-bar melodic pattern with 32,768
notes. Both are synthetic, validated projects. The test excludes project
I/O, audio, presentation and other panels.

| Case | Median before | Median after | p99 before | p99 after | Median with rebuild |
| --- | ---: | ---: | ---: | ---: | ---: |
| Repeated clips | 2.631 ms | 0.956 ms | 4.428 ms | 1.062 ms | 1.017 ms |
| Two visible bars | 0.130 ms | 0.083 ms | 0.164 ms | 0.098 ms | 0.189 ms |

Steady-state figures cover 240 frames after 20 warmups. Rebuild figures
cover 16 frames with invalidation before each draw and storage already
reserved. Rebuilding a long pattern can cost more than the original scan
for one frame. The software test compares the new output pixel by pixel
against direct note drawing at 1×, 1.5×, 2× and 3×.

## Cost of track metering

The same 16 voices feed a single stereo track. Each row represents 10,000
calls after 200 warmups. The metered path includes clearing, summing and
scanning the touched bus in tiles of at most 64 frames. It excludes preview,
device callback handoff and UI publication. No call overran its block budget.

| Frames | Reference p50 | Metered p50 | Metered p95 | Metered p99 | Metered max |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 64 | 0.708 µs | 0.875 µs | 1.041 µs | 1.125 µs | 11.25 µs |
| 128 | 1.500 µs | 1.750 µs | 1.916 µs | 2.167 µs | 15.79 µs |
| 256 | 2.917 µs | 3.417 µs | 3.792 µs | 4.500 µs | 20.46 µs |

Next measurements should cover history growth, peak memory, pathological
short loops, full callback times including plan transitions, and physical
device underruns under edit pressure. Increasing the 32,768-note document
limit needs a new storage benchmark and a more compact history design.

## Spectrum capture and idle cost

On the same M4 Max in an optimized build, a synthetic ten seconds of
stopped transport produced 1,868 spectrum publications and 1,196 FFTs
before silence detection. Both counts fell to zero with silence detection
across the same 1,875 calls at 256 frames and 1,200 simulated UI updates.
Muted playback also skips publication once the last signal leaves the
2,048-frame window.

| 256 frames at 48 kHz | Median | p95 | p99 |
| --- | ---: | ---: | ---: |
| Stopped callback before silence detection | 308 ns | 325 ns | 326 ns |
| Stopped callback after silence detection | 49 ns | 62 ns | 63 ns |
| Stopped callback with spectrum detached | 49 ns | 62 ns | 63 ns |
| Capture only, continuous stereo signal | 234 ns | 266 ns | 291 ns |

Each percentile covers 1,024 batches of 32 calls, divided by the batch
size. This measures processing in memory and excludes hardware scheduling,
conversion and rendering. Separately, the 2,048-frame FFT and 128 log bands
took 12.96 µs median and 16.33 µs p99 over 2,000 windows. The reference
and cached kernels agreed on all measured frequency bins and band levels.

```sh
odin test apps/desktop -o:speed -define:SIG_SCOPE_BENCH=true -define:ODIN_TEST_NAMES=main.probe_spectrum
odin run benchmarks/spectrum -o:speed
```

## Silent device probe

`build/sig-editor PROJECT.sigproj --probe native` times the variable-size
blocks delivered by miniaudio after any format and rate conversion. To
test the same fixed-size adapter used in the editor, substitute the
engine block size in frames for `native` (64, 128, 256, 512 or 1024).
The probe uses the default output, renders into scratch and sends silence.
It never starts a microphone. It opens a hidden window to exercise normal
editor drawing while measuring audio.

Compare the device period and sample rate in the report header with
the engine block duration. A 512-frame device at 48 kHz can request four
128-frame engine blocks in a burst. The intervals in that case describe
batching as well as scheduling. A long gap alone cannot diagnose a dropout.

### Read-only CoreAudio check, 29 December 2026

On an M4 Max, 64 GiB, macOS 27.2.1, Odin dev-2026-12 arm64 `-o:speed`,
the hyperhouse fixture played into scratch under the hidden 1440 × 900
Metal editor at 2×. An independent CoreAudio property reader observed
512 frames at 48 kHz before, during (88 reads across six runs) and after
all modes. The variable-size probe received 512 frames per call.
These short runs timed callback bodies only.

| Engine frames | Calls | Median µs | p95 µs | p99 µs | Maximum µs |
| ---: | ---: | ---: | ---: | ---: | ---: |
| Variable | 189 | 381.00 | 978.25 | 1688.50 | 1824.08 |
| 64 | 1593 | 44.92 | 149.75 | 452.33 | 675.71 |
| 128 | 781 | 88.46 | 285.04 | 517.67 | 738.79 |
| 256 | 397 | 189.08 | 654.00 | 950.83 | 997.71 |
| 512 | 199 | 365.13 | 1255.92 | 1786.00 | 1908.33 |
| 1024 | 100 | 913.92 | 1995.71 | 2362.96 | 2394.83 |

No body exceeded its nominal duration. At 64 and 128 frames the probe
counted 198 and 194 gaps of at least two engine blocks respectively,
consistent with batching into larger hardware buffers. No input,
external interface, round-trip latency or long session was measured.

The historical measurements below predate the
[CoreAudio buffer change](development.md). Those builds requested a change
to the shared device buffer. Current Darwin builds leave it in place.

### Silent CoreAudio probe, 28 December 2026

Run the following on a Mac with an available output device. Use an
unmodified example created by `sig studio Afterglow` for this comparison.
The command opens the default output and a hidden native window.
The device receives only silence. No microphone is opened.

```sh
just editor
for period in 64 128 256; do
  build/sig-editor Afterglow.sigproj --probe "$period"
done
```

The original M4 Max build delivered the requested frame count at 48 kHz in all three
runs. This measured the real callback processing an eight-sample,
four-track arrangement into private scratch, including track meters and
silencing the hardware output. The bounds-checked release build uses
`-o:speed`. The diagnostic stores up to 4,096 durations and actual frame
counts in preallocated memory. It reads and sorts them only after teardown.

| Frames | Calls | Median | p95 | p99 | Maximum | Above block duration |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 64 | 1,748 | 1.83 µs | 3.25 µs | 4.25 µs | 13.79 µs | 0 |
| 128 | 780 | 2.88 µs | 4.50 µs | 5.50 µs | 6.75 µs | 0 |
| 256 | 404 | 4.79 µs | 7.00 µs | 8.79 µs | 11.88 µs | 0 |

In each run SDL used Metal, 1440 × 900 logical points at 2×. The main
thread submitted 60 frames per editor with 8 ms sleep between frames.
The measurements include the first draw, waveform reads, text shaping and
view changes. Sleep is excluded. During the 64-frame run, median frame
submission was 2.08 ms, p95 5.15 ms, p99 8.45 ms and maximum 49.79 ms.
During the next two runs medians were 0.645 and 0.672 ms, and maxima
41.63 and 39.75 ms. Investigate first draw and view changes with a trace.

These short runs cover just the beginning of playback. A callback's
elapsed time cannot reveal whether it started late. There is no driver
underrun count, input-to-speaker measurement, visible presentation timing,
external baseline or long-run reliability result here.

## Where the time goes, 29 December 2026

The same silent probe now separates event polling, resize, drawing and
presentation. It stores callback start times in preallocated memory and
compares each interval to the preceding block's nominal duration. The
first callback pair can be back-to-back on startup. Counts include those
early starts. Long gaps are useful diagnostic signals, not direct measures
of a driver underrun.

During development the first 64-frame run's 37.11 ms worst frame consisted
of 19.01 ms in event polling and 18.08 ms in drawing. First switches to
Roll and Mixer took 1.18 and 1.71 ms. A separate 128-frame run measured
47.64 ms on the first frame (30.66 ms events, 16.92 ms draw), then 7.35
and 9.40 ms on switches. Renderer and machine state matter. The first
event pump belongs in startup measurements. Do not subtract it to claim
an improvement.

`just bench-depth` runs one 10,000-note edit, sync, and compile on a fresh
copy of the same starting bytes for every repetition. One warmup and seven
timed runs per depth. The initial snapshot format on this system at
`mrkvumyq` gave the following release medians.

| Requested undo depth | Stored before → after | Before bytes | Edit + publish + compile | Compile only |
| ---: | ---: | ---: | ---: | ---: |
| 0 | 0 → 1 | 807,406 | 24.12 ms | 0.30 ms |
| 8 | 8 → 9 | 7,266,301 | 157.91 ms | 0.34 ms |
| 16 | 10 → 10 | 8,881,025 | 270.14 ms | 0.29 ms |

The deepest starting file already lost six entries to the token budget.
Adding another entry forced a second encode. This benchmark excludes
rendering the UI, waiting for the next callback and speaker latency.

### Same workload with compact history

The first schema 4 run on the same M4 Max, release flags and fixture
kept the current project fully readable and stored unchanged prefixes
and suffixes as counts in each history entry.

| Requested depth | Undo before → after | Input bytes | Median edit including compile | Median compile |
| ---: | ---: | ---: | ---: | ---: |
| 0 | 0 → 1 | 807,406 | 16.99 ms | 0.34 ms |
| 8 | 8 → 9 | 811,437 | 19.80 ms | 0.36 ms |
| 16 | 16 → 16 | 815,470 | 21.57 ms | 0.31 ms |

This measures a one-note change. Broad changes with little shared prefix
or suffix can still hit the byte and token limits. Seven trials give
little information about the tail. These timings include the atomic save
and exclude device latency. No other workstation was measured.

### UI occupancy during a save

`just bench-depth` also runs `editor_publication` in the optimized desktop
test binary. On 29 December 2026, Apple M4 Max, macOS 27.2.1, Odin
dev-2026-12, `-o:speed`, 48 kHz, one 10,000-note pattern and one sample,
the benchmark restored the exact document before each iteration. Each
trial changes a note velocity, commits and compiles, then checks that the
new plan is pending. Two warm-ups and 31 timed trials per cell. Values
are median / p95. The worker column includes 1 ms SDL event waits.
The last column counts the longest UI poll in each worker trial.

| Undo depth | Synchronous ms | Worker ms | Worker submit µs | UI poll µs |
| ---: | ---: | ---: | ---: | ---: |
| 0 | 2.51 / 2.73 | 2.55 / 3.80 | 15.7 / 19.1 | 17.1 / 26.0 |
| 8 | 3.33 / 3.66 | 3.58 / 3.83 | 18.6 / 26.8 | 18.7 / 23.4 |
| 16 | 3.64 / 3.92 | 4.40 / 5.06 | 19.1 / 23.2 | 20.0 / 24.0 |

The extra time to publication buys UI availability during I/O and plan
preparation. The longest UI call in these 93 worker trials took 37.25 µs.
This uses SDL events only. It excludes painting, display latency and
consumption of the plan by a physical audio device. The final metadata
check still calls the filesystem on the UI thread.

### Metered short loops

`just bench-tiles` uses 128 tracks, one rendering thread and 48 kHz.
Each trial has 200 warmups and 2,000 calls. On the M4 Max with bounds
checks and `-o:speed`, 64 active tracks with one voice per track
looping every eight frames took 6.71 µs median and 8.25 µs p99 for
64-frame output blocks. At 128 frames it took 11.96 µs median, 14.04 µs
p99 and 28.92 µs maximum. The 2,400-frame loop with the same voice
count took 5.46 µs and 8.50 µs median respectively. No timed call
exceeded its nominal block length. This measures the kernel in isolation.

With a live monitor and an unchanged fader, the same 128-frame eight-frame
loop test measured 12.38 µs median and 17.96 µs p99. The first implementation
measured 22.13 µs median on that workload. Specializing the steady path
removed most of that overhead. Alternating a fader between two targets on
every block measured 24.08 µs median, 30.75 µs p99 and 41.42 µs maximum
on the eight-frame loop. At the ordinary 2,400-frame loop length, active
drag measured 8.38 µs median and 10.58 µs p99. No timed call exceeded
the 2.67 ms period in this run. These measurements exclude CoreAudio,
UI control publication, file operations and plan crossfades.

### Encoding dense patterns

Schema 5 added a per-clip mute flag. On the 10,000-note fixture with this
schema, the specialized manifest writer measured 11.43, 13.90 and 16.11 ms
median for an edit plus compile at depths 0, 8 and 16 respectively. The
16-entry input is 815,708 bytes. The writer specializes the note loop,
delegates float, string escape and secondary entity formatting to Odin JSON
and checks container and byte bounds. Differential tests compare the actual
bytes with `json.marshal`, including history, new fields and unusual text.

### Reusing validated project data

Every write still locks and reads the manifest. The editor retains the
last validated compact representation. If every byte matches, it copies
that data into the new request arena before expanding the history. A
changed file takes the full decoding and validation path regardless of
size, modification time or revision. The previous slot is then disposable.

`just bench-depth` measures both modes with the same manifest, save,
receipt and recompile at 48 kHz. M4 Max, macOS, Odin dev-2026-12,
`-o:speed`, one warmup then seven trials. Times are median milliseconds.

| Undo depth | Decode and validate | Reuse after byte comparison |
| ---: | ---: | ---: |
| 0 | 11.59 | 2.80 |
| 8 | 13.91 | 3.59 |
| 16 | 16.55 | 4.37 |

The initial read and externally modified projects still pay the decode
cost. These synthetic numbers exclude event delivery and audio hardware.

### Editing a note with a full undo stack

A separate desktop measurement timed release of a velocity handle through
publication of the new playback plan. The editor changed the first note on
each pass, with 18 warmups to fill the undo stack and 21 timed edits. The
dense fixture used the same 10,000-note pattern as `bench-depth`. The
reload case discarded the validated manifest before each edit. Both cases
included the locked read, edit, synchronized save, compile and grid refresh.

| Workload | Median before | Median after | p95 before | p95 after |
| --- | ---: | ---: | ---: | ---: |
| Dense, retained | 4.570 ms | 3.753 ms | 4.792 ms | 3.867 ms |
| Dense, reload | 17.153 ms | 16.418 ms | 17.538 ms | 16.741 ms |
| Studio example, retained | 1.402 ms | 1.386 ms | 1.457 ms | 1.467 ms |

The dense retained path spent 0.400 ms compacting history for the writer
and another 0.403 ms repeating the work for the desktop. The receipt now
keeps the same compact history. JSON preflight went from 1.243 to 0.858 ms
by handling separators and plain ASCII strings directly. Escaped strings,
non-ASCII text, numbers and containers still use the standard tokenizer.
The smaller example spent most of its time compiling audio and showed
little overall change.

These measurements used temporary instrumentation on the same M4 Max
with Odin dev-2026-12 and `-o:speed`. They exclude event delivery, drawing
and device latency. The standard `just bench-depth` benchmark, which ends
after compilation, measured 2.56, 3.00 and 3.70 ms median on the retained
path at depths 0, 8 and 16 after these changes.

## Integrated run, 29 December 2026

Apple M4 Max, 64 GiB, macOS 27.2.1, Odin dev-2026-12 arm64, `-o:speed`.
Run `just bench`, `just bench-depth` and `just bench-tiles`. The timings
below use one thread at 48 kHz. Values are microseconds per operation.

| Workload | Median | p95 | p99 | Maximum |
| --- | ---: | ---: | ---: | ---: |
| 16 voices, 64 frames | 0.666 | 0.667 | 0.792 | 2.625 |
| 16 voices, 128 frames | 1.333 | 1.375 | 1.625 | 14.667 |
| 16 voices, 256 frames | 2.500 | 2.666 | 3.208 | 17.792 |
| 16 voices, metered, 256 frames | 3.291 | 3.417 | 4.208 | 22.000 |
| 2048-frame spectrum, 128 bands | 12.917 | 13.250 | 16.459 | 29.208 |
| 1440 × 900 software frame | 325.667 | 351.208 | 381.125 | 428.125 |

None of the 10,000 processing trials per voice workload exceeded its
block period. The test exercises processing in isolation. It excludes
driver scheduling, hardware latency and unrelated device load. Spectrum
used 2,000 trials and matched the reference bins, bands and peak frequency.
Drawing used 1,000 software frames and excludes the window compositor.
Offline WAV export processed 1,500,000 frames at 1,245 audio seconds per
wall second on this fixture.

A 10,000-note edit at history depth 16 through synchronized save and plan
compilation measured 3.329 ms median with the validated revision retained,
15.168 ms after a reload. Maxima were 3.339 and 15.251 ms respectively.
Seven trials per case followed one warmup. This small sample is useful for
local comparison only.

### Vertical scrolling, 29 December 2026

`just bench` includes 360 timed frames after 20 warmups for each
1440 × 900 view. The arrangement and piano roll share a synthetic project
of 24 tracks, 192 clips and a 64-note pattern. The benchmark feeds a
repeatable gesture and checks its travel. These times on the M4 Max
include SDL software drawing and flushing. They exclude device sampling,
audio, the compositor and physical display latency.

| View | Scale | Median ms | p95 ms | p99 ms | Maximum ms |
| --- | --- | --- | --- | --- | --- |
| Arrangement | 1× | 0.892 | 0.950 | 0.997 | 1.082 |
| Piano roll | 1× | 0.902 | 0.964 | 1.064 | 1.122 |
| Arrangement | 2× | 1.889 | 1.986 | 2.054 | 2.218 |
| Piano roll | 2× | 1.829 | 1.943 | 2.043 | 2.163 |

With 76 commands, a fixed match count and macOS shortcut symbols, the
1× palette took 1.256 ms median, 1.308 ms p95 and 1.415 ms p99, with a
maximum of 1.450 ms over 360 frames. A separate 2× test checks that
a one-pixel row fragment stays clickable after another wheel packet.
Measure finger-to-display latency separately on hardware.

The list benchmark in `just bench` runs in the dummy SDL software renderer
at 1060 × 680. After 20 warmup frames it measures 240 contact packets
of ±8.5 points, including input routing, panel drawing and flush. On
the M4 Max above with Odin dev-2026-12 at `-o:speed`, the 95th percentile
was 107 µs at 1× and 245 µs at 2× for 1,000 library results. It was
85 µs at 1× and 187 µs at 2× for 74 shortcuts. The fixture excludes
directory scans, the rest of the frame and display latency.

For the [loudness panel](loudness.md), `just bench` fills a 600-second
trace with 5,997 synthetic readings, sweeps the pointer across it and
presents the complete 1440 × 900 mixer workspace on the hidden software
window. With one track on the same Mac at 1×, 360 frames after 20 warmups
took 0.573 ms median, 0.603 ms p95, 0.635 ms p99 and 0.660 ms maximum.
The [scan cost](loudness.md) is measured separately.

For the step sequencer, `main.navigation_clipped_rows` moves a 64-sound
grid vertically by half a point per packet at 2× and compares each visible
pixel in a column with the previous frame. It also checks a button press
mid-flick and dragging beyond the panel edge at 1×, 2× and 3×.
In the optimized build on the same Mac, 360 timed frames after 20 warmups
inside a 790 × 396 software panel took 116 µs median, 123 µs p95 and
133 µs p99 at 1×, and 246 µs median, 264 µs p95 and 286 µs p99 at 2×.
This measures input routing, drawing the panel and flushing SDL.

### First gesture after opening the palette

`main.palette_flick_cadence` opens Commands and immediately replays a
120 Hz input trace, before drawing the list. It checks every redraw
at 60 Hz, 120 Hz and alternating one- and two-packet intervals. One
direct packet and 119 decaying momentum packets should move 161.08
points. An 18-packet swipe with a shorter tail should move 414.30.
When row counts were computed only during paint, the first trace lost
all its motion and the second lost 15 to 30 points. Resolving the new
count on demand before the first wheel packet preserved both distances
and eliminated reverse movement in all six cases. These are headless
checks of input handling and layout. The Metal trials below measure a
different part of the path.

### Physical pixel alignment

On the same Apple M4 Max, 60 successive one-physical-pixel offsets at
2× previously produced 30 holds and 30 two-pixel jumps in both the piano
roll and arrangement. The row renderer now applies the residual offset in
the clipped viewport. Both paths moved one pixel on all 60 steps. The
palette regression also checks that changing the first visible row leaves
text in the same horizontal column at 125% and 175% scaling.

After this change a hidden 2× Metal editor on a 120 Hz display with
continuous redraw and paced input submitted 120.02 fps for 240 synthetic
packets at 120 Hz (zero repeats or bundled packets). At 119 and 121 Hz it
measured one repeat and two bundled packets respectively. These are short
synthetic trials. Real trackpad momentum, compositor latency and visible
frame delivery still require a hands-on check.

### Metal scroll timing, 29 December 2026

On macOS with an attached display, run `just bench-metal`. The benchmark
uses a hidden, synchronized 1440 × 900 Metal window at the display's
backing scale. A worker posts private SDL events to the palette. Audio
runs into a local 128-frame buffer in continuous trials. Audio and MIDI
devices stay closed.

Each two-second sweep reverses direction and verifies the final offset.
Trials include 60, 120 and 240 packets/s, plus one packet/s above and
below refresh during playback. Additional 120 Hz runs shift the requested
launch time by thirds of a refresh period. `launch` measures the actual
first packet time since the last warm-up present. These are CPU timings.
The benchmark excludes the digitizer, AppKit delivery, native menu and
project polling, compositor and screen scanout.

After ten frames, compare the oldest and newest accepted packets per
frame from enqueue to dequeue (`pump`) and to return from SDL presentation.
Ages use the SDL clock throughout. `build` covers resize and drawing.
`present` includes SDL command submission and any stall inside
`RenderPresent`. `wait calls` measures wall time inside positive-timeout
event waits for rendered frames, including SDL dispatch. It can be near
zero with a budget if a packet is already queued. `first` and `last`
include startup and refer to individual accepted packets.

Count frames without accepted updates as repeats and extra packets in
a frame as bundled. At 60 packets/s and 120 fps, roughly half the frames
should repeat. At equal rates, repeats followed by bundled updates indicate
uneven motion. `held` counts updates whose rounded palette offset did not
change. This is expected near the end of a slow glide.

The glide trace sends 12 contact samples and 108 decaying momentum
samples. The grab trace injects a private Down-arrow marker after 48
samples. Both grab runs verify that the keyboard keeps its selection.
The legacy run requests frames for the 72 discarded momentum samples.
The editor ignores those for pacing and redraw while honoring other work.
`tail_frames` counts renders caused solely by discarded input. Frame rate
covers the time through the last render, excluding any idle tail.

On this M4 Max at 2× and 120 Hz, the grab produced 71 tail-only renders
under the old redraw policy and zero with the gesture gate. The glide
produced 25 holds with no repeats. In the three paced 120 Hz playback
sweeps, p95 age of the newest packet ranged from 4.43 to 7.18 ms at
dequeue and 12.73 to 15.50 ms on return from presentation. Building the
frame took 0.78 to 0.91 ms at p95. These short synthetic runs show why
smooth frame intervals alone cannot establish low input latency.

During fast input the editor can spend part of the previous drawable
stall gathering events before drawing. It requires four packets spanning
less than 2.4 refresh periods and caps the shift at one third of a period.
A key, click, resize, pending write or gap interrupts or shortens the wait.
With precise input near the display rate (four packets spanning 2.4 to
under 3.6 refresh periods), continuous redraw can instead wait for the
first event, up to half a period or 4.5 ms, whichever is shorter. There
is no further wait once an event arrives. Idle windows retain their
event-driven behavior. The benchmark counts frames with a usable wait
budget, even if an event is already queued.

Three playback trials at 120 packets/s on this Mac's 120 Hz display showed
fewer repeated frames. Read each pair as baseline / paced.

| Trial | Repeats | Extra packets | Fresh packet p95 (ms) | fps |
| --- | ---: | ---: | ---: | ---: |
| 1 | 34 / 0 | 34 / 1 | 17.05 / 15.79 | 120.04 / 119.97 |
| 2 | 24 / 0 | 25 / 0 | 16.96 / 15.59 | 119.91 / 120.03 |
| 3 | 31 / 0 | 32 / 1 | 16.90 / 15.93 | 119.94 / 119.96 |

The original 240 packets/s trials on this Mac's 120 Hz display measured
fast input before adding playback and separate repeat counts. Units are
milliseconds.

| Redraw | Run | Baseline median / p95 | Paced median / p95 | Baseline / paced fps |
| --- | ---: | ---: | ---: | ---: |
| Events | 1 | 10.95 / 12.98 | 7.34 / 8.89 | 120.26 / 119.88 |
| Events | 2 | 10.41 / 12.74 | 9.21 / 10.36 | 120.07 / 117.34 |
| Continuous | 1 | 10.94 / 12.59 | 7.52 / 10.85 | 120.01 / 118.37 |
| Continuous | 2 | 11.34 / 12.23 | 6.90 / 8.77 | 119.99 / 119.75 |

Pacing reduced packet age at submission in these trials. Frame throughput
also fell by up to 2.73 fps. The result depends on event phase, display
and system load. Check both measures on visible windows before tuning.

Run `SIG_METAL_EDITS=1 just bench-metal` for nine sweeps near the display
frequency, each with sixteen edits sent to the normal writer. The test
checks the revision after every sweep. It also counts frames that began
with a pending edit and received no scroll packet after warmup. On the
same M4 Max, seven of 266 pending frames repeated, across 2,160 packets
at 119, 120 and 121 Hz. Total repeats also numbered seven. A separate
paired experiment over 6,227 measured frames per policy found that
waiting longer during writes reduced repeats in pending frames from
16/568 to 10/605 but increased overall repeats from 16 to 26. Sig keeps
the shorter wait. These counts depend on event phase and system load.

### Time to first wheel movement

A wheel notch can arrive while Metal is presenting the previous frame.
Starting an animation at dequeue time can leave the first frame on the
same pixel. From rest, Sig now credits up to 8 ms of SDL queue time at
the initial glide speed, capped at one physical pixel. This keeps the
same destination and landing time. Fine scrolling, native trackpad
momentum and retargeting an active glide bypass this step.

A paired run of the hidden Metal harness on the same M4 Max used 42
isolated notches at 7 Hz with Normal glide and 120 Hz playback redraw.
The project had 32 tracks, 8,192 Keys notes and 128 stereo clip placements.
The mixed view showed alternating stereo and MIDI rows with 127 tempo
changes. The other view showed MIDI rows first at constant tempo.
Each pair below measures milliseconds from enqueue to presentation
return for the first frame with a changed palette pixel.

| View | Before median / p95 | After median / p95 |
| --- | ---: | ---: |
| Mixed 1× | 19.89 / 24.13 | 12.48 / 16.29 |
| Mixed 2× | 11.74 / 17.03 | 12.72 / 16.12 |
| MIDI 1× | 20.56 / 24.18 | 12.39 / 16.89 |
| MIDI 2× | 19.55 / 24.65 | 12.59 / 16.43 |

Longer builds can already advance the animation before drawing the
palette. At 2× in the mixed view, only one of 41 post-warmup notches
had a stationary first frame before the change. The MIDI view had
31 such frames before and two after. These synthetic trials exclude
AppKit, devices and scanout. Event phase and machine load affect timings.

### Preview input and output checks

Use `just bench-recording` for the separate
[asset caching measurements](recording-capacity.md).

Create a project with `build/sig studio Motion --style hyperhouse`. Run
`build/sig-editor Motion.sigproj --probe 64` and repeat with 128 and 256.
The silent output probe renders into scratch while submitting hidden
Metal frames. In this earlier build, CoreAudio quantum sizes matched the requests at
48 kHz in this short run. Times are callback body durations in µs.

| Frames | Callbacks | Median | p95 | p99 | Maximum |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 64 | 1811 | 26.208 | 71.459 | 144.375 | 168.917 |
| 128 | 924 | 53.083 | 106.458 | 182.792 | 198.083 |
| 256 | 484 | 96.625 | 269.958 | 289.458 | 303.542 |

No body ran longer than its nominal period. No interval reached two
periods. A physical input-to-output loopback and a sustained session on a
loaded system are still needed to measure overdub alignment and dropouts.

## Track effect auditions

Run `python3 tests/pluginhost_real.py build/sig --listen` on Apple silicon
after building the CLI. This explicitly runs third-party code as described
in [the plug-in check](plugins.md#optional-third-party-check-on-apple-silicon).
These two runs used an M4 Max, 64 GiB, macOS 27.2.1, Odin dev-2026-12,
`-o:speed` and Nebula De-Esser 3.4.0 VST3 on the hats in the built-in
hyperhouse project. Times cover the single thread preparing each 128-frame
stereo block at 48 kHz, including native routing and the effect. They
exclude startup, reference comparison, IPC and the output device.

| Run | Calls | Median µs | p95 µs | p99 µs | Maximum µs | Over 2.667 ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Wet 1 | 16,567 | 106.58 | 187.42 | 196.75 | 257.58 | 0 |
| Wet 2 | 16,567 | 108.46 | 192.96 | 212.88 | 26,996.88 | 11 |

Both passes and their time-aligned bypasses matched all 2,119,719 frames
of their respective offline references within 0.5 PCM16 steps after
clamping. A separate 500-frame impulse project checks the case where the
reported latency of 512 frames exceeds the signal length. The long stall
is wall time. This test cannot tell whether the worker was descheduled
or whether buffered playback would have run dry.

The macOS and Linux harness now pairs each wall interval with thread
CPU time. On the M4 Max, six runs of the same 128-frame workload with
the 0.9 CLI and updated harness produced 198,804 measured blocks
(three runs, then three more started alongside developer checks,
each wet and bypassed). The per-pass wall p99 ranged
from 176.83 to 184.71 µs. The slowest block took 1,294.25 µs elapsed,
of which 340.38 µs was on this thread. No block in these six runs
crossed the budget. An earlier uninstrumented pass had six wet
overruns and a 30.92 ms maximum. A gap includes time waiting or
descheduled and excludes CPU used by other threads. We have no paired
reading for that earlier stall and cannot attribute its cause.

### Processing only connected tracks

Reproduce the native part of the worker with the following test. Repeat
with `SIG_TRACK_BLOCK=1024` for the offline block size.

```sh
mkdir -p build
odin test tests/audio -o:speed -out:build/track-bench \
  -define:ODIN_TEST_TRACK_MEMORY=false -define:ODIN_TEST_THREADS=1 \
  -define:ODIN_TEST_FANCY=false -define:ODIN_TEST_NAMES=audio_tests.track_path_benchmark \
  -define:SIG_TRACK_BENCH=true -define:SIG_TRACK_BLOCK=128
```

On the same M4 Max, each case ran 8,192 warm-up frames followed by
262,144 measured frames at 48 kHz stereo, on one thread. Seven paired
runs alternated order. The reference uses `c31d1ade` with the same
`tests/audio/track_bench.odin` file added. The new plan filters paths
after graph compilation. Both use a unity return and a shared send in
the two larger projects. Each cell gives the median of the run
percentiles, in µs per block. Times include both mixer passes and exclude
compilation, external effects, IPC and devices.

| Voices / native effects | Tap | Frames | Reference p50 / p95 / p99 | Filtered p50 / p95 / p99 |
| --- | --- | ---: | ---: | ---: |
| 4 / 0 | Channel | 128 | 2.46 / 2.63 / 3.08 | 1.67 / 1.75 / 2.00 |
| 8 / 4 | Channel | 128 | 37.58 / 132.42 / 140.42 | 19.96 / 106.21 / 109.33 |
| 8 / 4 | Group | 128 | 35.71 / 130.46 / 136.46 | 20.00 / 106.50 / 108.46 |
| 48 / 16 | Channel | 128 | 119.25 / 208.46 / 218.63 | 58.63 / 145.71 / 150.33 |
| 48 / 16 | Group | 128 | 116.08 / 205.29 / 215.42 | 58.88 / 145.75 / 150.08 |
| 48 / 16 | Channel | 1024 | 990.38 / 1203.63 / 1227.88 | 474.46 / 654.33 / 678.96 |
| 48 / 16 | Group | 1024 | 972.50 / 1187.96 / 1247.67 | 469.83 / 646.58 / 677.17 |

The checksums agreed on every pair. The separate
`track_split_shared_sends` test checks stereo samples, including a shared
source routed to several destinations. Repeating the Nebula hats pass
with filtering gave 96.29 / 136.08 / 183.54 µs wet and
96.29 / 135.08 / 182.92 µs dry. Neither run crossed 2.667 ms. Both still
matched their offline references within half a PCM16 step.

### Isolated worker and output queue

Build the optimized CLI with `just build`. Each line below launches an
independent sweep. The last line explicitly opens the default playback
device and sends silence. It requires Sig's pinned toolchain on macOS.
Each JSON line reports one new worker. The test uses only the in-tree
CLAP and VST3 fixtures.

```sh
python3 -B tests/listen_jitter.py build/sig --frames 512 --extra -3 --seconds 2 --repeats 1
python3 -B tests/listen_jitter.py build/sig --busy --seconds 12 --repeats 3 --extra 0 2
python3 -B tests/listen_jitter.py build/sig --device --busy --frames 64 128 256 512 1024 --seconds 12 --repeats 1
```

The first run deliberately leaves only 256 frames ready for each 512-frame
request. Both formats reported all 374 measured underruns in total and
95,744 missing frames. The other runs use a 7/8 project at 100 BPM with a
301-frame test effect, a 192-frame master limiter, twelve parallel compressors
and two convolution returns. Both wet and dry paths run in the isolated
worker. Each pass warms up for at least one second before counting samples.

On the M4 Max above, the simulated clock had the following results before
track graph pruning. Each row combines three runs per format. The callback
thread uses absolute deadlines and catches up after a scheduler stall.

| Frames | Calls | Underruns | With 256 extra frames | Median control response, ms | With extra frames, ms |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 128 | 27,000 | 121 | 6 | 16.80 | 22.27 |
| 256 | 13,500 | 26 | 6 | 20.71 | 26.03 |
| 512 | 6,750 | 0 | 5 | 28.18 | 33.36 |

Of the 147 misses at normal depth, 126 came less than three quarters of
a nominal interval after the preceding consumption. The control figures
are medians of per-run medians to the first changed sample on this virtual
clock. Extra buffering cost about 5.3 ms and did not prevent all stalls.

In the device sweep, the driver delivered 512 frames at 48 kHz. The
consumer used the same block conversion and queue lead as the desktop.
Across ten 12-second passes the worker delivered all 34,874 measured
blocks, with zero warm-up underruns. The maximum consumer measurement was
28.67 µs, including clearing scratch and reading the port. The marker
changed 1,108 times. Median time from enqueue to the start of the first
engine block containing the change ranged from 20.77 to 21.23 ms for
64–512 frames and 21.31 to 41.27 ms for 1,024 frames. Device playback
and acoustic latency are excluded.

With `--device --cold-start`, the worker attaches before the device
starts. The same sweep then had four warm-up underruns (one each at 256
and 512 frames per format) and zero in the measured intervals. Normal
Listen attaches to an already running output. Both cases use a silent
test consumer. They exclude the full GUI and cannot establish drop-free
playback on other machines.

### Auditioning a source before the inserts

Run `python3 -B tests/pluginhost_real.py build/sig --listen` with the
supported modules above. The source pass compares listening against a
separate 48 kHz stereo print routed through the track. With Nebula
De-Esser 3.4.0 VST3, maximum error over 2,119,719 frames was 0.74805
PCM16 steps wet and 0.50098 bypassed. This checks the built-in test
settings of this specific processor.

For 16,567 wet blocks of 128 frames, the isolated worker took 96.21 µs
median, 136.83 µs p95, 185.08 µs p99 and 13.56 ms maximum wall time.
Four blocks exceeded 2.67 ms. Maximum thread CPU time was 512.17 µs.
Other development jobs ran on the same host. This comparison exercises
the worker without the output queue or an audio device. It cannot measure
audible underruns.

## Restoring a frozen instrument

On the M4 Max above, a [ten-second stereo print](frozen-audio.md#rendering-and-verification)
at 48 kHz with 32,768 scheduled notes from one repeated pattern took
2.07 ms to verify, decode and compile once with an empty PCM cache.
That first timing includes filesystem reads with no OS cache eviction.
After 16 warmups, the same optimized one-thread Odin test measured
256 iterations with test allocation tracking enabled.

| Operation | Median | p95 | p99 |
| --- | ---: | ---: | ---: |
| Check source fingerprint | 4.29 µs | 4.50 µs | 4.54 µs |
| Compile with cached PCM | 46.46 µs | 50.67 µs | 54.21 µs |

This measures work before playback. The instrument itself, physical
output latency and the cost of creating the print are outside the test.

### Choosing recorded takes

On 29 December 2026, Apple M4 Max, macOS 27.2.1 arm64, Odin
dev-2026-12 `-o:speed`, one thread. Run `odin run benchmarks -o:speed`.
Each pass starts with an empty history, one shared 48 kHz stereo recording,
two seconds per take at 120 BPM and a fixed metadata lookup. It first cuts
the middle two beats, then chooses the first take over the same interval.
Every take sits at the end of the clip array. The other clips occupy the
first generated IDs. Medians and p95 cover 51 passes after five warmups.

| Session edit | Clips before edit | Median µs | p95 µs |
| --- | ---: | ---: | ---: |
| Cut 8 takes | 128 | 8.54 | 8.67 |
| Switch 8 takes | 144 | 6.96 | 7.17 |
| Cut 32 takes | 1,984 | 165.88 | 169.50 |
| Switch 32 takes | 2,048 | 152.17 | 161.75 |

These are in-memory transactions, including draft creation and validation.
WAV inspection, saving, playback compilation and drawing take extra time.
