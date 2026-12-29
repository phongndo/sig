# Recording an audio input

1. Open **Settings → Recording**, or right-click **Record** while idle.
2. Keep **System default** to follow the operating system's input, or click
   **Scan** and choose a microphone or audio interface. Use **Rescan** after
   connecting or unplugging a device.
3. Select a channel mode. For one microphone plugged into an interface, choose
   the mono channel that matches its socket.
4. Click **Apply** if you changed anything. Move the playhead to the start of
   the take, even on an empty ruler. Press **Cmd/Ctrl+R** or click
   **Record**. Press again or use **Stop** to finish.

Start playback first to play along, or leave the transport stopped for
a free take. Use the [metronome](click.md) to keep time. Sig records the
chosen input directly. For live monitoring, use your interface's headphone
output and direct monitor control.

The first input block latches the published output cursor at the nearest
preceding tick. The take stays linear if the backing loops. Sig does not
compensate for hardware latency or drift between separate device clocks.
Check the start against the grid after recording.

| Mode | Sound saved in the WAV |
| --- | --- |
| Stereo 1 + 2 | Input 1 on the left and input 2 on the right. A single-channel device feeds both sides. |
| Mono 1 | Input 1 only, saved as one channel. |
| Mono 2 | Input 2 only, saved as one channel. Requires at least two input channels. |

Sig uses the first channels in the order reported by the audio driver. Other
channels are ignored. Input choices apply to subsequent takes in this editor
session. **Reset section** restores System default and stereo. **Cancel**
discards pending changes. Input choices stay out of the project and reset
when you quit.

## Devices and permissions

Opening a project or Settings does not open a microphone. **Scan** lists
available inputs. **Record** opens the selected input and may trigger a
microphone permission prompt. If the input cannot open, check the system's
microphone permissions and the device connection.

A particular device stays selected if its row moves. Sig checks its audio
backend, device identifier and name again before recording. If these change
or the identifier is ambiguous, select the device again after rescanning.
Sig never substitutes the default input for an unavailable selection.

## Finding a take

Sig saves 48 kHz, 16-bit PCM under `recordings/Take-*.wav` in the project
folder. A take stops after ten minutes. Once the WAV is complete, Sig tries
to add it to the arrangement as a new track. A project edit during the take
can cause a revision conflict. Drag the WAV onto the timeline to add it
manually. The WAV survives both undo and [capacity limits](recording-capacity.md).

If the input disconnects, changes route or fills the recording buffer, Sig
stops and reports the interruption. When there are complete frames and the
disk write succeeds, the WAV keeps the audio up to the interruption. Check
the saved audio before adding it to the arrangement.
