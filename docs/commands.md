# Command API v1

Run `sig schema --json` for the field names and primitive types of the
installed operations, and `sig capabilities --json` for the available
methods. Use `--project DIR.sigproj` or work in the bundle. No global
active project is maintained. A successful edit saves immediately.

For [templates](templates.md), [starting from local audio](reference.md),
[personal Lua profiles](configuration.md) or [trusted offline plug-ins](plugins.md)
use the local CLI. These commands take filesystem paths or operate on a
personal library outside the musical command batch. [Transport, effects
and the sample library](control.md) have separate examples for CLI and MCP.

## Compose without a sample file

Start with the built-in keys. The following commands create a one-bar
pattern, place two notes on it and export the score.

```sh
sig new Study
cd Study.sigproj
sig sound add piano --kind keys-v1 --name Piano
sig track add lead
sig pattern create theme --bars 1
sig note insert theme a --sample piano --tick 0 --key 60 --duration 480
sig note insert theme b --sample piano --tick 480 --key 64 --duration 960
sig clip insert first --track lead --pattern theme --tick 0
sig midi export --output renders/theme.mid
```

Use `sig sound add score --kind midi` to write notes silently for a MIDI
file or [a trusted instrument](plugins.md). This sends no MIDI to devices
and loads no plug-in. To hear an existing score with the piano, use
`sig note replace-sample theme score piano` on a pattern containing score notes.

A sound shares the sample ID space with imported WAVs. Its name defaults
to the ID in the CLI. Choose a unique ID and use it anywhere a note takes
`--sample`. Use `sig query samples --fields id,name,kind,notes` to see which
sounds are in use. A WAV has an empty `kind` in queries and no `kind` field
in `inspect.samples`. Only WAVs can have sample loops, back recording clips,
serve as sample impulses or be copied to the sample library.

