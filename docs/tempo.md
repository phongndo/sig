# Tempo and sample positions

A project starts at its base `tempo_milli`. Each entry in `tempo_points`
sets a new tempo from its absolute tick through the tick before the next
change. For example, at 120 BPM a change to 60 BPM at tick 960 makes the
first quarter last half a second and the second last one second. At 48 kHz
the two quarters end at frames 24,000 and 72,000.

- One quarter has 960 ticks regardless of meter. Tempo changes leave the
  time signature, bar grid and note ticks intact.
- Tempi range from 20,000 to 400,000 milli-BPM. The optional list holds up
  to 4,096 points in strictly increasing tick order, from 1 to 999,999,999.
  Equal consecutive tempos are allowed. Tick zero belongs to the base tempo.
- Each point stores only `tick` and `tempo_milli`. The instrument score
  uses version 2 for a constant clock and version 3 for tempo changes.
  With [changes of meter](project-format.md#time), version 4 carries
  both maps. All changes before a clip are included, so relative notes
  land on the project's frame grid and plug-ins see the correct bar.
- Frozen instruments and channel prints include every tempo and meter point in their
  source fingerprints. Even an equal-tempo marker changes the fingerprint.
  Removing all points restores the original constant-tempo calculation.

## Rounding

Sig rounds each absolute position to the nearest frame, with exact halves
going to the later frame. For a note, subtract the rounded start from the
rounded end. For a recording, source cuts use the original anchor and the
source sample rate. The nominal length of a freshly imported pattern rounds
its duration once relative to its own start. At 120 BPM and 44.1 kHz, 16
ticks last 367.5 frames, so a 367-frame file spans 15 complete ticks even
when its first tick starts at a fractional frame.

`model.frame` and `model.tick_at_frame` accept either a constant milli-BPM
value or a prepared `model.Clock`. The inverse gives the last tick whose
rounded frame has started, saturating at tick 1,000,000,000. At the fastest
tempo and lowest supported rate of 8 kHz, consecutive ticks are still 1.25
frames apart before rounding. `model.tempo_index_at_frame` follows the same
rule for changes and returns −1 while the base tempo applies.

## Implementation limits

Build a private copy of the points and call `model.index_tempos` before
publication, including after a base tempo change. Invalid input leaves the
slice intact. `model.valid_clock` checks the values and every derived prefix.
The clock borrowed from `model.clock` shares its snapshot's lifetime.
Readers use binary search with no allocation or mutation.

Each interval of `d` ticks takes `d × 60,000 / (tempo_milli × 960)` seconds.
The index sums these intervals in signed 128-bit integers, rounding each
up to a multiple of 2⁻⁶⁴ seconds. The derived `elapsed` values never travel
in project or score JSON. Including the last partial interval, the excess
is below 4,097 × 2⁻⁶⁴ seconds, or 4.27 × 10⁻¹¹ frames at 192 kHz. Upward
rounding preserves exact half ties. With mixed tempos a rational position
that close below a half-frame boundary can also round up. At constant
tempo the smallest possible nonzero distance from a tie exceeds this bound,
even if all 4,096 points repeat the base tempo.

For frame `f` the inverse searches the prefixes up to the largest fixed-point
time strictly below `(f + 0.5) / rate`. It solves the remaining interval with
integer division. This inverts the same rounded positions used by playback,
including ties and changes that fall between integer frames.

Run `odin test tests/core/clock_test.odin -file -vet -o:speed -define:SIG_TEMPO_BENCH=true`
in the development shell to check the clock and time repeated forward and
inverse lookups. The benchmark measures arithmetic on synthetic timelines.
