# Mixer gain and pan automation

The track's static gain and pan apply until the first point of each enabled
lane. A point replaces one value from its exact frame onward. A bypassed
lane leaves the static value in control. Muting and soloing still apply.

A **step** holds its value up to the next point. A **linear** segment from A
to B interpolates in dB or pan using `(frame - A) / (B - A)`. The new point
owns frame B. For example, a gain ramp from −12 to 0 dB passes through
−6 dB halfway. Each point's absolute tick is rounded once at the plan's
sample rate. An abrupt step can click. Use a short linear segment when a
smooth transition matters.

The final value holds through the remaining song and effect tails. Points
alone never extend playback. A seek starts at the destination value. Each
lap of a loop uses the absolute song position, including loops beginning
between points. Live inputs follow the parked frame during pause and hold
the ending position after single-pass playback.

## Signal path

Track inserts precede the fader. Convert gain to amplitude using
`10^(dB / 20)`. Pan runs from −1 to +1, attenuating the opposite channel
linearly. Both values affect the track meter, main output and all sends.
Receiving buses use their own automation after their own inserts.
Source stems, pre-master feeds, range renders and playback share these
rules.

The compiled routing table owns numeric frame positions and slopes.
The callback locates the segment by binary search at tile and loop
boundaries, then evaluates each sample from the original endpoints. It
does no allocation or document lookup. Delay compensation subtracts each
rack's accumulated output delay before evaluating the fader. This keeps
parallel paths on the same song frame even when several loop seams fit
inside a single lookahead window.

For temporary audition, `mix_target` packs a target for one control.
`preview_target` takes that word with the same plan and row. The other
lane continues moving. A negative row releases the override. The 5 ms
crossfade blends linear amplitude or pan with the moving curve and starts
at the first valid rack output after a cold seek. Downstream lookahead
can still delay the audible response. The routing validator computes a
safe ceiling for one fader while every other track is at its loudest
allowed static or automated setting. The preview clamps there. Persistent
edits still undergo full validation.

## Measuring callback cost

From the repository's pinned shell run the following.

```sh
mkdir -p build
odin test tests/audio -vet -o:speed -define:ODIN_TEST_THREADS=1 \
  -define:ODIN_TEST_NAMES=audio_tests.automation_capacity \
  -define:SIG_AUTOMATION_BENCH=true -out:build/automation-tests
```

An Apple M4 Max running native arm64 macOS with Odin dev-2026-12 measured
1,000 metered 64-frame calls per case. The larger fixture uses 64
simultaneous stereo voices and one send per voice to 64 separate returns.
All 128 rows move gain and pan between consecutive ticks at 120 BPM, for
4,096 points. The static run keeps the same routing. The smaller fixture
uses eight voices and eight returns.

| Rows | Rate | Static median | Automated median | Automated p99 | Automated maximum |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 16 | 48 kHz | 2.3 µs | 12.5 µs | 13.5 µs | 22.5 µs |
| 16 | 192 kHz | 1.7 µs | 9.6 µs | 11.3 µs | 19.5 µs |
| 128 | 48 kHz | 11.4 µs | 66.5 µs | 76.9 µs | 82.1 µs |
| 128 | 192 kHz | 10.4 µs | 64.7 µs | 74.0 µs | 82.4 µs |

This synthetic run excludes devices, plug-ins, inserts and the desktop
callback wrapper. It measures this mixer's cost in isolation. Hardware
deadlines and scheduling reliability need separate tests.
