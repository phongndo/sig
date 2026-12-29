# Start a project from a WAV, FLAC or MP3

Use a local file you have permission to work with. Choose a new destination in
an existing folder. Sig adds the `.sigproj` extension if you omit it.

## Desktop

Choose **File > New from recording…** or press **Cmd/Ctrl+Shift+O**. Select
the recording, then choose **Create project…** or press Enter to pick a
destination. Sig opens a [linear audio clip](linear.md) on a 120 BPM grid.

On the Arrangement timeline, dropping a WAV, FLAC or MP3 adds an
[audio track](linear.md) to the current project at that position. Drop
outside the timeline to open the creation dialog for an MP3, FLAC or WAV
over 16 MiB. Smaller WAVs there become sampler sounds. Use the File menu to
start a new project with one of those sounds.

## Command line

Replace `My recording.wav` with your local file.

```sh
sig reference "My recording.wav" Listening --bpm 127.125 --linear --json
sig --project Listening.sigproj inspect
sig --project Listening.sigproj analyze peaks --rate 44100
sig --project Listening.sigproj render --rate 44100 --output check.wav
```

For an exact duration check, replace `44100` with the `rate` returned by
`reference` and compare the rendered `frames` with the import result. The
ordinary render default is 48 kHz. A full render of a 16-bit source at its
native sample rate preserves the PCM samples. The rendered WAV has a new
header and omits ancillary chunks. Wider sources retain their original bits
in the project asset and render to the usual stereo PCM16 output.

## Listen workspace

From the Sig checkout, open the project above with the optional
[Listen profile](../examples/listen.lua).

```sh
sig-editor Listening.sigproj --config examples/listen.lua
```

Press Space to play. The spectrum stays open while switching between
Arrangement and Mixer. Drag in the waveform with Shift+Alt to mark a
passage, then choose **Fit selection** and **Export loop**. The export
goes under `renders/`. **Fit song** restores the overview. The preview
keeps your personal layout intact. Changes to track gain or pan save to
the project and can be undone.

## What Sig creates

**New from recording** and `sig reference --linear` start with an audio
clip. Its source range is known from the first revision. MIDI export skips
the recording, even before you trim it. Omit `--linear` to start with a
sampler trigger instead. This keeps existing scripts and older projects
editable as notes. A first audio trim or split gives those clips a source
range too.

The project contains `assets/reference.wav` at the source sample rate.
The original file can then move or go offline. The project has one track at
unity, centered pan, a single clip starting at zero and no effects or sends.
The track, pattern, sample, clip and note each have ID `reference`.
The note plays the file once at key 60 and velocity 127. It runs to the last
frame without a fade or retrigger.

The optional tempo sets the editing grid. It defaults to 120 BPM and accepts
20 through 400 with up to three decimal places. There is no tempo detection,
time stretching, silence removal or normalization. The clip ends on the last
tick whose rounded frame falls at or before the source end. A full render
includes the source tail, which can extend a fraction of a tick past that
grid boundary. An explicit tick range stops at the requested end.

When you launch the desktop editor with this project and the clip spans at
least eight bars, the timeline fits the whole recording and playback starts
in Once mode so the final samples are audible. Drag along the ruler or
through the waveform to seek. Shift+Alt-drag selects a loop to the nearest
grid tick. On macOS use Option for Alt. Drag the header to move the clip.
Use **Cmd/Ctrl+0** to return to the overview after zooming and
**Cmd/Ctrl+Shift+0** to inspect a loop or selected clip. These two commands
leave the transport and loop boundaries in place.

Enabling Loop uses the tick boundary. The editor mixes at 48 kHz
and resamples other rates during playback.

## Input formats

- **WAV** is copied byte for byte, including metadata. Supply mono or stereo
  integer PCM with 8, 16, 24 or 32 bits per channel. A mono file stays mono
  on disk and plays at unity through both channels. Float WAVs are unsupported.
- **FLAC** decodes to PCM16 for sources of up to 16 bits or PCM24 for
  sources of up to 24 bits. Use native `.flac` files.
- **MP3** decodes to PCM24. Constant and variable bitrates are supported with
  a fixed sample rate and channel count. Standard ID3v2 headers and ID3v1
  trailers are accepted. Free-format streams and other trailing tags are
  unsupported. Decoded duration can include encoder padding when gapless
  timing metadata is missing. Decoding cannot restore lost detail.

For FLAC and MP3, mono input goes to both channels at unity. Stereo input
keeps each channel separate. The imported WAV omits tags and artwork. The
`bits` in the JSON response describes this WAV. Decoding uses the built-in
miniaudio library only during creation. Reopening and playback need only
the saved WAV.

## Limits and file safety

- Supply a regular local file up to 256 MiB at 8,000 through 192,000 Hz.
  The audio must span at least one grid tick and at most 600 seconds.
- Each project audio plan has a [768 MiB sample budget](recording-capacity.md).
  Each distinct loaded
  asset costs the larger of its complete file size and `8 × (frames + 1)`
  bytes for decoded stereo floats and an interpolation frame. This allows
  up to 33,554,431 frames for mono or stereo per asset. Ten minutes at
  44.1 or 48 kHz fits. Higher rates can reach the budget sooner.
- Creation streams the audio and checks the project WAV before saving the
  manifest. It refuses an existing destination, a symlinked source file
  or a symlink in place of the destination directory. Leave the source
  unchanged until the command finishes.
- `reference` is a local creation command. It grants no MCP file access.
  Ordinary sample and shared-library imports retain their 16 MiB file limit.
  Full-length project playback and offline rendering use the larger plan
  budget. Live keyboard audition still has a separate 32 MiB budget.
