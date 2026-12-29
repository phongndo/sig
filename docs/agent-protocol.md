# Agent control

Launch one process per trusted project. For example, an MCP host can start
`/absolute/path/to/sig` with the arguments
`["mcp", "--project", "/music/Session.sigproj"]`. The project must already
exist by default. The host chooses the executable and the project. Tool
arguments cannot retarget the process, run a shell or load a plugin.

The host can grant five independent capabilities at launch.

```sh
sig mcp --project New.sigproj --allow-new --import-dir ./incoming
```

- `--allow-new` exposes `sig_new`. Supply `{"name":"Session"}` to create the
  specified bundle once. An existing directory is never replaced.
- `--import-dir` exposes `sig_import` and `sig_audio_import`. Give `sig_import`
  `{"path":"pulse.wav","id":"pulse","expected_revision":0}` to copy
  a regular WAV from directly inside the granted directory. Sig rejects
  nested paths and symlinks. Use a directory containing only approved samples.
  To add a [new recording track](linear.md#add-a-track), call `sig_audio_import`
  with `{"path":"voice.wav","expected_revision":1,"start_tick":3840}`.
  Add `"track":"lead"` to that request to place the clip on an existing
  track and retain its routing. Overlapping clips are summed.
  Both tools accept only regular `.wav` basenames. Recording import requires
  the current revision. Use either `start_tick` (defaults to zero) or
  `start_frame` measured in the input rate. Negative `start_frame` hides the
  pre-roll before zero. Reposition a recording with `clip.align` in
  `sig_apply`. To keep exact timing when changing tracks, use
  `{"op":"clip.retrack","id":"take","track":"lead"}`. The original WAV remains unchanged. Supply `name`
  and a fresh `id` to override the default label and generated ID. The
  result gives the saved revision, placement, rate, frame count and IDs
  for the destination track and the new clip, sample and pattern.

- `--midi-dir` exposes `sig_midi_import` for plain .mid basenames in a
  separate host-selected directory. Provide `path` and exactly one of
  `sample` (existing sound or WAV ID) or `instrument` (`keys-v1` or `midi`).
  The latter creates one sound for all imported tracks in the same edit.
  Its generated ID appears as `sample` in the receipt, including dry runs.
  Set `muted` to `true` to import editable notes alongside an audio
  take without doubling playback. Only the new clips are muted. The
  default is `false`. Other options include `tick`, `adopt_tempo`,
  `adopt_meter`, `request_id`, `expected_revision` and `dry_run`.
  `adopt_tempo` and `adopt_meter` independently replace the complete
  tempo and meter maps. Use tick zero when adopting a map with changes.
  Check `source_tempo_changes` and `source_meter_changes` in the receipt.
  Adopting a constant value clears earlier changes for that map.
  Use `expression: true` for CC1, CC64, pitch bend and channel pressure
  with physical key releases. Each part and the whole receipt include
  `expression_events` in this mode. The default import bakes sustain into
  durations instead. Sig checks the full file before filtering.
  Preview with `dry_run` and inspect `parts` to choose a file track and
  channel. `source_track` counts all file tracks from 1 including the
  conductor. `channel` is 1–16. Filter on either or both. With one part
  selected, set `track` to an existing Sig track ID to layer a fresh clip.
  Each returned part identifies the selected source, note count and
  destination IDs. New tracks inherit the source `channel`. An existing
  track keeps its assignment. Compare `export_channel` with `channel` or
  check `channel_mismatch` before applying a dry run.
  See [MIDI placement and timing](commands.md#standard-midi-files)
  for the full receipt and file limits.
- `--library-dir DIR` grants `sig_library_list` and `sig_library_use` for a
  dedicated sample tree. Use copies a sound into the project. The library
  stays read-only.
- Read `meter`, `bar_ticks` and `beat_ticks` with `sig_inspect`. Change the
  project grid through `sig_apply` with a [project.meter edit](commands.md#set-the-musical-grid).
  For `sig_render`, `sig_analyze` and [`sig_loudness`](loudness.md), choose musical positions such as
  `{"from":"3:2","to":"4"}` or a pair of absolute tick values. Endpoints
  in bar notation use the previewed signature when `edits` is present.
- `--transport` grants `sig_transport` for the desktop session matching
  this project. Read `{"op":"status"}` before seeking, playing or changing
  the loop. See [live controls](control.md#grant-mcp-access).
  Use `{"op":"click"}` to read the [metronome](click.md), or send
  `{"op":"click","enabled":true,"db":-18,"expected_revision":4}`.
  Both settings are optional. The level accepts integers from −60 to 0.
  Only this operation returns `state.click` with `enabled` and `db`.
  It leaves the project revision unchanged and cannot start recording.

The flags are host arguments. An agent cannot enable them through the wire.
Without an import or library grant, add sounds with the CLI or desktop.

Use `sig_query` with `kind: "tracks"` and `fields: "id,midi_channel"` to
read assignments. The `sig_apply` command
`{"op":"track.midi_channel","id":"drums","channel":10}` changes the export
channel for all parts on a track. Use 1–16 or 0 to clear the assignment.
Unassigned tracks export on channel 1.

Read `sig_query` kind `expression` with optional `pattern`, `start_tick`
and exclusive `end_tick`. In addition to `sustain`, `mod`, `bend` and
`pressure`, `expression.insert` and `expression.update` accept arbitrary
MIDI CCs via `"kind": "cc:0"` through `"cc:127"`.

Agents also have full parity over Schema 19 orchestral and rack primitives:

- `sig_query` supports `track_delays`, `articulations`, `cc_fanout`,
  `macros`, `plugin_slots`, `track_colors`, `track_groups` and `note_details`
  (track-scoped kinds filterable by `track`, `@master` for master
  `plugin_slots`, `note_details` by `pattern`), plus `delay_ms`/`color` on
  `tracks` and `articulation` on `notes`.
- `sig_apply` supports `track.delay` (`-500..+500` ms with automatic bar-1
  lead compensation), `track.color`, `group.set/remove/collapse`,
  `track.cc_fanout`, `articulation.set/remove`, `note.articulation`,
  `note.detail` (per-note `pan`, `fine_pitch` cents, FL-style `slide`),
  `effect.asset` (in-place Convolver IR & Custom DSP mode/formula switching),
  4-band `eq`, RT-safe `custom_dsp` (`:soft_clip`, `:tape`, `:wavefold`,
  `:bitcrush`, `:ring_mod`, `:mid_side`, `expr:<formula>`), Convolver IR
  waveform shaping (`ir_start`, `ir_end`, `fade_in_ms`, `fade_out_ms`,
  `reverse`), `macro.set/remove/link/unlink/value`, `macro:<id>` automation
  lanes, and `plugin_slot.insert/remove/bypass/param/preset`.
- `sig_rack_save` and `sig_rack_load` save and recall portable `.sigrack`
  presets sandboxed to the project's `racks/` directory (`^[a-z0-9_-]{1,64}\.sigrack$`).

The default `sig_midi_export` tool accepts `output` such as `take.mid`
and optional `one_shot_ticks`, `expected_revision` and `notes_only`.
Its conductor includes both maps. The result counts changes after tick zero
in `tempo_changes` and `meter_changes`.
Projects with recording clips require `"notes_only": true`. This mode
skips recording clips, includes muted notes and reports `skipped_audio_clips`.
It requires at least one placed note. The output is always a fresh file
in the project’s renders folder. See [MIDI limits](commands.md#standard-midi-files).

## Wire protocol

Sig implements [MCP stdio](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/stdio)
over UTF-8 JSON-RPC 2.0. Send one object per newline, up to 2 MiB including
the delimiter. Use string or safe integer request IDs. Close stdin to stop.
Stdout carries protocol messages only.

For [2026-07-28](https://modelcontextprotocol.io/specification/2026-07-28/basic/versioning),
each request supplies its protocol version and client capabilities. No
initialization round trip is needed. A client can start with
[discovery](https://modelcontextprotocol.io/specification/2026-07-28/server/discover)
or call a tool directly.

```json
{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}
{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}},"name":"sig_inspect","arguments":{}}}
```

For the [2025-11-25](https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle)
and [2025-06-18](https://modelcontextprotocol.io/specification/2025-06-18/basic/lifecycle)
handshakes, send `initialize` with `protocolVersion`, `capabilities` and
`clientInfo`. Check the negotiated version. Send `notifications/initialized`
without an ID, then use `tools/list`, `tools/call` or `ping`. Notifications
receive no response.

## Working with a project

The embedded [tool schemas](../src/mcp/tools.json) use JSON Schema 2020-12.
`tools/list` returns one page. [Tool results](https://modelcontextprotocol.io/specification/2026-07-28/server/tools)
include the Sig response as `structuredContent` and JSON text for older
clients. Read either representation. `sig_inspect` and `sig_query` advertise
an `outputSchema` for their structured replies.

1. Call `sig_capabilities` and `sig_schema` to discover supported operations.
2. Read the current revision with `sig_inspect`. Supply a pattern ID,
   offset and limit when only a page of notes is needed.
3. Send `sig_apply` the same versioned request as `sig apply`. Start with
   `dry_run: true` and the revision just read as `expected_revision`.
   To commit, remove the dry-run flag and keep the revision guard.
4. Run `sig_analyze` for peak and RMS or `sig_loudness` for integrated
   loudness, window maxima and estimated true peak. Use `sig_render` with
   `{"output":"preview.wav"}` to write a preview under `renders/`
   (30 seconds maximum). Both accept `expected_revision` and the optional
   pair `start_tick`, `end_tick`. For example, audition bars 5–8 of a
   longer arrangement using `{"output":"b.wav","start_tick":15360,"end_tick":30720}`.
   The duration cap applies to the rendered slice. Earlier reverb tails
   and dynamics state carry into the selection. With active inserts, up
   to ten minutes of preceding audio can be processed before the slice.
   Supply `edits` as a nested `sig_apply` input to hear or measure a
   proposal without changing the project. The reply identifies the
   original revision and sets `audition` to true. A stale guard in either
   the proposal or outer request fails before writing an output file.
   Both tools accept a temporary `listen` object. For example,
   `{"listen":{"solo":[{"track":"kit","sample":"kick"}]}}` measures that
   lane with `sig_analyze`. Add `"bus":"verb"` inside `listen` to isolate
   its path through the verb bus in place of saved track solos. The
   optional `mute` array uses the same lane objects and takes precedence.
   Each array must be nonempty and free of duplicate pairs. IDs resolve
   against the proposed project after `edits`. A listen request sets
   `audition` to true and leaves the saved mix unchanged.
5. Read `sig_history_list` for retained snapshots in nearest-first order.
   Preview changes from the current state with `sig_diff`. Pass exactly
   one target, for example `{"undo":1}`, `{"redo":2}` or `{"edits": ...}`
   with a full `sig_apply` input. These [read-only tools](history.md)
   accept `expected_revision`. Diff returns totals by kind and 32 changes
   per page by default, up to 128. Each entry includes both values.
6. `sig_history` supports `{"action":"undo"}` and `{"action":"redo"}`.
   Guard either operation with `expected_revision` to avoid undoing a
   concurrent edit.

### Compose in an empty project

Use `sig_apply` with
`{"op":"sound.create","id":"lead","name":"Lead","kind":"keys-v1"}`
in the commands array. Reference `"sample":"lead"` in `note.insert` in
the same batch. No file grants are required. Discover the available
`sound_kinds` with `sig_schema`. Built-in `keys-v1` produces sound and
`midi` is silent for score work and MIDI export. Neither loads a plug-in
or connects to hardware. Query `{"kind":"samples","fields":"id,name,kind,notes"}`
with `sig_query` to see the sources. A WAV returns an empty kind in this
projection. See the [CLI walkthrough](commands.md#compose-without-a-sample-file).

### Shape a phrase

Discover `note_transforms` with `sig_schema`. Each mode lists its
`unit`, `min_amount`, `max_amount`, `nonzero` and `description`.
Read `max_notes` per edit and `max_scanned_notes` per batch.
`sig_query` accepts musical bounds for notes in a single pattern.

```json
{"kind":"notes","pattern":"theme","start_tick":0,"end_tick":1920,"min_key":60,"max_velocity":100}
```

Copy those selectors into a `note.phrase` command, omitting `kind`.
Both match onsets in the half-open interval and include both key and
velocity bounds. Use the query revision for `expected_revision`.
For example, pass this proposal as `edits` to `sig_diff` and then as
the arguments of `sig_apply` after review.

```json
{
  "version": 1,
  "expected_revision": 8,
  "commands": [
    {"op":"note.phrase","pattern":"theme","start_tick":0,"end_tick":1920,"min_key":60,"max_velocity":100,"mode":"legato","amount":0},
    {"op":"note.patch","pattern":"theme","id":"a","velocity":92}
  ]
}
```

Legato ignores unselected notes and stops the last selected chord at
1920. To target exact IDs instead, use `note.transform` with `ids`.
Only explicit legato accepts an optional `end_tick`. A `note.patch`
changes only the supplied fields and requires at least one change field.
Use `note.update` for a full replacement with optional duration.
See [phrase edits and limits](commands.md#edit-a-phrase).

### Read the arrangement

Use `sig_inspect.meter` for the opening time signature and
`meter_changes` for the count after tick zero. Page `sig_query` with
`kind: "meters"` for `tick,bar,numerator,denominator,beat_ticks,bar_ticks,frame_48k`.
Bar numbers are one-based. The lengths describe the nominal signature.
A change starts a new bar, so use the next marker to cap the last bar
in the previous segment. A range filters changes by their absolute tick.

Use `project.meter` for the opening. To switch to 7/8 after one full
4/4 bar, send `{"op":"meter.set","tick":3840,"numerator":7,"denominator":8}`
in `sig_apply`. Use `{"op":"meter.remove","tick":3840}` to drop the
change. Auditions resolve `from` and `to` against the proposed map.
Changing bar numbers never moves a stored musical event.

The initial `tempo_milli` counts quarter notes per minute × 1,000.
`sig_inspect.tempo_changes` excludes the base tempo. Page `sig_query`
with `kind: "tempos"` for tick zero and each change. Available columns
are `tick`, `tempo_milli` and `frame_48k`. A tick range filters events
in the half-open interval. Query the last change at or before the start
if you need the tempo already in effect.

Set a new tempo at a positive tick with `tempo.set`. Use
`project.tempo` for tick zero and `tempo.remove` for later points.
For example, change to 95.5 BPM after four quarters, then return to
120 BPM after another four.

```json
{"version":1,"commands":[
  {"op":"tempo.set","tick":3840,"tempo_milli":95500},
  {"op":"tempo.set","tick":7680,"tempo_milli":120000}
]}
```

`sig_inspect` reports `ppq`, `tempo_milli`, the arrangement's
`duration_ticks` and `clip_count` even when a page contains only one
clip. With a `pattern` argument it returns a note page and `total`.
Use `sig_schema` to discover `queries.clips.fields` and `defaults`, then
pass selected columns to `sig_query` as a comma-separated string.

Use `sig_query` with `{"kind":"presets","track":"piano","fields":"id,name,format"}`
to find saved sounds. Metadata actions `preset.rename`, `preset.assign` and
`preset.remove` use `sig_apply`. To link a MIDI sound to an existing preset,
send `{"op":"sound.preset","sample":"score","preset":"warm"}` in a batch.
An empty `preset` string detaches the link. Read it with `sig_query` using
`{"kind":"samples","fields":"id,kind,preset"}`. The link is inert.
Missing assets appear in
`sig_inspect.missing_presets`. The [local preset commands](plugins.md#project-presets)
are the only file import and export path for saved plug-in state. No MCP
grant can open a native module or retrieve the contents of a state file.

Use `sig_query` with `kind: "freezes"`, `track` and `sample` to check
whether a MIDI lane is ready, muted, bypassed or stale. `sig_inspect`
also reports missing print files. Use `sig_apply` with a revision and
[`lane.bypass` or `lane.thaw`](commands.md#freeze-an-instrument) to
silence or remove one print. Enabling a bypassed lane checks the audio
against the saved digest. A new instrument pass requires the user to
choose a module in the editor or CLI. No MCP tool loads the plug-in.

For [printed channel effects](commands.md#print-a-channel-effect), use
`sig_query` with `{"kind":"prints","track":"keys"}`. A row gives the
preset, frame count, state, bypass flag, source validity and output file
availability. The presence check covers file type and length. Playback
and rendering verify the complete output digest. Fetch
`track,preset,source_sha256,media_sha256,wav_sha256` via `fields` to
compare known identities without reading audio. Use `sig_apply` with
`print.bypass` or `print.remove` and a revision guard. Creating a new
print requires an explicit local plug-in choice outside MCP.

For [fader automation](commands.md#automate-a-fader), read the `automation`
summary in `sig_inspect` and the parameter ranges and point fields in
`sig_schema.automation`. Request `kind: "automation"`, a track and
`parameter` from `sig_query`. Tick filters select points in a half-open
arrangement interval. An `index` is the zero-based position in the
original lane. For a local change, send `automation.splice` with
`track`, `parameter`, `start_tick`, `end_tick` and the new `points`
inside the range. An empty array clears just that range. For a whole-lane
`automation.set`, read **all** its pages
with `fields: "tick,value,shape"` at one revision before replacing it.
Supply the same `expected_revision` to `sig_apply`. A single point edit
in a shared lane affects every clip that plays through that mixer track.

```json
{
  "kind": "clips",
  "fields": "id,track_name,pattern_name,tick,end_tick,audio",
  "start_tick": 0,
  "end_tick": 3840,
  "limit": 32
}
```

The range selects clips overlapping bar one. For notes it selects
onsets within a pattern. The end tick is exclusive. `audio` describes
the exact [recording interval and fades](linear.md#timing-and-storage)
in source frames, or is `null` if there is no separate interval.
When `has_more` is true, request the next page with `offset` set to
the previous `offset + returned`. For `sig_inspect`, `sig_query` and
`sig_diff`, pass the original `revision` as `expected_revision` to reject
stale pages. Restart on a conflict.

### Edit a clip

The [individual clip commands](commands.md#edit-individual-clips) are
available through `sig_apply`. Omit optional fields when unused. For example,
this dry run creates an independent clip from `main-0` on its existing
track at the start of bar nine, then extends the copy to two bars.

```json
{"version":1,"expected_revision":1,"dry_run":true,"commands":[
  {"op":"clip.duplicate","source":"main-0","id":"ending","tick":30720},
  {"op":"clip.resize","id":"ending","length":7680}
]}
```

### Audition a comp

Use `sig_inspect` to find recorded clip IDs on different tracks. Each take
must cover the whole passage. Include the winner in `ids` (2–32 unique
clips). To preview a choice, send `sig_render` the following arguments,
substituting the current revision and a fresh output name.

```json
{"output":"try-b.wav","edits":{"version":1,"expected_revision":7,"commands":[
  {"op":"clip.comp","id":"take-b","ids":["take-a","take-b"],"start_tick":960,"end_tick":1920}
]}}
```

Listen across the hard cuts, especially if the recordings have different
sample rates. To keep the choice, send the same `edits`
object as the arguments to `sig_apply`. Only the winner is unmuted among
these clips in `[960,1920)`. The middle pieces retain their IDs, so a
later batch can switch the winner without splitting again. Query the
clips after committing to find the new IDs outside the range. The
source WAVs, existing fades and mixer settings stay intact.

For two takes with A audible and B muted, add
`"from_take":"take-a","crossfade_ms":5` to that command to audition
a [crossfade at both ends](commands.md#crossfade-between-two-recordings).
Both center clips then contribute to the passage. Query `kind: "blends"`
by either track and a tick range to see which recording carries the middle
(`to`) and which supplies the edges (`from`). The same pair appears on
each inspect page that contains one of its clips. Deduplicate by
`from` and `to` when joining pages. The corresponding history diff uses
`kind: "blend"` and the directed ID `take-a>take-b`.

Malformed requests and unknown tools produce JSON-RPC errors. Domain
failures return `isError: true` with the API error. On conflict, inspect
again and reconsider the edit. After a lost response, check the project
before retrying a mutation. The JSON-RPC ID correlates one transport
exchange. A Sig request ID belongs to the musical operation.

## Current limits

The server processes one complete request at a time. Each request gets a
fresh arena and calls the same API as the CLI with origin `mcp`. A running
render blocks subsequent requests and cannot be interrupted by a cancellation
notification. Progress, subscriptions, HTTP and background jobs are future work.
No client-specific credentials, model service or network listener are needed.

Run `python3 tests/mcp/test.py build/sig` after building to exercise both
protocol paths, error recovery, revision guards, disk persistence, and the
CLI and MCP rendering comparison using a synthetic WAV.

## Optional SDK check

The normal build and test suite have no MCP SDK dependency. To exercise
the [official Python client](https://modelcontextprotocol.io/docs/sdk)
from the checkout's pinned Nix packages, run the following after building.

```sh
nix shell --impure --expr '
  let pkgs = (builtins.getFlake (toString ./.)).inputs.nixpkgs.legacyPackages.${builtins.currentSystem};
  in pkgs.python3.withPackages (p: [ p.mcp ])' \
  -c python3 -B tests/mcp/sdk.py build/sig
```

This opens a temporary project over stdio. It tests discovery, unsupported
version recovery, schema validation, a dry run and preview, a guarded edit,
and reopening via legacy initialization with fewer grants. It compares
the preview and committed WAV files without starting playback.
