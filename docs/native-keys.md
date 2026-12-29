# Native Keys and MIDI-only sounds

Use `keys-v1` for a pitched sound that travels with the project. A soft strike
has a rounded attack. Play harder for a brighter metallic onset and longer
decay. A pair of quiet, slightly detuned voices gives the sound stereo width.
Use `midi` for a silent score, for example to record a part before choosing an
instrument. Both keep ordinary note timing, pitch and velocity.

These sound kinds need no WAV, sample loop, waveform or cache lease. A WAV
left over under the same ID has no effect. The default sound kind still
plays the project's WAV. Recordings and convolution impulses require real
audio data.

## Playing and arranging

Press **K** on a blank project and play the Z and Q rows. Enable a MIDI
device from the Keys header to play a controller. Keep take commits a new
part. Use **+** in Sounds to add keys or a silent MIDI lane directly.
Choose another row to change the sound for new notes.

Press and hold a key in the piano roll or the Electric keys inspector.
Drag across the keyboard to play a glissando. With **Hold keys** on,
leaving the keys releases the note and moving back plays a new one.
Release the button or press **Esc** to finish. Each pitch you touch
plays once, even if you move around within the key. **One-shot** lets
each sound finish on its own, including WAV previews.

Turn on **Keys** with **K** before playing to capture pointer notes
alongside typing. With Keys off, pointer playing is a preview. The
keyboards highlight held pitches, including sustained MIDI notes.
Typing, the pointer and a MIDI controller can hold the same pitch
independently. Changing octave leaves already held pitches alone.

- A held key rings until release. The live controller honors sustain and
  fades over 5 ms after release. A one-shot Electric keys note plays for a second.
  Live notes use the same dry, post-master monitor path as the sampler.
- Arrangement playback and rendering apply the track mixer, inserts and
  routing. The taper fits **inside** the note, up to 5 ms or half the note,
  whichever is shorter. A note with zero duration gets one sixteenth,
  shortened at the pattern boundary. This is the same gate used by the
  plug-in score.
- MIDI-only notes preserve clip length and take capture. They use the usual
  live controller slots to track note-offs and pedal state. They consume
  zero arrangement voices. The compiler skips these notes once per pattern
  even when thousands of clips reuse it.

## Sustain in a pattern

By default, MIDI import lengthens notes held by the pedal. Import with
[expression](commands.md#edit-midi-expression) to keep the original key
releases and edit pedal moves separately. In playback and rendering, a
sustain value of 64 or more holds released Keys notes and looped WAVs
with positive note durations. The controller leaves one-shots, unlooped
WAVs and recordings alone. These sounds ignore modulation, bend and pressure.

A held note ends at the first pedal lift, the next strike of that pitch
on the same sound, or the clip end. A strike only cuts notes already
released. At a shared tick, only controllers in the `before` phase can
catch a release. Every placement starts with the pedal up, even when
clips overlap. Linked placements share one calculation in pattern ticks.
The compiler converts the resulting gates to frames at each placement,
so the audio callback needs no controller queue.

## Sound and timing checks

`keys-v1` fixes the tuning (A4 = 440 Hz), six partials and velocity response.
Partials taper from 76% to 94% of Nyquist. Extremely high notes can be
silent at low rates. An immutable pitch bank and interpolated sine table
take about 16 KiB per plan or prepared keyboard using Keys. Phase and
envelope use the absolute note offset, so seeking and splitting a block
need no oscillator warm-up.

The output trim is 0.25 per voice. At 48 kHz and velocity 127 with a
unity fader, eight simultaneous low keys (MIDI 36–43) peaked at 0.656
and eight stacked C4s at 0.751 in the one-second reference check.
This leaves headroom for those voicings. More voices, track gain and
processors can still overload a mix. The dry keyboard uses the same
velocity response live and on a kept take. Compare before the mixer.

Run the optimized audio tests in the pinned shell with the optional
benchmark enabled.

```sh
odin test tests/audio -out:build/keys-test -vet -thread-count:4 -o:speed \
  -define:ODIN_TEST_THREADS=1 -define:SIG_KEYS_BENCH=true
```

On an Apple M4 Max with Odin dev-2026-12, a metered track looping 64 held
notes (keys 32–95, velocities 64–127) took the following time in microseconds
per 64-frame block. Each run warmed up for 128 blocks and measured 4,096
with both Odin allocators set to panic during processing.

| Rate | Median | p95 | p99 | Max |
| --- | ---: | ---: | ---: | ---: |
| 48 kHz | 24.8 | 25.3 | 29.5 | 40.1 |
| 192 kHz | 24.8 | 25.2 | 29.6 | 41.7 |

A separate compile of 2,048 linked clips sharing one Keys note and 32,767
MIDI-only notes took 0.39 ms. These synthetic checks exclude device I/O,
editor work, effects and plug-ins. They do not establish device latency or
dropout rates.

The same benchmark compares compile time for explicit pedal moves
against equivalent pre-lengthened notes. On that machine, the median
of 21 paired trials at 48 kHz with 16 voices and 4,096 CC64 events was
4.94 ms versus 1.37 ms for a single 32,768-note pattern. For 2,048
placements of a 16-note pattern it was 1.47 ms versus 1.44 ms.
These timings cover plan compilation only.
