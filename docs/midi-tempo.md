# MIDI tempo and meter maps

Use `--adopt-tempo` to open an arrangement at its original tempos and
`--adopt-meter` to keep its time signatures and pickups. Omit both to
bring a part into a song that already has its own timing.

```sh
sig new Song.sigproj
sig --project Song.sigproj midi import score.mid --instrument keys-v1 --adopt-tempo --adopt-meter --dry-run --json
sig --project Song.sigproj midi import score.mid --instrument keys-v1 --adopt-tempo --adopt-meter
sig --project Song.sigproj query tempos --json
sig --project Song.sigproj query meters --json
sig --project Song.sigproj midi export --output arrangement.mid
```

The import receipt gives the initial `source_tempo_milli` and `source_meter`,
plus counts of later `source_tempo_changes` and `source_meter_changes`.
Export reports `tempo_changes` and `meter_changes`. Both queries include
tick zero. The `frame_48k` column shows where each event lands in a 48 kHz
render. The meter query also gives the one-based bar number.

## Placing notes

- By default, import keeps both project maps. `--tick` moves the
  imported parts together. Notes and expression events follow the destination
  clock, including any changes during a held note.
- `--adopt-tempo` replaces the project clock in the same undoable edit as the
  notes. A constant file clears old changes. If the file omits the opening
  tempo, the opening is 120 BPM. The replacement applies to the whole song,
  including material already in the project.
- `--adopt-meter` replaces all project time signatures. The opening defaults
  to 4/4 when omitted. Every later signature starts a bar at its own tick,
  even if the previous bar was incomplete or the signature repeats.
- Use `--tick 0` (the default) when adopting a map that changes after tick
  zero. You can still adopt a constant meter or tempo at an offset. To
  place a part later while keeping the project grid, omit both flags.
- A source track or channel filter selects parts. Sig reads the conductor
  from the entire file. Import requires at least one selected note.

## Pickups and trailing rests

Suppose a file starts in 4/4 and changes to 7/8 at tick 480. Adopting
its meter gives you an eighth-note pickup, then bar 2 at tick 480.
If the file ends at tick 2,000, the imported patterns extend to tick
3,840, the next downbeat. An end exactly at 3,840 adds no extra bar.
A later change can cut a bar short, even after just one tick.

All parts keep the file's leading and trailing rests. With a mapped
destination, padding uses the project bar lines at the placement. With
a constant meter, Sig rounds the file duration to whole bars measured
from the clip start. Neither operation moves notes.

The same options apply to MCP `sig_midi_import` as `tick`, `adopt_tempo` and
`adopt_meter`. See [MIDI commands](commands.md) for file grants and limits.

## File details

Sig reads metrical [Standard MIDI Files](https://midi.org/standard-midi-files)
in format 0 or 1. Set Tempo events (`FF 51 03`) change the clock immediately
at their ticks. There is no interpolation. The reader rounds absolute ticks
to the nearest 960 PPQ tick, with halves rounded up. It merges declarations
from all tracks before applying the implicit starting tempo. At the same
rounded tick, identical microsecond values collapse to one event and
conflicting ones reject the file, even when keeping project tempo.

Time Signature events (`FF 58 04`) use the numerator and power-of-two
denominator. Sig accepts 1–16 beats of 1/2, 1/4, 1/8 or 1/16, up to 64
sixteenths per bar. Up to 4,096 changes may follow tick zero. Signatures
that round to the same tick must agree, including with an implicit opening
of 4/4. The metronome and notation bytes do not affect note timing.

The clock supports 20 to 400 BPM and up to 4,096 change points at ticks
1 through 999,999,999. A repeated value at a later tick keeps that point.
Sig stores milli-BPM. MIDI stores integer microseconds per quarter note.
Both conversions round to the nearest integer, with halves rounded up.
For example, at very fast tempos a round-trip may change a value by
0.001 BPM. Note positions remain in musical ticks.

Project export writes the initial tempo and meter at tick zero on the
format 1 conductor track, followed by every change in order. A tempo event
comes first when both maps change on the same tick. The conductor extends
through the latest placed pattern edge, tempo change or meter change.

The separate MIDI file saved with a live performance uses the opening
meter and a constant tempo to preserve elapsed playing time. Use project
export to share the arrangement's maps.
