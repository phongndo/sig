# Audio reference engine

The device and offline engines use the same contextless processing
functions. Compile plans and prepare stream state on a control or offline
thread. Processing, metering, seeking and loop changes use preallocated
memory. No device is needed for the tests.

## From document to samples

1. `compile` takes a validated project, a caller-selected bundle root and a
   sample rate. It resolves clips, tracks and patterns by ID. Scheduled
   notes and active convolvers share a single decode of each referenced
   WAV per plan.
2. For every note, convert the **sum** of the clip and note ticks to an
   absolute frame with `model.frame`. Sort by frame, then preserve clip array
   order followed by note array order for ties. Events occupy half-open spans.
3. Assign each event to the lowest available voice lane. Lanes hold contiguous
   arrays of non-overlapping events. Mixing proceeds in ascending lane order.
   A note ending at frame N can share a lane with one starting at N.
4. At velocity 127, key 60 and matching rates, playback preserves the source
   amplitude and speed. Velocity scales amplitude linearly. Track gain is
   `10^(dB/20)`. Stereo balance attenuates the opposite channel linearly,
   with unity at center. Mono input is duplicated before balance.
5. Pitch changes playback speed by `2^((key-60)/12)`. Multiply by the
   input/output rate ratio and round to the nearest unsigned 32.32 phase step.
   Evaluate source phase from the absolute event offset on each block. Linear
   interpolation uses a trailing zero sentinel. This first sampler can alias
   when pitching up. Impulse conversion uses a separate band-limited filter.

A plan holds no editor pointers. Allocate it in a dedicated arena and keep
that arena alive until **all** readers are finished, including any crossfade.
Discard the arena on compile failure. Compilation uses separate short-lived
sorting storage and releases file buffers as it decodes them. Start at frame
zero with `prepare_cursor(plan, allocator)`. A zeroed `Cursor` also works
for plans without inserts. Each playback instance owns its cursor, effects
state and output buffer exclusively. Prepare a new cursor on plan change.
Call `seek` when changing position. Never mutate cursor fields independently.
Seek clamps to `[0, frames]` and binary searches
each lane, with at most 19 comparisons per lane.

`process` overwrites the requested stereo float32 frames. Each event visited
within a lane mixes at least one frame, so work scales with the requested
frame count times the voice bound, even across repeated loop boundaries.
The engine has no event queue, worker threads or locks. `plan.length` is
the last clip end. Loop playback wraps there and cuts tails, which can click
at discontinuous boundaries. Non-loop playback includes ringing samples
through `plan.frames` and then emits silence. The empty plan is silent.
Muted clips still set the arrangement end but contribute no voices. A
transport region stores start and end ticks together in one atomic word.
At a block boundary the callback converts both absolute endpoints using
the active tempo. `process_region` restores the starting lane cursors on
wrap, including notes that began before the region. The period is exactly
`frame(end) - frame(start)` even if a block contains several wraps.

On a tempo edit, the transport keeps its current musical tick. The offset
inside the old tick scales to the width of the new tick with nearest-frame
rounding, capped at its last sample. A faster tempo cannot push the cursor
into the next note or wrap a loop one frame early. See [the clock](tempo.md).

## Routing and inserts

Tracks mix their own voices with incoming buses before inserts, gain
and balance. A main route replaces a track’s direct feed to master.
Post-fader sends add parallel feeds. A compiled acyclic graph orders
sources before their destinations. The compiler rejects cycles, duplicate
links, multiple main outputs and coherent path gains above +48 dB.
This path check covers routes and faders only. DSP makeup and the
combined level from many sources can still cause clipping.

Mute closes a bus and all of its outputs. During solo, the compiler keeps
the incoming and outgoing paths of the soloed tracks. A soloed send
return receives its sources while their direct paths stay silent. Soloing
a source keeps its sends and downstream buses while excluding their
unrelated voices. Multiple solos enable the union of their links and
share the sum and effects state at each bus.

See [native inserts](audio-effects.md) for per-stream ownership,
compensated limiter timing, convolver tails, stem isolation and benchmarks.

