# Metronome

Turn on **Click** with Cmd Shift C on macOS or Ctrl Shift C on Linux and
Windows. Start playback or record a take. A higher, stronger pulse marks
beat one of each bar. The other pulses are quieter. The denominator
sets the pulse. In 6/8 you hear six eighth notes per bar. Choose a
[time signature](desktop.md#time-signature) next to BPM.
Toggle it during playback without moving the playhead.

Each desktop session starts with Click off and the level set to −18 dB.
Drag the metronome icon vertically to set its level in whole dB from
−60 to 0. Right-click it to restore −18 dB. Turning Click off
keeps its level until you close the session. Neither setting changes the
project, its revision or undo history.

## Playing and recording

The pulse follows the arrangement through seeks, tempo changes and loops.
A [tempo change](tempo.md) takes effect at its tick, even between beats.
It changes when the next beat lands. The bar accent stays on the original
grid. A loop that begins between beats keeps that position in the bar.
Each pass follows the same changes without an extra click at the boundary.

You can record with the transport stopped, even in an empty arrangement.
The metronome keeps the exact parked sample frame, even when you start
between two ticks. A manual recording offset shifts the saved take and
leaves the pulse alone. If playback is running, the click follows it.
While recording with playback stopped or after a one-shot arrangement
ends, the click continues along the tempo map saved when you armed the
take. Beyond the last change it holds that tempo.

Choose a [recording count-in](inputs.md#count-in) to hear one or two bars
before a stopped take. The count uses the Click level at the time you arm
recording, even with Click off. Your original setting takes effect on the
first recorded frame. A pickup between downbeats keeps the accent on the
project's beat one. The lead follows the preceding bars and extends the
project's starting tempo back before zero. A tempo change right at the
recording start therefore affects the take from its first beat.

The metronome feeds the monitor output after the master effects. It stays
out of track inserts, recorded audio data and rendered mixes. When using
a microphone, wear headphones so it won't pick up the speakers.

## Live control

Run these commands inside the project open in the desktop editor, or use
`sig --project Verse.sigproj transport …`.

```sh
sig transport click --json
sig transport click on -18
sig transport click level -24
sig transport click off
```

Only a `click` request adds `state.click` to the transport reply. Its
`enabled` and `db` fields describe the resulting settings. Read the live
revision first and use `--expected-revision N` to guard a change. See
[agent access](agent-protocol.md) for the equivalent MCP requests.
