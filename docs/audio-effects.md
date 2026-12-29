# Native inserts

## In the mixer

Choose **FX** on any channel or Master. The inspector stays alongside
the mixer on wide panels and opens over narrow ones. Its arrows step
through channels and Master. Use **Add insert** for the four unified native
processors: **Compressor**, **Convolver**, **EQ** (zero-latency 4-band
parametric EQ with Butterworth HPF) and **Limiter**. Each channel supports
up to 16 inserts (256 per project, up to 16 convolvers). The power button
bypasses an insert. The chevrons move it earlier or later in this channel's
chain.

Inside **Convolver**, switch impulse responses in-place (`Studio`, `Plate`,
`Hall`, project WAV IRs, or direct WAV import) and shape the IR waveform
directly with the interactive preview and `IR start`, `IR end`, `Fade in`,
`Fade out`, and `Reverse` controls. In the mixer header, switch strip
density between **Compact** (~56 px for orchestral templates), **Normal**
and **Wide**; drag the channel **Delay** control (`-500..+500 ms`) for
native negative/positive track delay with automatic bar-1 lead compensation.

Open a processor to edit its parameters. Drag up or right to increase a
value. Release to apply one undoable edit, press Escape to cancel, or
right-click to reset. Click the limiter's **True peak** control to toggle.

With focus in Mixer, use I for inserts, O for output or D to add a send.
Left and Right step through channels. Up and Down select an insert or list
entry, Enter opens it and B toggles bypass. Inside a processor, Up and
Down select a control, Left and Right change its value, Shift takes larger
steps and Backspace restores its default. Escape returns to the channel.

## Outputs and buses

Click the destination below a channel fader, or press O in the channel
inspector. The strip shows the main destination and a count of extra
feeds. A check marks each active destination in **Outputs**.

- Choose **Main** to replace the main destination while keeping its level.
- Choose **+ Feed** to add a parallel post-fader output at 0 dB. Click the
  active **Feed** again to remove it. The same connection appears under
  **Sends** in the inspector, where adding a send starts it at −12 dB.
- Choose **+ Feed** on Master to hear the dry signal alongside a bus.
  Master becomes the main output and the former main becomes a feed at
  its existing level. Changes to one level leave the others alone.
- Choose **New bus** or press N to insert an empty channel between this
  strip and its current main destination. You can chain buses the same
  way. Undo reverses creation and routing together. Sig disables feedback
  paths and prevents connecting to the same destination twice.

Drag a destination’s dB value to set its level from −120 to 0 dB. The
upper 24 dB occupy two thirds of the slider. Escape cancels the drag.
Use Up and Down to select a destination, Enter to make it the main
output, or Shift Enter to toggle a feed. Left and Right change an active
level by 0.1 dB, or 1 dB with Shift. Backspace or right-click in
**Outputs** resets the level to 0 dB.

For example, with tracks named by the IDs `kit` and `room`, run
`sig mixer bus kit --id drums --name Drums` to insert a drums bus, then
`sig mixer send kit room --gain -9` to feed the room in parallel.

## Temporary listening

In the step sequencer, **M** and **S** apply to one sample on the
current track across all its clips. Option M and Option S toggle the
selected lane in Steps or Piano roll. Use Alt on other keyboards.
Multiple soloed lanes play together. Mute wins when both are set.

In the mixer, **M** and **S** edit the saved track mix. **L** listens
through one bus in place of the saved track solos. Other mutes still
apply. Press Option L for the selected mixer channel. Click **Clear**
on Master, click the highlighted footer or press Option 0 to restore
the saved mix. The footer occupies the usual track count position.

