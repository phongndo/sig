# Frozen MIDI lanes

A freeze plays one pre-fader instrument print from song frame zero. The
lane is the pair of destination track and MIDI sound. Reusing a pattern
or assigning the same sound to another track keeps those destinations
independent. The MIDI clips stay editable. An ordinary audio clip placed
with **Add audio** remains a separate layer.

## When a print can play

The editor skips an out-of-date print. Render and stem export reject an
audible stale lane with its track and sound IDs. Reprint it, bypass it, or
thaw it. Undo can make the original print current again. A current print
requires its WAV. It can play without the plug-in installed or its preset
file available.

Muting all placements silences the lane and retains the freeze. Unmuting
a different subset changes the source. Removing or moving its last
placement thaws the lane at the end of that transaction. Undo restores
the placement and its print together. A batch that brings an inactive
print back into use must pass the same WAV integrity and memory budget
checks as an explicit enable. Dry runs perform these checks too.

The source fingerprint covers tempo, resolved meter, effective MIDI
channel, the linked preset ID, format, class and saved state digest, and
the ordered unmuted placements that contain this sound. Each distinct
pattern contributes its length, the selected note ticks, keys, velocities
and durations, and the ordered controller events including phases. An
expressive pattern containing another sound makes the print stale.
The fingerprint excludes revision, labels, track mute and solo, unrelated
lanes and mixer edits. Those controls operate on the print during playback.

## Rendering and verification

Each project can hold 32 frozen lanes. Each print is a Sig stereo 48 kHz
PCM16 WAV of up to ten minutes at `assets/<sha256>.freeze.wav`. Compilation
checks the canonical 44-byte header, length, file identity and SHA-256
while decoding. A cache hit requires both file identity and a verified
digest. Identical prints share storage in the 768 MiB plan budget.

The scheduled voice participates in the same balance, automation, sends,
inserts and delay compensation as an ordinary WAV. A release can extend
the full render beyond the last clip. Loops still wrap at the chosen
musical boundary. Rehearsal and in-mix instrument prints replace just the
selected frozen lane in their backing mix.

To benchmark fingerprinting and plan compilation on synthetic data, run
`odin test tests/audio -o:speed -define:SIG_FREEZE_BENCH=true -define:ODIN_TEST_THREADS=1`
in the development shell. The test uses a ten-second print, 128 placements
of a 256-note pattern, 16 warmups and 256 timed iterations. It measures
one initial compile with an empty PCM cache, then the source check and
a full cached compile. It excludes device I/O and plug-in execution.
