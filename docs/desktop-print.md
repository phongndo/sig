# Print an effect on a mixer channel

Use **Print source** to keep a plug-in effect in the song while you
continue mixing. The printed stereo audio feeds the channel before
its native inserts. The clips stay editable. The fader, pan, automation,
sends and native effects stay live. Playback and export use the saved
audio without loading the plug-in.

## Hear the effect in context

1. Select the channel in **Mixer** and open **FX → Source print** or
   press **P** with Mixer focused. Choose **Plug-ins** or press **Enter**.
   Use a track with no incoming sends or other routes.
2. Open a trusted local CLAP or VST3 effect. The mixer shortcut selects
   **Track → Source**. From elsewhere in Plug-ins, use **Cmd/Ctrl 8**.
   Check the track name or use **Alt ← / →** to change it.
3. Click **Listen** (**Cmd/Ctrl L**) to hear the full mix from bar one.
   Adjust the effect as it plays. **Bypass** (**Cmd/Ctrl B**) lets you
   compare with the original source. Both signals pass through the
   same native inserts, fader, pan and sends. No preset is required.
4. Press **Esc** or **Stop** before saving or printing. Listen uses an
   audio output and leaves the project unchanged. Its bypass switch
   applies only to this pass.

[**Solo** and **In mix**](track-print.md) put the effect after the
channel fader. Use **Solo** (**Cmd/Ctrl 5**) for a separate WAV or
sample, or **In mix** (**Cmd/Ctrl 6**) for the post-fader effect in
the full mix. Switch back to **Source** to hear the signal path that
**Print source** will use.

## Make a print

Choose **Save preset** (**Cmd/Ctrl Shift S**), name it and press
**Enter**. When the save succeeds you can print immediately. To use
an existing project preset instead, open **Presets** (**Cmd/Ctrl P**)
and recall it on the matching effect. If you change controls, save a
new preset or recall the original.

Click **Print source** or press **Cmd/Ctrl Shift F**. Printing runs
the saved preset again in a fresh instance. An effect with random
variation can sound different on each pass. **Reprint source** and
**Listen** in Source always start from the original clips.

Sig processes the source from bar one, including any active
[frozen MIDI lanes](desktop-freeze.md). Freeze a MIDI-only part first
if you want its instrument in the print. A project can hold up to 16
channel prints, one per track. Each print can last up to ten minutes
at 48 kHz including the effect tail. Printing works offline.

The desktop keeps the WAV in `renders/` and adds a verified copy to
the project in one undoable edit. Clipping, a changed file or a
conflicting project edit stops the replacement. If the effect clips,
lower its gain and save a new preset. The mixer fader comes later.

## Compare with the original

Return to **Mixer → FX**. The print badge shows its current state.
Open it for the preset name, duration and controls.

- **Bypass** plays the original clips. **Enable** brings back a valid
  print. Press **B** to switch.
- **Remove** (**Delete** or **Backspace**) returns to the clips and
  frees the print slot. Undo restores the print. **Esc** goes back.
- **Stale** means the source changed. **Missing** means a required
  file could not be verified. The editor skips an unusable print.
  Reprint, bypass or remove it before exporting that channel.
- **Isolated** means the current listening selection excludes part of
  the source. **Muted** means the channel is silent in this mix.
