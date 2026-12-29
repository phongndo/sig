# Play and render through plug-ins

Sig can render a WAV through a CLAP or VST3 effect, or send timed notes to
an instrument. The resulting WAV is portable. Import it once and the project
plays on machines without the plug-in.

**Open only plug-ins you trust.** A plug-in runs native code with your
permissions. Browsing, filtering, highlighting a file and opening a project
never start that code. Opening a class, loading state, previewing, rendering
and saving with monitoring off each start a fresh instance in the CLI
process. **Play live** keeps one separate instrument running until disarmed.
**Listen** runs a separate effect for one pass through the mix.
**Open editor** starts a dedicated window process only when you click it.
A separate process can contain a crash
but gives the plug-in no security restrictions. The local CLI can hang or
crash if a plug-in misbehaves. These commands are unavailable through MCP.

## Persistent multi-instance live plug-in graph

In addition to one-shot bounces and channel prints, projects can store
persistent live CLAP and VST3 `plugin_slots` on any track or on Master
(instruments and effects, with saved parameter overrides and linked
`.sigstate` presets).

- **Headless by default (`0` GUI handles):** Opening a project or running
  `sig plugin render-graph --output mix.wav` instantiates every active
  CLAP and VST3 slot with zero native GUI windows allocated until an editor
  is explicitly opened, scaling cleanly past 60+ simultaneous plug-ins
  without hitting OS GDI/window handle limits.
- **Automatic PDC & graceful missing-plugin fallback:** Every active slot's
  reported latency is compensated automatically; bypassed slots are skipped
  and uninstalled/missing binaries report `status: "missing"` cleanly
  without crashing or blocking other tracks.
- **Live editor audio:** `pluginhost.activate_live_editor` and
  `pluginhost.process_editor_audio` enable real-time audio processing while
  a plug-in's native GUI window is open.
- **Articulation maps & CC fan-out:** Multi-articulation MIDI lanes dispatch
  per-articulation MIDI channels, pre-attack keyswitches, negative/positive
  per-articulation delays (with automatic bar-1 lead compensation), and
  automatic multi-channel MIDI CC fan-out across all track channels.

## In the editor

1. For an effect, select the original sound in Samples. Open **Plug-ins**
   from the command palette or press Cmd/Ctrl Alt P.
2. Type part of a name or format. Select a file, verify its location, then
   click **Open plug-in** or press Enter. The class arrows open other
   processors in the same file. Switching classes discards the current
   settings. The editor shows only CLAP and VST3 files.
3. Filter the published parameters by name. Drag a slider or click its
   number, type a value and press Enter. Right-click a parameter to restore
   its default. For an instrument, choose **Note** to set a pitch and duration.
4. Choose **Preview** to hear a temporary render without editing the project.
   Preview requires an output device. In Sample or Note mode, **Add sample**
   renders again and imports a separate, selected sound. Undo removes it.
5. Choose [Track](track-print.md) to process a mixer strip or return bus.
   Use [Source](desktop-print.md) for a reversible print before the track's
   native inserts, or **In mix** to process the channel after the fader.
   Press **Cmd/Ctrl+L** to listen from the start while adjusting
   parameters. **Cmd/Ctrl+B** crossfades
   between the aligned dry and processed signals in 5 ms. **Esc** stops
   the pass. Saving a preset retains the settings for reuse. The project
   does not run the effect automatically when you reopen it.
   **Print WAV** exports the full result to the project's renders folder.
   In Solo and In mix, available exports reuse an unchanged preview,
   including sounds with random variation. The dry mix stays intact.

### Use the plug-in’s own window

1. Inspect the trusted class with **Open plug-in**. Stop live playback of
   the instrument if needed. Load a trusted Sig state or adjust controls first.
2. Click **Open editor** beside the close button. Sig opens a separate
   window with the plug-in’s own interface. Edit the sound there. The
   instrument stays silent while you edit.
3. Return to Sig **with the window still open** and click **Use edits**.
   Sig captures the state, closes the worker and checks that the same
   class can restore the result in a fresh instance. Preview the sound,
   play live or render it. **Save state** writes it to a new `.sigstate`
   file. Switching classes or closing Plug-ins discards unsaved changes.

Closing the plug-in window, choosing **Discard** or pressing Esc in Sig
keeps the previous sound. A failed capture, timeout or worker crash also
leaves your existing controls intact. A responsive editor can stay open
as long as needed. Sig stops a worker that stalls for 30 seconds.

Some plug-ins expose no compatible editor. You can still use the published
parameters. Without native state support, only writable parameters survive.
Keep the original plug-in and any private samples or libraries it requires.

### Play an instrument live

Select the destination track and open a trusted CLAP or VST3 instrument.
Choose **Play live** or Cmd/Ctrl L. The output label names the selected
track. The path includes that strip's mute, level and pan, sends, downstream
buses, inserts and master. A blank project uses a temporary unity strip.