### Listening to a track through an external effect

The [track print](track-print.md) worker reads stereo floats after a
channel’s native processing, pan and fader. Solo export ends at the effect.
For a full mix, a second cursor shares the immutable sources and kernels.
Its plan removes the selected row’s notes, incoming routes, automation and
inserts. The wet signal takes their place before the original outputs
and sends. Other destinations of the incoming routes stay connected.

Once the full song is validated and timed, a reverse walk of its routing
order picks the sources for each cursor. The first keeps every path to the
chosen fader. The second keeps every path to Master that avoids that fader
plus the wet return. A source with a parallel send may belong to both.
Filtering preserves row indices, summation order, compensation, tail
reservations and voice order. The worker never drops a processor based on
input level. The walk assumes native processors depend on their own strip.
Add any future sidechain dependencies to the walk before enabling this
optimization on those projects.

The external processor's latency is trimmed before the return. The row still
waits for its original native delay so parallel paths meet at the same
sample. The second cursor runs the downstream effects and Master. The worker
discards that plan’s leading delay and reserves the longest downstream decay
after the effect tail. This can leave silence at the end. The cost is two
sets of mutable voices, delay buffers and filter histories in the worker.
The mixer consumes bounded tiles. No sound file carries intermediate audio.

## Note lengths and sampler sustain

A note with `duration=0` always uses the original one-shot path, even
when a sample has a loop. A positive duration gives the exact end tick
in pattern time. Convert the end plus clip offset independently to a
frame, just like the onset. When cut short, taper the last 5 ms or half
the voice, whichever is shorter, with a smoothstep envelope. Unlooped
samples can finish naturally before the note ends.

Set `sample.loop` to hold a sample. Both bounds are in source frames,
end exclusive. At the end of the region, crossfade into its beginning
over 5 ms or one quarter of the region, whichever is shorter, then
continue past the overlap. This shortens the repeated period by the
overlap. Use material at a steady pitch with similar phase and spectrum.
Loop phase at a random seek uses a 128-bit product and modulo. Each
subsequent increment stays in range even for very short loops at high
pitch. Live gated keys sustain until key-up and then release over up
to 5 ms. Committed notes finish their release inside their written length.

## Files, analysis and limits

- Input accepts RIFF/WAVE integer PCM, mono or stereo, unsigned 8-bit or
  signed 16/24/32-bit, including PCM extensible with full-width valid bits.
  Input and output rates span 8,000–192,000 Hz. The POSIX loader refuses
  symlinks at `assets` and at the WAV leaf. It checks regular-file type and
  size on the opened descriptor.
- Ordinary imports are limited to 16 MiB per file. Project assets, including
  [full-length references](reference.md), share a [768 MiB plan budget](recording-capacity.md).
  Each asset must also fit a 256 MiB limit.
  The cost per loaded WAV is the larger of the encoded file and its decoded
  stereo floats with one extra interpolation frame. Assets larger than 16 MiB
  may span at most 600 seconds. Compilation decodes in 64 KiB blocks before
  playback. Compilation rejects more than 262,144 scheduled events or
  128 concurrent arrangement voices across all tracks. Check `voices` in
  `sig capabilities --json` for the running build. Overlapping WAV tails and held
  Keys both count. MIDI-only notes occupy no voices. Compilation fails on
  overflow before playback, so no arrangement note gets stolen. The live
  controller and plug-in monitors have separate limits.
- A full offline render requires a nonempty arrangement of at most 600
  seconds including tails. An explicit tick interval within the arrangement
  produces an exact frame count. Plans with active inserts and voices
  process from frame zero to reconstruct all effect state before writing
  or measuring any samples. This extra work has a separate 600-second
  preroll limit. Other plans seek directly to the first frame.
  The limiter can read past the end of an export range. Live loops wrap
  the limiter input at that boundary.
  Preview bounds the output from the requested start but still validates
  and compiles the whole project. Empty output path measures only.
