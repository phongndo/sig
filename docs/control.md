# Sounds, effects and live playback

Use `sig --project Demo.sigproj` before the command, or run inside the bundle.
Add `--json` for scripts. `sig help library`, `sig help effect` and
`sig help transport` show examples.

## Share sounds across projects

The library is a directory of WAV files. It defaults to `~/Music/Sig/Samples`
on macOS and Linux, or `%USERPROFILE%\Music\Sig\Samples` on Windows. Set
`SIG_SAMPLE_LIBRARY` before launching the CLI or editor to choose another
location. Listing a missing library leaves it absent.

```sh
sig library add "Soft kick.wav"
sig library list --search "kick soft" --limit 20 --offset 0 --json
sig --project Verse.sigproj library use "Soft kick.wav" --id kick
sig --project Verse.sigproj library save kick --as "Verse kick.wav"
```

| Action | Result |
| --- | --- |
| `list` | Sorted relative paths and byte counts. Every search word must match the path, ignoring case. Pages default to 64 entries and allow up to 512. |
| `add FILE` | Validate and copy a local WAV under its filename. No project is needed. |
| `save ID` | Copy the project's original WAV to `ID.wav`. Loop settings stay in the project. |
| `use REL --id ID` | Copy the selected WAV into `assets/ID.wav` and register one project sample in a single undoable edit. The project keeps its own audio if the library moves. |

For `add` and `save`, `--as REL` chooses another library filename or a path
under an existing subdirectory. A top-level save creates the library directory.
Copies never replace existing WAVs. Both `save` and `use` accept
`--expected-revision N`. Undo retains imported audio for redo. Reusing that
sample ID with different bytes is rejected.

In the desktop Samples panel, click a project sound to audition it. **Save**
copies the selected sound to the library using its WAV name when possible.
**Swap** compares project sounds against the arrangement. The folder button
or Cmd/Ctrl Shift B switches to the library and focuses search. Click a
result or press Up or Down to hear it. Enter with no selection previews the
first result. **Add** or Enter with a selection imports it. Escape first
clears a search, then returns to project samples. Scanning and preview decoding
run on one worker. The editor skips obsolete previews. Explicit copies and
project commits still run synchronously.

Paths use `/` between components. Sig rejects absolute paths, dot components,
hidden dot names, backslashes, symlinks and reparse points within the library.
The scan examines up to 32,768 directory entries, eight subfolder levels and
8,192 WAV candidates. Check `truncated` for an incomplete scan and `has_more`
for additional pages. A listing checks file metadata. Preview and import
validate WAV contents, with a 16 MiB file limit.

## Edit a processing chain

```sh
sig effect insert kit compressor --id glue --set threshold_db=-24,ratio=3
sig effect insert kit convolver --id room --asset :plate --set wet=0.15
sig effect move room 0
sig effect set glue --set attack_ms=12,mix=0.8
sig effect bypass room on
sig effect insert @master limiter --id safe --set ceiling_db=-1,true_peak=1
sig effect list kit
sig query effects --track @master --fields id,index,kind,parameters --json
sig effect remove room
```

An insert and its parameter settings form one undo step. All effect edits
accept `--expected-revision N` and `--dry-run`. Use `sig schema --json` or
`sig_schema` to read `effects` for parameter units, ranges, initial values,
impulses and chain limits. Both `effect list` and `query effects` return
effective values including defaults. Query fields are `track`, `index`, `id`,
`kind`, `bypassed`, `asset` and `parameters`. The index starts at zero within
each owner and includes bypassed slots. Search matches ID, owner, kind or asset.

Each track or bus and the master allow four processors, with a project limit
of 16 processors including at most two convolvers. Convolvers accept a project
sample ID or `:studio`, `:hall` or `:plate`. The CLI defaults to `:studio`.
A limiter can finish any track, return or master chain. It must be the
last active processor on that chain. Parallel feeds are delay-compensated.
Set
`true_peak` to 0 or 1. Compressor `detector_hp` accepts 0 for off or 20–500 Hz.

For programmatic edits, send the same batch to `sig apply --stdin` or
`sig_apply`. Set `expected_revision` from the latest inspection. Use an empty
`track` for master in `effect.insert` and an empty `asset` for processors
other than convolvers. This example creates a bypassed master compressor.

```json
{
  "version": 1,
  "expected_revision": 1,
  "commands": [
    {"op":"effect.insert","track":"","kind":"compressor","id":"bus","asset":""},
    {"op":"parameter.set","effect":"bus","name":"ratio","value":2},
    {"op":"effect.bypass","id":"bus","value":true}
  ]
}
```

Use `{"op":"effect.move","id":"bus","index":0}` to reorder and
`{"op":"effect.remove","id":"bus"}` to remove. `sig_query` with
`{"kind":"effects","track":"@master"}` reads the resulting chain.

## Control an open desktop session

```sh
sig transport status --json
sig transport loop 0 3840
sig transport seek 960
sig transport play
sig transport pause
sig transport clear
sig transport stop
```

