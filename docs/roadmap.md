# Roadmap

Sig is an offline workstation with one musical command system for people
and programs. Keep every new edit undoable, scriptable and testable without
a device. Protect the real-time path and measure release builds.

## Working today

- [CLI and MCP](agent-protocol.md) share typed transactions, revision
  checks, preview renders, measurements and undo. The portable
  [project format](project-format.md) has finite resource limits.
- [Desktop](desktop.md) has arrangement clips, steps, a piano roll, MIDI
  input, capture, library, keyboard shortcuts and configurable workspaces.
  [Lua](configuration.md) composes native panels. Live transport uses local
  IPC. Headless writers commit to disk under a project lock.
- [Record](inputs.md) mono or stereo to disk, import [audio tracks](linear.md),
  split by source frame and trim or fade the edges without changing the WAV.
  [Templates](templates.md) can capture a whole song or its starting setup.
  Mixing includes [buses and parallel levels](audio-effects.md), native
  compression, convolution and limiting. Third-party [plug-ins](plugins.md)
  can render in separate processes. One CLAP or VST3 instrument can play
  through a mixer track and be frozen into the project.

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
2. **Native platforms.** Run the [Windows suite](windows.md) on real
   x64 Windows, including NTFS, named pipes, visible menus and devices.
   Check Linux display scaling, input and MIDI hotplug. Measure visible
   frame delivery and pointer latency on Apple silicon.
3. **Interactive editing.** Move file work and compilation off the UI
   thread. Keep pending work bounded, preserve order and reject stale
   edits. Measure click to publication on the 10k fixture at history
   depths 0, 8 and 16. Keep draft rollback, undo and audio results exact.
4. **Linear audio and composition.** Support count-in and latency
   alignment for overdubs. Add meter and tempo changes. Preserve musical
   positions for notes and source frames for recordings, including splits
   across tempo changes, save, reload and undo. Test automation and
   different workflows with musicians.
5. **Live processors.** Measure latency and tails on parallel paths, add
   compensation and test bypass alignment. Require isolated scan and
   recovery after missing or failed plug-ins, plus state recall and MIDI
   timing, before exposing live third-party inserts. Test each format
   separately. Keep the scalar reference and document numerical budgets.
6. **Agent sessions.** Extend transport with bounded change notifications,
   progress and cancellation. A slow or disconnected client must never
   stall playback. Prove safe reconnect and conflict handling across
   desktop, CLI and MCP operations.
7. **Experimentation.** Build named snapshots, musical diffs, branches and
   selective merges. Verify independent edits, A/B playback and portable
   recovery on projects containing shared samples.

Long-range workloads include 100k and 1M notes, deep and wide graphs and
large sample sets. A 10× target needs comparable source material, timing,
audio quality and a measured external baseline. No such comparison has
been made.
