# 003 · Enter a note and shape a phrase

**Decision, 29 December 2026.** Let the musician choose each note's
default length and edit a whole phrase with one reversible gesture.
Keep one-shot playback available for the same sample as held playback.

## Evidence

The original poster in [a producer discussion about moving from FL Studio
to Ableton](https://www.reddit.com/r/ableton/comments/1qweli9/) values
single-click entry and remembering note length. Others prefer a stable
grid. A [question from a new FL Studio user](https://www.reddit.com/r/FLStudioBeginners/comments/1mko2c4/piano_roll_notes_stuck/)
illustrates how an implicit last length can be difficult to discover.
[Producers sharing piano roll shortcuts](https://www.reddit.com/r/FL_Studio/comments/cr0420/)
describe the usefulness of instant repetition, drag-copy and octave
moves. These are public reports. They do not measure usability in Sig.

## Decision and tradeoffs

- Grid is predictable on a fresh roll. Last, One-shot and fixed lengths
  are named alternatives. Dragging an edge updates Last without changing
  the selected mode. A coarse snap cannot reduce a shorter note to one
  tick. Alt enables a deliberate fine edit.
- A group keeps its internal intervals and timing while moving. The
  earliest boundary limits the group. Repetition rounds its span up to
  the grid. A numeric clipboard targets the selected sound, so it needs
  no stale IDs or pointers after switching projects.
- The piano roll selects one sample within one shared pattern. Cross-sound
  selection would need explicit rules for pasting and routing. Revisit
  it when arranging drum fills and doubled parts across several sounds.
- A zero duration preserves the original sample trigger. Positive
  durations are exact gates. A sustain region belongs to the sample.
  Reconsider per-note sample regions when independent articulation or
  multisampling is implemented.

## Get out of the loop

In [MusicRadar's producer interviews](https://www.musicradar.com/music-tech/8-pro-producers-show-how-to-break-out-of-the-loop-and-turn-basic-ideas-into-finished-tracks),
Eats Everything and Lawrence Hart describe building out a timeline and
subtracting parts. [Ableton users](https://www.reddit.com/r/ableton/comments/101jl0e/)
describe similar ways to get past an eight-bar loop. This points to a
useful first test. Repeat a whole section, drop out one instrument on the
second pass, and change a phrase there without touching the first pass.

The ruler selects one interval for audition, repetition and export. Repeat
keeps shared patterns, mute belongs to an occurrence and Unlink preserves
the clip ID. Refuse to split a clip at a boundary or overwrite an occupied
destination until those operations have explicit semantics. Revisit when
the arrangement supports trimmed clips.

## Choose a sound inside the beat

One [FL Studio user](https://www.reddit.com/r/FL_Studio/comments/qxvd7j/)
describes a temporary replacement that returns to the original hit.
[A producer working in Ableton](https://www.reddit.com/r/ableton/comments/10mvymn/)
reports that a second preview hit obscures the comparison. [Another](https://www.reddit.com/r/ableton/comments/zioxre/)
wants to cycle through sounds while a drum pattern plays.

Keep isolated preview on a normal click. Swap auditions a complete proposed
mix while the selected clip loops. A and B stay ready to alternate without
reloading. Only Keep writes history. An explicit warning explains that
choosing a sample already in the pattern combines lanes. The next test
is to compare three kicks, return to the first and recover an unrelated
edit from history. Revisit the sidebar mode if it interrupts frequent
edits between auditions.

## Check with musicians

Time a first chord, its octave double and an independent second phrase
starting with an empty pattern. Count unexpected edits and whether people
can restore the intended note length unaided. Try a mouse, trackpad and
keyboard-only workflow. No participant study has been run yet.