Play a connected MIDI controller or use the two computer-keyboard rows
starting at Z and Q. Cmd/Ctrl Up and Down move by octaves. Hold a note
while changing a parameter, including during a slider drag. Space toggles
the song. Backspace releases the notes and Esc stops the instrument.
Use **Record** to keep the performance. Use **Freeze clip** to print
an existing pattern, or **Add sample** to reuse a sound. A project change
outside the take, rescan, class switch, state change or offline job disarms
the current instance.

A separate process runs one instrument at 48 kHz. It sends the project
tempo, meter, play state and song position to the plug-in. While paused
or counting in, the song position stays put and the instrument keeps
processing keys, pedals and releases. The worker splits its 128-frame
blocks at tempo and time signature changes, loop wraps and the end of
playback. Changes take effect on the first sample at that position.
A seek affects the next unrendered audio. Frames already in the queue
still play out.

Sig checks the plug-in delay again after the first processing call,
before publishing any audio or recording a take. A VST3 requesting a
latency change can reactivate once on silent startup, before any
performance input. A later delay change or a delay over ten seconds
stops the instrument. The displayed delay excludes the queue and device.

The desktop sends up to 128 queued events per input and 512 queued
parameter changes. Overflow releases the held notes. The bounded stereo
ring holds 8,192 frames. The worker converts one device period to whole
48 kHz engine blocks. It queues at least 128 frames and keeps another
128-frame block in reserve. A 512-frame device running at 44.1 kHz can
request two 512-frame engine blocks at once. Live playback supports bursts up to 4,096 engine frames. If a device
switch outgrows this queue target, start plug-in playback again.
Hardware MIDI and typing share 64 voices. MIDI 1.0 has no per-note ID for
overlapping notes on the same channel and pitch. Typing and parameter
changes start on block boundaries. A physical MIDI burst starts at the next
available block. Sig preserves short timestamp intervals up to 10 ms from
the first event, including across blocks. Controllers that report identical
timestamps can still produce simultaneous notes. Panic releases earlier
notes and lets you play again immediately.
An underrun ramps down the last sample. The song clock advances over
the missing frames. Sig stops a nonresponsive process.
The editor does not execute plug-in code in its callback.
Try the [pitch wheel, modulation and channel pressure](midi-expression.md)
on a compatible instrument. Only the WAV captures how those gestures sound.
System-exclusive messages, polyphonic aftertouch, MIDI learn, persistent third-party
inserts and restoring live instances with the project remain future work.

If the instrument stops, check the message below its controls. A restart
request or a change to the plug-in's configuration or parameter definitions
requires a fresh instance. Reopen the plug-in, load your saved state if
needed and choose **Play live** again. Sig also reports processing errors
and discards any block containing NaN or infinity before it reaches the
mixer. If the error repeats, try the same class with its initial settings.

### Record an instrument

1. Select a clip on the destination track or start with an empty project.
   Open **Plug-ins**, pick an instrument and choose **Play live**.
2. Check **Record to** and the **Pre-fader** meter. This meter shows the
   instrument by itself. The track and master meters include routing and
   processing. Muting a track silences its output without erasing the input.
3. Park the playhead before opening Plug-ins, or press **Space** to play
   along. Press **Cmd/Ctrl+R** or **Record**, then play. The clock shows
   elapsed recording time. Adjust parameters as you play.
4. Press **Cmd/Ctrl+R** again or click **Finish**. Keep playing as Sig
   saves and places the recording. **Stop live** finishes the take and
   disconnects the instrument. Leave Plug-ins to edit or undo the clip.

Sig records the sound entering the strip, including the plug-in's own
processing and input ramp. Song audio, the metronome, strip processing,
fader, sends and master processing stay out of the recording. These still
apply when you play the new clip. The input never opens a microphone.
The hardware recording offset does not apply.

