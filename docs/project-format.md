# Project format 19

A portable project is a directory ending in `.sigproj`. Copy it as a unit.
`project.json` is UTF-8 JSON with a stable field order on save and no
platform data. A blank bundle has this logical content.

```json
{
  "schema": 19,
  "revision": 0,
  "project": {
    "name": "Session",
    "tempo_milli": 120000,
    "tracks": [],
    "patterns": [],
    "clips": [],
    "samples": [],
    "routes": [],
    "effects": [],
    "audio_clips": [],
    "meter": {"numerator": 4, "denominator": 4},
    "automation": [],
    "plugin_presets": [],
    "freezes": [],
    "blends": []
  },
  "undo": [],
  "redo": [],
  "origin": "create",
  "request_id": ""
}
```

Sample `kind`, MIDI sound `preset`, track `midi_channel`, note `articulation` and pattern
`expression` are optional. The writer omits empty `prints`, `tempo_points`, `meter_points`,
`track_delays`, `articulations`, `cc_fanout`, `macros`, `plugin_slots`, `track_colors`,
`track_groups` and `note_details`.
Other fields are required exactly once.
Use literal ASCII keys. Unknown
fields, nulls, quoted numeric values and unsupported schemas are rejected.
The reader checks the manifest shape against the declared value types
before decoding, then checks invariants on the current and historical
documents. Schemas 1 through 18 remain readable. Every snapshot must use
the declared schema, including entries in undo and redo. Loading supplies
these defaults for fields absent from older schemas.

| Added in schema | New fields | Default for earlier projects |
| --- | --- | --- |
| 2 | Track `muted`, `solo` | Both false |
| 3 | Note `duration`, sample `loop_start` and `loop_end` | Zero for all three |
| 4 | History entry `reuse` | Empty array, complete snapshots |
| 5 | Clip `muted` | False |
| 6 | Project `routes` | Empty array, each track feeds master directly |
| 7 | Project `effects` | Empty array, no inserts |
| 8 | Track `output_gain_db` | 0 dB, unity on the primary output |
| 9 | Project `audio_clips` | Empty array, no source ranges or fades |
| 10 | Project `meter` with integer `numerator` and `denominator` | 4/4 in every snapshot |
| 11 | Project `automation` | Empty array, static fader and pan |
| 12 | Project `plugin_presets` | Empty array, no saved plug-in sounds |
| 13 | Optional sample `kind` | Empty string, backed by WAV |
| 14 | Optional track `midi_channel`, pattern `expression` and MIDI sound `preset` | Unassigned channel, no controller events or preset link |
| 15 | Project `freezes` and [negative audio anchors](linear.md) for exact repeats | Empty array, anchors inside the recording |
| 16 | Project `blends` for crossfades and optional `prints` for channel effects | Empty arrays |
| 17 | Optional `tempo_points` with a tick and milli-BPM for each change | Empty array |
| 18 | Optional `meter_points` with `tick`, `numerator` and `denominator` | Empty array |
| 19 | Optional `track_delays` (`-500..+500` ms), `articulations`, `cc_fanout`, `macros`, `plugin_slots`, `track_colors` (`#RRGGBB`), `track_groups` (collapsible mixer folders), `note_details` (per-note `pan`, `fine_pitch` cents, FL-style `slide` portamento), note `articulation`, 4-band `eq`, RT-safe `custom_dsp` waveshaper/formula VM, Convolver IR shaping parameters, `cc:0..127` expression events, `macro:<id>` automation, and orchestral ceilings (`256` tracks/effects, `16` inserts/track, `65,536` notes, `8,192` clips, `1,024` routes) | Empty arrays / empty articulation |

Only a successful write upgrades the manifest to schema 19. Keep a copy
before editing if you need to reopen a project with an older binary.

The [tempo map](tempo.md) holds at most 4,096 changes per snapshot, each
with a positive `tick` below 1,000,000,000 and `tempo_milli` in
20,000–400,000. Ticks must increase strictly. The project-level tempo
applies from tick zero. A derived time index exists only in memory.
The writer omits an empty map. A declared map needs schema 17 even
when it is empty or only appears in undo history.

