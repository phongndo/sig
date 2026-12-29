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

- A held key rings until release. The live controller honors sustain and
  fades over 5 ms after release. A tapped audition plays for one second.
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

## Sound and timing checks

`keys-v1` fixes the tuning (A4 = 440 Hz), six partials and velocity response.
Partials taper from 76% to 94% of Nyquist. Extremely high notes can be
silent at low rates. An immutable pitch bank and interpolated sine table
take about 16 KiB per plan or prepared keyboard using Keys. Phase and
envelope use the absolute note offset, so seeking and splitting a block
need no oscillator warm-up.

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
|---|---:|---:|---:|---:|
| 48 kHz | 25.3 | 30.2 | 31.7 | 46.0 |
| 192 kHz | 25.5 | 30.8 | 31.8 | 55.8 |

A separate compile of 2,048 linked clips sharing one Keys note and 32,767
MIDI-only notes took 0.43 ms. These synthetic checks exclude device I/O,
editor work, effects and plug-ins. They do not establish device latency or
dropout rates.