For a pickup, set [Count-in](inputs.md#count-in) before opening the
instrument. From a stopped transport **Record** counts down one or two
bars. You can play during the count. Sig starts the backing on the
downbeat, keeps the sounding portion of held notes and omits the count
from both files. **Cancel** or **Space** during the count leaves the instrument live
and the project untouched. A rolling transport skips the count.

The first recorded sample sets the position, even between ticks. A take
stays linear across backing loops. It lasts up to ten minutes. Sig adds
the WAV to the selected track in one edit, creating a track in an empty
project. **Undo** leaves the original files in `recordings/`. If the
plug-in drops out, Sig ends the take at the gap and reports the saved
prefix. Recover the WAV manually if the project changed during the take.

If you played notes, the matching **.mid** file contains the
[performed gates and velocities](played-notes.md). The controller stream
can include [pitch bend, CC1 and channel pressure](midi-expression.md).
Save the preset separately to recall the sound. A failed MIDI export
never discards a valid WAV.

To edit the notes, select a sampler sound and drop the MIDI file while
holding **Option** or **Alt**. The part arrives muted. Assign another
sound with **S**, then press **M** to unmute the clip. The new part is
independent of the recording. Sig's MIDI importer reads notes and
sustain. Keep the original file for wheel and pressure movements.

### Reuse a sound

Press Cmd/Ctrl S and choose a **new filename**. The editor adds
`.sigstate` if needed and refuses to overwrite existing files.

- While playing live, choose **Stop & save** to capture the running
  instrument. Opening the dialog releases held notes. Cancel the dialog
  to keep playing. Confirming stops monitoring and asks that instance for
  its native state, including any hidden settings the plug-in saves.
  Sig stores your latest control edits separately, even if the last
  change hasn't reached the audio processor yet.
- With monitoring off, **Save state** starts a fresh instance with the
  loaded snapshot and your control edits. Stopping normally or changing
  projects discards the live instance without capturing it.

If the plug-in has no native state support, Sig saves writable controls
only. A crash, a native save error, cancellation during capture or a
30-second timeout leaves monitoring off and existing files untouched.

To use the captured sound, choose **Load state** (Cmd/Ctrl O) in the same
plug-in and class. Saving keeps the previously loaded snapshot selected.
The loaded filename appears under the class name. A failed load keeps the
previous controls. On success the editor keeps a private copy for live
play and renders, so an external change to the file cannot change your
next take. Switching classes, rescanning or closing the panel discards
this copy.

**Load only state files you trust.** The plug-in interprets its own bytes
and may use external resources. Keep its libraries installed. Sig does
not package them or load a state file when you open a project. For a
portable result, add the rendered sample or freeze the clip.

### Listen to a MIDI lane in the song

1. Choose a clip on the destination track and its **MIDI only** sound
   in Sounds. Open Plug-ins and explicitly open a trusted CLAP or VST3
   instrument. **Song** appears in the source strip where a WAV would
   normally use Sample. Switching tabs never starts a plug-in pass.
2. Press **Cmd/Ctrl+L** or click **Listen**. The pass starts at bar 1
   and includes the unmuted occurrences of that sound on the clip's
   track, even in other patterns. Previously selecting a different
   mixer strip does not change this destination. Sig uses the saved
   mix with its inserts and sends. Temporary listening filters stay
   out of the pass. Live keyboard input stays off.
3. Adjust instrument parameters in the list. **Cmd/Ctrl+B** fades
   just that instrument out or in over 5 ms. Backing tracks keep
   playing. **Esc** stops. You can restart as soon as the pass ends.
4. Choose **Note** to play live or **Lane** to freeze one clip. The
   arrangement remains unchanged after listening. The main transport
   stays paused at its previous position.

Song follows the project tempo and meter. A note without an explicit
duration gets a sixteenth note or the remaining pattern length, whichever
is shorter. Notes use the track's MIDI channel, defaulting to 1. Listen
checks the saved revision and manifest, compensates plug-in latency
and requires an active path to Master. The current limits are 10 minutes,
32,768 scheduled notes across repeats and 448 simultaneous events. A
muted track or empty lane cannot play this way. See
[the track guide](track-print.md) for effect listening.

### Turn a MIDI lane into audio

Stop listening, then choose an action in **Song**. All four start a new
render through the current plug-in with the controls shown. Instruments
with random variation can sound different from the listening pass.

| Action | Shortcut | Result |
| --- | --- | --- |
| [Freeze lane](desktop-freeze.md) | Cmd/Ctrl Shift F | Keep the linked preset’s sound on the MIDI lane, replacing its previous print |
| Add audio | Cmd/Ctrl Enter | Print the stem and layer it on the selected clip's track at bar 1 |
| Stem | Cmd/Ctrl Alt Enter | Export the instrument before track inserts, fader, pan or sends |
| Mix | Cmd/Ctrl Shift Enter | Export the full arrangement, including the instrument and mixer effects |

Each WAV gets its own filename under `renders/`. Exporting a stem or mix
leaves the project revision alone. **Add audio** keeps the silent MIDI
lane and makes one undoable audio edit. The track's effects run once.
Mute or undo an earlier print before layering another take unless you
want to hear both. The editor checks the file identity, project revision
and destination before placement. If the render clips, reduce the gain
in the instrument before trying again. No recording offset is applied.

The same [CLI printing options](print-lane.md) work without an audio device.
See [controller support](midi-expression.md#rehearse-recorded-expression)
for sustain, pressure, modulation and pitch bend.

### Freeze an instrument part

Select an arrangement clip and a sound before opening Plug-ins. Choose an
instrument and set its controls. **Lane** sends only the selected sound's
notes in that clip. **Pattern** sends every note in the clip to the same
instrument. Both include all pages of the pattern. A plug-in with stereo
and note inputs can also process the selected **Sample**.

Choose **Preview** to hear just the rendered part, before the track mixer
and effects. Choose **Freeze clip** to keep that exact take. Changing the
input, class, loaded state or a control discards the take. You can also freeze directly
without previewing, even with no audio device.

Freeze creates a project sample and an independent pattern. Only the
selected clip switches to it. Its position, track, mute state and mixer
routing stay intact. Lane freeze keeps the other lanes in the new pattern.
A single note at tick zero plays the new WAV at its original pitch. The
original pattern and linked copies remain editable. One Undo restores the
clip and removes the sample and pattern from the project. Sig retains the
audio for Redo. The frozen recording has a fixed duration if you change
the project tempo later.

| Keyboard | Action |
| --- | --- |
| Tab | Switch between files and controls |
| Up / Down, Page Up / Down, Home / End | Move in the focused list |
| Cmd/Ctrl Left / Right | Open previous or next class |
| Cmd/Ctrl O / S | Load trusted state or save to a new file |
| Left / Right | Move one step, or 1% for continuous parameters |
| Shift Left / Right | Move a continuous parameter by 0.1% |
| Enter | Open the selected file or edit the selected value |
| Delete | Restore the parameter default |
| Space | Preview from controls with an empty parameter filter |
| Cmd/Ctrl 1, 2, 3, 4 | Choose Sample, Note, Lane or Pattern when available |
| Cmd/Ctrl 5, 6, 7 | Track solo, track in mix or MIDI lane in song |
| Cmd/Ctrl L | Start or stop listening in mix or song mode, otherwise play an instrument live |
| Cmd/Ctrl B | While listening, mute the scheduled instrument or bypass the track effect |
| Cmd/Ctrl Enter | Add a sample, freeze the selected clip or add audio from Song |
| Cmd/Ctrl R | Rescan the catalog and discard current controls |
| Esc | Cancel the active edit or job, otherwise close |

The editor looks for `sig` (`sig.exe` on Windows) beside the running editor
executable, including inside a macOS bundle. Set `SIG_CLI` to an absolute path
to select another trusted build. Add a folder to the system locations with
`sig settings set plugin_folder /path/to/plug-ins` and refresh the list.
To browse only one directory, set `SIG_PLUGIN_DIR` to its absolute path.
An explicit directory in `sig plugin list DIRECTORY` takes precedence over
both. See [User settings](commands.md#user-settings). Projects cannot change
these locations or designate an executable.

One background worker handles discovery or a child process. Inspection and
state operations time out after 30 seconds, rendering after 120. The editor accepts
up to 8 MiB of response JSON. It copies input from the project's assets
directory into a temporary folder, validates the rendered WAV and checks the
project revision before importing. A failed import or preview leaves the
project unchanged. Temporary output is discarded after use or cancellation.

## At the command line

List filesystem entries without executing them. Use the actual path from the
listing for inspection. An optional directory limits the search.

```sh
sig plugin list --json
sig plugin list /path/to/plug-ins
sig vst3 inspect /path/to/Effect.vst3 --json
sig clap inspect /path/to/Synth.clap --json
```

Inspection defaults to the first audio class in a VST3 module or the first
CLAP descriptor. The reply lists class IDs and the chosen class's input
types and controls. Pass `--plugin-id ID` to inspect or render a particular
class. VST3 IDs are 32 hexadecimal digits. CLAP IDs are case sensitive.

For an effect, use a mono or stereo PCM WAV. Mono feeds both channels.
Choose a new destination. Substitute the decimal parameter IDs and values
reported by your plug-in for the example settings.

```sh
sig vst3 bounce /path/to/Effect.vst3 dry.wav --set 17=0.4,38=1 --output wet.wav
sig sample import wet.wav --id processed --project Song.sigproj
```

VST3 controls are normalized from 0 to 1. CLAP controls use their published
ranges. Inspect reports the current value, default, minimum, maximum,
writability and step. A continuous control has a zero step. Submit up to 512
distinct writable IDs in one comma-separated `--set` argument.

For an instrument, pass up to 32,768 notes with `--notes`. Each event uses
`KEY:VELOCITY:START_MS:DURATION_MS` with integer fields, key 0–127, velocity
1–127, start time from zero and positive duration. Times are absolute,
rounded to the nearest frame. Notes use the first input port and MIDI
channel 1. At a shared boundary note-offs precede note-ons. The default
instrument rate is 48,000 Hz. WAV processing preserves the source rate.
Use [a score file](#freeze-from-the-cli) for long parts that exceed your
operating system's command-line length limit.

```sh
sig clap bounce /path/to/Synth.clap --notes 60:100:0:400,67:80:400:350 --rate 48000 --output phrase.wav --json
```

Both formats accept `--json`. A successful bounce reports the class, sample
rate, input and output lengths, compensated latency, tail length and cap
status, peak level and clipped frame count. Output is stereo integer PCM16
without dither. Sig rejects non-finite audio and never replaces an existing
destination. It accepts 8,000–192,000 Hz, up to 16 MiB of input audio and
10 minutes of rendered audio including tails. Sig checks latency and tail
length again after processing the first block of real input. It keeps
that block, trims the reported latency and flushes the end of the signal.
If either value changes in a later block, the bounce fails and leaves no
new WAV. Reported latency above ten seconds is rejected. Reported tails
are capped at ten seconds. Project samples and desktop previews are
limited to 16 MiB even when a standalone CLI bounce is longer.

On macOS, use `sig au list`, `sig au inspect MFR SUB` and
`sig au bounce MFR SUB dry.wav --output wet.wav` for stereo Audio Unit
effects. Use the manufacturer and subtype from the registry listing.

### Print a track or bus through an effect

To keep a reversible effect at the start of a mixer channel, use
[Print source](desktop-print.md) or [`--print-effect`](commands.md#print-a-channel-effect).
For a separate file with the mixer already applied, use the steps below.

Choose a saved mixer row by ID and name a trusted stereo effect. Use the
revision reported by `inspect`. This command renders a new WAV without
editing, soloing or replacing any part of the project.

```sh
sig --project Song.sigproj inspect --json
sig clap bounce ./Effect.clap --project Song.sigproj --track drums --expected-revision 3 --output drums.wav
sig vst3 bounce ./Effect.vst3 --project Song.sigproj --track room --expected-revision 3 --preset wide --output room.wav --json
sig clap bounce ./Effect.clap --project Song.sigproj --track drums --expected-revision 3 --in-mix --output mix.wav --json
```

The post-fader signal includes the row’s own clips, incoming buses and
sends, native inserts and automated gain and pan. Delay compensation keeps
parallel paths aligned. The tap comes before the selected row’s output
levels, downstream processing and master effects. A return can carry audio
even with no clips of its own. Saved mute and solo settings apply. A silent
connected row is valid. A muted row or one without an active path to Master
is rejected.

By default you hear just the processed row. Add `--in-mix` to hear it in
the full stereo mix. The processed signal replaces that row after its fader,
feeding every original output and send at the saved levels. Downstream buses
and Master process the result alongside the other tracks. The original row
does not play a second time. This affects only the exported WAV.

Sig streams stereo floats directly into the effect, preserving headroom
until the final PCM16 conversion. Choose `--rate HZ` or use the 48 kHz
default. Processing starts at frame zero with the project tempo and meter.
The input spans the full pre-master mix, including natural tails. The
external effect adds its own tail. The same ten-minute output limit
applies. The 16 MiB source WAV limit applies only to direct WAV input.
Use the [project’s normal media limits](audio.md#files-analysis-and-limits)
for track sources.

`--track` requires both `--project` and `--expected-revision`. It replaces
the WAV, score or note input. You can still use `--plugin-id`, `--set` and
one of `--state` or `--preset`. Sig reads the preset and track from the
same revision. It checks the manifest again before publishing. If the
project changed, refresh the revision and review your selection before
retrying. JSON adds `track`, `tap` (`post-fader`) and the source `revision`.
`latency_frames` and `tail_frames` describe the external effect.

For `--in-mix` the reply also includes `in_mix: true`, `mix_latency_frames`
and `mix_tail_frames`. Sig trims the effect latency before returning audio
to the mixer and trims the mix latency before writing audio. The WAV length
in frames is `input_frames + tail_frames + mix_tail_frames`. The last term
allows downstream effects to decay after the last possible wet sample. Even
a unity effect can leave extra silence at the end. Peak and clipping refer
to the completed mix. This local command does not grant MCP clients
permission to run plug-ins.

### Save and restore an instance

Substitute your plug-in's real parameter IDs. Each export creates a new
file. You can derive a variation from a saved sound without changing it.

```sh
sig vst3 save-state /path/to/Effect.vst3 --set 17=0.4 --output soft.sigstate --json
sig vst3 inspect /path/to/Effect.vst3 --state soft.sigstate
sig vst3 save-state /path/to/Effect.vst3 --state soft.sigstate --set 17=0.8 --output bright.sigstate
sig vst3 bounce /path/to/Effect.vst3 dry.wav --state bright.sigstate --output bright.wav
```

The same flags work with `sig clap`, including on instrument bounces with
`--notes` or `--score`. You always choose the plug-in binary. The CLI uses
the saved class if you omit `--plugin-id`. A conflicting class or format
fails. Explicit `--set` values override saved controls. Sig validates up to
512 combined writable controls against the restored instance.

The binary `SIGINST1` container stores the class ID, controls and up to
8 MiB of native state. A checksum detects accidental damage. The host
captures inactive CLAP state or the VST3 component and optional controller
state. It stores parameter changes separately so saving never needs an
extra audio block. Inspect and save report `state_kind` and
`state_controls` in JSON. Save also reports `component_bytes` and
`controller_bytes`. If the plug-in lacks native state, `state_kind` is
`parameters` and Sig saves all writable controls, up to 512. This fallback
cannot preserve unpublished settings. A failed native save is an error.
See Steinberg's [persistence sequence](https://steinbergmedia.github.io/vst3_dev_portal/pages/FAQ/Persistence.html)
and [IBStream interface](https://steinbergmedia.github.io/vst3_doc/base/classSteinberg_1_1IBStream.html).

## Project presets

Keep several sounds from one plug-in with a song. Select **Save preset**
in Plug-ins or press **Cmd/Ctrl+Shift+S**. Name the sound, change its track
with the arrows and press Enter. On a live instrument, **Stop & save**
stops playback and captures that running instance. Immediate replay uses
the captured settings. If the project lock is busy, press Enter when it
clears to retry the same bytes. Esc cancels the form. A parameter-only
save is marked in the confirmation.

Open **Presets** with **Cmd/Ctrl+P**. Search by name, track, format,
class or ID. Tab switches between files and presets. Enter on a file
returns focus to the preset list. Check the displayed module path and
class, then choose **Load preset** or press Enter on a preset. For a file
that has yet to be inspected, confirm with **Trust & load**. The worker
checks the project snapshot and asset before starting a child. After
inspection it checks that the project still matches. If a module has
multiple classes, the saved class is used. Failure keeps the previous
controls.

### Link a preset to a MIDI sound

Select a MIDI-only sound and open Plug-ins. Save a preset as above or
choose one in **Presets**. Click **Link** or press **Cmd/Ctrl+J** with
the preset list focused. The link icon marks the saved choice. Select
another preset and link it to replace the choice in one undo step.
**Unlink** or the same shortcut on the linked row clears the choice.
Unlink a preset from all sounds before removing it.

The link follows the sound across patterns and template copies. Click
its name in **Source** to return to that preset. Choose a matching
module, check its path and load the preset to [listen in the song](#listen-to-a-midi-lane-in-the-song).
A link remembers the preset ID. It never authorizes native code, stores
a module path or adds sound to normal transport. [Freeze the lane](desktop-freeze.md)
to play the linked sound without the plug-in. Use **Add audio** for an
independent recording you can cut or move.

F2 changes the name and track in a single undo step. Cycle past the
first track for **Unassigned**. Delete opens a confirmation. Removing
a preset leaves the state bytes available to undo. Browse, edit and
remove work even when the original plug-in is missing.

For the CLI, start with a `.sigstate` file from the editor or `save-state`.
The example assumes the current project has a track with ID `piano`.

```sh
sig preset import ../Keys.sigstate --id warm --name "Warm piano" --track piano
sig preset list --track piano
sig preset rename warm "Late piano"
sig preset detach warm
sig preset assign warm piano
sig preset export warm --output ../Late.sigstate
sig template save "Late session" --setup-only
```

To recall directly, pass a specific trusted module path, preset ID and
project. The host checks the stored format, digest and class before it
loads the module. Add `--expected-revision N` to guard the read. The
optional `--plugin-id` must agree with the saved class. `--preset` and
`--state` are mutually exclusive.

```sh
sig clap inspect /path/to/Keys.clap --project Song.sigproj --preset warm
sig clap bounce /path/to/Keys.clap --project Song.sigproj --preset warm --notes 60:90:0:300 --output check.wav
```

Both formats accept these options for inspect, bounce and save-state.
An import copies the checked state into the bundle. To update the sound,
use `sig preset import ../Take2.sigstate --id warm --replace --expected-revision N`
with the current revision. Omitted track and name keep their current
values. Use `sig preset remove warm` to drop the reference. Undo can
restore the previous state. Export always creates a new file.

Importing and managing these references never runs a module. A track
association is a recall hint. Playback still uses samples and native
processing until you explicitly open a plug-in. [Templates](templates.md)
carry the sounds, including their track associations, independently of the
source project. Install the corresponding trusted plug-in and any external
libraries separately. State can contain private settings and paths. Only
load state from a source you trust.

### Freeze from the CLI

This example starts with an unedited `sig studio Song` project. Substitute
the trusted instrument path and use the revision returned by the score
export. The commands keep the native module separate from project access.

```sh
sig --project Song.sigproj sample score call-5 --sample pluck --output part.json --json
sig vst3 bounce /path/to/Synth.vst3 --score part.json --output part.wav --json
sig --project Song.sigproj sample freeze call-5 part.wav --sample pluck --id take --expected-revision 1
sig --project Song.sigproj undo
```

Replace `--sample pluck` with `--whole-pattern` in both project commands to
render every lane. A version 2 JSON score contains `version`, `revision`,
`clip`, `sample`, `whole_pattern`, `tempo_milli`, `meter`, `start_tick`, `length`
and `notes`. The meter is the starting signature, for example
`{"numerator":7,"denominator":8}`. Version 1 scores omit the meter and
still bounce in 4/4. Version 3 adds `tempo_points`. Version 4 includes
`meter_points` and, if the tempo changes, `tempo_points` too. Each list
holds up to 4,096 changes in ascending project tick order, including
changes before the clip. A meter change contains `tick`, `numerator`
and `denominator`. A tempo change contains `tick` and `tempo_milli`.

Each note has a clip-relative tick, duration, key and velocity.
The score uses 960 ticks per quarter, 1–32,768 notes and at most 4 MiB.
It contains no paths or plug-in settings. Audio clips have no instrument
score. Their sample triggers represent recorded audio.
One-shots get a 240-tick gate shortened at the pattern end. Held notes keep
their original gates. Sig rounds absolute note boundaries to sample frames
at the requested rate. Leading and trailing rests stay in the WAV.

Both `--score` and `--notes` allow 512 note events at one sample frame,
counting releases and attacks together. A chord of 256 notes can end on
the same frame the next 256 begin. Sig rejects denser groups before
loading a plug-in and reports the zero-based frame. Spread the attacks
or releases across adjacent frames to render the part. The offline host
sorts up to 65,536 events once and shortens processing blocks as needed
to keep simultaneous events together in its fixed event buffers. Live
instrument limits stay unchanged.

The local API methods `clip_score` and `clip_freeze` accept the same fields
as the project commands, using `whole_pattern` and `expected_revision`.
Pass `output` for export or `path` for the rendered WAV. Freeze requires a
revision and an ID unused by samples and patterns. It accepts stereo PCM16
covering the clip plus up to ten seconds of tail within 16 MiB. The caller
chooses the WAV, so match the clip, lane and revision to the bounce report.
The API checks the audio format and length, and cannot establish which
instrument or notes produced it. Audio import and clip reassignment share
one revision and history entry under the project writer lock. Freeze keeps
the source pattern for other clips. The replacement needs one new trigger
and a copy of each note on unselected lanes within the 32,768-note project
limit. A score can still be rendered to a separate WAV when the project
has no room for a freeze. If the project has changed, export a fresh score
before trying again.

## Compatibility and verification

- The native hosts process offline in blocks of up to 1,024 frames with
  planar float32 stereo. A fresh instance starts from the plug-in's initial
  state unless you explicitly restore a Sig snapshot. Sig sends control
  values before processing or at sample zero. Third-party preset file
  import, plug-in parameter automation, live inserts and sidechain routing
  are unsupported.
- **Open editor** uses the [SDL native window properties](https://wiki.libsdl.org/SDL3/SDL_GetWindowProperties)
  for a macOS NSView, Windows HWND or X11 parent on Linux. Linux needs
  X11 or XWayland. Floating-only and native Wayland views are unsupported.
  The plug-in controls the size, up to 8,192 units per dimension. The
  worker runs an inactive instance and never processes a block. Plug-ins
  that need active audio to update their window may behave differently.
- The worker implements embedded [CLAP GUI](https://github.com/free-audio/clap/blob/main/include/clap/ext/gui.h)
  and [parameter flush](https://github.com/free-audio/clap/blob/main/include/clap/ext/params.h),
  plus VST3 [IPlugView and IPlugFrame](https://github.com/steinbergmedia/vst3_pluginterfaces/blob/master/gui/iplugview.h),
  [display scaling](https://github.com/steinbergmedia/vst3_pluginterfaces/blob/master/gui/iplugviewcontentscalesupport.h)
  and [controller gestures](https://github.com/steinbergmedia/vst3_pluginterfaces/blob/master/vst/ivsteditcontroller.h).
  Explicit overrides and changed parameters share the 512-control limit.
  A structural restart, ambiguous CLAP ID or mismatched class aborts the
  operation. The window loop supports up to 64 [CLAP timers](https://github.com/free-audio/clap/blob/main/include/clap/ext/timer-support.h)
  and on Linux up to 64 [CLAP file descriptors](https://github.com/free-audio/clap/blob/main/include/clap/ext/posix-fd-support.h)
  or VST3 IRunLoop handlers and 64 timers. See [interface licenses](../THIRD_PARTY.md).
- CLAP uses one stereo output and zero or one stereo input. Sig prefers
  native CLAP notes on the first note input and falls back to MIDI 1.0
  note-on and note-off messages when supported. MIDI 1.0 cannot distinguish
  overlapping instances of the same key on one channel. VST3 uses the first stereo
  main output, optional main input and first event input. Other buses are
  inactive. Both hosts send the score tempo, time signature, absolute
  position and start of the current bar. Musical positions count quarter
  notes from the start of the project, so a bar of 7/8 spans 3.5 quarters.
  Each time signature change starts a new bar and can shorten the previous
  one. Both hosts report the actual downbeat position even after a pickup.
  CLAP also receives a zero-based bar number. Standalone notes and WAV
  bounces start at zero in 4/4 at 120 BPM. A plug-in requiring
  additional host services, messages, UI or a loaded library may fail or
  produce silence. Compatibility with Kontakt has not been tested.
- macOS uses bundles. Linux and Windows support architecture-specific VST3
  bundles and explicit shared libraries. The CLI type-checks for x86-64 Linux
  and Windows. Local fixtures ran on Apple silicon macOS. The Windows x64
  CLI also passed CLAP and VST3 state, note and effect tests in Wine 11.0
  on x86-64 Linux. See the [Windows test procedure](windows.md#optional-plug-in-smoke-test).
  Native Windows devices and installed third-party plug-ins remain unverified.
- Run `python3 tests/pluginhost.py build/sig --desktop` in the development
  environment to build temporary test modules and exercise inspection,
  class selection, parameter changes, independent state snapshots,
  live capture and reload of a hidden sound change in both formats,
  corrupt files, exact stereo and note output,
  publication failure, temporary preview, sample import, clip freeze,
  stale edits, portable reload and undo. The clip test checks every sample
  against the expected note gates at 106 BPM and 32 kHz. A second test
  checks all 40,960 stereo frames of 32,768 shuffled and overlapping notes
  in 7/8 at 400 BPM and 8 kHz, plus simultaneous event and file limits.
  On an Apple M4 Max running macOS, the optimized CLI rendered that
  1,927,070-byte score in a median 25.0 ms for CLAP and 26.5 ms for VST3
  across five runs after two warmups. Each timed invocation included
  startup, fixture loading, JSON parsing, scheduling and WAV publication.
  These synthetic timings say little about third-party DSP costs.
  The desktop test passes selected paths directly to the dialog handler.
  Its isolated editor fixtures use dummy video and, on macOS, a detached
  NSView. They exercise resize, timers, local pipe callbacks, discard,
  native save failure, timeout, teardown failure, repeat editing and
  handoff to the live worker. They do not verify visible window behavior,
  plug-in drawing or compatibility with installed third-party editors.
  `odin test tests/vst3host` checks layout, class ID byte order and stream bounds.
- A separate local C++ probe used Steinberg's
  [3.8.1 interfaces at 4f547e8](https://github.com/steinbergmedia/vst3_pluginterfaces/tree/4f547e8e102b47de4a8b8aaf343c73b700786372).
  On arm64 macOS it verified structure sizes and offsets, and a test module
  built against those headers passed class discovery, normalized parameter
  delivery, a 2,051-frame stereo render and a 2,688-frame timed-note render.
  The probe used a combined component and controller. The Odin fixture also
  exercises a separate controller and inactive auxiliary audio output.
  The SDK is unnecessary for the build. See
  [Steinberg's licensing information](https://www.steinberg.net/developers/vstsdk/)
  and the [MIT notice](../src/vst3host/LICENSE.txt).

### Optional third-party check on Apple silicon

After building the CLI, run `python3 tests/pluginhost_real.py build/sig` from
the checkout. This explicitly runs third-party code. Nix may fetch or build
the `dexed` and `nebula-de-esser` packages from the pinned input. The test
uses `sandbox-exec` with a temporary home and network access denied for
the CLI and plug-ins. It uses only those package paths, a generated note
and stereo impulses. It opens no editor or playback device.

The test compares repeated bounces, direct controls, saved state, preset
export and project recall at 48 kHz. On Apple silicon, Dexed 1.0.1 produced
identical PCM across its CLAP and VST3 builds before and after a cutoff
change. Nebula De-Esser 3.4.0 VST3 reported 512 frames of latency after its
first block. The test checks both ends of the compensated main output,
including a 511-frame input. A second check compares four impulses in a
500-frame WAV and a post-fader track, both with and without a project
preset. Nebula’s Filter Solo mode can bypass the delay while still
reporting it.

For the live effect comparison, run
`python3 tests/pluginhost_real.py build/sig --listen`. This adds the
built-in hyperhouse project and checks every sample of the 128-frame
Listen path against an offline mix and a bypass reference. It times
processing without the worker queue or hardware. See
[measurements](performance.md#track-effect-auditions).
