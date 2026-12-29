# Native editor

Run `just studio` from the development shell. The first run creates
`Afterglow.sigproj` in this checkout, with eight synthesized sounds, four
tracks and an eight-bar arrangement. Later runs reopen it. On macOS use
`just app` and open `build/Sig.app` in Finder. From the project name
menu, choose a project **folder** to open.

## Launch and recent projects

The packaged editor and `sig-editor` without a path resume your last
interactive project, stopped. On first use or if that project is
unavailable, Sig opens `Music/Sig/Sketchpad.sigproj` in your home folder.
This is a normal autosaved project. **Cmd/Ctrl+N** makes another one.
**Settings → Locations → On launch** can instead always open Sketchpad
or the separate Afterglow demo. An explicit path takes priority.

Use **Cmd/Ctrl+Alt+O** (Option on Mac) for **Open recent**. Search by
name or folder, then press Enter or double-click. To forget the selected
path, choose **Remove from list** or press Cmd/Ctrl+Backspace. The project
stays on disk. The list holds up to 12 paths in `recent.json` next to
the settings file. It never becomes part of a project or an exported Lua
profile. Opening the list leaves the referenced drives alone. Snapshots,
development live reloads and explicit Lua previews keep the list unchanged.

## Write from the first note

Create a blank song with **Cmd/Ctrl+N**. Click a step, or press **2**
and draw a note at the pitch you want. The first edit adds the missing
sound, track, pattern and clip. Undo removes them together. Snap and
Length work before you draw. You can also press **K** and play immediately.
The temporary [electric keys](native-keys.md) become a project instrument
only when you keep a take or add them explicitly.

Use **+** in Sounds to add an instrument or WAV. Pick **MIDI only** for
a silent score. Both new options are bindable in Settings → Shortcuts.
A blank project shows these choices directly. A recording stays on its
own track when you add a new instrument over it.

## Try a writing session

1. Play with Space. Click the bass clip and open Piano roll. Play the keys
   on its left, or choose a different sound in Sounds. Click a pitch to
   write a note. Drag it to another beat or pitch. Right click to erase.
2. Click Repeat to append another instance. Edits affect both clips.
   Unlink the new clip, change a note and listen for the difference.
   Clone appends an independent copy directly.
3. Choose Glass Keys in Sounds, enable Keys with K, and play Z, C and B
   together. Try the row beginning with Q one octave higher. Use −/+ by
   Keys to transpose the keyboard. Choose one, two or four bars, then
   Keep take. A separate track appears. Turn off Keys with K.
4. Try Cmd/Ctrl Shift U on the take for half-strength quantization, or
   Quantize for full strength. Undo once to hear the original timing.
5. Double click a track label to rename it. Adjust gain and pan in Mixer,
   then Export. Every successful transaction saves. The WAV goes to a new
   file under the project's `renders/` directory.

**New with these sounds** starts an independent project from this one's samples,
initial tempo, track names, order, gain and pan. Each track gets a blank two-bar
pattern. Mute and solo reset. Only the new destination is written. A
missing or invalid WAV blocks creation. See the [design evidence](decisions/002-workflows.md).

