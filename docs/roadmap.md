# Roadmap

Sig is an offline workstation with one musical command system for people
and programs. Keep every new edit undoable, scriptable and testable without
a device. Protect the real-time path and measure release builds.

## Working today

- [CLI and MCP](agent-protocol.md) share typed transactions, revision
  checks, preview renders, [loudness](loudness.md), paged history,
  musical diffs and undo. The CLI can [watch saved revisions](commands.md). The portable
  [project format](project-format.md) has finite resource limits.
- [Desktop](desktop.md) resumes a recent song or opens a blank Sketchpad.
  [Set or tap a tempo](desktop.md#tempo-map), drag changes on the ruler
  or exchange a MIDI conductor track. Set [mixed signatures and pickups](desktop.md#time-signature).
  Click, count-in, waveform editing,
  capture, automation and renders use the same [clock](tempo.md).
  Play electric keys on a typing keyboard or MIDI controller, draw the
  first note, or import one MIDI part into its own track. Edit the pedal,
  pitch wheel, modulation and channel pressure [in the piano roll](desktop.md#velocity-and-midi-controllers).
  Arranged Keys plays sustain and pitch bend. Scroll the
  arrangement, piano roll, mixer strips and sends with a trackpad.
  A step sequencer, sample library and configurable shortcuts share
  the same workspace.
  [Lua](configuration.md) composes native panels. Live transport uses local
  IPC. Headless writers commit to disk under a project lock.
- [Record](inputs.md) mono or stereo to disk, import [audio tracks](linear.md),
  count in with the project meter, adjust placement by sample frames
  and edit source frames in the waveform without changing the WAV.
  [Measure recording offset](inputs.md#measure-a-cable-loopback) offline.
  [Choose a take](commands.md#comp-recorded-takes) for a phrase from up to
  32 tracks, audition other takes or blend the edges.
  [Templates](templates.md) can capture a whole song or its starting setup.
  Mixing includes [buses and parallel levels](audio-effects.md), native
  compression, convolution, limiting and delay compensation on parallel
  paths. Draw [fader and pan curves](automation-editor.md), audition a
  temporary override, or splice points via the CLI or MCP. Third-party [plug-ins](plugins.md)
  can render in separate processes. One CLAP or VST3 instrument can play
  through a mixer track, respond to [wheel and pressure changes](midi-expression.md),
  [record audio and MIDI](plugins.md#record-an-instrument),
  save a project preset and freeze a clip into the project. [Song mode](plugins.md#listen-to-a-midi-lane-in-the-song)
  rehearses one MIDI sound on a track against its backing. Print the
  instrument stem, place it on the timeline or render a full mix.
  [Freeze the lane](desktop-freeze.md) to share its sound without sharing
  the plug-in. The MIDI and mixer stay editable.
  [Listen through a CLAP or VST3 effect](track-print.md), adjust it
  during a pass, compare with aligned bypass and print a channel or mix.
  [Commit an effect before the inserts](desktop-print.md) with the original
  source available for bypass and the fader, native inserts and sends live.
  Open supported native editors in separate processes. Project presets
  survive template copies and remain inert until explicitly recalled.

See the [platform matrix](development.md#verification-matrix) and
[measurements](performance.md). The editor and plug-in paths remain
experimental. Null audio and software snapshots cover deterministic cases.
Professional device reliability needs sustained tests on real systems.

## Next acceptance gates

1. **Playback and input.** Measure arrival jitter, underruns, input timing
   and physical loopback at 64, 128 and 256 frames. Exercise sustained
   swaps, abrupt stops, short loops, controller disconnects and silent
   tails. Compare with offline blocks. Instrument allocation and lock
   attempts. Start with 48 kHz and validate a second live rate before
   exposing rate selection.
2. **Native platforms.** Keep [Windows hosted checks](windows.md) green and
   exercise consumer Windows 10 and 11 with real controllers and devices.
   Check Linux display scaling, input and MIDI hotplug. Measure visible
   frame delivery and pointer latency on Apple silicon.
3. **Interactive editing.** Extend the guarded edit worker to external
   reload and specialized imports. Measure visible response, queued
   gesture latency and actual block adoption alongside the existing
   [10,000-note publication test](performance.md#ui-occupancy-during-a-save).
   Keep draft rollback, undo and audio results exact.
4. **Linear audio and composition.** Validate physical overdub placement
   with count-in. Test long projects with multiple short pickups, tempo
   changes, comp edits, save, reload and undo. Extend the pattern grid to
   optionally follow each arrangement downbeat across multiple signatures. Test automation and
   different workflows with musicians.
5. **Live processors.** Extend reversible source prints to streaming
   inserts. Preserve the original on missing modules or worker failure.
   Support latency changes during playback, bypass across loops and long
   tails. Verify automatic state recall and MIDI timing before enabling
   persistent live inserts. Test each format
   separately. Keep the scalar reference and document numerical budgets.
6. **Agent sessions.** Extend transport with bounded change notifications,
   progress and cancellation. A slow or disconnected client must never
   stall playback. Prove safe reconnect and conflict handling across
   desktop, CLI and MCP operations.
7. **Experimentation.** Extend musical diffs to named snapshots, branches
   and selective merges. Verify independent edits, A/B playback and portable
   recovery on projects containing shared samples.

Long-range workloads include 100k and 1M notes, deep and wide graphs and
large sample sets. A 10× target needs comparable source material, timing,
audio quality and a measured external baseline. No such comparison has
been made.
