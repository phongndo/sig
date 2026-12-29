# Edit a recording by source frame

Start a [recording project](reference.md) or add a recording to an existing
project. The returned `rate` and `frames` describe the WAV inside the project.
At 48 kHz, frame 48000 is exactly one second in. A stereo frame contains both
channels.

## Add a track

Drop a WAV, FLAC or MP3 on the Arrangement timeline, or place the playhead
and press **Cmd/Ctrl+Alt+I**. While dragging, the guide marks the insertion
time and the ruler shows bar, beat and tick within the beat. The timeline
stops following playback while the guide is visible. Release to place the
file at that tick, or hold **Shift** before releasing to align to the
nearest visible grid line. Choose Bar, Beat, Step or Off in **Settings →
Editing → Clip snap**. MIDI drops use the same guide and keep leading rests.

Hold **Option** on Mac or **Alt** on Windows and Linux to drop audio onto
the highlighted track. The footer names the destination. Layering adds
another clip and keeps any existing audio. Combine the modifier with
**Shift** to snap. A drop over the ruler, automation area or blank space
with the layer modifier held cannot silently create a new track. If an
edit moves your destination, point at its row again.

Hold **Option** or **Alt** when dropping MIDI on the timeline to start
with muted clips on new tracks. Use this for the notes from a
[recorded instrument](plugins.md#record-an-instrument) over its existing
audio. Select the sound for the notes first. After editing, press **M**
on a selected MIDI clip to hear it. Mute the original audio if needed.

To record a new performance directly into the arrangement, use
[Record](inputs.md).

Read the current revision with `inspect`. For example, to add a vocal on
the second bar of a project at revision 3, run

```sh
sig --project Song.sigproj audio import "Voice.wav" --expected-revision 3 \
  --start-tick 3840 --name "Lead vocal" --id lead --json
```

To overdub on that strip, use the returned revision and its track ID. For
example, after revision 3 advances to 4, add a harmony to `lead` with

```sh
sig --project Song.sigproj audio import "Harmony.wav" --expected-revision 4 \
  --track lead --start-tick 3840 --json
```

Both clips play together through the track’s current gain, sends, automation
and effects. A missing destination fails the edit. A distinct clip ID
lets you mute or trim the harmony independently.

For precise timing, replace `--start-tick` with `--start-frame`. Use
the source sample rate. At 48 kHz, `--start-frame 48007` places the first
sample seven frames after one second. A negative value hides any pre-roll
before the project starts. For example, `--start-frame -240` plays from
source frame 240 at timeline zero and keeps the first 5 ms in the WAV.
A take entirely before the start or beyond the timeline is rejected.
The JSON receipt includes the audible timeline `start_frame`, the first
used source frame `source_start`, the preceding or coincident `start_tick`
and the full file length `frames`.

The local CLI accepts WAV, FLAC and MP3. The import preserves the project
tempo and plays the recording at its original speed. Omit `--start-tick` to
start at zero. Omit `--name` to use the filename. Omit `--id` to generate a
free ID. An explicit ID must be available for the sample, track, pattern,
clip and WAV in `assets/`.

One edit adds a sample, pattern and full-length clip with independent
source edges. Omitting `--track` also creates a track. The result includes `sample`, `track`, `pattern`,
`clip`, `revision`, `start_tick`, `rate` and `frames`. The original file can
then move or disappear. Undo removes only what this import created and
keeps the internal WAV for redo. A stale revision leaves the project untouched. The source
must span at least one tick and fit the ten-minute limit and the remaining
[768 MiB project audio budget](recording-capacity.md), including a
256 MiB limit per asset.

## Desktop

Select the clip by its header in the Arrangement. Click the ruler to place
the playhead inside the recording. Use **Cmd/Ctrl+Shift+X**, the scissors
button or **Split audio at playhead** in the command palette. Sig selects
the right half. Click its header to move the clip, or drag the playhead
to make another cut.

When you select a recording, the Sequencer dock opens **Waveform**.
The two channels share a fixed vertical scale. The dimmed margins are
audio you can restore. The source view draws the original samples under
the fade curve. The arrangement previews the fades applied to those samples.

- Scroll to pan. Pinch or hold **Cmd/Ctrl** and turn the wheel to zoom at
  the pointer. Left and Right pan, Up and Down zoom. The ruler switches
  from seconds to source frames as you zoom in.
- Drag in the active waveform to seek in the song. Use the fit icon to
  bring the cut back into view. Muted clips may show cached peaks in
  32-frame groups until you unmute them.
- Choose **Steps** or press **1** to keep the step grid for recordings
  during this session. Click **Waveform** above the grid to switch back.
- Drag either vertical grip at the side of the waveform to trim. Drag
  outward to restore audio from the project WAV. The header offset shows
  where the clip starts in that file.
- Drag the small squares along the top of the waveform inward to add fades.
  Drag back to the edge to remove one. Zoom in if a narrow clip hides the
  handles.
- Hold **Cmd/Ctrl** when starting a drag for one source frame per point.
  The waveform previews the edit and the status bar shows frames and
  milliseconds. **Esc** cancels. Release to save one undoable edit.

When a trim would cut through a fade, the editor shortens the fades to fit
in the same transaction, preserving the opposite fade where possible.
Splitting preserves the sound of an existing ramp. Editing a fragment's
edges afterward anchors its visible ramps to the fragment.

## Command line

For a recording at least three seconds long at 48 kHz, this example cuts
after the first second, keeps the next two seconds, and fades the last
10 ms. The whole edit takes one undo step.

```sh
sig --project Listening.sigproj apply --stdin <<'JSON'
{
  "version": 1,
  "expected_revision": 1,
  "commands": [
    {"op":"clip.split","id":"reference","right_id":"second","frame":48000},
    {"op":"clip.trim","id":"second","start_frame":48000,"end_frame":144000},
    {"op":"clip.fade","id":"second","fade_in":0,"fade_out":480}
  ]
}
JSON
sig --project Listening.sigproj inspect --json
sig --project Listening.sigproj render --rate 48000 --output cut.wav
```

The [command API](commands.md) and `sig_apply` over MCP accept the same
batch. Use the current revision from `inspect` when editing an existing
session. Preview with `render` or `analyze` and their `edits` argument.
A dry run checks the requested ranges against the project WAV.

## Edges and placement

- **Split** at an integer source frame strictly inside the clip. The left
  half keeps its ID. The right half gets the new ID, same track, pattern
  and mute state. Playback continues at the original interpolation phase
  even across a cut inside an existing fade. No automatic taper is added.
- **Trim** to `[start_frame, end_frame)` in the original WAV. Include the
  start frame and exclude the end frame. Leave at least one frame. Trimming
  keeps surviving audio at its original time, so removing an intro leaves
  space before the new start. Extend either edge back into the file while
  staying inside the timeline. Trimming resets the fade positions to the
  new edges and requires both fade lengths to fit.
- **Fade** sets both lengths in source frames. Use zero to disable an
  edge. The two nonnegative lengths may span the clip but cannot overlap.
  The curves use smoothstep, reaching silence on the first or last
  rendered frame of each nonempty ramp.
- **Align** with `{"op":"clip.align","id":"second","frame":48007}` to
  place the first retained frame at an absolute timeline frame in the
  source rate. The frame must be nonnegative. The source region and fade
  endpoints stay intact. The clip follows its new anchor tick after a
  tempo change. Repeated edits start at absolute frames without accumulating
  rounding error. If the entire source is so short that no tick falls
  inside it at that position, Sig rejects the edit.
- **Retrack** with `{"op":"clip.retrack","id":"reference","track":"vocals"}`
  to change only the destination track. Dragging vertically in the
  arrangement uses this operation when horizontal movement snaps to zero.
  Both halves of a split stay in phase across tracks.
- **Move** places the first retained frame at the specified project tick.
  To close the gap after trimming an intro, include
  `{"op":"clip.move","id":"reference","track":"reference","tick":0}`.
  A tempo change moves the original placement tick in time. The recording
  plays at normal speed and the split points stay aligned to the audio.

To rejoin adjacent untouched halves, remove the right clip and extend the
left clip to the original end in one batch. Undo restores both halves.
Only the project manifest changes. The project WAV and import source stay
untouched. Full templates copy the edits. Setup-only templates clear them.

## Timing and storage

A first edit requires one ungated key-60 note at tick zero in a pattern
whose length matches the recording in whole ticks. This includes earlier
`sig reference` projects at their original tempo. Each edited occurrence
keeps its own source range, even when the pattern is shared. Duplicates
copy the range and fades. Removing a clip removes its range. The underlying
note must continue to reference the same sample at its original pitch and
position. Linked velocity edits still affect all occurrences. Use
`clip.trim` for audio lengths. Instrument scores and freezing cannot represent
these recording edits. **Export MIDI** skips recording clips and reports how
many it left out. Choose `sig midi export --notes-only --output score.mid`
to do the same from the terminal. Muted notes remain in the score.

Schema 9 adds `project.audio_clips` to each snapshot. This sparse array
is sorted by clip `id`. Each entry records the `sample`, source `rate`
and `frames`, the mapping from `origin_frame` to `origin_tick`, the
retained `start_frame` and `end_frame`, and the `fade_in` and `fade_out`
lengths anchored at `fade_start` and `fade_end`. Anchors can extend beyond
a fragment when a split divides a ramp. Older schemas default to an
empty array. `inspect` includes entries for the current page of clips.

The musical timeline shows the last tick reached at each edge, with a
minimum visible length of one tick. `query clips` uses those bounds.

From schema 15, `clip.duplicate` without a tick or offset places a
recording immediately after its retained frames. This applies to
`audio import`, `reference --linear` and edited recordings. Ordinary
sampler clips still repeat at the pattern length. A recording copy keeps
the original `origin_tick` and subtracts the retained length from
`origin_frame`. A negative anchor counts virtual source frames before
frame zero, up to 1,073,741,824 frames.
The audible interval always stays inside the WAV. An explicit move or
alignment sets a fresh anchor. Copies share timing through tempo changes
but editing, muting or deleting an earlier copy never moves later ones.

Rendering evaluates exact source boundaries using the playback rate.
A tiny cut may contain zero output frames when downsampling. A tick range
can end before a fractional tail, so render the full project to include
every last frame. Each referenced sample is charged once per plan.
The desktop reuses immutable PCM while a matching snapshot is live. Changed source rates or frame counts invalidate
edited playback until the matching media is restored.