A signature map uses the same tick bounds, order and 4,096-change limit.
Its opening signature is the project `meter`. A declared `meter_points`
array requires schema 18 even on a historical snapshot. The writer never
persists derived bar numbers. They depend on every preceding signature
and are rebuilt during validation. [MIDI maps](midi-tempo.md) follow
the same downbeats.

The writer emits an integer `midi_channel` on every track. Zero means
unassigned and exports as channel 1. Values 1–16 select the MIDI channel
for all notes placed on that track, including linked patterns and muted
clips. A new track created by MIDI import inherits its source channel.
Channel assignment leaves audio routing and input monitoring unchanged.

A pattern's optional `expression` array stores controller events. Each
snapshot permits 4,096 events across all patterns. The writer omits empty
arrays. Each event has a pattern-local `id`, integer `tick` from zero
through pattern length, `kind`, integer `value` and `phase`. See the
[MIDI expression table](commands.md#edit-midi-expression) for ranges and
ordering. Preserve array order for simultaneous events with equal phase.
History stores these rows directly, independently of note reuse.

## Take crossfades

A `blends` row holds two clip IDs (`from` and `to`), absolute
`start_tick` and exclusive `end_tick`, and integer `milliseconds` per
edge. Each member must be a distinct recording window on a different
track. Both windows must match the exact source frames for those ticks.
A clip can belong to just one pair. As many as 1,024 pairs fit in the
2,048-clip arrangement. Full templates keep the pairs, setup templates
leave them out.

Playback uses the common interval of the requested timeline range and
both resampled source windows. Let N be the fade duration in output frames
rounded to nearest, half up. For the first N frames, `t = i / (N - 1)`.
The incoming gain is `g = t² × (3 − 2t)` and the original gain is
`1 − g`. The final N frames run in reverse. Only the original covers
any extra frames beside the shared interval. These factors multiply existing
source fades. The gains sum to one for identical inputs before individual
track processing. Two unrelated signals can dip at the join. Audition the
edges in context.

## Saved plug-in sounds

A preset is an inert record with its own `id` and `name`. Several sounds
can share a class and a track. An empty `track` means unassigned. Removing
a track unassigns its presets. `format` is `clap` or `vst3`. `class_id`
is the exact printable CLAP identifier up to 1,024 UTF-8 bytes or the
32 uppercase hexadecimal digits used by the VST3 adapter.

A sample with `kind: "midi"` can store a `preset` string. It refers to a
preset ID in the same snapshot, independently of the optional track tag.
An empty or absent ID means no assignment. The writer omits empty links.
Multiple MIDI sounds can share a preset. Each link follows replacements
within the same format and class. Detach all links before removal or a class
change. Missing state files or plug-ins do not prevent opening the project.
A link contains no executable path and grants no permission to load code.

The remaining preset fields are the byte count `bytes` and lowercase hex `sha256`
of a complete Sig state envelope. The only file implied by a record is
`assets/<sha256>.sigstate`. Each snapshot permits 128 records, each up to
8,395,808 bytes, and 128 MiB of unique state data. Replacing or removing
a sound retains the old asset for history. Both full and setup-only
templates validate and copy one file per referenced digest.

Inspection reports absent or wrong-size files in `missing_presets`.
Recall, export and template copy also verify content and exact class.
A digest detects accidental edits. It cannot establish trust in a project.
Opaque state may include sample paths, personal settings or other private
data. Check before sharing. Plug-in binaries and external libraries are
never bundled. See [using presets](plugins.md#project-presets).

## Channel effects

A `prints` entry identifies one pre-insert effect by `track` and `preset`.
Both reference stable IDs. Up to 16 distinct tracks may have one print
apiece. History diffs use `print` and the track ID. A full template keeps
these entries. A setup-only template keeps the presets and discards
rendered performances.

- `source_sha256` describes the preset, tempo, meter and audible source
  events on the track, including cuts, fades, controller data and
  frozen instruments. Incoming routes invalidate a source print.
- `media_sha256` covers the exact WAV files used by those events. The
  digest input starts with the ASCII bytes of `Sig print media v1`.
  For each distinct WAV sample in ascending ID order append its ID
  length as one byte, the ASCII ID, and the 32 raw bytes of its file's
  SHA-256. File names elsewhere in the library have no effect.
- `wav_sha256`, `frames` and `bypassed` follow the storage rules below.
  Both kinds of print share one file for the same output digest.

A matching print replaces the original voices once, before track inserts,
automation and routes. Bypass plays the originals. Isolating individual
sounds can also require those voices. Stale or missing active prints fall
back to the originals in the editor. Offline export reports the affected
track so the user can reprint, bypass or remove its effect. A valid print
can play on another machine without loading the plug-in or its state.

## Frozen MIDI lanes

A freeze stores a rendered MIDI performance while keeping the original
notes editable. Each project and history snapshot has a `freezes` array
of up to 32 entries. Each pair of `track` and `sample` IDs appears at most
once, in any order. The IDs must resolve to a track and a MIDI sound in
that snapshot. History diffs use the kind `freeze` and ID `track/sample`.

Each entry has four more fields.

- `source_sha256` identifies the input to the render, including the
  linked preset, placed notes, expression, channel, tempo and meter.
  A missing link or changed source makes the print stale. Track faders,
  inserts and routing still apply after the print.
- `wav_sha256` covers the entire file at
  `assets/<wav_sha256>.freeze.wav`. Both hashes use 64 lowercase hex digits.
- `frames` is an integer from 1 through 28,800,000. The file has Sig's
  44-byte WAV header followed by exactly four bytes per frame of 48 kHz
  stereo 16-bit PCM. Lanes sharing the same file must agree on the length.
- `bypassed` is a boolean. A bypassed or stale print stays in the project
  but does not play.

Keep files referenced by either history stack, including stale and
bypassed prints. Loading metadata requires no WAV access. Full
[templates](templates.md) verify and copy each referenced print once.

## Automation

Each lane has a track ID in `track`, one `parameter` (`gain_db` or `pan`),
a `bypassed` boolean and a nonempty `points` array. Lanes appear once,
sorted by track ID then parameter. Points contain absolute integer arrangement
`tick`, numeric `value` and outgoing `shape` (`linear` or `step`).
Ticks increase strictly. A point at tick zero can override the initial
mix. The static fader applies before the first point and while bypassed.
After the last point the value holds without extending the arrangement.

Values span −120 to +12 dB or −1 (left) to 1 (right). Linear segments
interpolate in those units between the two absolute sample positions.
A step holds the previous value until the next point's exact frame.
Up to 2,048 points per lane and 4,096 per project fit each snapshot.
The routing headroom test uses the largest of the static setting and all
gain points on each track, including bypassed lanes. A project can always
toggle a lane without invalidating the gain bound.

## Musical values

| Entity | Fields and semantics |
| --- | --- |
| Track | `id`, `name`, `gain_db` from −120 to +12, `pan` from −1 left to +1 right, booleans `muted` and `solo`, `output_gain_db` from −120 to 0 for the primary output, `midi_channel` from 0 to 16 |
| Pattern | `id`, `name`, `length` in ticks, `notes` and optional `expression` in stable insertion order |
| Note | `id`, `sample`, `tick` from zero up to but excluding pattern length, `key` 0–127, `velocity` 1–127, `duration` in ticks, 0 for one-shot, positive up to `length - tick` for held notes |
| Clip | `id`, `track`, `pattern`, `tick` as absolute start, boolean `muted`. Spans the pattern once unless an audio range specifies the duration |
| Audio clip | [Source range and fades](linear.md) for a clip by `id`. Sorted by ID. Source sample, rate and frame count identify the expected media |
| Sample | `id`, display `name`, `loop_start` and `loop_end` in source frames, optional `kind`. Set both bounds to zero to disable looping. A loop must span at least 32 frames and fit the source WAV |
| Route | Track IDs `source` and `destination`, numeric `gain_db`, boolean `send` |
| Effect | `id`, `track` (empty string for master), `kind`, `asset`, boolean `bypassed`, `parameters` array of overrides |
| Parameter | `name` and numeric `value` within the effect's range |

IDs match `[a-z0-9_-]{1,64}`. Each entity kind has its own namespace.
Note IDs are local to a pattern. Names are UTF-8 up to 128 bytes without
ASCII control characters. Display order follows arrays. Runtime lane
numbers are transient. Revision is a monotonic project-local safe integer,
independent of IDs. There is no content hash or automatic media relinking.

A pattern is shared by every referencing clip. Two clips can overlap on
one track. [Clip edits](commands.md#edit-individual-clips) use ordinary
patterns. Independent duplicates create a new pattern, and changing one
shared clip's length detaches it with a copy. Samples belong to notes,
allowing multiple sounds on one track and one pattern across many tracks.

Sample IDs share one namespace for WAVs and [sample-free sounds](commands.md#compose-without-a-sample-file).
The optional `kind` field determines how to interpret the ID in each snapshot.

- Empty or absent selects `assets/<id>.wav`. The writer omits the empty field.
- `keys-v1` selects Sig's built-in keys. `midi` holds notes silently for scoring
  and MIDI export. Neither kind reads a file or sends MIDI to external devices.
  Both require zero loop bounds. Neither can back a recording or an impulse
  response, even if a file with a matching ID remains from an earlier edit.

Other kinds are rejected, including in history. All three sources count
toward the same 128-sample limit. Note `sample` IDs and note timing have the
same meaning across all sources.

A recorded audio clip keeps a half-open source range. The musical start
comes from the clip. The source runs at its original speed when tempo
changes. A split preserves the old fade anchors and can cut through a
fade without restarting it. Imported PCM lives in `assets/`. Record also
keeps the unedited take in `recordings/` for recovery, outside undo history.
See [recording capacity](recording-capacity.md) for memory and file limits.

### Mixer routing and effects

Each track has one primary output. An entry in `routes` with `send: false`
sets its destination to another track. Without that entry the primary
destination is master. A primary route always stores `gain_db: 0`. The
source track's `output_gain_db` controls that path, including a direct
feed to master. Each `send: true` entry adds a parallel destination with
its own `gain_db` from −120 to 0. Track gain and pan affect every path
before these independent levels. The master has no track ID.

A bus is an ordinary track that receives audio from other tracks. Incoming
signals and the track's own clips share its inserts and fader. The graph
allows at most 256 explicit routes. Self-links, duplicate source/destination
pairs, cycles and multiple primary routes from one track are invalid.
Combined path gain from a single source to master may not exceed +48 dB
before effects. See [routing commands](commands.md#route-a-track-to-multiple-outputs).

The order of `effects` for a given `track` determines its processing order.
A `compressor` or `limiter` has an empty `asset`. A `convolver` takes a WAV sample
ID or `:studio`, `:hall` or `:plate`. A limiter can finish any track,
return or master chain. It must be the last active processor on that chain. The limits are 16 inserts
overall, four per chain including master and two convolvers overall.
Use `sig schema --json` for parameter names, ranges and defaults. Each
override name can occur once per effect. See [native inserts](audio-effects.md).

### Time

Use 1–16 beats per bar, a denominator
of 2, 4, 8 or 16, and a maximum bar length of 64 sixteenths. The default
is 4/4. A 7/8 bar has 3,360 ticks and seven 480-tick beats. A signature
change moves the bar lines and click accents. Existing tick positions,
pattern lengths, recording offsets and sample data stay fixed.

Tick zero starts bar 1. Each later time signature starts the next bar
at its exact tick, shortening the preceding bar if needed. Repeating a
signature can mark a pickup. For example, 4/4 followed by 4/4 at tick
240 gives a one-sixteenth first bar and bar 2 at tick 240. Positions
past the pickup such as `1:2` are invalid. Existing events never move
when bar numbers change.

A quarter note is always 960 ticks. Bars and beats start at one, ticks and
frames at zero. A sixteenth is 240 ticks and each eighth-note triplet is
320 ticks. `tempo_milli` counts quarter notes per minute × 1,000 in
20,000–400,000. Absolute positions span 0–1,000,000,000 ticks. Frame
conversion uses 128-bit products.

```text
beat_ticks = 3840 / denominator
bar_ticks = numerator * beat_ticks
next_segment_bar = segment_bar + ceil((next_tick - segment_tick) / bar_ticks)
bar_start = segment_tick + (bar - segment_bar) * bar_ticks
tick = bar_start + (beat - 1) * beat_ticks + subdivision_ticks
seconds = sum(segment_ticks * 60000 / (segment_tempo_milli * 960))
frame = floor(seconds * rate + 1/2)
```

Integrate from tick zero to the absolute tick including clip start. Round
once, ties toward the later frame. Use `model.grid_tick` for a bar,
beat and tick within a meter map. It returns −1 on invalid inputs,
including the missing part of a shortened bar. Rendering uses integer frames and half-open
spans. Subdivisions that cannot be expressed in whole ticks, swing and
continuous tempo ramps are future work. See [audio](audio.md) for loop tails.

## Storage, limits and recovery

- At most 128 tracks, 128 patterns, 128 samples, 2,048 clips and 32,768
  notes total. The manifest limit is 16 MiB, depth 32, 140,000 containers
  and fewer than 3,000,000 tokens. No raw NUL or non-UTF-8 input.
- History stacks contain snapshots with `project`, `origin`, `request_id`
  and `reuse`. The nearest entry is last. Keep up to 16 snapshots
  combined. If the encoded file exceeds its budget, evict from the far
  end of the deeper stack. Undo, redo and commits each advance revision.
  A new commit after undo clears redo.
- The head is always a complete project. Decode each stack from its last
  entry towards index zero, initially using the head as the reference.
  For each `{"pattern":"verse","prefix":37,"suffix":5}` in `reuse`,
  find the same pattern ID in the reference, prepend its first 37 notes
  and append its last five notes around the stored middle. The resulting
  project is the next reference. Other patterns are complete. Each ID can
  occur once per list. The two runs must be nonnegative, nonoverlapping
  and together nonempty. Writers omit a run pair saving under 32 notes.
  Readers check all expanded sizes before allocating the notes, then
  validate each reconstructed project. Never edit the head in isolation
  when retaining history. Use `sig apply` or rebuild the stacks.
- Sig opens regular files with size bounds and refuses symlinked WAV
  leaves. Import copies PCM before publishing its reference. Undo keeps
  the file for redo. Re-import after undo requires identical bytes for
  that ID. Keep all assets reachable from either history stack. Missing
  files appear in `inspect.missing` and block rendering when used.
- Writers acquire a nonblocking exclusive lock on the project directory.
  An edit syncs a sibling temporary file and compares the original manifest
  bytes against the current file immediately before replacing it. A late
  change returns a conflict. If a new asset was already published it stays
  on disk because the other document might reference it. There is still a
  race between the last check and rename for writers ignoring the lock.
  Directory sync is best effort. After interruption reopen
  `project.json`. It names the previous or new complete state on a local
  filesystem with atomic rename. A crash can leave unreferenced samples
  or hidden temporary files. Inspect them with writers stopped. There is
  no power-loss guarantee or repair of externally corrupted manifests.
- Exports in `renders/` can be removed without changing playback. No
  derived cache is required. Export and import require hard links for
  atomic publication without overwriting existing files. Trust the host
  filesystem and bundle owner. The lock coordinates cooperating processes.
