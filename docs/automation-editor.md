# Draw track automation

Select a track and press **A** or click **Automation** beside the
arrangement ruler. From the mixer, click a channel’s gain or pan readout
to open that curve directly. The command palette lists **Toggle automation
lane**. The shortcut can be changed in Settings under `view.automation`.

The lane shares the ruler, zoom, loop markers and playhead with the
arrangement. Select **Gain** or **Pan** in its left column. The arrows beside
the track name also reach buses without clips. On a shallow dock, one button
switches between Gain and Pan, and the curve can occupy the entire area
below the ruler. Press **A** again to bring the clips back into view.

## Make a move

1. Click to set a point at the start of the move. The first point takes
   effect immediately at its tick. Up to that tick the static mixer value
   still applies.
2. Add another point where the move should end. Select the earlier point
   and click its shape button to switch between **Linear** and **Step**.
   Linear ramps in dB or pan. Step holds the first value until the next
   point. The last value holds through the end of the song and effect tails.
3. Drag a point to see the proposed curve, position and value. Release
   to apply one edit. Escape cancels the drag. Playback continues with
   the previous curve until the edit takes effect.
4. Click **Bypass** to compare with the static mix. All points remain
   editable. Click Bypass again to restore automation.

Points use absolute arrangement time. Moving a clip leaves the curve
in place. A point can land on either edge of the view. Clicking at an
occupied tick sets its value. Dragging a point stops at its neighbors.

The highlighted horizontal line marks 0 dB or center. Gain runs from
+12 to −120 dB. The upper three quarters cover +12 to −36 dB for finer
control. A straight ramp in dB changes its screen slope at −36 dB.
The time readout shows bar, beat and ticks within the beat in the project
meter. With no point selected, the shape button chooses the next point’s
outgoing shape.

## Edit precisely

| Gesture in the lane | Result |
| --- | --- |
| Drag | Move by the clip snap grid, preserving an existing timing offset |
| Command or Ctrl while pressing | Use unsnapped timing |
| Shift while pressing | Adjust by 0.1 dB or 1% pan per vertical point |
| Left or Right | Move a selected point one tick |
| Shift with Left or Right | Move by the clip grid |
| Up or Down | Adjust by 0.1 dB or 1% pan |
| Shift with Up or Down | Adjust by 1 dB or 10% pan |
| Option or Alt with Left or Right | Select the previous or next point |
| Home or End | Reveal the first or last point without moving playback |
| Right-click a point | Delete that point |
| Delete or Backspace | Delete the selected point |
| Escape | Cancel a drag, clear point selection or close the lane |

Deleting the last point restores the static mixer setting. Undo and redo
include edits, deletion and bypass. A lane can contain 2,048 points and a
project can contain 4,096 across all tracks.

## Audition in the mixer

An accented gain or pan readout follows the curve at the playhead. The
fixed mark beside that fader or pan slider shows the static setting.
Drag the automated control to audition a temporary override. Releasing it
returns to the curve without writing a point or changing the static mix.
Right-clicking the automated control opens its curve. To change the base
setting, bypass that lane and adjust the mixer. The other parameter remains
independent throughout.

A saved move belongs to the project. Lane visibility, selected point and
temporary mixer gestures stay local to the editor. See [timing and mix
order](audio-automation.md) and [editing from a script](commands.md#automate-a-fader).
