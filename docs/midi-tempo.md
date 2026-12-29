# MIDI tempo maps

Use `--adopt-tempo` when opening an arrangement with tempo changes. Leave it
off when bringing a part into a song that already has its own timing.

```sh
sig new Song.sigproj
sig --project Song.sigproj midi import score.mid --instrument keys-v1 --adopt-tempo --dry-run --json
sig --project Song.sigproj midi import score.mid --instrument keys-v1 --adopt-tempo
sig --project Song.sigproj query tempos --json
sig --project Song.sigproj midi export --output arrangement.mid
```

The import receipt gives the initial `source_tempo_milli` and the number of
later `source_tempo_changes`. Export and inspect report `tempo_changes`.
The tempo query includes tick zero. Its `frame_48k` column shows where each
change lands in a 48 kHz render.

## Placing notes

- By default, import keeps the entire project tempo map. `--tick` moves the
  imported parts together. Notes and expression events follow the destination
  clock, including any changes during a held note.
- `--adopt-tempo` replaces the project clock in the same undoable edit as the
  notes. A constant file clears old changes. If the file omits the opening
  tempo, the opening is 120 BPM. The replacement applies to the whole song,
  including material already in the project.
- A file with changes after tick zero requires `--tick 0` (the default) when
  adopting tempo. To place its notes later, omit `--adopt-tempo`. A constant
  tempo can still be adopted while placing notes at an offset.
- Filtering by source track or channel selects parts. The conductor is always
  read from the whole file. Choose `--adopt-meter` separately for the file's
  single time signature. Import still requires at least one selected note.

The same options apply to MCP `sig_midi_import` as `tick`, `adopt_tempo` and
`adopt_meter`. See [MIDI commands](commands.md) for file grants and limits.

## File details

Sig reads and writes [Standard MIDI Files](https://midi.org/standard-midi-files).

Sig reads metrical [Standard MIDI Files](https://midi.org/standard-midi-files)
in format 0 or 1. Set Tempo events (`FF 51 03`) change the clock immediately
at their ticks. There is no interpolation. The reader rounds absolute ticks
to the nearest 960 PPQ tick, with halves rounded up. It merges declarations
from all tracks before applying the implicit starting tempo. At the same
rounded tick, identical microsecond values collapse to one event and
conflicting ones reject the file, even when keeping project tempo.

The clock supports 20 to 400 BPM and up to 4,096 change points at ticks
1 through 999,999,999. A repeated value at a later tick keeps that point.
Sig stores milli-BPM. MIDI stores integer microseconds per quarter note.
Both conversions round to the nearest integer, with halves rounded up.
For example, at very fast tempos a round-trip may change a value by
0.001 BPM. Note positions remain in musical ticks.

Project export writes the initial tempo and meter at tick zero on the
format 1 conductor track, followed by every change in order. The conductor
ends at the later of the last placed pattern edge or the last tempo point.
A late change can therefore extend the trailing rest. The separate MIDI
file saved with a live performance uses a constant tempo to preserve elapsed
playing time. Use project export to share the arrangement's tempo map.
