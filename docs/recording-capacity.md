# Recording capacity

A ten-minute stereo take at 48 kHz has 28,800,000 frames. A 16-bit WAV
with a standard header occupies 115,200,044 bytes. Sig decodes it to
230,400,008 bytes of stereo float PCM, including one silent frame for
interpolation. Three such takes fit in a playback plan. Four exceed its
sample budget. Trimming and splitting preserve the full underlying file,
so they do not reduce its memory charge.

## Limits

- A single asset may cost up to 256 MiB. Sig charges the greater of the
  file size including metadata and the decoded size, 8 × (frames + 1)
  bytes. This applies to mono, stereo and sparse files alike.
- Recording imports and references are limited to ten minutes and
  33,554,431 decoded frames. At 96 kHz the frame limit is reached after
  about 5 minutes 50 seconds. The file limit can apply sooner. Ordinary
  sample imports retain their 16 MiB file limit.
- A plan may use up to 768 MiB for WAV assets, including external impulse
  responses. Each loaded sample ID is charged once even if many clips use
  it or its audio is already cached. Placing a recording checks unmuted
  clips before publishing its file. Templates must fit all copied assets.
- The editor limits shared PCM to 1 GiB across snapshots, including
  concurrent decode reservations, auditions and older versions still in
  use. Replacing several large sources together can hit this limit. After
  the previous playback and preview have retired, reload to retry.
- These figures cover sample data. Plan structures, effects, capture and
  device buffers, and display peaks use additional memory. The stereo clip
  peak pyramid costs about one byte per source frame. Offline rendering
  and stem export each use their own plan, released at the end of the pass.
  Concurrent exports have independent budgets. The ten-minute offline
  duration limit includes effect tails for a full mix.

## Ownership and invalidation

Each compilation opens the asset through the project directory without
following links. On supported filesystems, an open file's volume and file
identity, size, modification time and change time identify a previous
decode. Missing or inaccessible paths fail even when an older plan still
plays. Sig reads new audio in 64 KiB blocks, checks the file metadata again
and stores the decoded samples in owned memory. It never maps the source
file into playback. Each new decode gets a generation number so a
same-length replacement refreshes the waveform.

This is a metadata check. A filesystem reporting stale or indistinguishable
metadata can hide in-place edits. Prefer atomic file replacement and use a
local filesystem with high-resolution timestamps. Sig skips reuse when
an identifier is unavailable or POSIX timestamps have only whole seconds.

An editor owns one stationary `audio.Asset_Cache`. Each compiled snapshot
or project audition holds a separate `audio.Asset_Lease`. Keep its arena
and lease alive until all readers finish, including the outgoing side of
a crossfade. Release the lease with `audio.release_assets` before reusing
the slot or on shutdown. A failed compilation releases partial acquisitions.
The last release frees the PCM. The callback only reads immutable sample
slices. File access, allocation, locking and release happen outside it.
Callers omitting the lease own a private decode in their plan arena.

## Reproducing the measurements

Run from the checkout in the pinned development shell on macOS.

```sh
mkdir -p build
odin build benchmarks/recording -o:speed -out:build/recording-bench-run
for mode in uncached five ten; do
  /usr/bin/time -l build/recording-bench-run "$mode"
done
/usr/bin/time -l build/recording-bench-run
```

On a MacBook Pro with Apple M4 Max, each process generated its own
48 kHz stereo PCM16 impulse files, compiled once, then changed track gain
31 times while rotating three plan arenas. Times include retirement and
compilation. The first compile reads newly written files, so the OS file
cache may already be warm. Peak resident memory covers the benchmark
process. These figures exclude editor drawing, saving, and audio devices.

| Tracks and duration | PCM reuse | First compile | Edit median | Edit p95 | Peak RSS |
| --- | --- | ---: | ---: | ---: | ---: |
| 1 × 5 min | No | 33.1 ms | 28.43 ms | 29.45 ms | 332.1 MiB |
| 1 × 5 min | Yes | 27.6 ms | 29.6 µs | 44.5 µs | 112.4 MiB |
| 1 × 10 min | Yes | 57.2 ms | 28.7 µs | 36.8 µs | 222.2 MiB |
| 3 × 10 min | Yes | 171.4 ms | 77.9 µs | 88.4 µs | 661.7 MiB |