- Peak is the largest absolute sample on either channel. RMS is the square
  root of mean squared amplitude over both channels and all frames including
  silence. A frame counts once in `clipped_frames` if either absolute sample
  exceeds 1. These are linear measurements before quantization.
- Export rounds the float bus scaled by 32,768 and saturates to signed PCM16
  without dithering. The renderer streams 1,024-frame blocks, syncs and closes
  a sibling temporary file, then publishes by hard link. Existing files are
  never replaced. A crash can leave a hidden `.sig-render-*` temporary file.
  Callers must authorize the output directory. Filesystems without hard links
  cannot publish exports by this method.

Run `odin test tests/audio` to check malformed input, PCM variants, missing
assets, mix and file bytes, loop boundaries, seeking, and bit-exact agreement
across block sizes on the same build and machine. Cross-platform bit identity
is unverified, especially for fractional pitch and decibel conversion.

## Metered playback

To measure the voice budget, run
`odin test tests/audio -o:speed -define:SIG_POLY_BENCH=true -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_NAMES=audio_tests.polyphony_benchmark`.
The test plays 128 simultaneous Keys notes on 128 metered tracks. It measures
64-frame calls both dry and with 64 sends and 4,096 automation points. The
one-frame loop deliberately stresses repeated wraps. On an Apple M4 Max
and a Ryzen 9 9950X with Odin dev-2026-12, routed 250 ms loops at 48 kHz
took under 90 µs at p99 over 512 calls per CPU after 32 warm-ups.
The 64-frame budget falls from 1,333 µs at 48 kHz to 333 µs at 192 kHz.
These synthetic timings exclude devices, inserts and scheduling jitter
from other audio work. Leave headroom for effects and for peaks when
layering many voices.

For a region shorter than one callback, a stateless complete lap can be
copied into the same output block. Partial laps still render normally.
This path excludes plans with inserts, external live input and active
gain/pan previews. The reference test compares the stereo output, cursor,
fader state and peak meters with processing one frame at a time. In the
synthetic one-frame loop at 192 kHz the 128-track routed workload above
took 4.4 µs at p99 on M4 Max. Such a tiny region is an engine stress case,
well below the musical tick grid.

`process_metered` uses the same voice loop and interpolation as `process`.
A 64-frame tile accumulates post-gain and post-pan stereo contributions
in a fixed scratch buffer per track. On the direct path, a track’s first
voice overwrites the covered samples and clears the two remaining edges.
Subsequent voices add in the same order. A fixed list of touched tracks
limits the peak scan. On the routed path each bus accumulates its input
before processing, including any ringing insert on a silent tile. Track
peaks follow the audible frames through the same delay as the master
limiter. Each channel reports the absolute peak of its sum across tiles.
The scratch belongs to the audio consumer. Track peaks exclude audition
and the transition fade. The unmodified master accumulation order remains
the reference contract. `tests/audio/levels.odin` compares both paths
sample for sample over irregular blocks and loop boundaries. The extra
cases in `tests/audio/tiles.odin` exercise short loops, partial writes,
silent tracks and high track indices. Run `just bench-tiles` to isolate
metering cost from device scheduling.

### Live mix gestures

The UI computes the target balance and atomically stores its left and
right float32 factors as a pair. It then publishes the row in the current
snapshot. Zero releases the override. Each row has its own pair so a
change of selection cannot apply a different track's gain. The callback
reads one target per block. The scalar reference interpolates linear
amplitude factors over five milliseconds, including when panning from a
silent side. Repeated targets continue the ramp. A new target starts from
the current value. The ramp advances once per frame, independent of the
number of voices, tile boundaries and loop wraps.

The steady mix uses a separate compile-time specialization. Direct live
previews use per-event velocity to reconstruct track gain. Routed previews
apply the ramp to the bus output before fan-out. Publication
of the committed plan resets the override. Its crossfade starts with the
audible old mix, including the drag. The UI can monitor one track at a
time. This is a transient preview of `mixer.set`. Automation and live
multi-touch mixing need separate scheduling.