Use a [saved project preset](plugins.md#project-presets) to remember which
instrument sound belongs to a MIDI part. For a MIDI sound named `score`
and a preset named `warm`, use their IDs.

```sh
sig sound preset score warm
sig query samples --fields id,kind,preset
sig sound detach score
```

Every use of `score` shares this link, including clips on different tracks.
The link stores no module path. It leaves ordinary playback silent and never
executes code. To render, choose the trusted plug-in and pass `--preset warm`
explicitly. Verify the instrument accepts notes when you load it. A project
preset can also describe an effect.

You can detach a missing sound and undo the edit. Detach all users before
removing the preset or replacing it with a different plug-in class. Replacing
the state for the same class updates every link in one undoable edit.

## Watch committed changes

Run `sig watch` inside a project for a compact summary of its current saved
revision. Add `--json` for one JSON object per line. To wait for a newer
save, pass the last revision you processed. A save already committed
before the command starts counts immediately.

```sh
sig watch --json
sig watch --after 12 --timeout-ms 5000 --json
sig watch --limit 4 --timeout-ms 60000
```

Without `--after`, the first event is `head` and counts toward the limit.
The last example prints the current head and waits for three changes.
`--limit` accepts 1 to 256 events and defaults to 1. The total wait is
30,000 ms by default. Set `--timeout-ms` to 0 for one poll or up to 600,000
for ten minutes. Reading the manifest and writing output can add time.
Drain stdout as the command runs.

Each success has `ok:true`, `event` (`head` or `change`), `revision`,
`event_id`, `skipped`, `origin`, `request_id`, `name`, `tempo_milli`, `meter`,
counts for `tracks`, `patterns`, `clips` and `samples`, and `undo_depth` and
`redo_depth`. The event ID is the lowercase SHA-256 of the saved manifest.
Pass it with `--after-id HEX --after N` to detect replacement at revision N.
A lower revision or different bytes at the same observed revision stop
the feed with a conflict. A newer head cannot prove its ancestry.

Polling every 100 ms can combine saves into one event. For example, a
change from revision 12 to 15 reports `skipped:2`. Undo and redo also
advance the revision. After an import or MIDI take, use the event revision
with `sig query clips --expected-revision N` or a revision-pinned MCP read.
Refresh on conflict. The feed reads only the manifest, takes no writer
lock and excludes live notes, transport changes and unsaved gestures.

If the wait ends before the event limit, `watch` exits 4. JSON mode
appends one error line with `error.code` set to `timeout` and the last
observed revision. Earlier events remain valid. Human mode writes the
diagnostic to stderr. A missing or invalid manifest ends the read immediately.

## Live metronome

Use `sig transport click` to read the [metronome](click.md) for the
desktop session running this project. Use `sig transport click on -18`
to enable it at −18 dB, `sig transport click level -24` to change just
the level, or `sig transport click off` to silence it. The level must be
an integer from −60 to 0. Omitting it with `on` keeps the session level.
The optional `--expected-revision N` checks the active desktop revision.
These controls leave project files and renders unchanged.

## Orchestral timing, articulations, macros, racks and live plug-in slots

Sig exposes equal CLI and MCP interfaces for orchestral-scale templates,
negative/positive track delay, articulation maps, CC fan-out, 4-band
parametric EQ, unified convolver IR shaping, macro control surfaces,
persistent live VST3/CLAP slots and portable `.sigrack` presets.

```sh
# Native negative track delay (-500..+500 ms) with automatic bar-1 lead compensation, custom colors & collapsible folder groups
sig track delay vln -80
sig track color vln '#4f9dff'
sig group set strings --name "Strings" --color '#4f9dff' --tracks vln,vln2
sig group collapse strings on

# Articulation map (per-articulation MIDI channel, keyswitch, and delay) + CC fan-out + per-note FL slide/pan/pitch
sig track cc-fanout vln 1,11
sig articulation set vln leg --name "Legato" --channel 1 --keyswitch 24 --delay -110
sig articulation set vln spic --name "Spiccato" --channel 9 --keyswitch 26 --delay -45
sig note articulation p_vln n1 leg
sig note detail p_vln n1 --pan -0.25 --fine-pitch 8 --slide
sig expression insert p_vln e1 --kind cc:11 --tick 480 --value 108 --phase before

# Built-in 4-band Parametric EQ + RT-safe Custom DSP sandbox + unified Convolver (in-place IR switching & waveform shaping)
sig effect insert vln eq --id air --set high_pass_hz=80,band4_freq=10000,band4_gain=4.5
sig effect insert vln custom_dsp --id sat --asset "expr:tanh(x * drive) * 0.9" --set drive=2.4,mix=0.7
sig effect insert vln convolver --id room --asset :hall --set ir_start=0.05,ir_end=0.85,fade_in_ms=10,fade_out_ms=60,reverse=0
sig effect asset room :plate

# Modular Macro Control Surface + macro automation
sig macro set sparkle --track vln --name "High Sparkle" --value 0.5
sig macro link sparkle --kind effect.param --track vln --target air --param band4_gain --min 0 --max 6 --curve linear
sig macro link sparkle --kind midi.cc --track vln --target 11 --min 20 --max 127 --curve exp
sig macro value sparkle 0.85

# Persistent headless live VST3/CLAP slots & multi-instance graph render
sig slot insert synth1 --track vln --role instrument --format clap --class dev.sig.test.tone --module ./Synth.clap
sig slot param synth1 10 0.5
sig plugin render-graph --output mix.wav --rate 48000 --json

# Save and recall the entire track rack as a portable .sigrack preset
sig rack save vln --output Violins1.sigrack --name "Violins 1"
sig rack load vln2 Violins1.sigrack

# Query all new entities with CLI/MCP parity
sig query track_delays --track vln --json
sig query track_colors --track vln --json
sig query track_groups --json
sig query note_details --pattern p_vln --json
sig query articulations --track vln --json
sig query cc_fanout --track vln --json
sig query macros --track vln --json
sig query plugin_slots --track vln --json
```

## Batch editing

Send one JSON object to `sig apply edits.json`, `sig apply --stdin` or
`sig_apply` over [MCP](agent-protocol.md). For a new project at revision 0,
the following request creates an empty arrangement.

```json
{
  "version": 1,
  "request_id": "intro-1",
  "expected_revision": 0,
  "commands": [
    {"op":"track.create","id":"drums","name":"Drums"},
    {"op":"pattern.create","id":"intro","name":"Intro","bars":1},
    {"op":"clip.insert","id":"one","track":"drums","pattern":"intro","tick":0}
  ]
}
```

`version` and `commands` are required. Use 1–4,096 operations, with a
2 MiB request limit. Every operation takes `op` and all fields shown by
the registry except fields with a `?` type suffix. Strict JSON types apply. Unknown fields fail validation.
See [the document contract](project-format.md) for ranges and units.

| Operations | Arguments after op |
| --- | --- |
| track.create, track.rename | id, name |
| track.midi_channel | id, channel (1–16 or 0 to clear) |
| track.remove, pattern.remove, clip.remove | id |
| pattern.create | id, name, bars |
| pattern.clone | id, name, source |
| pattern.rename | id, name |
| pattern.resize | id, length (ticks) |
| expression.insert, expression.update | pattern, id, kind, tick, value, phase (see [MIDI expression](#edit-midi-expression)) |
| expression.remove | pattern, id |
| note.insert, note.update | pattern, id, sample, tick, key, velocity, optional duration |
| note.patch | pattern, id, at least one of sample, tick, key, velocity, duration |
| note.transform | pattern, ids (string array), mode, amount, optional end_tick for legato |
| note.phrase | pattern, start_tick, end_tick, mode, amount, optional sample, min_key, max_key, min_velocity, max_velocity |
| note.duration | pattern, id, duration |
| note.replace_sample | pattern, source, sample (replacement) |
| sound.create | id, name, kind (`keys-v1` or `midi`) |
| sound.preset | sample, preset (MIDI sound ID and project preset ID, empty preset to detach) |
| sample.loop | sample, loop_start, loop_end |
| note.quantize | pattern, sample, from_tick, to_tick, grid, strength |
| note.remove | pattern, id |
| clip.create | id, track, tick, length, optional pattern and name |
| clip.duplicate | id, source, optional track, tick or offset, linked (boolean), pattern |
| clip.resize | id, length, optional pattern when detaching |
| clip.insert | id, track, pattern, tick, optional muted |
| clip.move | id, track, tick |
| clip.retrack | id, track |
| clip.comp | id (winner), ids (array of 2–32 clip IDs including the winner), start_tick, end_tick, optional from_take and crossfade_ms |
| clip.mute | id, value (boolean) |
| clip.assign | id, pattern |
| arrangement.repeat | start_tick, end_tick, copies (1–64) |
| mixer.set | track, gain_db, pan |
| mixer.mute, mixer.solo | track, value (boolean) |
| mixer.route | track, output (track ID or empty string for master) |
| mixer.output_gain | track, gain_db (−120 to 0 on the primary path) |
| mixer.send | track, output (track ID), gain_db (−120 to 0) |
| mixer.remove_send | track, output (track ID) |
| effect.insert | id, track (empty string for master), kind, asset |
| effect.move | id, index (zero-based within the chain) |
| effect.bypass | id, value (boolean) |
| effect.remove | id |
| parameter.set | effect, name, value (number) |
| preset.assign | id, track (empty string to unassign) |
| preset.rename | id, name |
| preset.remove | id |
| automation.set | track, parameter, points, optional bypassed (boolean) |
| automation.splice | track, parameter, start_tick, end_tick, points |
| automation.bypass | track, parameter, value (boolean) |
| automation.remove | track, parameter |
| project.tempo | tempo_milli |
| tempo.set | tick, tempo_milli |
| tempo.remove | tick |
| project.meter | numerator, denominator |
| meter.set | tick, numerator, denominator |
| meter.remove | tick |

`duration` is an integer tick count. Zero plays the sample once. Positive
values gate the sound, within the pattern. Omitting it inserts a one-shot
or preserves the existing length on update. `sig note duration intro n1
--duration 960` sets a quarter note. `sig sample loop keys 4800 16800`
assigns a sustain region in source frames. Use `0 0` to clear. Loop edits,
including dry runs, check final regions against actual WAV files with an
aggregate read limit of 128 MiB. Missing unrelated assets do not block edits.

Quantization operates on one sample in the half-open pattern interval
`[from_tick, to_tick)`. Supply a positive integer tick grid no longer than
the range, anchored at its start. Nearest-grid ties go forward. The last
target stays inside the interval. Strength is an integer percentage from
1 to 100. Movement rounds to whole ticks, ties away from zero. Stacked
notes keep their IDs. Onsets stop at the last tick that fits the original
duration. The [shared note scan limit](#edit-a-phrase) applies.

`sig note replace-sample main kick clap` reassigns all kick notes in
`main`, including stacked and off-grid notes, to clap in one undo step.
Existing clap notes remain intact. Note IDs, durations, keys, timing,
order and velocities are preserved. Source and replacement must differ.
At least one source note must exist. Linked occurrences all change.

Mute wins over solo. Solo keeps incoming paths to a soloed track and its
outgoing paths through downstream buses. Silent clips still determine
the song length. See [routing and inserts](audio.md#routing-and-inserts).

Operations execute in order on one private draft. Note edits require an
existing pattern. Relationships and numerical ranges are checked on the
result, so a referenced track can be removed if its clips are removed in
the same transaction. Note updates replace all required fields. The draft
bounds cumulative note copies at 69,632 including the initial clone.
Validation normally returns a zero-based command index for failures during
an edit. Final document errors can involve more than one operation.

A successful batch adds one undo step and returns `ok`, `revision`,
`commands` (count), `request_id`, `origin` and `dry_run`. A failed batch
leaves the head unchanged. `--dry-run` or `"dry_run":true` validates only,
without promising that audio compilation or a filesystem write will succeed.
Revision checks happen under lock. A stale `expected_revision` fails with
`conflict`. Omit it to edit the latest head. Request IDs are optional
correlation labels. They do not deduplicate retries. Use revision guards.

## Edit a phrase

In the [piano example](#compose-without-a-sample-file), change one
velocity, inspect the notes in the first half of the bar and try legato.

```sh
sig note patch theme a --velocity 88
sig query notes --pattern theme --start-tick 0 --end-tick 1920 --min-key 60
sig note phrase theme legato --start-tick 0 --end-tick 1920 --min-key 60 --dry-run
sig note transform theme legato --ids a,b --end-tick 1920
```

Use `note.patch` to keep every omitted field. `note.update` replaces the
sound, tick, key and velocity together. Its CLI defaults are key 60 and
velocity 127, even on update. JSON requires all four. Both preserve an
omitted duration. An explicit zero is a one-shot.

Choose one selector per transform. `note.transform` takes unique IDs.
`note.phrase` matches starts in `[start_tick, end_tick)` inside one
pattern, after earlier commands in the batch. A note held across the
start is excluded. Combine `--sample` with any of `--min-key`,
`--max-key`, `--min-velocity` and `--max-velocity`. Key bounds (0–127)
and velocity bounds (1–127) are inclusive. Use the same options with
`query notes --pattern ID` and guard the edit with `--expected-revision`.
Query pagination and text search do not narrow an edit.

| Mode | Integer amount | Result for selected notes |
| --- | --- | --- |
| `legato` | 0 | End each chord at the next distinct selected onset. End the last chord at `end_tick`. |
| `reverse` | 0 | Reflect starts between the first and last selected onsets. Keep durations. |
| `strum` | ±1–240 ticks | Delay successive chord tones low to high for positive amounts or high to low for negative. Keep gate ends when possible. |
| `transpose` | ±1–127 semitones | Shift keys. Reject the batch if any result leaves 0–127. |
| `velocity` | ±1–126 | Add to each velocity and clamp to 1–127. |
| `humanize` | 1–48 ticks | Vary onsets by up to the amount and velocities by up to `ceil(amount / 4)`, deterministically by note ID. |

Pass `--amount` except for legato and reverse, where zero is the default.
JSON always requires `amount`. See `sig schema --json` under `note_transforms`.
Unselected notes stay unchanged, even within a chord. They neither end
a legato gate nor count towards strum spacing. For explicit IDs, only
legato accepts `end_tick`. It must follow every selected onset and
defaults to the pattern end. The phrase range selects the original
onsets. Strum and humanize may move notes beyond that range within the
pattern. Gate lengths and starts must fit the pattern.

Each transform requires 1–4,096 matching notes. The batch may scan up to
262,144 note entries. Each phrase counts all pattern rows, including
pending removals. Explicit selections count each ID. Quantization,
sample replacement and recording lookups share the same budget.
A rejected command rolls back the batch. Linked clips share the edit.

## Review history

Use `sig history` to list available undo and redo steps. Compare the current
project with `sig diff undo`, `sig diff redo 2` or `sig diff --edits try.json`.
These [read-only comparisons](history.md) show exact musical changes,
including note edits, clip moves, recording fades and mix settings.
Use `--expected-revision N` to pin a read. For a diff, use `--offset N`
and `--limit N` to page through changes. The default is 32, up to 128.

## Work with saved plug-in sounds

[Import and export preset files](plugins.md#project-presets) locally.
Use `sig preset list` or `sig query presets` for metadata. Default fields
are `id,name,track,format,class_id`. Request `sha256,bytes` for content
identity. Filter by track ID or search by name, ID, class or format.
The metadata edits accept dry runs, revision checks and undo as part of
a batch. `preset.assign` tags a preset with a track for browsing. It is
independent of the `sound.preset` link on a MIDI sound. Changing that link
can make a frozen lane stale. Neither operation loads plug-in code.

## Freeze an instrument

Choose a trusted local instrument and the exact saved preset linked to
the MIDI-only sound. Replace `12` with the revision from `sig inspect`.
Use `vst3` in place of `clap` for a VST3 instrument.

```sh
sig --project Song.sigproj clap bounce ./Keys.clap --track lead --lane score \
  --preset warm --expected-revision 12 --freeze
sig --project Song.sigproj query freezes --track lead --sample score --json
sig --project Song.sigproj lane bypass lead score
sig --project Song.sigproj lane enable lead score
sig --project Song.sigproj lane thaw lead score
```

`--freeze` commits a verified pre-fader WAV as one undoable edit. Use it
without parameter overrides, state files, rate, output or in-mix options.
[Freeze rules](frozen-audio.md) cover source edits, missing media, limits
and how the print plays back. `--output` without `--freeze` is a separate
[export](print-lane.md).

For a batch, use `{"op":"lane.bypass","track":"lead","sample":"score","bypassed":true}`.
Use `false` to enable it. `{"op":"lane.thaw","track":"lead","sample":"score"}`
removes only the print. Query `freezes` for the track, sound, state,
length in frames, bypass and source validity. Request `wav_sha256` and
`source_sha256` explicitly when comparing print identities.

## Print a channel effect

Use a trusted local stereo effect, a project preset for that effect and a
track without incoming routes. Replace `12` with the current revision.
Use `vst3` in place of `clap` for a VST3 effect.

```sh
sig --project Song.sigproj clap bounce ./Tape.clap --track keys \
  --preset warm --expected-revision 12 --pre-insert --output trial.wav
sig --project Song.sigproj clap bounce ./Tape.clap --track keys \
  --preset warm --expected-revision 12 --print-effect
sig --project Song.sigproj query prints --track keys --json
sig --project Song.sigproj print bypass keys
sig --project Song.sigproj print enable keys
sig --project Song.sigproj print remove keys
```

The trial renders only the processed source. The second command attaches
that preset's result in one undo step. Either command starts from the
original voices, including active frozen MIDI lanes. Save changed controls
as a preset first. A print uses stereo 48 kHz PCM16, with reported latency
removed and up to ten seconds of tail. The total must fit ten minutes.
Clipping or an intervening edit prevents attachment. An ordinary
[track bounce](plugins.md#print-a-track-or-bus-through-an-effect) takes
its input later, after the track's fader.

Use `{"op":"print.bypass","track":"keys","value":true}` in a batch.
Use `false` to restore a valid print or
`{"op":"print.remove","track":"keys"}` to detach it. All three preserve
the source clips, preset, inserts and sends. You can keep one effect
print per track and [16 per project](project-format.md#channel-effects).

## Automate a fader

Run these from a project with a `kit` track. The first command fades the
kit from −36 to −6 dB across two quarter notes, holds that level, then
jumps to −9 dB at tick 3840. Bypass lets you hear the static fader again.

```sh
sig automation set kit gain_db 0:-36 1920:-6:step 3840:-9
sig automation set kit pan 0:-0.5 3840:0.5
sig query automation --track kit --parameter gain_db --fields tick,value,shape
sig automation bypass kit gain_db on
sig automation bypass kit gain_db off
sig automation remove kit pan
```

For a local correction, use `splice`. The first command below replaces
the point at 1920 with −4 dB. The second erases points from
1920 up to tick 3840. An empty interval with no new points is an error.

```sh
sig automation splice kit gain_db --start-tick 1920 --end-tick 1921 1920:-4
sig automation splice kit gain_db --start-tick 1920 --end-tick 3840
```

`automation.splice` accepts a half-open interval. Every new point must
fall in that interval. Other points retain their values and shapes, so
neighboring segments interpolate to any new endpoints. The bypass flag is
preserved. Writing to a new lane enables it. Removing the last point
removes the lane. To include the final possible tick (1,000,000,000)
in a splice or point query, set the exclusive end to 1,000,000,001.

The CLI shorthand uses `TICK:VALUE[:linear|step]` and defaults to linear.
Ticks are absolute. Each track can have one gain lane (−120..12 dB) and
one pan lane (−1 left through 1 right). The `shape` of the earlier point
governs each segment. See [mix timing and playback](audio-automation.md).

`automation.set` replaces one complete lane. An omitted `bypassed` keeps
the existing flag or starts a new lane enabled. Supply 1–2,048 points
in strictly increasing order. The project holds 4,096 points, and one
batch may submit up to 8,192 including repeated replacements. Remove
lanes when deleting their track. These operations share one undo entry
when submitted in a single batch.

```json
{
  "version": 1,
  "commands": [
    {
      "op": "automation.set",
      "track": "kit",
      "parameter": "gain_db",
      "points": [
        {"tick": 0, "value": -36, "shape": "linear"},
        {"tick": 1920, "value": -6, "shape": "step"},
        {"tick": 3840, "value": -9, "shape": "linear"}
      ]
    }
  ]
}
```

## Route a track to multiple outputs

Start with a project containing a track named `kit`. These commands insert
a drum bus, create a parallel reverb return and set the two levels.

```sh
sig mixer bus kit --id drums --name "Drum bus"
sig track add room --name "Room return"
sig effect insert room convolver --asset :studio --id reverb --set wet=1
sig mixer outputs kit 'drums:-3,room:-12' --dry-run
sig mixer outputs kit 'drums:-3,room:-12'
sig mixer list --json
```

`mixer bus TRACK --id ID` creates a unity-gain track between the source
and its previous primary destination. The source keeps its primary level
and parallel sends. The new bus feeds the original destination. Pass
`--expected-revision N` to guard the insertion.

`mixer outputs TRACK DEST[:DB],...` replaces the entire set of direct
destinations in one undo step. Use a comma-separated list without spaces.
The first destination is primary unless `@master` appears anywhere, in
which case master is primary. The other destinations receive post-fader
sends. Each level ranges from −120 to 0 dB. Omit a level to preserve the
destination's previous setting, even when switching between primary and
send. New destinations default to 0 dB. Duplicate destinations and
feedback loops fail without saving. An identical assignment leaves the
revision and undo history unchanged.

For example, `sig mixer outputs kit 'room,@master:-6'` keeps the room send
at −12 dB, disconnects the drum bus and sets the direct feed to master
to −6 dB. `--dry-run` validates the entire change. Use the returned
`revision` with `--expected-revision N` when committing. The JSON result
includes `track` and an `outputs` array with `output`, `gain_db` and
`primary` for each destination, primary first.

To change a single path, `sig mixer output kit drums` reroutes the primary
feed while keeping its level and the other sends. `sig mixer send kit
room --gain -18` adds or updates a send. The single-send command defaults
to −12 dB. `sig mixer remove-send kit room` removes it. The channel fader
in `sig mixer set kit --gain -3` affects every outgoing path.

`sig mixer list --json` reports the primary destination as `output`, its
level as `output_gain_db`, and other destinations in `sends`. In a batch,
use `mixer.route` with `"output":""` for master and `mixer.output_gain` for
its level. For example, this keeps the existing sends.

```json
{"version":1,"commands":[
  {"op":"mixer.route","track":"kit","output":""},
  {"op":"mixer.output_gain","track":"kit","gain_db":-6}
]}
```

## Set the musical grid

The project starts at 120 BPM. At tick 3,840 (the start of bar two
in 4/4), this example drops to 90 BPM. A second change brings it back
up a bar later. `tempo list` shows tick zero and the changes in order.

```sh
sig tempo 120
sig tempo 90 --tick 3840
sig tempo 120 --tick 7680
sig tempo list
sig query tempos --start-tick 3840 --fields tick,tempo_milli,frame_48k --json
sig tempo remove --tick 7680
```

A new value at an existing tick replaces it. Each change holds until
the next change. There are no ramps. Setting `--tick 0` or omitting it
edits the starting tempo. Quarter notes always contain 960 ticks.
The displayed frame shows the exact 48 kHz render boundary. See the
[clock specification](tempo.md) for other rates and rounding.
Recordings retain source frames. Musical clips follow the beat grid.
Changing a clock can make a saved instrument or effect print stale.

To change the opening time signature and use bar positions, run

```sh
sig tempo 120.125
sig meter 7/8 --dry-run
sig meter 7/8
sig inspect --json
sig pattern create bridge --bars 2
sig render --from 1 --to 2 --output bar.wav
```

The tempo counts quarter notes per minute in every meter. A signature
changes the ruler, click and bar-based commands. Existing notes, pattern
lengths and recordings stay in place. Inspection reports the opening `meter`,
`bar_ticks`, `beat_ticks`, and a count of later `meter_changes`. Position
`1:7:479` is the last tick of a full 7/8 bar. A render excludes its end.

To switch to 3/4 after two bars of 7/8 and hear the next bar, use

```sh
sig meter 3/4 --tick 6720
sig meter list
sig query meters --fields bar,tick,numerator,denominator,frame_48k --json
sig render --from 3 --to 4 --output change.wav
sig meter remove --tick 6720
```

Use `project.meter` at the start and `meter.set` or `meter.remove`
for ticks 1–999,999,999. A change starts a bar at exactly that tick,
even for a repeated signature. To mark a pickup, place a change on its
first full downbeat. A position outside the shortened bar is invalid.
Each map holds 4,096 later changes. `meter list` aliases `query meters`.
It includes the opening at zero, the one-based bar number of every
change, and nominal bar and beat lengths. Ranges filter by change tick.

Within a transaction `pattern.create` counts whole bars in the opening
signature at that step, independently of where a clip will play. Use
`pattern.resize` in the same batch for an exact duration in ticks.
The following batch creates a 5,760-tick part. During an audition, bar
ranges use the proposed map and the saved project stays unchanged.

```json
{"version":1,"commands":[
  {"op":"project.meter","numerator":3,"denominator":4},
  {"op":"pattern.create","id":"waltz","name":"Waltz","bars":2}
]}
```

## Edit individual clips

Use these commands inside a project with a track named `drums`. Times and
lengths are ticks, with 960 per quarter note.

```sh
sig clip create pickup --track drums --tick 0 --length 960 --name Pickup
sig clip duplicate pickup answer --linked
sig clip resize answer --length 1920 --pattern response
sig clip duplicate answer variation --offset 1920
```

`clip.create` makes a fresh empty pattern of the exact requested length
and places it in one edit. Its display name defaults to the clip ID.
Use `clip.insert` to place an existing pattern instead.

`clip.duplicate` puts an independent copy immediately after the source on its
track, preserving the notes, pattern name and clip mute. Use `--track ID`
for another track, `--tick N` for an absolute start, or `--offset N` for a
signed displacement from the source start. Choose at most one timing option.
For a [recording](linear.md), omit both timing options to join the exact
audio boundaries, even between ticks. Explicit timing uses the tick grid.
A copy at the source's displayed tick keeps its original sub-tick timing.
`--linked` shares the original pattern so later note edits affect both.
All three commands allow layered clips on the same track, like `clip.move`.

Use `sig clip retrack pickup --track drums` to send a clip to an existing
track at its exact current position. This keeps a recording's sub-tick
timing. Use `sig clip move pickup --track drums --tick 0` to align its
first retained frame to a tick, even if the displayed tick was already 0.
Both edits use the destination track's mixer settings.

`clip.resize` changes the end while keeping the start. If the length changes
and other clips use the pattern, Sig detaches this clip first. Otherwise
its pattern ID stays the same. Use `pattern.resize` to change all linked
clips together. The final notes and their durations must fit. Sig never
trims a note silently.

When creating a pattern, Sig tries the clip ID, then a numbered suffix
if that ID already exists. Pass `--pattern ID` to request an exact unused
ID for creation, independent duplication or a resize that detaches a clip.
These operations are each a single undo step. Use `--dry-run` to validate
and `--expected-revision N` to guard against intervening edits.

## Comp recorded takes

Choose one recording for a passage while keeping the other takes available.
Use clip IDs from `sig inspect --json`. Each take must be a recording on a
different track and cover the entire interval. Include the winner in
`--ids`. The end tick is exclusive.

```sh
sig clip comp take-b --ids take-a,take-b --start-tick 960 --end-tick 1920 --dry-run
sig clip comp take-b --ids take-a,take-b --start-tick 960 --end-tick 1920 --expected-revision 7
```

Replace 7 with the revision you inspected. Sig cuts each take at the
corresponding source frames, keeping the original WAV and any fade ramps
intact. The default is a hard cut. Sig rounds each boundary
at the recording's own sample rate. With different rates the cuts can
land on slightly different output frames, so audition both edges.

In the selected passage,
`take-b` is unmuted and `take-a` is muted. Those middle pieces keep their
IDs, so you can choose `take-a` over the same interval without making
more cuts. The surrounding pieces get fresh IDs and retain their previous
mute settings. Other clips and mixer settings stay unchanged. One Undo
restores the whole edit.

### Crossfade between two recordings

When a cut clicks or the two source rates differ, audition a short
crossfade. Start with A audible and B muted. The first 5 ms blend from
A to B, and the last 5 ms return to A. Both fades lie inside the selection.

```sh
sig clip comp take-b --ids take-a,take-b --start-tick 960 --end-tick 1920 \
  --from-take take-a --crossfade-ms 5
sig query blends --track vocal --json
```

Use two different tracks. Choose 1–100 ms per edge and leave at least
2 ms between ramps. Both center clips remain unmuted. Each track still
uses its own gain, effects and sends. Muting one side silences its part.
It won't restore the other side to full volume.

Repeat with the same IDs and range to change the duration. Omit both
fade options to keep a single take and release the pair before trimming,
splitting or changing its timing. Deleting one center leaves the other
intact and removes the blend. Section repeats copy both members together.
A repeat that can't preserve the source-frame boundaries fails atomically.
See [blend timing](project-format.md#take-crossfades).

## Build a section

`sig arrangement repeat --start-tick 0 --end-tick 30720 --copies 1`
appends the first eight bars at bar nine. The region is half-open. Every
intersecting clip must fit entirely inside it. The destination must be
empty on each contributing track. Copies keep the original relative timing,
mute flags and pattern links. Find the generated clip IDs with `inspect`.

Use `sig clip mute ID on` to drop out one part without changing its other
uses. Pair `pattern.clone` with `clip.assign` in one batch to vary one
occurrence while preserving clip identity. A change to a pattern's length
affects all its clips. Resizing rejects notes or gates outside the new
length at validation. It never trims material implicitly.

## Listen before committing

Save this as `try.json` next to a fresh studio project.

```json
{"version":1,"expected_revision":1,"commands":[
  {"op":"note.replace_sample","pattern":"main","source":"kick","sample":"clap"}
]}
```

```sh
sig --project Beat.sigproj analyze peaks --edits try.json
sig --project Beat.sigproj render --edits try.json --output try.wav
sig --project Beat.sigproj apply try.json
```

The first two requests validate and evaluate a private proposal. They
leave the project, history and revision unchanged. Only `apply` commits.
All three accept the same batch file. A revision conflict prevents a stale
render or commit. Render and analysis report the baseline revision and
`audition` flag. The separate `preview` flag identifies a duration-limited
MCP render.

## Monitor individual lanes and buses

Use these options with `render`, `analyze peaks` or `analyze loudness`. They apply to one
request after any `--edits` draft. The result sets `audition` to true.
The project, undo history and desktop monitor are unchanged.

```sh
sig analyze peaks --solo-lanes kit/kick,kit/snare
sig render --mute-lanes kit/kick --output no-kick.wav
sig render --listen-bus verb --output return.wav
```

A lane is a track ID and sample ID separated by a slash. It covers every
clip on that track, including linked patterns and pitched notes. The same
sample on a different track or in an impulse response stays independent.
Solo includes the listed lanes. Mute excludes lanes and takes precedence.
`--listen-bus TRACK` temporarily replaces saved track solos with one
monitored bus. It retains clip and track mutes, routed feeds, inserts and
master processing. Lane filters and bus listening can be combined. A bus
with no clips can still have an audible return.

## Inspect and render

- `sig inspect` reports a compact summary, track and sample details, pattern
  counts, automation lane summaries, a clip page and missing sample IDs. `--pattern ID` selects a
  note page. Both use `--offset 0 --limit 64` by default, with a maximum of
  512. Each JSON page includes `offset`, `limit`, `returned` and `has_more`.
  The overview's `duration_ticks` covers the entire arrangement including
  muted clips. It excludes effect tails. Both `inspect` and `query` accept
  `--expected-revision N` to reject stale pages.
- `sig schema --json` lists all selectable `fields` and `defaults` under
  `queries` for each entity kind. For example, run
  `sig query clips --fields id,track_name,pattern_name,tick,end_tick,audio --json`.
  The optional `audio` column contains the exact [source interval and
  fades](linear.md#timing-and-storage) or `null` for a clip without
  per-occurrence audio data. Existing default columns stay the same.
- `sig studio NAME` creates an eight-bar arrangement with eight synthesized sounds.
  `sig --project SOURCE.sigproj sketch NAME` reuses the kit in an independent
  two-bar project. It leaves out presets and their MIDI links. Use a setup-only
  template to keep them. Local project paths are unavailable to MCP.
  `sig mixer mute TRACK on` and `sig mixer solo TRACK off` set explicit flags.
- `sig audio import PATH --expected-revision N` adds a WAV, FLAC or MP3 as a
  [new recording track](linear.md#add-a-track) in one edit. Include
  `--track ID` to layer a new clip on an existing track. Choose a musical
  position with `--start-tick` or an exact position with `--start-frame`
  in the file's sample rate. Use `clip.align` for later frame placement.
  Set `--name` and `--id` for the label and a shared fresh ID for
  the sample, pattern, clip and optional new track. Defaults are tick zero, the source
  filename and an automatically generated ID.
- `sig sample import PATH --id ID` consolidates a WAV as one transaction.
  `sig fixture PATH --kind kick` creates a synthetic sample outside history.
- [`sig loopback reference FILE.wav`](inputs.md#measure-a-cable-loopback)
  creates a new low-level stereo calibration WAV.
  `sig loopback measure TAKE.wav [--channel 1|2] [--offset N] --json`
  measures the original 48 kHz take and suggests an absolute recording
  offset. Both local commands operate on files only and leave settings unchanged.
- [`sig analyze loudness`](loudness.md) also measures integrated LUFS,
  the highest 400 ms and 3 s readings, and estimated 4× true peak in dBTP.
  Use `--edits` to compare an uncommitted proposal.
- `sig analyze peaks` and `sig render --output mix.wav` report linear peak,
  RMS and clipped frame count, before PCM16 conversion. Use `--rate 44100`
  to change the default 48 kHz. Output paths are relative to the working
  directory. Existing files are preserved. Supply both `--start-tick N` and
  `--end-tick M` for an exact slice of the mix, including any active voices
  at the start and excluding the end. No extra tail is added to a range.
- `sig undo` and `sig redo` work across restarts. Inspect the returned
  revision before issuing a dependent request.

With `--json` stdout contains one JSON object, including on error,
except for [watch](#watch-committed-changes), which uses JSON Lines.
Errors have `ok:false`, `error.code`, `error.message`, `revision` (−1 if
unavailable) and `request_id` when known. Exit codes are 0 for success,
1 for project, render or filesystem failure, 2 for usage or invalid input,
3 for contention or conflict, and 4 for a watch timeout. Retry a busy writer with bounded backoff.
Reinspect before retrying a conflict.

### Render a section by bar

```sh
sig render --from 5 --to 9 --output chorus.wav
sig analyze peaks --from 5 --to 9
sig export stems --from 5:3:120 --to 8:4 --output chorus-stems
```

The first two examples select bars 5–8. The end marks the first position
**excluded**. Type a bar number or `BAR:BEAT:TICK`. Bars and beats start at
one, beats run through four and ticks run from zero through 959. Omitted
beat and tick default to one and zero. Use either musical positions or
absolute ticks, and always supply both endpoints. For example, `--from 5
--to 9` equals `--start-tick 15360 --end-tick 30720`. Use
`--expected-revision N` to refuse a changed project.

Full mixes and stems include natural tails. An explicit range ends exactly
at the requested position. Earlier notes and effect tails continue into
the range. Sig runs the effects from the start to reconstruct their state,
so the wait can grow with the starting bar. Effect preroll and the exported
audio each have a ten-minute limit. Live playback seeking is independent.

### Print multitracks before mastering

```sh
sig export stems --tap pre-master --output multitracks --json
sig export stems --tap pre-master --from 5 --to 9 --output chorus
```

Use `--tap pre-master` to mix or master in another session. Drag every WAV
to the same start point at unity gain. Sig runs the mixer once and prints
each active feed into the master after inserts, gain, pan and primary
output level. A group
contains its members. A reverb return contains the combined sends, even
when it has no clips. Saved mute and solo paths apply. Connected tracks
that happen to be silent still get a file. All files have the same length
and exclude master processing, including limiter lookahead and master tails.

The default `--tap source` isolates each track's clips and renders them
through all downstream processing, including sends and master effects.
This gives one file per project track. A return without clips is silent
in this mode. Adding these isolated renders can change the mix when a
shared compressor or limiter reacts differently to each source.

Both modes require a new output directory and write stereo PCM16 without
normalization. Use `--rate HZ` for 8000–192000 Hz, default 48000. Total WAV
output is capped at 2 GiB. Independent PCM rounding can introduce small
differences when summing. If an individual feed clips, lower its level
and export again.

Pre-master writes `manifest.json` last. Its fields also appear in the
`--json` response. `revision`, `rate`, `start_frame` and `frames` identify the
source and exact placement. `files` lists the WAVs. `feeds` gives each
track ID, name, filename, linear peak and RMS before encoding, and
`clipped_frames`. The floating-point mix before mastering has its own
`sum_peak`, `sum_rms` and `sum_clipped_frames`. The last counts frames where
either channel exceeds unity. Even clean feeds can exceed unity together.
Leave headroom when mixing them. `omitted` identifies tracks that are `muted`,
`solo-excluded` or `routed` to a named destination. If no feeds reach the
master, the directory contains only the manifest. The local `stems` API
accepts the same `tap` values. Stem export is unavailable over MCP.

## Standard MIDI files

```sh
sig midi import idea.mid --instrument keys-v1
sig midi import score.mid --instrument midi --adopt-tempo --adopt-meter
sig midi import idea.mid --sample keys --tick 3840 --dry-run
sig midi import idea.mid --sample keys --tick 3840
sig midi import take.mid --sample keys --muted
sig midi import band.mid --instrument midi --dry-run --json
sig midi import band.mid --source-track 2 --channel 10 --track drums --sample kit
sig track set-channel drums 10
sig query tracks --fields id,midi_channel
sig midi export --output score.mid --one-shot-ticks 240
sig midi export --notes-only --output performance.mid
```

By default, import creates a track, pattern and clip for each populated
combination of file track and MIDI channel. Choose one sound for all
selected parts. Use `--sample ID` for an existing WAV or sound. Use `--instrument keys-v1`
or `--instrument midi` to create one new sound in the same edit. In this
case the JSON receipt includes its generated ID as `sample`. A dry run
returns the same ID as a commit at the same revision. The default start
is tick zero. Imports keep project tempo and meter by default. Use
`--adopt-tempo` or `--adopt-meter` independently to change them across
the whole project. A missing MIDI signature means 4/4. Undo reverses
the complete transaction.

Use `--dry-run --json` to list populated parts and the proposed IDs.
`--source-track N` selects a file track, counting from 1 and including the
conductor and empty tracks. Format 0 has only track 1. `--channel N`
selects MIDI channel 1–16 across tracks. Combine both for a single part.
Sig validates the entire file and keeps its timeline, even when you import
just one part. With a single meter it rounds duration up to whole bars.
With meter changes it pads to the next project bar line, stopping on an
exact boundary. A second import at the same tick with a different selection
can use another sound.

Each new track inherits its source channel. The import receipt gives the
source `channel` and destination `export_channel` for every part. When they
differ, `channel_mismatch` is true. Reusing a track preserves its channel,
including 0 (unassigned), which exports as channel 1. Use `sig track set-channel ID N`
to change every part on a track or pass 0 to clear.
This export setting leaves playback, monitoring and audio routing unchanged.

`--track ID` places exactly one selected part on an existing Sig track.
It adds a new pattern and clip, keeping the track mix and all previous
notes intact. Overlapping clips play together. Use `--muted` to keep an
editable MIDI performance alongside its audio take without doubling playback.
This mutes only the new clips. A recording assigned with `--sample` would
retrigger the recording on every note. Choose another sound before you
unmute it. Play a part with `sig clip mute ID off`. MIDI export includes
muted clips.

In JSON, `tracks` and `notes` count selected parts and notes. Each entry
in `parts` gives its `source_track`, `channel`, `name`, `notes` and the
destination `track`, `pattern`, `clip` and `sample` IDs. IDs stay stable
between a dry run and commit for the same file, options and project revision.
`source_parts` counts all populated parts before filtering. `source_ppq`
is the original division. `source_end_tick` is the full file end in Sig's
960 PPQ time, before bar padding or placement.

Sig reads format 0 and 1 files in PPQ time with [tempo and meter maps](midi-tempo.md).
Each adoption flag replaces its entire map. Adopting a constant value clears
the corresponding changes. Place the file at tick zero when adopting a map
with changes. The receipt gives `source_tempo_milli` and `source_meter` at
tick zero and counts later points in `source_tempo_changes` and
`source_meter_changes`. Each map allows up to 4,096 changes.
Sig rounds events to 960 PPQ and assigns at least one tick to each note.
The default import bakes pedal sustain into note
durations and skips the controllers. Use [`--expression`](#edit-midi-expression)
to keep key releases and four controller types for export.
The reader accepts up to 1 MiB, 131,072 events, 129
source tracks including the conductor, 128 populated parts and 32,768 notes.
Project limits still apply, including 32,768 notes across all patterns. The receipt's
`commands` count includes one insert per note and can exceed 4,096 for
this single undoable import. The `apply` limit stays at 4,096 commands.

MIDI export normally rejects projects with recording clips. Use
`--notes-only` to skip those clips and export the placed notes, including
muted parts. A sampler note still exports even if it uses the same sound
as a recording. This mode reports `skipped_audio_clips` in JSON and writes
no file if there are no placed notes.

Export writes format 1 at 960 PPQ with tempo and meter on the conductor
track. The receipt counts `tempo_changes` and `meter_changes` after tick zero.
The conductor ends at the latest placed pattern edge, tempo point or meter
point. This preserves
leading and trailing rests including empty or muted placements. Skipped
recordings do not extend this time. Each populated track and sample pair
exports as one part on the assigned track channel, including muted music.
Parts without expression can share a channel. Programs are omitted. A one-shot
uses a sixteenth by default, bounded by the pattern end. Use 1–3840 ticks
to change that. Simultaneous same-pitch notes on the same part merge at
maximum velocity and length. Later retriggers trim the preceding note.
The response counts these resolutions in `overlaps`. The export limit
is 262,144 expanded events, counting two per note plus controllers and
resets. Large exports can exceed the import limits.
WAVs, routing, gain, effects and exact pattern
linkage remain in Sig. MIDI interchange is intentionally lossy.

## Edit MIDI expression

Use `--expression` to keep physical key releases and edit the pedal separately.
[Native Keys and gated loop samples](native-keys.md#sustain-in-a-pattern)
follow CC64 during playback and rendering. Keys also follow the 14-bit
pitch wheel over a two-semitone range in each direction. Both ignore
modulation and pressure. MIDI export keeps all four controls.

```sh
sig midi import solo.mid --instrument midi --expression --dry-run --json
sig midi import solo.mid --instrument midi --expression
sig query expression --pattern midi-1-1 --start-tick 0 --end-tick 960
sig expression insert midi-1-1 wheel --kind mod --tick 480 --value 56 --phase before
sig expression update midi-1-1 wheel --kind mod --tick 510 --value 72 --phase before
sig midi export --output expressive.mid
sig expression remove midi-1-1 wheel
```

Use the pattern ID in your receipt. The receipt and each selected
part report `expression_events`. The command count includes one extra
operation per pattern with expression.

| Kind | MIDI message | Values |
| --- | --- | --- |
| `sustain` | Damper pedal, CC64 | 0–127, down from 64 |
| `mod` | Modulation wheel, CC1 | 0–127 |
| `pressure` | Channel pressure | 0–127 |
| `bend` | Pitch bend | 0–16,383, center 8,192 |

Ticks are pattern-relative, including the endpoint. At each tick Sig
orders `before` controllers, note releases, `attack` controllers, note
attacks, then `after` controllers. Tied controllers in one phase keep
insertion order. An update replaces the full event without changing its ID
or order. Query rows use insertion order and include the zero-based `index`.
Moving a clip moves its events. Linked clips share edits. Clones have
independent events. Note-only transforms leave controllers in place.

Export includes stored expression, even for muted parts or `--notes-only`.
An open pedal closes at the source track end during import. At each clip
end Sig resets any remaining non-neutral controllers after the old
releases and before the next placement's attacks. The receiving
instrument sets the pitch bend range.

With `--expression`, All Sound Off (CC120) ends current notes. If the
pedal is down, Sig writes a lift and restores the exact CC64 value before
the next attack. Both events count toward the import limit. All Notes
Off (CC123) honors the pedal. Reset All Controllers (CC121) lifts it.
When CC120 follows an attack on the same 960 PPQ tick with the pedal down,
use the default import. Expressive import rejects this order because a
gate rounded up to one tick could sustain a note that CC120 silenced.

- Each controller-bearing file track and channel must contain notes.
  Sig checks the whole source before filtering. It rejects controllers
  interleaved between simultaneous attacks or between simultaneous releases
  when 960 PPQ and the three phases cannot preserve that order.
- Give an expressive track a channel of its own, use one sound on it and
  keep expressive clips clear of other musical clips on that channel.
  Each placed pattern with expression needs at least one note. Sig checks
  these conditions on expressive import and export. If later edits create
  a conflict, change the channel, separate the placements or remove
  the events before exporting.
- The source and project each allow 4,096 expression events, including
  import cleanup. Program changes, polyphonic key pressure, other controller
  curves, SysEx and plug-in state are outside this interchange format.

## User settings

Settings apply to the current user across projects. Run these commands
outside the project API. They work offline without opening a device,
connecting to MIDI, scanning media or executing a plug-in.

```sh
sig settings show --json
sig settings set audio_output "Studio interface" buffer_frames 128
sig settings set sample_library "/Volumes/SSD/Sounds" plugin_folder "/Volumes/SSD/Plug-ins"
sig settings set preview_gain_db -12 follow_playhead true
sig settings set wheel_glide short
sig settings reset audio_output buffer_frames
```

Supply one or more key and value pairs to `set`, or one or more keys to
`reset`. One command updates all named fields together. A repeated key,
invalid value or busy settings writer leaves the file unchanged.
`show --json` reports the file path, saved values with defaults in
`settings`, resolved preferences in `effective`, and the origin of the
two folder settings in `sources`. Device names are preferences. Check
the editor for the actual connected device.

| Key | Default | Accepted values |
| --- | --- | --- |
| `audio_output` | System default | Output device name, or `@offline` to disable output |
| `buffer_frames` | 256 | Engine block at 48 kHz. 64, 128, 256, 512 or 1024 frames. The driver can use another size. |
| `recording_count_in_bars` | 0 | 0 (off), 1 or 2 project bars before recording from stopped playback |
| `recording_offset_frames` | 0 | Integer from −48000 to 48000 at 48 kHz. Negative moves the take earlier. |
| `midi_input` | No automatic connection | A unique MIDI input name |
| `preview_gain_db` | −6 | Integer from −60 to 0 for sample and plug-in previews |
| `follow_playhead` | false | true or false |
| `show_guides` | true | true or false |
| `new_velocity` | 108 | Integer from 1 to 127 |
| `clip_snap` | beat | bar, beat, step or off |
| `wheel_glide` | normal | normal, short or off. Changes how quickly each mouse wheel step settles. |
| `on_launch` | resume | [Last project, sketchpad or demo](desktop.md#launch-and-recent-projects) via `resume`, `sketchpad` or `example` |
| `sample_library` | Music/Sig/Samples in the home folder | Absolute directory path |
| `plugin_folder` | Standard plug-in folders only | Additional absolute directory path |

Device names allow up to 512 UTF-8 bytes. Choose specific folders below
the drive root. Setting a path leaves the folder and its files untouched.
A disconnected sample library stays selected until you reconnect it or
change the setting. `SIG_SAMPLE_LIBRARY` overrides the sample folder.
`SIG_PLUGIN_DIR` limits discovery to one folder. Neither environment
override changes the saved values. An explicit `sig plugin list DIRECTORY`
wins over both the plug-in setting and the environment. See
[Plug-ins](plugins.md) for the trust model and clip freeze workflow.

Sig writes `settings.json` beside the theme, key bindings and workspaces.
The file uses version 1 and is limited to 32 KiB. Set `SIG_CONFIG_HOME`
to an absolute user-owned directory to isolate a profile. Missing files
use defaults. A malformed settings file must be repaired or moved aside
before editing. Projects and MCP requests cannot modify these preferences.
MCP library access still requires its own explicit `--library-dir` grant.
