# Measure loudness

Use `sig analyze loudness` to check a stereo mix or compare a proposed edit.
It measures the same master signal as [render](audio.md#files-analysis-and-limits)
before PCM16 conversion, so an overloaded mix can read above 0 dBTP.
It leaves the project, history, transport and output files alone.

```sh
sig --project Beat.sigproj analyze loudness
sig --project Beat.sigproj analyze loudness --from 3 --to 7 --rate 44100 --json
sig --project Beat.sigproj analyze loudness --edits try.json --expected-revision 2 --json
```

The API method `loudness` and [MCP](agent-protocol.md) tool `sig_loudness`
take the same arguments as `analyze` and `sig_analyze`. A client comparing
two mixes should pass the same `expected_revision` on both requests.
A nested [edit batch](commands.md) can carry its own revision guard.
Transient `listen` options apply to the resulting draft. For example, this
measures bars 3–6 of the kit alone at the default 48 kHz.

```json
{"expected_revision":2,"from":"3","to":"7","listen":{"bus":"kit"}}
```

A whole song includes effect tails. For a section, give both `from` and
`to` or both `start_tick` and `end_tick`. The end is exclusive. Effects
inherit earlier audio through preroll. The meter starts fresh at the
selected frame and receives only the selected samples. A silent section
of a song can be measured. An empty arrangement is a render error.

## Listen to a reading in the editor

Press **Command-Shift-M** on macOS or **Ctrl-Shift-M** on Windows and
Linux. You can also click the Master label or peak readout in the mixer
and choose **Mix** or **Loop**. Both actions are searchable in the
command palette. The inspector measures the saved 48 kHz mix on a
background worker. Playback can continue. Temporary solos, audition
sounds and live inputs stay out of the reading.

- **Go to peak** parks at the reconstructed peak's source frame. The
  footer shows the channel and absolute project time. If a peak falls
  in a tail beyond the playable arrangement, Sig parks at its end and
  keeps the measured time visible.
- Hover over the graph to read momentary LUFS and project time. Each
  window is centered on the time axis. A dense column includes its
  highest and lowest readings. Drag to seek, even during playback.
  Escape during a drag restores the prior position and loop.
- **Enter** measures again in the focused inspector. **Esc** or the
  close icon cancels a running scan. Editing or reloading the project
  invalidates the report. Changing just the selection leaves a measured
  loop available as **Previous loop**. Click **Loop** to replace it.

## Read the result

The response keeps the fields from `analyze peaks`, including linear
`peak`, `rms`, `clipped_frames`, `rate`, `frames`, `revision` and
`audition`. `output` is empty and `preview` is false. For sample levels
alone, `analyze peaks` skips K-weighting and true-peak interpolation.

| Additional field | Meaning |
| --- | --- |
| `integrated_lufs` | Loudness across the measured interval after both gates |
| `momentary_max_lufs` | Loudest complete 400 ms window |
| `short_term_max_lufs` | Loudest complete 3 s window |
| `blocks` | Complete 400 ms windows on a 100 ms grid |
| `gated_blocks` | Windows retained in the integrated result |
| `true_peak` | Estimated peak linear amplitude across both channels |
| `true_peak_dbtp` | 20 × log₁₀ of that amplitude in dBTP |

A logarithmic result is `null` for digital zero or an unavailable
measurement. For example, a 250 ms sound has a true peak but no LUFS
readings. A quiet passage can have finite window maxima while every
block falls below the integrated gate. The CLI prints “unavailable”
for each such field. JSON preserves the calculated precision.

## Algorithm and limits

Sig uses the stereo K-weighting and energy calculation from
[ITU-R BS.1770-5, Annex 1](https://www.itu.int/dms_pubrec/itu-r/rec/bs/R-REC-BS.1770-5-202311-I!!PDF-E.pdf#page=6).
Each channel has a shelf and a high-pass filter. Sig calculates their
coefficients at the render rate using the filter parameters in
[FFmpeg’s ebur128 implementation](https://ffmpeg.org/doxygen/trunk/f__ebur128_8c_source.html).
The 48 kHz coefficients are checked against the published tables.
The meter sums the two channels’ mean square energies and computes
LUFS as −0.691 + 10 × log₁₀ of that sum.

Following [EBU Tech 3341, section 2](https://tech.ebu.ch/docs/tech/tech3341.pdf),
Sig computes ungated window maxima and applies two gates to integrated
loudness. First, discard blocks at or below −70 LUFS. Next, compute the
mean power of the remaining blocks and discard any at or below one tenth
of that mean, a relative threshold of −10 LU. Convert the final mean power
to LUFS. Window boundaries advance in 100 ms steps rounded to the nearest
sample from the selection start. Incomplete final windows are omitted.

Sig’s [true-peak estimator](../src/analysis/truepeak.odin) preserves
every sample and tests three equally spaced intermediate points with
48-tap interpolation. It zero-pads the edges and measures through the
last sample, including any final fraction of a loudness window. Peaks
between interpolation points or near Nyquist may be underestimated.
Other meters can use different filters and edge conventions. These
readings are intended for mixing and comparison without a broadcast
certification claim.

Offline analysis accepts 8,000–192,000 Hz and at most 600 seconds of
audio, with the same [preroll limits](audio.md#files-analysis-and-limits)
as rendering. The gate stores at most 5,997 double-precision block
powers. Only one pass through the mix is needed.

## Reproduce the checks

```sh
just build
odin test tests/analysis -out:build/analysis-tests
python3 tests/loudness.py build/sig
python3 tests/loudness.py build/sig --ffmpeg
```

Only the last command needs FFmpeg’s `ffprobe` with the `ebur128`
filter. It checks Sig’s float measurements against a separate reading
of the rendered PCM16 file. The six-second fixture contains a quiet
100 Hz stereo tone, a louder 1 kHz stereo tone, a left-only passage
and silence. The table shows absolute differences on that fixture with
FFmpeg 9.0.2 on Apple silicon. It describes this comparison only. PCM
rounding, histogram bins and reported metadata precision can affect it.

| Rate (Hz) | Integrated (LU) | Momentary max (LU) | Short-term max (LU) | True peak (dB) |
| --- | --- | --- | --- | --- |
| 8,000 | 0.00348 | 0.00050 | 0.00030 | 0.03423 |
| 44,100 | 0.00881 | 0.00015 | 0.00037 | 0.00300 |
| 48,000 | 0.00845 | 0.00049 | 0.00027 | 0.00500 |
| 96,000 | 0.00385 | 0.00010 | 0.00033 | 0.00500 |
| 192,000 | 0.00178 | 0.00018 | 0.00040 | 0.00500 |

Odin tests also cover a fractional 100 ms hop at 11,025 Hz, block
partitioning, stereo channel weighting, silence, both gates, window
boundaries and an intersample peak. The CLI checks include a draft
that clips, revision conflicts and unchanged project files.

## Reuse the meter

The synchronous `api.measure_mix` call takes a caller-owned
`analysis.Loudness_Meter`. Keep it at a fixed address on one worker.
Optional atomic progress counts measured frames, excluding preroll.
Cancellation is checked between offline processing blocks. On success,
`meter.power[:report.blocks]` holds the momentary curve in linear power
at window ends 0.4 s, 0.5 s and so on. Use `analysis.loudness_lufs`
to convert each point for display.

For rolling levels alone, initialize `analysis.Loudness_Levels` with
`analysis.loudness_levels_init` before processing. Feed stereo frames
to `analysis.loudness_step`. A true return signals a new 100 ms boundary.
The `momentary` and `short_term` powers become available at 4 and 30
hops respectively. This fixed-size path requires no allocations.
Transfer powers to a reader for logarithmic conversion. Reset at a
discontinuity when earlier audio should be excluded. Sig’s playback
callback does not run this meter.
