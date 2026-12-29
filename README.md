# Sig

Sig is a native, offline music workstation written in Odin. Record audio,
play a MIDI controller, edit a take by source frame or build an arrangement
from reusable patterns. The desktop, CLI and MCP server use the same project,
edits and undo history. Editing and rendering also work without a device.

![Sig showing the Motion session, sample waveforms, spectrum, arrangement, piano roll and note velocities](docs/images/studio.png)

## Get Sig

Choose a [release preview](https://github.com/phongndo/sig/releases) for
your computer. Keep the extracted files together. The preview is
experimental. Back up important projects before opening them.

| Platform | Start the editor |
| --- | --- |
| [Windows 10 or 11 x64](docs/windows.md) | Extract the ZIP and open **sig-editor.exe**. The binaries are unsigned. |
| [macOS 14+ on Apple silicon](docs/macos.md) | Extract **Sig.app**. It is ad hoc signed and has no notarization. |
| [Linux x64 with glibc 2.38+](docs/linux.md) | Extract the tarball and run `./sig-editor` in the folder. |

## Play a session

On first launch the editor opens a blank **Sketchpad**. Press **K** to
play the built-in keyboard or drop a MIDI file on the timeline. Sig
remembers the last project you opened. Use **Cmd/Ctrl+Alt+O** to search
recent projects. Change this startup behavior in **Settings → Locations**.

To explore the demo from a source checkout with [Nix](docs/development.md), run

```sh
nix develop
just studio
```

Press **Space**. Select a clip to edit it, then press **1** for the
sequencer, **2** for the piano roll or **3** for the mixer. Click a sound
to hear it. Enable **Keys** with K and play the Z and Q rows. **Keep take**
adds your last phrase as a separate track. Edits save immediately.
**Export** writes a new stereo WAV under the project's `renders/` directory.
Search commands with **Cmd/Ctrl+K**. Click **BPM** to [tap a tempo or
add a tempo change](docs/desktop.md#tempo-map) at the playhead.
Right-click the signature next to BPM to [begin a new bar](docs/desktop.md#time-signature)
at the playhead. A change in the middle of a bar creates a pickup.
For a faster or instant mouse wheel, choose **Settings → Editing →
[Mouse wheel glide](docs/desktop.md#navigating-by-mouse-or-trackpad)**.
Precise trackpads keep the system’s own momentum.

- **Play from a blank project** with **Cmd/Ctrl+N**, then **K** or a MIDI
  keyboard. [Electric keys](docs/native-keys.md) are built in. Draw a note
  or click a step to create the first part, or drop in a MIDI file to
  inherit its tempo and time signature maps.
- **Bend a note** in the piano roll. With Keys mode off, press **V**,
  choose [Pitch bend](docs/desktop.md#velocity-and-midi-controllers)
  and draw a point. Electric keys follow the wheel up to two semitones
  each way. Double-click a point to center it.
- **Play a MIDI part through a plug-in.** Select a MIDI-only sound and clip.
  Open a trusted CLAP or VST3 instrument, then choose
  [Song](docs/plugins.md#listen-to-a-midi-lane-in-the-song). **Cmd/Ctrl+L**
  listens with the backing tracks. Stop and choose **Add audio** to keep
  the take on the timeline with the original notes intact. You can
  [link a preset](docs/plugins.md#link-a-preset-to-a-midi-sound) to
  the sound for later recall. To share the project with someone who
  doesn’t have that instrument, [freeze the lane](docs/desktop-freeze.md)
  in Song with **Cmd/Ctrl+Shift+F**. Your collaborator can press Space,
  hear the instrument through the mixer and still edit the notes.
- **Record** with **Cmd/Ctrl+R**. Right-click the record icon to [choose
  an input](docs/inputs.md). Select the meter next to BPM and set a one-
  or two-bar count-in under Recording. **Cmd/Ctrl+Shift+C** toggles the
  [click](docs/click.md).
- **Edit** by dropping audio or MIDI on the timeline. Hold Shift to snap
  the guide to your clip grid. Hold Option or Alt to layer audio on an
  existing track or import muted MIDI for editing. Drag to seek,
  [split at the playhead](docs/linear.md) with **Cmd/Ctrl+Shift+X**, trim
  the edges and pull the top handles inward for fades.
- **Mix** by routing a strip to a bus, adding parallel sends and adjusting
  each level. Use **I** in Mixer to add a [compressor, convolver or
  limiter](docs/audio-effects.md).
- **Measure** the [saved mix](docs/loudness.md) with **Cmd/Ctrl+Shift+M**.
  Hover to check a passage, drag the curve to hear it or jump to its peak.
- **Play** a trusted [CLAP or VST3 instrument](docs/plugins.md) live through
  a selected mixer strip. In Play live, press **Cmd/Ctrl+R** to
  [record its audio and notes](docs/plugins.md#record-an-instrument).
  Try [pitch bend, modulation and pressure](docs/midi-expression.md) on
  a compatible plug-in.
  Save [presets](docs/plugins.md#project-presets)
  with the song, recall them with **Cmd/Ctrl+P** inside Plug-ins or freeze
  the result to audio.
- **Process a track or bus** with **Cmd/Ctrl+Alt+P** from Mixer. Open a
  trusted effect, choose [Track → In mix](docs/track-print.md) and press
  **Cmd/Ctrl+L** to listen. Adjust parameters, compare with **Cmd/Ctrl+B**
  and print the result to a new WAV. To keep an effect before a track's
  inserts and sends, use [Print source](docs/desktop-print.md).

`just studio` creates or reopens `Afterglow.sigproj` in this directory.
Choose **New with these sounds** to start with this kit or **New project**
for an empty session. For your own [recording](docs/reference.md), press
**Cmd/Ctrl+Shift+O** and choose a local WAV, MP3 or FLAC. Drag through a
long waveform to seek. Press **Cmd/Ctrl+0** to fit the arrangement.

Save a [template](docs/templates.md) with **Cmd/Ctrl+Shift+S**. Choose
**Setup only** for a new song with your sounds, routing and effects in place.
Open the template browser with **Cmd/Ctrl+Shift+N**.

On macOS, run `just app` then open `build/Sig.app`. Without a path the
app uses a separate example under `~/Music/Sig`. Both this developer
build and `result/Applications/Sig.app` depend on their local Nix closure.

## Use it headlessly

```sh
nix build
nix flake check
export PATH="$PWD/result/bin:$PATH"

sig new demo-headless
sig fixture pulse.wav
(
  cd demo-headless.sigproj
  sig inspect --json
  sig track add drums
  sig pattern create intro --bars 4
  sig sample import ../pulse.wav --id pulse
  sig apply --dry-run ../examples/edits.json
  sig apply ../examples/edits.json
  sig inspect --pattern intro
  sig render --output renders/mix.wav
  sig analyze peaks
  sig analyze loudness
  sig diff undo
  sig undo
  sig redo
)
```

For automation, use `sig --project demo-headless.sigproj inspect --json`.
Start the stdio server with `sig mcp --project demo-headless.sigproj`.
Run `sig --help` or `sig schema --json` for the installed control surface.

## Make a workspace

After `just build` and `just editor` in the development shell, try the
example on a fresh project. The profile preview leaves personal settings
alone. Musical edits still save.

```sh
build/sig config check examples/config.lua
build/sig studio Sketch
build/sig-editor Sketch.sigproj --config examples/config.lua
```

Read [the Lua guide](docs/configuration.md) to make a panel or change a
binding. Use `just watch Sketch.sigproj` for a native development preview
that rebuilds on source changes.

## Scope

This preview supports [gain and pan automation](docs/automation-editor.md),
tempo changes and mixed time signatures. Saving writes
[format 18](docs/project-format.md). Keep an original copy if you need
to return to an older release. Audio takes have a
[ten-minute limit and memory budget](docs/recording-capacity.md).
Input timing still depends on device latency. Native track and master effects
run during playback and rendering. External effects can be auditioned
and [printed into a project](docs/plugins.md). Persistent third-party inserts
and automatic plug-in recall remain open work. See the [verification matrix](docs/development.md#verification-matrix)
for what has run on each platform.

Sig's source is [MIT licensed](LICENSE). See [third-party notices](THIRD_PARTY.md)
and the licenses supplied with each distribution.

- [Editor](docs/desktop.md) · [Shortcuts](docs/shortcuts.md) · [MIDI and shared samples](docs/control.md)
- [Commands](docs/commands.md) · [MCP](docs/agent-protocol.md) · [Design evidence](docs/decisions/002-workflows.md)
- [Routing](docs/commands.md#route-a-track-to-multiple-outputs) · [Native effects](docs/audio-effects.md) · [Plug-ins](docs/plugins.md)
- [Project files](docs/project-format.md) · [Audio contracts](docs/audio.md)
- [Development](docs/development.md) · [Windows](docs/windows.md) · [Architecture](docs/architecture.md) ·
  [Measurements](docs/performance.md) · [Roadmap](docs/roadmap.md)
