# Freeze a MIDI lane

Freeze turns one MIDI-only sound on one track into playable stereo audio.
The notes, expression and preset stay editable. Playback uses the saved
audio through the track’s current mixer, effects and routing. Opening
the project or playing the frozen lane never starts the plug-in.

1. Select a clip and its MIDI-only row. In **Source**, choose **Plug-ins
   → Song** or the linked preset.
2. Choose a trusted local CLAP or VST3 instrument. In **Presets**,
   select the saved sound and press **Link** if needed. Recall that
   preset on the matching instrument and confirm the load. If you
   change controls, save and link a new preset or recall the original.
3. Select **Song** and stop **Listen**. Choose **Freeze lane** or press
   **Cmd Shift F** on Mac or **Ctrl Shift F** on Windows and Linux.

Sig prints the entire lane from bar 1 before track effects and gain.
It keeps the stem in `renders/` and saves a verified copy with the
project. A clipped render, changed WAV or conflicting project edit
cannot replace the lane. No audio device is required.

## Find a print in Arrangement

A snowflake beside a track name opens the frozen MIDI lane in **Source**.
Click again to cycle through prints on that track. A warning square means
a stale print is blocking audio export. Sig shows that lane first.
A dim snowflake means every print on the track is bypassed or muted.
Clicking the snowflake never loads a plug-in or changes your song.

## Update or remove a print

- **Frozen** in Source means the print matches its MIDI and preset.
  **Bypass** silences the print without removing it. **Enable** brings
  it back. **Add audio** is unavailable while the print is engaged.
- **Stale** means the source changed. Sig skips the old print during
  playback. For audio export, recall the linked preset and choose
  **Reprint** in Song, or bypass or thaw the lane.
- **Muted** means all its clips are muted. Unmute them to hear a
  matching print again.
- **Thaw** removes the print from the lane. The MIDI and linked preset
  remain. Undo restores the previous state.

**Listen** and **Mix** substitute the chosen instrument for that lane’s
print. **Stem** makes a separate WAV. **Add audio** places a separate
audio clip that can play alongside the original lane.
