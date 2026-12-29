# Print a track or bus through a plug-in

Use **Track** to process a mixer channel through a trusted CLAP or VST3 effect.
For example, send several drum tracks to one return, select that return in Mixer,
and print the combined sound. A return can have no clips of its own.

1. Select a mixer channel and open **Plug-ins** with **Cmd/Ctrl+Alt+P**.
   Verify the local module path before choosing **Open plug-in**.
   A [plug-in](plugins.md) runs in a separate process with your permissions.
2. Choose **Track** with **Cmd/Ctrl+5**. Sig starts here when you open a compatible
   effect from Mixer. Use the arrows beside the channel number or **Alt+Left/Right**
   to switch tracks. If Master was selected, choose a track or bus first.
3. Set the parameters or recall a preset. **Preview** plays a temporary render
   through an available audio output. **Space** previews when the controls have
   focus, the parameter search is empty and live playing is off.
4. Choose **Print WAV** with **Cmd/Ctrl+Shift+Enter** to write a new stereo file
   under the project's `renders/` folder. The printed file stays outside the undo
   history. Alternatively, **Add sample** with **Cmd/Ctrl+Enter** imports a new
   project sound in one undoable edit. Both work without an audio device.

Both actions reuse the last preview while the source, processor, settings and
project remain unchanged. This preserves the exact take even for randomized
effects. Changing a control or switching sources discards that preview.
Press **Esc** to cancel a render. If the project changes, reopen **Plug-ins**
to work with the new revision. The original routing and clips stay intact.

## What you hear

Sig renders the saved arrangement from the beginning, including incoming sends,
channel inserts, gain, pan and automation. The tap follows the channel fader and
precedes its outgoing send and output trims. Downstream buses and Master inserts
are excluded. Saved mutes and solos apply. Temporary listening filters and the
transport loop have no effect on the print.

The output is stereo 48 kHz PCM16. Sig compensates for the external effect's
reported latency and includes up to ten seconds of its tail. Preview shows the
duration in seconds, plus latency and tail in frames. **cap** marks a truncated
tail. For clipped frames, reduce the level and render again.

**Preview** and **Add sample** accept up to 16 MiB, about 87.38 seconds including
the tail. **Print WAV** accepts up to ten minutes including tails. The final
duration can depend on the processor, so Sig checks it again during rendering.
