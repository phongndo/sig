# Print an effect on a mixer channel

Use **Print source** to keep a plug-in effect in the song while you
continue mixing. The printed stereo audio feeds the channel before
its native inserts. The clips stay editable. The fader, pan, automation,
sends and native effects stay live. Playback and export use the saved
audio without loading the plug-in.

## Make a print

1. Select the channel in **Mixer**. Open **FX → Source print** or
   press **P** with the mixer focused. Choose **Plug-ins** or press
   **Enter**. Use a track with no incoming sends or other routes.
2. Choose a trusted local CLAP or VST3 effect. To keep new settings,
   choose **Save preset** (**Cmd/Ctrl Shift S**). Open **Presets**
   (**Cmd/Ctrl P**) and recall the project preset on that effect.
   After changing any controls, save and recall a new preset or
   recall the original again.
3. Stop **Listen** or live playing. Select **Track → Solo**
   (**Cmd/Ctrl 5**). Check the track name or use **Alt ← / →** to
   change it. Click **Print source** or press **Cmd/Ctrl Shift F**.
   **Reprint source** always starts from the original clips.

Sig processes the source from bar one, including any active
[frozen MIDI lanes](desktop-freeze.md). Freeze a MIDI-only part first
if you want its instrument in the print. A project can hold up to 16
channel prints, one per track. Each print can last up to ten minutes
at 48 kHz including the effect tail. No audio device is required.

The desktop keeps the WAV in `renders/` and adds a verified copy to
the project in one undoable edit. Clipping, a changed file or a
conflicting project edit stops the replacement. If the effect clips,
lower its gain and save a new preset. The mixer fader comes later.
**Preview** and **Print WAV** in Solo use the post-fader signal and
leave the source unchanged. **In mix** includes the rest of the mix.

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
