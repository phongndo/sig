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
the backing loops. A [tempo change](tempo.md) shifts where musical ticks
fall within a take. The audio keeps its recorded speed and duration.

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

Sig counts the actual preceding bars, following changes in tempo and
time signature. A shortened bar counts as one bar. Before tick zero Sig
extends the starting tempo and meter backwards. The lead runs straight
through, even when the take starts at a loop boundary.

For a pickup, Sig counts back one or two bars and uses the same number
of ticks into that bar. If the offset falls outside the shorter bar, the
count starts on its last beat. For example, recording from beat three of
a 4/4 bar after 3/8 starts a one-bar count on the third eighth note.
Sig preserves the fraction of a tick when you park between ticks.

The first input packet starts the countdown. Sig counts frames on both
48 kHz streams, using the project's tempo and time signature. The driver
can deliver the downbeat in the middle of a packet. Sig splits that packet,
drops the lead from the saved WAV and starts any backing at the parked
position. An empty arrangement still gets the count. The count requires
a connected audio output. Changing the transport during the count can
cancel the start. Sig cancels if the backing is late or its tempo or
meter no longer matches the count.

Separate device clocks, driver buffers and acoustics can shift the
recorded performance. Check a loopback take before relying on placement
and set the recording offset if needed.

## Keeping a keyboard performance

During playback, **Keep take** uses the song ticks where keys were played
and released. A held note can span a tempo change. With playback stopped,
the first note starts at tick zero and elapsed time follows the project's
tempo map from there. Save the take before editing the map. If the map
changed, restore it before keeping the take or play a new one.

Changing time signatures leaves the performance ticks intact. **Keep take**
uses the bar boundaries in effect when you save. It counts back from the
bar of the last attack. A shortened bar counts as one bar. A note held
past the end of the selected one, two or four bars ends at that boundary.

A [recorded plug-in instrument](plugins.md#record-an-instrument) also saves
a separate MIDI performance when note data is available. That file uses
the project's base tempo throughout to keep event times aligned with the WAV
in seconds, including when the backing loops.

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
shifts placement by an exact number of frames. A fixed offset cannot
compensate for variable callback timing or drift between device clocks.

## Measure a cable loopback

**Prevent feedback.** Disconnect headphones and speakers. Turn off software
input monitoring and direct monitoring on the interface. Start with low
levels and connect matching
[line outputs and line inputs](https://support.focusrite.com/hc/en-gb/articles/115004171025-What-are-the-differences-between-mic-line-and-instrument-level).
The count-in uses the
[Click level](click.md) even with Click off, and can be louder than the
test signal.

The two local commands below work on WAV files only. They never play audio,
open an input or change your preferences. To make a fresh calibration project,
choose unused names and run

```sh
sig loopback reference Probe.wav
sig reference Probe.wav Test --linear
```

1. Connect output 1 to input 1 and output 2 to input 2. For a single
   cable, connect one output to a line input. Keep monitoring off.
2. Open `Test.sigproj` in Sig. Select the devices and buffer size you
   intend to use. In **Settings → Recording**, choose **Stereo 1 + 2**,
   or the connected **Mono** input for one cable. Set **Count-in** to
   **1 bar**. Note your recording offset and click **Apply**.
3. Leave the track at unity. Turn off Loop and Click. With playback
   stopped at frame zero, press **Record**. The backing starts after
   the count. Record the full seven seconds and stop the recording.
   Discard any interrupted take. Undo the added track before repeating
   so only the original probe plays.
4. Measure the original 48 kHz PCM16 file from `recordings`. Replace the
   example name with the saved filename. Avoid trimming, moving, mixing
   or exporting the take first.

```sh
sig loopback measure "Test.sigproj/recordings/Take-1.wav" --json
```

For a mono take add `--channel 1` or `--channel 2` for the connected
**output**, even if the cable runs to a different input. For stereo,
both paths must work independently. A duplicated mono signal cannot
calibrate two channels.

A positive `delay_frames` means the captured audio arrived late. Use
`recommended_offset_frames` as the **new absolute value**. The raw take
has already lost the count-in, but the recording offset affects only
the arrangement. To check placement, supply the setting used for this
take with `--offset N`. For example, 240 frames of delay with
`--offset -211` gives a `placed_error_frames` of 29 frames late.
Set the offset to −240, then check another take. Keep the setting
unchanged if repeated measurements disagree. Restore your count-in,
Click and Loop choices when finished.

### Reading the measurement

The stereo reference contains five short coded bursts per output at
−30.1 dBFS peak. Sig checks their identity and polarity, measures
integer-frame delays on the 48 kHz grid and takes the median for each
path. A consistent polarity inversion is flagged. The stereo result
averages both medians, rounding a half frame toward zero. Each channel
reports the five delays in `probe_frames`, their spread, linear peak and
minimum normalized correlation. `max_echo_ratio` and `max_other_ratio`
compare competing matches with the strongest one on a two-frame grid.
They can be nonzero on a clean signal and do not measure physical bleed.

The analysis accepts 6–20 seconds with every burst intact and at least
10 ms of audio after the last burst. It rejects missing or weak probes,
near-full-scale PCM, correlations below 0.75,
strong competing echoes or mixed channels, polarity changes, delays
outside ±48,000 frames, a spread above 16 frames or stereo medians
more than eight frames apart. Check cable routing and gain, turn off
all input monitoring and use a shared device clock if possible.

This estimates the combined delay of a counted take. Punching in during
playback can give a different result because the first input packet
samples a moving output playhead. The WAV cannot distinguish a shifted
start or a single delayed copy from genuine latency, or prove that the
devices stayed synchronized. Always start from zero with the count-in
and repeat after changes.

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
