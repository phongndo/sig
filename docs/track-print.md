# Listen to and print a track through a plug-in

Use **Track** to process one mixer channel through a trusted CLAP or VST3 effect.
For example, send the drums to a return, select that return in Mixer and compare
the processed drums alone with their sound in the song. The return can have
no clips of its own.

1. Select a mixer channel and open **Plug-ins** with **Cmd/Ctrl+Alt+P**.
   Verify the local module path before choosing **Open plug-in**.
   A [plug-in](plugins.md) runs in a separate process with your permissions.
2. Choose **Track**. Sig starts here when you open a compatible effect from Mixer.
   Use the arrows beside the channel number or **Alt+Left/Right** to switch
   tracks. If Master was selected, choose a track or bus first.
3. Choose **Solo** with **Cmd/Ctrl+5** or **In mix** with **Cmd/Ctrl+6**.
   These choices leave the project mixer unchanged.
4. Set the parameters or recall a preset. **Preview** plays a temporary render
   through an available audio output. **Space** previews when the controls have
   focus, the parameter search is empty and live instrument playing is off.

## Adjust the effect while the song plays

In **Track → In mix**, press **Cmd/Ctrl+L** or click **Listen**. Sig pauses
arrangement playback in place, stops any preview and plays the saved mix
from the beginning through an available audio output. The effect runs in a
separate process for this pass. The footer shows elapsed and total time,
latency in frames and any buffer underruns.

- Search the parameters, drag a slider, use **Left/Right** to adjust a value
  or press **Enter** to type one. Listen accepts no keyboard or MIDI notes.
- Press **Cmd/Ctrl+B** or click **Bypass** to compare the original channel
  with the processed one. The effect keeps running while Sig switches between
  the time-aligned signals. Bypass applies only to this listening pass.
- Press **Esc**, **Cmd/Ctrl+L** or **Stop** to end the pass. Changing the
  source or opening Presets also stops it. Stop before saving a preset or state.

**Listen** streams up to ten minutes including tails. It keeps your current
parameter values in the dialog without recording the performance. **Preview**
and **Print mix WAV** stop Listen and use the effect settings with bypass off.
To keep an exact take from a randomized effect, use Preview first.

## Choose the output

| Mode | What you hear | What you can keep |
| --- | --- | --- |
| **Solo** (default) | The processed channel alone, before its outgoing trims and downstream effects | **Print WAV** or **Add sample** |
| **In mix** | The song with the processed channel routed through its original outputs, sends and Master | **Print mix WAV** |

**Cmd/Ctrl+Shift+Enter** prints a new stereo WAV under the project's `renders/`
folder. Full mix filenames start with `mix-`. Printed files stay outside the
undo history. In Solo, **Cmd/Ctrl+Enter** adds a separate project sample in one
undoable edit. Printing and adding a sample both work without an audio device.

Both actions reuse the last **Preview** while the source, mode, processor, settings
and project remain unchanged. This preserves the exact take even for randomized
effects. Changing a control or switching modes discards that preview.
Press **Esc** to cancel a render. If the project changes, reopen **Plug-ins**
to work with the new revision. The original routing and clips stay intact.

## Signal path and duration

Sig renders the saved arrangement from the beginning. The plug-in receives the
selected channel after its incoming sends, inserts, gain, pan and automation.
**In mix** replaces that channel's signal with the processed audio once. Other
channels and downstream effects, including Master inserts, remain in the mix.
Saved mutes and solos apply. Temporary listening filters and the transport loop
have no effect on a print.

The output is stereo 48 kHz PCM16. Sig compensates for the external effect's
reported latency and includes up to ten seconds of its tail. Preview shows the
duration in seconds and the latency and tail in frames. In mix, each pair lists
the plug-in first and the mixer second. **Tail cap** marks a truncated plug-in
tail. For clipped frames, reduce the level and render again.

**Preview** and **Add sample** accept up to 16 MiB, about 87.38 seconds including
tails. Both print modes accept up to ten minutes including tails. The final
duration can depend on the effect and downstream processors, so Sig checks it
again during rendering.
