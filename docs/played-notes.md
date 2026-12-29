# Instrument take timing

The live instrument records the stereo signal entering its mixer strip.
Its MIDI companion carries the performed notes and [wheel and pressure
messages](midi-expression.md) submitted to the instrument. Keep the WAV
for the actual sound, including preset choices, parameter edits and tails.

## Files

Choose **Record** in [Play live](plugins.md#record-an-instrument).
The original 48 kHz stereo PCM16 WAV and its Standard MIDI File share a
basename in `recordings/`. A take with no gates produces only the WAV.
Both use exclusive publication. An existing MIDI file at that name stays
intact and the editor reports the failure. Only the audio is placed on
the timeline automatically.

The type 1 file has 24,000 ticks per quarter, a tempo and meter track
and one track per used MIDI channel. It includes 14-bit pitch bend, CC1
modulation and channel pressure. A controller can change an entire
instrument, so channels with gestures but no notes also get a track when
the performance contains notes.

Typing plays on channel 1. Its separate track takes the first free
melodic channel, skipping 10. If hardware notes also use channel 1, Sig
copies that channel's gestures onto the remapped Typing track. If no
melodic channel is free, Typing shares channel 1 and a gesture is written
only once. A MIDI player determines ordering between separate tracks.

Each boundary rounds to the nearest tick relative to the beginning of
the WAV using the integer microseconds per quarter stored in the file.
Ties round up. Each gate lasts at least one tick. A note onset or controller
message rounding to the end moves inward to the last playable tick. On
expressive tracks, ties preserve source frame and worker order within
that frame. Other tracks retain release-before-attack ordering at equal
ticks. The final track length includes trailing silence.

**Importing into Sig** brings the notes back on the project's 960 PPQ
grid, with sustain already included in their durations. The default import
skips controllers. Use [`--expression`](commands.md#edit-midi-expression)
to edit supported gestures on note-bearing channels within the 4,096-event
project limit. Keep the original file for the finer timing and larger
controller budget, including gestures on channels without notes.

## Reading a take

On the disk worker, call `instrument_job_performance(j)` once `capture_save`
returns and before setting `j.done`. Check `j.published` separately. A dropout
can leave a valid WAV and a warning together. If the WAV writer fails, the
performed notes can still be read up to the contiguous captured prefix, but
there may be no published WAV to accompany. A failure before the tap starts
leaves no transcript.

On the UI thread, call `instrument_performance(c)` only after
`capture_poll(c).done`. Both readers return `(bridge.Performance, string)`.
A nonempty error means no usable note data. A successful silent take can have
zero notes. The slices are read-only and borrowed from the job until
`capture_close`. Copy them before queuing a task that can outlive the job.

- `start_frame` is the song frame of the first recorded sample. `frames` is the
  length of the uninterrupted take. Both use 48 kHz. A seek or loop does not
  restart the take.
- `latency` is the reported processor delay in frames. Note starts are processor
  input times relative to frame zero of the captured output blocks. They have
  no extra delay or compensation applied. A delayed sound can continue after
  its gate closes.
- Each `Played_Note` carries `start_frame`, `duration_frames`, `pitch`, `velocity`
  and `channel`. Hardware channels use 0–15 and `TYPING_CHANNEL` is 16.
  Durations include sustain. Panic, retrigger and voice stealing reflect the
  actual release frame. Starts are ordered, including ties in worker order.
  Same-frame on and off is valid and has zero duration.
- Held keys at punch-in start at frame zero in voice-slot order and have
  `clipped_start`. A carried key released at the punch-in frame is omitted.
  A gate still active at the end gets `clipped_end` and ends at `frames`.
  The interval excludes onsets at `frames`.
- Each `Played_Gesture` has a WAV-relative `frame`, an `order` and MIDI
  bytes `status`, `first` and `second`. Channel pressure has only one data
  byte. With gestures present, `edges` holds the corresponding on and off
  order for each note. Non-neutral controls held at punch-in are written
  at frame zero before carried keys. The end of the take is exclusive.

## Limits and ownership

Mapping version 8 adds the project meter and a transport position tied
to the read cursor. Each 128-frame PCM block retains its own controller
snapshot and messages even when a loop edge splits processing. The editor
and worker must have matching signatures and sizes. The mapping occupies
259,280 bytes on 64-bit platforms.
The worker snapshots up to 64 held keys and all 48 controller values
before each block, then publishes up to 256 note events and 174 controller
messages with the PCM write head. The input queue admits at most 63
wheel or pressure messages in a snapshot. Each can have one reset, plus
up to 48 resets for values carried from the preceding block.

On arm, the note buffer takes 527,992 bytes and the separate controller
buffer takes 899,160 bytes on 64-bit platforms. The callback copies each
packet once while holding the PCM read head. It validates private counts,
offsets, note and controller ordering, ranges and state continuity. At
most nine blocks intersect a 1,024-frame tile. The callback never waits,
allocates or follows a pointer from the worker. After the callback retires,
the writer trims both streams to the committed WAV length.

- Invalid gates or more than 32,768 notes disable the MIDI file.
- Up to 64,000 controller messages fit, including initial values, resets
  and Typing copies. This leaves room for two events per note and metadata
  within Sig's 131,072-event and 1 MiB MIDI import limits.
- If controller data is invalid, exceeds the budget or cannot be stored,
  Sig writes the complete notes without any expression and displays a
  warning. A partial controller stream could leave a wheel stuck.
- A MIDI failure leaves the WAV intact.

For a synthetic timing check, run from the project root in the development shell.

```sh
mkdir -p build
odin test tests/monitor -o:speed -out:build/played-bench \
  -define:SIG_PERFORMANCE_BENCH=true -define:ODIN_TEST_THREADS=1 \
  -define:ODIN_TEST_TRACK_MEMORY=false -define:ODIN_TEST_NAMES=test_monitor.performance_bench
```

On an Apple M4 Max with Odin dev-2026-12 the median across seven optimized
runs was 99 ns per 128-frame packet with recording disabled, matching the
earlier note-only build. It was 140 ns with a held key and 788 ns with
256 note events. At the synthetic maximum of 256 note events and 174
controller messages, consumption took 1,132 ns and worker publication
406 ns. Each sample averaged a full 8,192-frame ring. These timings
exclude plug-in processing, mixing downstream, file I/O and device scheduling.

## Instrument callback

Run the desktop test alone in the pinned development shell.

```sh
mkdir -p build
odin test apps/desktop -out:build/take-bench -o:speed -thread-count:4 -vet \
  -define:SIG_TAKE_BENCH=true -define:ODIN_TEST_THREADS=1 \
  -define:ODIN_TEST_NAMES=main.instrument_callback -keep-executable
for run in 2 3 4 5; do build/take-bench; done
```

The test times `device_output` on a running, empty eight-bar loop with
a live strip, send, return, meters and spectrum tap. A seeded stereo
fixture starts 13 frames into a 128-frame worker packet. Each case warms
up for 128 calls, then reports p50, p95, p99 and maximum over 2,048 calls.
It checks exact monitor samples, single consumption, pre-fader PCM16,
note gates and expression capture. The timed call runs with panic
allocators for both regular and temporary allocations.

On Apple M4 Max (Odin dev-2026-12, 48 kHz), these were the **64-frame**
results in nanoseconds. Each percentile is the median of five runs.
Max is the largest individual measurement across all runs.

| Callback | p50 | p95 | p99 | Max |
| --- | ---: | ---: | ---: | ---: |
| Monitor only | 375 | 667 | 709 | 1,000 |
| WAV only | 500 | 750 | 792 | 1,000 |
| WAV and one held note | 541 | 792 | 875 | 1,083 |
| WAV and 256 note events per worker block | 875 | 1,208 | 1,250 | 12,583 |
| Same with 174 controller messages per block | 1,250 | 1,583 | 1,625 | 7,292 |
| Same-source plan handoff | 625 | 875 | 959 | 6,416 |

The handoff case models the switch after recording stops. It alternates
two identical plans on one input page every callback. At 128, 379, 1,024
and 1,057 frames, the combined note and controller case measured 2.83,
7.75, 18.67 and 19.13 µs at p99. The last size crosses the internal
1,024-frame tile boundary.

These measurements exclude plan setup, worker and plug-in processing,
device scheduling, disk writes and MIDI encoding. They describe a
prefilled ring and a small mixer. They do not predict device reliability.