| Control | Action |
| --- | --- |
| Cmd/Ctrl N, O, I, E | New, open, import WAV, export stereo WAV |
| Shift Cmd/Ctrl N, S | [Start from a template or save one](templates.md) |
| Shift Cmd/Ctrl O | [Create a project from a recording](reference.md) |
| Shift Cmd/Ctrl I, E | Import MIDI using the selected sound, export notes to `renders/` including muted parts. The export reports any skipped audio clips. |
| Drop .mid or .midi | Place new tracks at the drop time in Arrangement, or at the song start elsewhere. On an untouched blank song, a file placed at tick zero sets both tempo and signature maps. Other imports keep the song clock. |
| Option or Alt while dropping MIDI on the timeline | Import muted clips on new tracks and open the piano roll. Press M to unmute the selected clip. |
| Drop a WAV, MP3 or FLAC on the timeline | Add an [audio track](linear.md) at the drop position |
| Option (Mac) or Alt (Windows/Linux) while dropping audio | Layer a new clip on the highlighted track, keeping its fader, sends and effects. Hold Shift as well to snap. |
| Hold Shift when dropping audio or MIDI | Snap to the nearest visible Clip snap division from Settings → Editing. The ruler shows bar, beat and tick. |
| Drop audio outside the timeline | Add a sampler sound for PCM WAV up to 16 MiB. Otherwise open New from recording |
| Drop a .sigproj | Open that project |
| Cmd/Ctrl Alt I | Add an audio track at the playhead |
| Cmd/Ctrl R | [Record an input](inputs.md) or the [live instrument](plugins.md#record-an-instrument) in Plug-ins. Press again to finish |
| Cmd/Ctrl Shift C | [Metronome](click.md). Drag vertically for level or right-click to reset |
| Cmd/Ctrl Shift X | [Split the selected audio clip](linear.md) at the playhead |
| Space, Shift Space, Home | Play or pause, stop and rewind, rewind |
| L, loop button | Switch between looping (section or whole song) and one pass |
| Click or drag the ruler, playhead or empty lane | Seek freely. Step numbers seek to sixteenths |
| Drag ruler with Cmd/Ctrl, Shift, Alt or Shift+Alt | Loop by bars, beats, sixteenths or individual ticks respectively. Right-click to clear |
| Cmd/Ctrl L | Loop the selected clip |
| A or a mixer readout | Draw [gain and pan automation](automation-editor.md) on the arrangement timeline |
| M or right-click on clip | Mute or restore one occurrence |
| S or Swap | Loop this clip and compare sounds on the selected pattern lane |
| Click the BPM number or its label | Edit the current tempo or place a [change at the playhead](#tempo-map) |
| Drag the number or turn a mouse wheel over BPM | Adjust the current tempo in 1 BPM steps. Shift-drag for tenths |
| Shift + right click on the ruler | Place a change on the clip grid. Add Alt/Option for free timing |
| 1, 2, 3 | Sequencer, Piano roll, Mixer |
| Double-click an empty track lane | Create an empty one-bar clip in the bar you clicked |
| Shift-click a recording header | Add or remove a [take](#comp-recorded-takes). Click a member to choose it, then press Enter to use it in the range |
| Shift-drag empty space in a track | Draw a new independent clip in either direction |
| Click or drag a clip | Select the clip or move it in time and across tracks. Double-click to open Piano roll |
| Alt/Option-drag a clip | Copy it independently. Add Shift to link the copy to the same pattern |
| Drag the right handle of a clip | Resize this occurrence. Shared clips detach automatically. A warning prevents cutting off notes |
| Hold Cmd/Ctrl as you start a clip drag | Bypass clip snapping. Set the normal grid in Settings. Esc cancels the preview and release saves one undoable edit |
| Cmd/Ctrl D, add Shift | Repeat the selected section or linked clip. Shift clones a clip independently |
| Export area | Save the selected tick range as a stereo WAV in `renders/` |
| Delete or Backspace | Remove the selected clip in Arrangement, or selected notes when Piano roll has focus |
| Timeline arrows and −/+ | Pan half a view or zoom from one bar to at least 64 bars |
| Cmd/Ctrl 0 or the Fit icon | Show the whole arrangement, including songs longer than 64 bars |
| Shift Cmd/Ctrl 0 or Shift-click Fit | Zoom to the active loop, otherwise the selected clip |
| Pinch or Cmd/Ctrl + wheel | Zoom horizontally at the pointer in Arrangement or Piano roll |
| Horizontal scroll or Shift + wheel | Pan through time |
| Vertical scroll | Scroll tracks or pitches, including during diagonal two-finger scrolling |
| Arrows and Enter | Move the step cursor and toggle a hit |
| Brackets or bar arrows | Change the visible bar of the selected pattern |
| Step pads | Paint from empty, erase from filled, right drag to erase |
| Shift-click a hit | Select the displayed note in the piano roll |
| Alt/Option-drag a hit horizontally | Move it one tick per pixel within its bar. Escape cancels |
| Velocity | Draw across existing steps or drag individual piano note handles |
| K | Toggle the computer keyboard as a two-row chromatic instrument |
| Guides | Toggle noninteractive notes from other parts in arrangement time |
| Wheel over piano or pitch −/+ | Scroll pitches or shift an octave |
| Cmd/Ctrl U, add Shift | Quantize selected sound on the visible pattern bars by 100% or 50% |
| M, S buttons | Mute or solo a track. Mute wins |
| Drag fader or pan | Hear the adjustment immediately. Release to commit once, Esc to restore. Right-click resets |
| Cmd/Ctrl Z, add Shift | Undo or redo a transaction |
| Escape, R | Cancel gesture or rename, reload project and media |

### Tempo map

Click the **number** to adjust the tempo already in effect. To set a new
tempo from the current playhead position, click **BPM**, right-click the
number or search for **Edit tempo map** in the command palette. The editor
keeps that position even if playback continues. **At playhead** updates it.

- Type a tempo from 20 to 400, with up to three decimal places. The up
  and down arrows step by one BPM. Hold Shift for tenths. Press T or
  click **Tap** on the beat to average the last four intervals. A gap
  over three seconds starts a fresh count.
- Use Left and Right to browse saved changes without seeking. Home selects
  the start and End takes the current playhead position. Space toggles
  playback. Enter commits one change. Escape or a click outside discards it.
- Click a marker at the lower edge of the ruler to edit it. Drag to move
  it on the clip grid or hold Alt/Option to move freely. A move is one
  undo step. Dropping onto another marker leaves both intact. **Remove**
  or Cmd/Ctrl+Backspace deletes the selected change. The initial tempo
  always remains.

A change lasts until the next marker. Notes keep their musical positions
and recordings run at their original speed. Tempo edits can leave a
frozen instrument or printed effect out of date. Refresh the render
before exporting. [Clock and precision](tempo.md) · [MIDI files](midi-tempo.md)

### Time signature

The signature beside BPM follows playback. Click it or search for
**Change time signature** to edit the active signature. Choose a preset
to commit immediately or type `11/8` and press Enter. Tab or Left and
Right switch fields. Up and Down step through legal values. Escape
cancels. The editor stays on the captured tick while playback advances.

| Action | Gesture |
| --- | --- |
| Start a bar at the exact playhead | Right-click the signature, or use **At playhead** (**P**) in the editor |
| Start a bar on the clip grid | Alt/Option + right-click the middle of the ruler |
| Visit changes without seeking | **[** and **]** or the arrows by the position |
| Move a change | Drag its flag on the upper edge of the ruler. Hold Alt/Option to bypass snap |
| Delete a change | Click the flag, then **Remove** or **Cmd/Ctrl+Backspace** |

The center of the ruler stays available for scrubbing. Tempo pins sit
on the lower edge, so you can edit both at the same tick. A signature
always starts a bar, even if you repeat the current signature to mark a
pickup. Sig shows which bar will shorten. Each edit takes one undo step
and leaves all notes and recording positions intact. The opening
signature can be changed but never removed.

The sequencer and roll use the signature at the start of the selected
clip for all pages. Selecting a linked copy under a different signature
changes the local grid. Both placements still share exactly the same
note ticks. On the arrangement, every signature change resets the snap
grid. You can zoom in to one sixteenth on mixed-meter songs.

Each sequencer pad is a sixteenth. There are 14 in a 7/8 bar. A shorter
final page marks the pattern end. Piano roll snaps restart at downbeats.
With a quarter-note grid, a grid-length note in the last cell of 7/8
fills the remaining eighth. Explicit lengths can cross downbeats.

### Navigating by mouse or trackpad

Point at a beat before zooming. The beat stays under the pointer until
the view reaches an edge. A pinch uses the pointer position at the start
of the gesture on systems that supply SDL pinch events. Wheel zoom
works with a mouse or trackpad. Fractional horizontal movement pans
continuously. Scroll vertically between tracks, piano pitches or sequencer
sounds. Each panel shows partial rows as they cross the edge. A mouse wheel notch travels
one row. Press to stop on the row you see. Keyboard navigation reveals the
whole target row. Resizing the panel preserves the fraction in view.

Choose **Settings → Editing → Mouse wheel glide** to adjust how quickly
a wheel step settles in the command palette, lists, mixer and editor rows.
**Normal** is the default. **Short** halves the glide time for a single
notch. **Off** moves immediately. All three travel the same distance.
Changing the setting takes effect on the next wheel step. Trackpad
momentum and fine scrolling keep their own timing.

The command palette follows precise trackpad motion. On macOS, Sig enables
[native momentum](https://wiki.libsdl.org/SDL3/SDL_HINT_MAC_SCROLL_MOMENTUM)
before video startup. Your gesture and its momentum stay in the original
panel. A fresh contact holds a moving list at its last displayed
position, even if you rest two fingers and lift them without swiping.
The first swipe counts even if you open the palette or clear a search
before the next redraw. When the selection has scrolled out of view,
Down or Up picks a fully visible command from that end of the list. A key, click or
pinch cancels the glide. Starting a shortcut with Cmd or Ctrl freezes
the displayed command, even when scroll events are still arriving.
A click on a moving command uses its last displayed position. The same rule applies when you grab a clip, a piano
note or the ruler during a horizontal pan or pinch. An incoming scroll
packet cannot move a different clip under that press.
If you switch to the keyboard, an earlier pointer
event cannot override an arrow key or a new search in the same frame.
Precise scrolling over BPM leaves the
tempo alone. Drag the BPM number to change it. With glide enabled,
successive mouse wheel steps carry forward the previous velocity.
Repeated turns against an edge finish at the original landing time.
On systems without gesture phases, a fractional delta on either axis
marks a fine scroll, even when the other axis moves by a whole unit.
Whole steps from the same device within 180 ms continue that gesture.
Windows and Linux can also report a whole vertical step first, with no
hint of precision. By default, Sig starts a wheel glide. If a fraction follows in
the same direction before the glide moves a pixel, both steps count.
Once the glide is visible, a fraction or reversal takes over from the
displayed position. This drops the rest of that first step to avoid a
jump when switching from a mouse to a trackpad. SDL can report the same
device ID for both, so a switch during a fine scroll can also make a
mouse notch move immediately.
With fine-resolution wheels in the sequencer or workspace menu,
fractions add up to one row per detent. In a long sequencer, swipe
over the pads, turn the wheel or drag the scrollbar. Scrolling leaves
the active sound, live keys and velocity lane alone. If the selected
row is offscreen, Down picks the first fully visible sound and Up picks
the last. Lua panels use 24 points per
detent. A whole unit in a recent fractional burst over BPM leaves tempo
alone.

Drag the scrollbar for fine control, or click its rail to jump and keep
dragging. Assigning a shortcut keeps a fully visible command in place.
At high display densities, a list can move one physical pixel at a time.

In Shortcuts, the sample library, templates and plug-in lists, scrolling
leaves your selection alone. If it scrolls completely out of view,
Down selects the first full row on screen and Up selects the last.
Page Up and Page Down move by a page, and Home and End go to the ends
of the list. Scrolling alone never runs a command or loads a plug-in.

Piano roll zoom ranges from one beat to four bars, capped by the pattern's
bar count. The span menu restores a whole-bar preset. Snapping stays
aligned to the pattern and quantization still covers entire visible bars,
including partially visible ones. Navigation leaves playback and selection
alone. A drag owns the view until release or Escape.

### Following a recording

**New from recording** and `sig reference --linear` open an audio clip. In
Arrangement, the upper waveform is the left channel and the lower one is
the right. When you open a single-track recording of eight bars or more,
the editor expands the lane. Drag through either channel to seek, or use
the ruler modifiers above to loop a passage. Drag the clip header to move
it and use the grip on the right edge to resize it. With enough height the
lower scale shows elapsed project time. Duration shows source length.
Adding another clip or track restores the ordinary clip gestures.
Zoom or pan to inspect the source peaks. They stay at the same scale
when you change the visible time range, track level or inserts.

The waveform appears when a pattern starts with a single ungated note
at its original pitch (MIDI 60) and the loaded sample lasts at least one
second. Other patterns keep their note previews. A source muted before
loading can show a note until you first unmute it. Use R after replacing
media on disk to rebuild the cached peaks.

The lower [waveform editor](linear.md#desktop) follows the selected
recording. Zoom in to inspect individual frames, restore a trimmed edge
or shape a fade while the arrangement stays at song scale. Use **Steps**
to keep the step grid open instead.

### Comp recorded takes

1. Put recordings on separate tracks. Click the first recording, then
   Shift-click the clip headers of the other takes. This groups up to
   32 recordings without changing playback. Shift-click again to remove
   a take. Dragging still moves the clip.
2. Drag the ruler with Cmd/Ctrl for bars or Shift for beats. Every grouped
   take must cover the whole range. The highlighted passage shows where
   the edit will land.
3. Click the take to keep. The check shows your choice, and an × still
   shows a currently muted clip. Click **Use take** or press Enter with
   Arrangement focused. Sig unmutes that passage and mutes it in the other
   grouped clips. The surrounding audio and mixer stay as they were.

To compare again, click another middle piece and press Enter. Sig reuses
the same cuts. Each choice is one undo step. Esc clears the group and keeps
the range. Selecting a clip outside the group or reloading the project
also clears it.

[Comping](commands.md#comp-recorded-takes) works on linear recordings,
including dropped audio and microphone takes. The default is a hard cut
at source frames. Listen across both edges, especially when combining
different sample rates.

#### Crossfade two takes

For a softer change, start with one clip unmuted and the replacement
muted. Group just those two takes, select the muted one and choose a
range of at least 12 ms. Click the crossed ramps marked **5 ms**. Sig
fades into the replacement and back out at the two ends, leaving both
pieces unmuted. The dim middle of the original shows where it falls silent.
Track mutes, solos and levels still apply.

Click the crossed ramps in either clip header to select the pair and loop
its exact range, even after reopening the project. On very narrow pieces
click the header itself. To remove the crossfades, click the take to keep
and choose **Hard cut** or press Enter. Do this before trimming, splitting
or reversing a blended pair. Undo restores the crossfades.

### Compare sounds in context

Select a pattern lane and click Swap or press S. An audible clip loops
against the other tracks. Choose a sample in the sidebar or use
Up and Down. A returns to the original. B replays the candidate in its
place. Enter or Keep B commits one undoable edit. Escape exits without
writing. An external revision closes the comparison and protects the
other edit. Use Unlink first if the change should affect only this clip.
Keeping a sound already used on another lane combines their notes. The
sample browser and A/B controls remain available during comparison.

When a clip or track is muted, or no output is available, Swap assigns
sounds silently. Pick a replacement with the same keys. The transport,
loop and mute settings stay as you left them. Changes affect all linked
occurrences of the pattern.

**Importing a MIDI part over a recording.** Choose a sampler sound first.
If the selected sound is used by a linear audio clip, Sig imports the new
MIDI clips muted to prevent each note from retriggering a recording. Use
S to change that sound, Enter to apply, then M to unmute the selected clip.
Import a second sound first if the project contains only the recording.
With one sound in the muted pattern, Swap offers that fresh import as B.
CLI and MCP imports use the explicitly supplied sample and mute flag.

### Import a MIDI performance

Choose **File → Import MIDI with expression…** to create silent MIDI-only
tracks. This preserves key releases, sustain, pitch bend, modulation and
channel pressure. On a fresh default project the file sets the [tempo map](#tempo-map)
and meter. Undo removes the whole import. Regular **Import MIDI** and file
drops keep their existing behavior, using the selected sound or Electric
keys and folding sustain into note lengths.

To hear the part, select its clip and MIDI-only sound. Click
**Plug-ins → Song** in Source or open **View → Plug-ins**. Choose a trusted CLAP or VST3
instrument, select **Song** with **Cmd/Ctrl+7**, then use **Cmd/Ctrl+L** to
[listen in context](plugins.md#listen-to-a-midi-lane-in-the-song). Opening
the browser alone starts no playback. After you [link a project
preset](plugins.md#link-a-preset-to-a-midi-sound), its name replaces
**Plug-ins → Song**. Clicking it returns to the saved preset. Choose and
confirm the installed module before listening. In Song, press **Cmd/Ctrl
Shift F** to [freeze the lane](desktop-freeze.md) for normal playback.

The **Ch** button in Source and **Pattern → Track MIDI channel…** both
target the selected clip’s track. Choose a number, or type 1–16 and press
Enter. The arrows move the selection. Use 0 for **Default** (channel 1)
or Esc to cancel. This is one undoable change for all clips on that track.
The MIDI input device stays unchanged. Both new commands are searchable
with **Cmd/Ctrl+K** and assignable in Settings → Shortcuts.

Expression needs a channel of its own for MIDI export. A dot marks a
channel where sharing with another track would block MIDI export. If
an import reports that conflict, move the existing part to a free channel
and retry. See [MIDI expression limits](commands.md#edit-midi-expression).

### Piano roll

Use Expand for the full height. Choose one, two or four bars, a straight
or triplet Snap, then a Length. Grid follows Snap, Last follows the most
recent note you touched and One-shot plays to the end of the sample.
Click to enter a note. Drag empty space to draw a longer gate. Drag the
right edge to set a duration and the body to change pitch or time. Hold
Alt for free timing. Every linked instance hears the edit.

| Gesture | Result |
| --- | --- |
| Cmd/Ctrl click or drag a box | Toggle a note or select a group |
| Shift drag from a note or empty space | Copy notes or add to the selection |
| Cmd/Ctrl A, add Shift | Select this sound in view or across the pattern |
| Cmd/Ctrl B | Repeat the selection after its end, rounded to grid length |
| Cmd/Ctrl X, C, V | Cut, copy and paste onto the current sound |
| Arrows and Return | Focus the cursor, navigate and toggle |
| Arrows with notes selected | Move by a grid division or semitone |
| Shift left/right, Cmd/Ctrl up/down | Change lengths or transpose an octave |
| Alt + arrows with notes selected | Move one tick or adjust velocity |
| Escape | Cancel gesture, clear selection, hide cursor or leave expanded mode |

Edits stop at the pattern boundary. A conflicting pitch and onset on the
same sound blocks the move or paste. One gesture can edit up to 4,096
notes. Clipboard values survive project changes for copying phrases.

#### Velocity and MIDI controllers

Open a pattern in Piano roll. Click **Velocity** below the keys, or press
**V**, choose a lane with the arrows and press Enter. Keys mode uses V
as a note. The lane menu shows how many events each control has. The
small square in the selector means this pattern carries expression.

Velocity belongs to a note on the selected sound. **Pitch bend**,
**Modulation**, **Pressure** and **Sustain** apply across the pattern.
The line shows the last value held until the next event. At the end of
a placement the instrument returns to neutral. Linked clips share edits.

- Click an empty spot to write a value on the Snap grid. At an occupied
  tick the last value changes. Grab a handle to edit a particular event.
- Drag horizontally to move in time while keeping the original value.
  Drag vertically to keep imported timing. Hold Alt for free timing or
  Shift to move one value per point of vertical travel.
- Pitch bend shows signed displacement from center. Pedal clicks choose
  Up or Down. Shift-drag a pedal point for intermediate CC64 values.
- Double-click a point to set its neutral value. Right-click to delete.
  Escape cancels a drag. Release commits a single undo step.

**Exact event editing.** Cmd/Ctrl-click a point or empty lane, or choose
a controller with V and press Shift+Enter. Shift+Enter finds the nearest
event to the playhead in view, using the view start when playback is
elsewhere. In an empty lane it starts a new neutral event. Tab between
MIDI value, message order and tick. Enter digits or use the arrow keys.
Pitch bend uses raw MIDI values here, with 8192 at center. Use brackets
to move through unchanged events, including any at the same tick.
Enter applies and Esc cancels.

See [instrument support](midi-expression.md) and
[controller ordering and export](commands.md#edit-midi-expression).
For a headless view set `SIG_SNAPSHOT_LANE` to `velocity`, `bend`, `mod`,
`pressure` or `sustain` with `--snapshot image.png roll`.

### Playing and keeping takes

Keys mode takes precedence over unmodified mapped shortcuts, including 2,
3, L, R and brackets. Z starts at MIDI 60, Q at 72. Keys default to held notes. Choose Hold keys in
the WAV inspector for key-up durations. Drag on the large waveform
to sustain a section of the source and enable Hold keys. Right click to
clear the sample loop. One-shots always ignore it. Each new note starts in
the first callback that sees it. Its captured time comes from the last
published transport frame, or the monotonic clock since the first hit
when stopped. Device and event latency are uncompensated.

The local 256-note memory accepts computer keys while Keys is enabled
and input from the active MIDI device independently. No microphone, other applications or general typing are
recorded. Keep take ends its window on the bar containing the last hit.
WAV and instrument notes use separate aligned tracks in a mixed take.
One Undo removes the entire take. You can keep playing or scroll away
while it saves. On success,
only the submitted portion of the take buffer clears. New notes and
their pending releases stay available for the next take. If saving
fails, the take stays in memory, subject to the same 256-note limit.
A new note after a change of playback mode, tempo or backward playhead
movement starts a new phrase. Keep before wrapping the loop. Switching
projects and quitting discard the uncommitted buffer.

The sequencer shows each hit at the nearest available sixteenth in its
own bar. Halfway hits appear on the later step. A short mark at the top
left means early, and one at the top right means late. Hover for the
pitch, exact tick offset, velocity and note ID. Drawing velocity keeps
the original onset and gate.

A number on a pad counts stacked hits. A narrow pad shows + if the
number won't fit. The last note in pattern order is on top. Erasing
reveals the next one. Timing and velocity edits affect only the top
note. Timing stops at the bar edge or where the gate would run past
the pattern. As in the piano roll, another note of the same sound and
pitch at the destination blocks the move.

The piano roll displays exact timing, pitch and duration. A triangular
end marks a one-shot. Very dense simultaneous onsets can overlap.
Mixing changes commit on release, so listening reflects the saved
value after the gesture.

## Set up the desk

Open **Settings** with Cmd/Ctrl-comma. Choose an output and engine block in
Audio, connect a [MIDI controller](control.md#play-a-midi-keyboard), or
change editing defaults, shortcuts, colors, workspace and library folders.
See the [settings rationale](decisions/004-settings.md).

In Mixer, swipe horizontally across the channel strips or turn the wheel
to move one channel per notch. Vertical swipes over the strips also move
across the bank. Master and the inspector stay fixed. Scroll the list of
sends, destinations or insert choices vertically, or drag its scrollbar.
Scrolling keeps the selected channel and levels unchanged. Grab a visible
part of a pan control or fader to stop scrolling and edit that channel.
When the focused channel is offscreen, Left or Right in the channel
inspector resumes from the nearest full strip in that direction.

For parallel processing, open Mixer, select a channel and press **O**.
Use **New bus** to insert a bus before the current destination. Choose
**+ Feed** on another destination, then drag the level for that feed.
See [outputs and buses](audio-effects.md#outputs-and-buses) for routing,
level limits and keyboard controls. The same transaction is available
from [the command API](commands.md#route-a-track-to-multiple-outputs).

Click **Master** in the mixer or press **Cmd/Ctrl-Shift-M** to
[measure loudness](loudness.md#listen-to-a-reading-in-the-editor).
Scrub the curve to listen or use **Go to peak** to find a transient.

## Ownership and concurrency

The UI thread handles SDL input, gestures and drawing. A worker saves
each ordinary edit, undo, redo, sample drop or MIDI import and prepares
playback from the committed view. During **Saving…**, navigation, search
and transport stay available. Up to 16 well-defined follow-up gestures
(such as step toggles, fader moves or undo) can wait, followed by one file
drop. The editor resolves their targets by ID after each save. If a target
disappears or a revision conflicts, it cancels dependent edits and reports
the reason. A change that depends on an ambiguous selection must be retried.

The UI checks the receipt against the current manifest before publishing
the new plan. It polls for external changes every 250 ms outside drags,
inline edits and pending writes. External reload, project switches,
sample-library imports and plug-in imports can still involve synchronous
work. A separate worker exports an independent revision-checked snapshot.
Finish saving or exporting before switching projects. Quitting drains
accepted edits and joins workers.

Miniaudio requests stereo float32 at 48 kHz, converting to the native
device rate as needed. The engine processes 256 frames per block by default.
You can choose 64, 128, 256, 512 or 1,024 frames. Settings shows the active
engine block duration and the device buffer at the driver's sample rate.
One driver request can result in several engine calls or consume part of
a single block. Neither duration measures round-trip latency. Pause
transport to change output. The UI joins the
previous stream before starting another and attempts to restore the
previous device if opening the new one fails. A disconnect pauses transport
and leaves editing and offline export available.

Track meters measure the post-pan sum on each track before the plan
crossfade. Master meters include the crossfade, live keyboard and preview.
The UI coalesces block peaks with a 36 dB/s release. The spectrum reads
the latest 2,048 stereo frames through a triple buffer. Only the UI runs
the FFT. The display holds band peaks for 550 ms and releases them at
24 dB/s. Each 160 ms readout retains the strongest measured frequency
and its matching level. After a full window of digital silence the
callback skips further copies until sound resumes. Use offline analysis
for signal measurements.

- The UI builds immutable plans in thirteen arena slots. Live instrument setup
  and recording placement may each borrow a base and a destination.
  If the same instrument keeps playing, placement also prepares a new
  armed plan. In the callback one input read feeds both sides of the
  transition and preserves the ramp. Retirement waits for the old plan's
  last audio borrow. [Note capture](played-notes.md) shares that input read.
  A loudness scan borrows one base. Only cancellation and the measured
  frame count cross threads while the scan is running.
  A sequentially consistent atomic exchange publishes one pending pointer. Superseding
  an unconsumed plan retires it on the producer. Every commit persists.
- When presenting a plan, the UI copies stereo peaks into a cache shared
  by linked clips. The finest level stores a minimum and maximum per
  channel every 32 source frames. Coarser levels combine adjacent pairs.
  The peak arrays occupy about one byte per source frame, up to roughly
  96 MiB at the [sample budget](recording-capacity.md). Drawing reads only the visible
  peak bins. The cache holds no pointers into the plan.
- Play, pause and a pending seek travel together in one atomic 64-bit
  word. A 16-bit generation counter advances with each control change.
  The consumer clears a seek or stops at EOF with one compare-exchange
  against the version it observed. A newer play request wins. This assumes
  fewer than 65,536 transport changes during a single callback.
- At block entry the single consumer exchanges pending for nil and owns
  the cursor. It seeks to the corresponding musical position at the new
  tempo and blends the previous signal over at most 128 frames. The loop
  boundary cuts tails. A separate four-slot mailbox handles sample preview.
  Retrigger replaces the previous preview.
- Above 264 frames of lookahead at 48 kHz, a worker prepares mixer history
  before playback starts, seeks or changes plan or loop. The callback
  retains the latest publication and grants the worker one separate
  snapshot borrow. It keeps the old graph running or stays paused until
  the matching cursor is ready. Only the callback consumes live input.
  [Mixer measurements](audio-effects.md#desktop-handoff) cover both
  callback time and the delay before the requested sound is available.
- Old and new plans can overlap during a fade and a third may be pending.
  The UI pins the original and a variant for instant A/B switching, leaving
  at least one slot free. Each pending or active reference holds one atomic
  borrow. Republishing an active plan is safe. Only the UI reclaims an
  unpinned slot after observing zero borrows or joining the device.
- Keys uses four sample banks of up to 32 MiB decoded each. The UI
  precomputes the 128 pitch increments for each. It publishes a voice
  by setting an atomic active flag after initialization. The callback
  reads up to 16 voices, adds them to the master using the same scalar
  sampler, and clears each flag after its last read. A bank is reusable
  only when none of its voices are active. Overload rejects a new trigger
  with a visible notice. Preview and live keys are monitoring signals.
  Export includes only committed music.

## Backend and verification

Odin supplies miniaudio, SDL3 and SDL_ttf bindings. SDL chooses the
platform renderer. Text uses Inter from Nix at physical pixel sizes.
Revisit direct CoreAudio and Metal after measuring native latency and
frame costs. See [audio](audio.md) for numerical contracts and
[performance](performance.md) for benchmark methodology.

`just check` uses a null device, actual bundles, live plan swaps and a
hidden software surface. Capture a project with no audio device or visible
window, using a fresh output path.

```sh
build/sig-editor Afterglow.sigproj --snapshot build/steps.png
build/sig-editor Afterglow.sigproj --snapshot build/keys.png roll air-0
build/sig-editor Afterglow.sigproj --snapshot build/four-bars.png compose air-0
build/sig-editor Afterglow.sigproj --snapshot build/mixer.png mixer main-0 6290
build/sig-editor Afterglow.sigproj --snapshot build/levels.png loudness main-0 6290
```

Optional arguments select a clip ID, absolute playback tick and a replacement
sample ID to view an A/B comparison without opening a device or writing edits.
With a tick, the real callback runs offline over the preceding 100 ms to
measure the meters. No transport state is written. Physical audio latency, real
speaker output, native panel interaction and GPU presentation remain
unverified by these tests. See the [silent hardware probe](performance.md) for
separate measurements on the default device.
