# Print a MIDI lane through an instrument

Use `--track` and `--lane` together to turn every unmuted placement of a
MIDI-only sound on one track into a stereo WAV. The track and lane arguments
are the **track ID** and **sound ID**. Look them up with `sig inspect`, which
also reports the project revision. Use that revision in the print command.

```sh
sig --project Study.sigproj inspect --json
sig clap bounce ./Keys.clap --project Study.sigproj --expected-revision 7 \
  --track piano --lane part --preset soft --output piano.wav --json
sig vst3 bounce ./Keys.vst3 --project Study.sigproj --expected-revision 7 \
  --track piano --lane part --in-mix --output study.wav --json
```

Choose a trusted local instrument every time. A module runs native code
inside the CLI process. Select a class with `--plugin-id` if needed. Restore
one trusted `--state FILE.sigstate` or `--preset ID`, then optionally
override controls with `--set ID=VALUE,...`. Opening a project never starts
a print. There is no MCP tool to execute the module.

To hear the instrument on ordinary playback and pass the project to
another musician, [freeze the lane](commands.md#freeze-an-instrument)
with its linked preset. A freeze stores a single verified print in the
project and keeps the notes editable.

## Choose what to hear

- **Lane alone** is the default. The file starts at project frame zero and
  runs through the last matching unmuted clip plus instrument tail. This
  preserves the lead-in for alignment. Track inserts, automation, fader,
  mute, solo and sends are bypassed. Other audio assets need no decoding.
- **Full arrangement** with `--in-mix` adds the instrument to its strip
  before inserts, automation and fader. Backing tracks, sends, master
  processing and their tails follow the same path as Rehearse. The track
  needs an active route to Master and must be audible under mute and solo.

The instrument receives the project meter and tempo, the track’s MIDI
channel (default 1) and scheduled notes in real-time processor mode.
The CLI pulls 128-frame blocks without an audio device. It shortens blocks
for dense passages and the end of the score. An instrument that uses
randomness or external state may sound different on each run.

## Expression and timing

Sustain holds a released key while CC64 is at least 64. Pedal up, a
retrigger of the same pitch or the end of the clip releases it. This works
without a pedal mapping in the instrument. Within one tick the order is
`before`, releases, `attack`, new notes, `after`. Equal-phase gestures follow
pattern order. The earlier clip finishes and returns its controls to neutral
before an adjacent one starts.

Pitch bend, modulation and channel pressure require a CLAP port accepting
raw MIDI or a writable VST3 MIDI mapping on that channel. Missing support
stops the print before the first block. A plug-in can accept MIDI and
ignore it. VST3 receives separate note and parameter queues. For multiple
values on one parameter at one sample, the last one wins. Overlapping notes
of one pitch need note IDs. Use one sound per expressive pattern and avoid
overlapping expressive clips with other placements on the selected lane.

A pass allows 32,768 notes and 32,768 controller events including repeats.
At most 448 events can be dispatched at one frame, including pedal releases
and generated resets. An indivisible group over that limit stops the print.

## Output and verification

The destination must be new. The CLI checks the requested revision before
loading the instrument and compares the exact project manifest again before
publishing. No edit to the arrangement is made. To place a long print back
in the project, use [audio import](commands.md) at tick zero. Sample import
has a separate 16 MiB limit.

The WAV is stereo PCM16 at 48 kHz by default. `--rate` accepts 8000 to
192000 Hz. The CLI removes reported latency, rejects latency above ten
seconds, caps the instrument tail at ten seconds and rejects a change to
either timing after the first block. The complete file including tails must
fit within ten minutes and the WAV size limit.

The JSON reply names the output, instrument class, track, lane and revision.
`tap` is `pre-fader` for the instrument contribution. `rendered_frames` is
`input_frames` plus `tail_frames` and, for `in_mix`, `mix_tail_frames`.
The reported instrument and mixer latencies have already been removed.
Check `tail_capped`, `peak` and `clipped_frames` before keeping the print.