Temporary listening follows stable IDs through edits and undo. It clears
on project switch. Normal desktop export and source stems use the saved
mix. To export a monitored bus or lane explicitly, use the
[render options](commands.md#monitor-individual-lanes-and-buses).

## Signal flow

The mixer sums voices and incoming routes into each track in source-first
order. Its inserts run on stereo audio before gain and pan. Meters, main
outputs and sends all take the resulting post-fader signal. Routing a track
to a bus replaces its main output. Sending to a bus keeps the main output.
A solo follows the active paths through the soloed node. A soloed return
therefore isolates its wet signal if the return's convolver is fully wet.

Master inserts run on the sum. Each track, bus and Master can have one
active limiter, placed last in that chain. Auditions and live keys join after the project mix
and can exceed its ceiling. Master processing also applies when exporting
a stem isolated at its source. A bus with no clips has a silent source stem.
Because dynamics react to the combined signal, adding isolated stems can
differ from rendering the full mix.

## Playback state and timing

Compile a validated project with `audio.compile`. Use `audio.prepare_cursor`
outside processing for every simultaneous stream. Keep its arena and the
plan arena alive through the last read. A zero cursor still works for a
dry plan. An effects plan with missing or mismatched state outputs silence.
A cursor copy shares the same processor memory. During a crossfade, finish
the old position before rendering a seek on that same stream. Use
`audio.mark_reset` if a copied cursor has advanced the state. Seeking marks
a reset automatically.

Samples and impulses share a [768 MiB plan budget](recording-capacity.md)
with 256 MiB per asset. Normalization uses a separate copy when an impulse also
supplies a sampler voice. Inserts using the same impulse and pre-delay
share its immutable spectra. Each has independent history. Replacing or
removing a file only affects subsequent compilations. A missing active
impulse fails compilation before export, while bypass skips it. A zero
wet setting still validates the impulse and applies output gain, but
allocates no convolution history and adds no tail.

`process`, `process_metered`, `process_region`, export, preview and stems
use the same stereo kernels. The callback reads immutable plan data and
updates only its own stream state. Scratch, frequency-domain delay lines,
filter histories and meter delays are preallocated. On a live seek, start the
detectors and reverb cold at the new position. Earlier transients cannot
ring through the seek. A seek in the middle of a compressor release can
therefore sound different from uninterrupted playback.

## Parallel path compensation

Each limiter needs 1–5 ms of lookahead, rounded to frames, plus 24 frames
with **True peak** enabled. At every bus the mixer delays faster inputs
to match the slowest active input before processing their sum. This also
aligns local notes, sends, direct outputs, level meters and pre-master
stems. Bypassed processors, muted routes and tracks with no source or
incoming audio add no delay. Reverb pre-delay remains audible.

For example, send a track to a return with a 4 ms limiter at 48 kHz. Sig
holds the direct feed for 192 frames. Adding a 2 ms limiter on Master
brings the total lookahead to 288 frames. Playback and export read ahead
by that amount, keeping the transport and WAV aligned to the original
timeline through the final sample. A live instrument entering the mixer
has to wait those 288 frames, in addition to plug-in and device delays.
Live fader changes affect incoming audio, so queued material can precede
the change.

Looping cuts upstream tails when the wrap reaches each processor. Limiters
keep their queued audio and envelopes, including on very short loops.
Full render length is the greater of the arrangement length and the last
audible event end plus the decay along its longest active path. Serial
impulse lengths add their frame counts minus one each, including pre-delay.
Parallel tails overlap. Explicit tick ranges retain their exact requested
length. Offline ranges process earlier frames in fixed-size buffers so
reverb tails, compressor release and limiter state match the corresponding
slice of a full render. Preroll audio is excluded from the output and
statistics. The limiter still sees upcoming project audio at the cut.
The same rule applies to each isolated stem and to previews. With inserts
active, preroll is capped at ten minutes, separately from the output limit.

## Kernels

- **Compressor.** A stereo-linked peak detector drives log-domain attack
  and release. The soft knee is quadratic. The optional high-pass filters
  only the detector. Makeup is applied to the compressed branch before the
  parallel blend.
- **Convolver.** Stereo processing is diagonal, with mono impulses copied
  to both channels. WAV impulses use a Blackman-windowed sinc filter
  for rate conversion.
  Both channels are scaled together if either L2 norm exceeds one.
  The maximum length including pre-delay is 480,000 frames. Built-in
  studio, plate and hall responses are synthesized at the project rate.
  A direct 64-tap head and FFT partitions of 64, 256, 1,024 and 4,096
  frames cover the impulse. Later tiers distribute work over 64-frame
  quanta. Reset invalidates their histories without clearing the large
  spectral arrays.
- **Limiter.** A sliding peak deque, exponential release and two moving
  averages produce one stereo gain. A lower ceiling also caps gain for
  already queued samples. The optional 4× detector evaluates integer
  samples and three fractional phases with a 48-tap Blackman-windowed
  sinc per phase and reserves approximately 0.13 dB for interpolation
  and gain changes. This is an estimate. Continuous reconstruction,
  conversion to a different sample rate or lossy encoding can still
  exceed the target. No standards compliance is claimed.

## Measurement

Run `odin run benchmarks/effects -o:speed` in the pinned shell. The full
run uses a synthetic 48 kHz stereo signal, pre-warms the entire IR, and
uses panic allocators while processing. On y, Apple M4 Max, Darwin arm64,
Odin dev-2026-12, a local run gave the following 128-frame results.
The block duration is 2,667 µs.

| Kernel | Blocks | Median µs | p99 µs | Maximum µs |
| --- | ---: | ---: | ---: | ---: |
| Compressor with detector filter | 2,000 | 2.58 | 3.50 | 7.46 |
| Sample limiter | 2,000 | 1.33 | 1.75 | 1.92 |
| Intersample limiter | 2,000 | 5.83 | 7.71 | 17.50 |
| Convolver, 1 s | 1,500 | 12.00 | 104.63 | 115.17 |
| Convolver, 10 s | 512 | 22.17 | 107.13 | 120.42 |

The same run measured a metered mixer with 64 sustained sampler voices,
eight compressors with detector filters, two post-fader returns with
distinct 10-second stereo impulses and a 4× master limiter. The block
duration is 5,333 µs at 256 frames. The first row follows a full warmup.
Each seek includes the 216-frame limiter prime.

| Workload | Blocks | Median µs | p99 µs | Maximum µs |
| --- | ---: | ---: | ---: | ---: |
| Continuous playback | 1,536 | 171.17 | 331.08 | 388.63 |
| Seek on each block | 512 | 180.88 | 217.58 | 237.08 |
| Loop over 25 frames | 512 | 81.25 | 106.71 | 175.50 |

Compiling the mixer and preparing one cursor took 21.80 ms. Their
allocator tracked 32,423,386 bytes, excluding temporary file and compiler
storage, meter scratch supplied by the caller and allocator overhead.
The timing windows exclude crossfades, UI work and device scheduling.
No physical device was used.

### Maximum serial lookahead

The mixer shares each track's post-fader history across its outgoing paths.
A receiving bus also queues its own local input. Together these queues
use at most one stereo frame per track per frame of total lookahead.
The hard limit is 15,744 frames at 192 kHz, or 15.375 MiB for 128 rows.
Seeking invalidates history without clearing that allocation.

The synthetic stress test runs 16 serial 5 ms true-peak limiters with
128 rows playing staggered impulses. The cursor, including history and
processor state, used 4,938,408 bytes at 48 kHz (4,224 frames of delay)
and 16,642,728 bytes at 192 kHz (15,744 frames).

With the same machine and toolchain, each cell shows median / p99 in
microseconds. **Prepare** times `prepare_cursor` in a fresh arena after
compiling the plan. **First** renders the first block on that cursor.
**Steady** covers 1,000 continuous blocks. Both seek columns include
seeking to zero on a reused cursor and rendering one block, including
priming. The final column loops a single frame. Each measurement except
steady playback uses 128 samples.

| Rate | Frames | Budget µs | Prepare | First | Steady | Seek | One-frame seek |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 48 kHz | 64 | 1,333 | 57 / 90 | 1,480 / 2,288 | 43 / 59 | 1,313 / 1,417 | 1,345 / 1,455 |
| 48 kHz | 256 | 5,333 | 56 / 67 | 1,604 / 1,733 | 169 / 189 | 1,440 / 1,544 | 1,471 / 1,606 |
| 192 kHz | 64 | 333 | 69 / 82 | 5,618 / 6,070 | 43 / 51 | 4,996 / 9,334 | 5,103 / 5,538 |
| 192 kHz | 256 | 1,333 | 68 / 79 | 5,633 / 6,062 | 172 / 203 | 4,996 / 5,398 | 5,106 / 5,350 |

At 48 kHz and 64 frames, all 128 first blocks exceeded the budget.
Repeated seeks also ran over, 9 of 128 in this run and 99 of 128 in a
repeat. With a one-frame loop the counts were 112 and 128. At 48 kHz
and 256 frames, every measured block fit. At 192 kHz every first block
and seek exceeded its budget. Steady playback fit in all four cases.

These are DSP timings without crossfades, device scheduling or UI work.
They measure the synchronous renderer. No physical device was used.

```sh
mkdir -p build
odin test tests/audio -o:speed -vet -out:build/compensation-tests \
  -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_NAMES=audio_tests.parallel_maximum \
  -define:SIG_COMPENSATION_BENCH=true
```

### Desktop handoff

The 48 kHz editor processes up to 264 frames of lookahead directly.
That covers a single 5 ms true-peak limiter. Longer paths use one
worker and two cursor arenas, each capped at 24 MiB and allocated on
demand. The stress cursor used 4,938,536 bytes per arena. With 14
serial limiters and two full 10-second stereo convolvers it used
20,602,056 bytes. The worker shares the immutable plan and its decoded
audio. It sleeps while paused outside count-in, and for shorter paths.

The worker seeks, primes the song and returns the cursor together with
the live mixer ramp. It consumes no instrument input. Playback starts
or seeks on the first matching block. During playback an edit targets
a sample boundary at least 512 frames ahead. The callback can split the
block there, mapping the old position through loop wraps and tempo
changes. A late result leaves the previous graph playing. The replacement
gets a longer lead, up to 250 ms for normal device periods. Changes to
the plan, transport, loop or preview balance invalidate stale results.
Count-in requires a prepared cursor by the downbeat. A missed downbeat
cancels the take.

The following test calls the editor's device output function with
spectrum capture enabled. It uses the same synthetic 128-row graph and
toolchain as the DSP test above. It times 128 starts, 128 seeks with
crossfades and 1,000 continuous blocks per size. A separate synchronous
run measures the same seeks without the worker. Values are median / p99
in microseconds.

| Frames | Synchronous seek | First playback | Seek crossfade | Continuous |
| --- | ---: | ---: | ---: | ---: |
| 64 | 1,379 / 1,501 | 43 / 60 | 94 / 119 | 44 / 49 |
| 256 | 1,557 / 1,664 | 168 / 212 | 245 / 309 | 172 / 191 |

At 64 frames, 125 of 128 synchronous seeks exceeded the 1,333 µs budget.
The one-limiter control peaked at 79 µs. All worker-assisted blocks fit
at both sizes, including those rendered while a seek was pending. The
maximum measured callback times were 125 µs and 309 µs respectively.

The test sleeps for the remainder of each period while awaiting the
worker. The time from request through completion of the first block
containing the requested impulse includes these sleeps and scheduling
jitter. At 64 frames the median / p99 was 3.05 / 3.40 ms for starts
and 3.09 / 3.43 ms for seeks. At 256 frames the figures were 6.83 /
6.88 ms and 6.82 / 6.91 ms. This does not measure device or acoustic
latency. No physical output or recording device is opened.

```sh
mkdir -p build
odin test apps/desktop -o:speed -vet -out:build/primer-tests \
  -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_NAMES=main.primed_benchmark \
  -define:SIG_COMPENSATION_BENCH=true
```
