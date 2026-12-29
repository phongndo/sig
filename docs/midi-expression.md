# Playing an instrument with MIDI expression

Choose a MIDI input, arm a trusted [CLAP or VST3 instrument](plugins.md)
and hold a note while moving the pitch or modulation wheel. A keyboard
with channel aftertouch can also change the sound as you press harder.
Try MIDI channel 1 first. The instrument and its preset determine what
you hear, including the pitch bend range.

Sig sends 14-bit pitch bend, 7-bit modulation (CC1) and 7-bit channel
pressure. Hardware events share the notes' timing, including short bursts
up to 10 ms. Computer keys play on MIDI channel 1, so a hardware wheel
on that channel can affect them too. The built-in sampler ignores these
three messages. Polyphonic aftertouch, MPE, MIDI 2.0 and MIDI learn
are outside this path.

## Recording a performance

**Keep the stereo WAV for the sound you heard.** The matching MIDI file
includes the notes with sustain-adjusted durations, pitch bend, CC1 and
channel pressure. Sig records what it sent to the host. A plug-in can
ignore a message or map it to a parameter. The file contains no preset,
bend-range setting or plug-in parameter automation.

You can move a wheel during count-in and hold it over the downbeat. Sig
writes its starting value before the first recorded note. If the take has
notes, it also keeps controller messages on channels without notes. A
take without notes produces only a WAV. A take that exceeds the
[controller budget](played-notes.md#limits-and-ownership) keeps the notes
and audio with a warning.

Import the MIDI companion into Sig to edit the notes. Use
[`--expression`](commands.md#edit-midi-expression) to edit wheel and
pressure messages for rehearsal and export when each source channel with gestures also
contains notes and the file fits the project limits.

In the arrangement, [native Keys](native-keys.md) play the pedal and
pitch wheel (±2 semitones). Gated loop samples follow the pedal. Neither
plays CC1 or channel pressure. This applies to events in a pattern.
Play [Electric keys with a controller](native-keys.md#live-pitch-wheel)
to bend held notes per channel and keep the gestures in a take.

## Rehearse recorded expression

Choose a MIDI-only sound and a clip, then open the trusted instrument and
[listen in Song mode](plugins.md#listen-to-a-midi-lane-in-the-song).
The pass follows the track's MIDI channel. The host uses CC64 to delay
note releases. It also sends modulation, pitch bend and channel pressure
at their scheduled times, resetting changed controls at the clip boundary.

For those three messages the CLAP instrument must accept raw MIDI, or
the VST3 instrument must publish a writable mapping on that channel.
If the plug-in lacks a required mapping the pass stops with a diagnostic.
When two VST3 messages address the same parameter at one sample offset,
the last value wins. Set pitch bend range inside the instrument.

Keep the expressive lane on its own track. Overlapping expressive
placements and mixed sounds in the same expressive pattern are ambiguous.
The pass supports 32,768 source controller events including repeats and
448 events at one frame including generated releases and resets.

## Which instruments respond

- **CLAP** uses the first [note input](https://github.com/free-audio/clap/blob/e0657772aac32bb40ab383d9bc2e342ee77aab6a/include/clap/ext/note-ports.h).
  A MIDI 1.0 port receives raw MIDI notes and controllers. If the port also
  supports native CLAP notes, Sig sends native notes with IDs and raw MIDI
  controllers. Each note is [encoded only once](https://github.com/free-audio/clap/blob/e0657772aac32bb40ab383d9bc2e342ee77aab6a/include/clap/events.h).
  Some dual-dialect instruments ignore mixed events. A native-only CLAP
  port gets notes without these controllers.
- **VST3** uses the first event input and the instrument's
  [IMidiMapping assignments](https://steinbergmedia.github.io/vst3_doc/vstinterfaces/classSteinberg_1_1Vst_1_1IMidiMapping.html).
  Sig sends timed changes only to exposed, writable parameter IDs mapped on
  the incoming channel. If two messages address one parameter at the same
  sample, the last wins. The instrument decides how to interpolate changes.
  Outside the bus's declared channel range, notes fall back to MIDI
  channel 1 and controllers are ignored. Reopen the instrument if its
  assignments change.

## Releasing notes

CC64 holds released keys on the sending channel. CC121 lifts that pedal,
finishes deferred notes and returns changed controllers to neutral while
you keep playing held keys. CC120 and CC123 release all voices on that
channel. Panic releases every voice and resets changed controllers.
Neutral means centered bend, zero modulation and zero pressure.

If controller traffic overwhelms the input queue, Sig protects note releases
and pedal messages first. It discards the overloaded batch of wheel and
pressure changes and returns those controllers to neutral. Move a wheel
again to resume control. If the note queue itself fills, Sig releases the
held notes.
