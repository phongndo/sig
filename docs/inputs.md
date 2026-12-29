# Recording an audio input

For [live instrument recording](plugins.md#record-an-instrument), use
**Record** in the plug-in window. The steps below use a hardware input.

1. Open **Settings → Recording**, or right-click **Record** while idle.
2. Keep **System default** to follow the operating system's input, or click
   **Scan** and choose a microphone or audio interface. Use **Rescan** after
   connecting or unplugging a device.
3. Select a channel mode. For one microphone plugged into an interface, choose
   the mono channel that matches its socket.
4. Click **Apply** if you changed anything. Move the playhead to the start of
   the take, even on an empty ruler. Press **Cmd/Ctrl+R** or click
   **Record**. Press again or use **Stop** to finish.

With count-in off (the default), start playback first to play along,
or leave the transport stopped for a free take. Use the [metronome](click.md) to keep time. Sig records the
chosen input directly. For live monitoring, use your interface's headphone
output and direct monitor control. Capture uses a separate 256-frame
engine block at 48 kHz. On macOS the packaged app reads the system input
buffer size without changing it.

For immediate recording, the first input block reads the output playhead in 48 kHz frames. Sig
keeps that position even between musical ticks. The take stays linear if
the backing loops.

| Mode | Sound saved in the WAV |
| --- | --- |
| Stereo 1 + 2 | Input 1 on the left and input 2 on the right. A single-channel device feeds both sides. |
| Mono 1 | Input 1 only, saved as one channel. |
| Mono 2 | Input 2 only, saved as one channel. Requires at least two input channels. |

Sig uses the first channels in the order reported by the audio driver. Other
channels are ignored. Input choices apply to subsequent takes in this editor
session. **Reset section** restores System default, stereo, no count-in and zero offset.
**Cancel** discards pending changes. The device and channel reset on quit.

## Count-in

Set **Count-in** to **1 bar** or **2 bars** in Recording and press **Apply**.
With playback stopped, park on the first note of the take and press
**Record**. An active loop starts at its left edge if the playhead is
outside it. The footer shows the current bar and beat. **Stop** or a second
press of **Record** during the count cancels without adding a file or edit.
Recording while already playing always starts immediately.

The first input packet starts the countdown. Sig counts frames on both
48 kHz streams, using the project's tempo and time signature. The driver
can deliver the downbeat in the middle of a packet. Sig splits that packet,
drops the lead from the saved WAV and starts any backing at the parked
position. An empty arrangement still gets the count. The count requires
a connected audio output. Changing the transport during the count can
cancel the start. A late backing graph also cancels the start.

Separate device clocks, driver buffers and acoustics can shift the
recorded performance. Check a loopback take before relying on placement
and set the recording offset if needed.

## Correcting recording latency

If a recorded transient lands 5 ms late, set **Recording offset** to
**−240 frames** and click **Apply**. Negative values move new takes earlier.
Positive values move them later. One millisecond is 48 frames. The range is
−48,000 to +48,000 frames and the default is zero.

Use the buttons to step by 10 ms, 1 ms or one frame. With the offset in
focus, press Left or Right for one frame, or hold Shift for 1 ms. Click the
value or press Delete to reset it. Sig saves this offset in your local
settings and uses the value in effect when you press **Record**. It leaves
the click, previous takes and imported files alone.

```sh
sig settings set recording_offset_frames -240
sig settings show
sig settings reset recording_offset_frames
```

If a take starts before project zero, playback skips just the frames before
zero. If the whole take falls before zero or its end exceeds the timeline,
Sig keeps the WAV and reports its location without adding a track. The
original recording always retains those frames. Leave a little room before
the first note when using a negative offset.

Check the result after changing devices or buffer sizes. The correction
shifts placement by an exact number of frames. Sig does not measure
hardware latency, variable callback timing or drift between device clocks.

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
can cause a revision conflict. Sig also checks the identity of the saved
WAV before and after copying its contents. If the WAV was replaced or
the filesystem cannot identify it, automatic placement stops. Check the
original, then drag it onto the timeline to add it manually. The WAV
survives both undo and [capacity limits](recording-capacity.md).

If the input disconnects, changes route or fills the recording buffer, Sig
stops and reports the interruption. When there are complete frames and the
disk write succeeds, the WAV keeps the audio up to the interruption. Check
the saved audio before adding it to the arrangement.
