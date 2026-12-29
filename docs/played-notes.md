# Instrument take timing

The live instrument records the stereo signal entering its mixer strip. Alongside
that signal the editor can retain the note gates accepted by the isolated worker.
This describes a performance. It does not reproduce the plug-in's sound,
parameter gestures, release tails or raw MIDI controller traffic.

## Files

Choose **Record** in [Play live](plugins.md#record-an-instrument).
The original 48 kHz stereo PCM16 WAV and its Standard MIDI File share a
basename in `recordings/`. A take with no gates produces only the WAV.
Both use exclusive publication. An existing MIDI file at that name stays
intact and the editor reports the failure. Only the audio is placed on
the timeline automatically.

The type 1 file has 24,000 ticks per quarter, a tempo and meter track
and one track per used channel. The separate Typing track uses the first
unused channel except 10, falling back to 1. Each boundary rounds to the
nearest tick relative to the beginning of the WAV, using the actual
integer microseconds per quarter stored in the file. Ties round up.
Each gate lasts at least one tick inside the file. At equal ticks
releases come first. The final track length includes trailing silence.
Import rounds positions onto the project's 960 PPQ grid.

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
zero notes. The notes are read-only and borrowed from the job until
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

## Ownership and cost

Mapping version 6 adds a pointer-free note block beside each 128-frame PCM
block. The worker snapshots up to 64 held keys and at most 256 events and
publishes them with the PCM write head. This adds 94,720 bytes per mapping.
The initial snapshot lets recording start partway into a block without waiting
for a new round trip to the worker.

An instrument recording reserves 526,832 bytes on arm, including 32,768 note
slots. When armed, the callback copies each block once while it owns the PCM
read head. It validates private counts, offsets, slot transitions and ranges
before using them. At most nine blocks intersect a 1,024-frame tile. It never
waits, allocates or follows a pointer from the worker. Once the callback
retires, the writer trims to the number of frames accepted by the recording
ring. Overflow within that prefix or invalid metadata disables the entire
transcript without discarding the audio.

For a synthetic timing check, run from the project root in the development shell.

```sh
mkdir -p build
odin test tests/monitor -o:speed -out:build/played-bench \
  -define:SIG_PERFORMANCE_BENCH=true -define:ODIN_TEST_THREADS=1 \
  -define:ODIN_TEST_TRACK_MEMORY=false -define:ODIN_TEST_NAMES=test_monitor.performance_bench
```

On y (Apple M4 Max), median times across seven optimized runs were 101 ns
per 128-frame packet with recording disabled, 124 ns with a held note, and
604 ns with 256 events in every block. The original consumer took 100 ns.
Worker publication measured 7 ns on an empty block and 275 ns at maximum
event density. Each sample averaged a full 8,192-frame ring. These timings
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
It checks exact monitor samples, single consumption, pre-fader PCM16 and
note gates. The timed call runs with panic allocators for both regular
and temporary allocations.

On Apple M4 Max (Odin dev-2026-12, 48 kHz), these were the **64-frame**
results in nanoseconds. Each percentile is the median of five runs.
Max is the largest individual measurement across all runs.

| Callback | p50 | p95 | p99 | Max |
| --- | ---: | ---: | ---: | ---: |
| Monitor only | 375 | 667 | 750 | 1,375 |
| WAV only | 459 | 750 | 834 | 6,625 |
| WAV and one held note | 500 | 792 | 875 | 6,333 |
| WAV and 256 events per worker block | 750 | 1,083 | 1,125 | 9,417 |
| Same-source plan handoff | 625 | 875 | 1,000 | 7,375 |

The handoff case models the switch after recording stops. It alternates
two identical plans on one input page every callback. At 128, 379, 1,024 and 1,057 frames,
dense recording p99 was 2.08, 5.04, 13.38 and 14.08 µs respectively.
The last size crosses the internal 1,024-frame tile boundary.

These measurements exclude plan setup, worker and plug-in processing,
device scheduling, disk writes and MIDI encoding. They describe a
prefilled ring and a small mixer. They do not predict device reliability.