Target the project open in the desktop editor. The transport uses local IPC.
Playback changes leave the manifest and history untouched. Ticks start at zero
with 960 per quarter note. CLI and MCP report the same musical position.

- For a constant signature, `state.grid` gives `beat_ticks` and `bar_ticks`.
  An omitted grid means 4/4, with 960 ticks per beat and 3,840 per bar.
- With meter changes, `state.grid` always describes the active signature,
  including in 4/4. `state.bar` gives the current bar's one-based `number`,
  inclusive `start_tick` and exclusive `end_tick`. A change can end a bar
  early. Subtract `start_tick` from `state.tick` before counting beats.

For example, if 7/8 starts at tick 1 after a one-tick pickup, tick 960 is
`2:2.479` in `sig transport status`. The second beat began at tick 481.
The loop end is exclusive. `clear` removes the loop.
An empty project accepts seeks on its 64-bar ruler to place a first take.
Play and Loop need arranged material. Stop also finishes an active take.
Only a local editor action can open an input for recording.
Use `--expected-revision N` to require a particular live revision. A stale
revision exits with code 3. An unavailable desktop exits with code 1.

## Grant MCP access

```sh
sig mcp --project Verse.sigproj --library-dir ./Approved --transport
```

The [MCP host](agent-protocol.md) controls two independent optional grants.
Without each flag the corresponding tools are absent from discovery and
direct calls fail. Project queries and effect edits need neither flag.

- `--library-dir DIR` exposes `sig_library_list` and `sig_library_use`.
  Choose an existing dedicated directory. The grant includes nested folders.
  The server uses that directory even when the local environment selects a
  different library. It exposes no library writes. A list accepts
  `{"search":"kick","offset":0,"limit":8}`. Use requires a relative path,
  a new sample ID and the latest revision, for example
  `{"path":"Kits/Kick.wav","id":"kick","expected_revision":4}`.
- `--transport` exposes `sig_transport`. Query `{"op":"status"}` for the live
  revision and state. Other operations use the CLI verbs, for example
  `{"op":"seek","tick":960,"expected_revision":4}` or
  `{"op":"loop","start_tick":0,"end_tick":3840}`. An optional `request_id`
  is echoed. Live status also reports device and sample rate.

## Play a MIDI keyboard

Choose **MIDI input** in the command palette or click the piano icon in
the Keys panel header. Select an input with the arrows and Enter, or click
its name. MIDI starts off and requires an audio output. The input plays
the selected sound across all 16 channels independently of computer
keyboard mode. You can play [electric keys](native-keys.md) on a blank
project, or capture a MIDI-only lane silently.

Note velocity, note-off timing and sustain pedal releases enter the
256-note take buffer. Choose one, two or four bars and **Keep take** to
commit the phrase. Mixed WAV and keyboard takes use two aligned tracks
with separate gain settings. Notes follow the transport during playback.
With playback stopped, timing follows elapsed audio frames.

The sampler plays the first event of a burst at the next processing
boundary. For events waiting together, it preserves timestamp differences
of up to 10 ms from the first event, even across short audio blocks.
Keep take uses the times the sampler actually played. A driver that
reports identical timestamps can still make notes sound together. Device
latency is uncompensated. [Live plug-ins](plugins.md#play-an-instrument-live)
follow the same 10 ms timing window, including across 128-frame worker
blocks. Playing on the computer keyboard starts on a block boundary.
A compatible plug-in can also receive [pitch bend, modulation and channel
pressure](midi-expression.md). The sampler ignores those messages.
Plug-in notes stay outside the sampler take. In **Play live**, use
[Record](plugins.md#record-an-instrument) to save a performance with
its own audio and MIDI. The sampler waits to reload until you leave
the live route.

The sampler supports 32 live MIDI voices. Starting a live plug-in releases
existing sampler notes and sustain at a block boundary. Events carry a
route generation so a late key-down from the previous sampler route cannot
sound after the switch. Stopping the plug-in returns new notes to the
sampler. If an input queue overflows, play the affected notes again.

In the chooser use **Panic** (P) to release held notes or **Input off** (O)
to disconnect. **Rescan** (R) is available with the input off. Changing
projects disconnects the input. The editor does not store device preferences
in the project or send MIDI output.

The editor checks the chosen input's name and backend again before opening
it. If the driver reports a disconnect or overflow, the editor releases
notes and disconnects. A silent unplug can look like an idle keyboard.
Use **Panic** or **Input off** if a note hangs. A full event queue cancels
the affected gates and warns that the take may be incomplete.

On macOS this opt-in check exercises a temporary private CoreMIDI source.
It connects a same-client input to Sig's polling worker with a test driver
because CoreMIDI hides private sources from PortMidi's separate client.
It opens no output port. It checks the path through capture, without
measuring hardware latency or testing a physical driver.

```sh
odin test apps/desktop -out:build/core-midi-test \
  -define:ODIN_TEST_NAMES=main.coremidi_private_source \
  -define:SIG_COREMIDI_TEST=true -define:ODIN_TEST_THREADS=1
```
