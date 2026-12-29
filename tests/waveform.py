"""Independent PCM16 oracle for the CLI sampler. No production codec or DSP code."""

import json
import math
import struct
import subprocess
import sys
import tempfile
import wave
from pathlib import Path

SIG = Path(sys.argv[1]).resolve()
RATE = 48_000
FRAMES = 96_000  # One bar at 120 BPM
# Dyadic impulses straddle the 480-frame and 1024-frame block boundaries
# at 24480 and 24576 when scheduled at tick 960. The last tap tests EOF.
TAPS = {0: 16384, 479: -4096, 480: 8192, 575: -8192, 576: 16384, 577: -8192, 1023: 8192}


def run(*args, body=None):
    payload = json.dumps(body).encode() if body else None
    data = subprocess.check_output([SIG, *args, "--json"], input=payload, timeout=15)
    result = json.loads(data)
    assert result["ok"], result
    return result


def scenario(root, fixture, name, ticks):
    project = root / f"{name}.sigproj"
    run("new", project)
    run("sample", "import", fixture, "--id", "pulse", "--project", project)
    commands = [
        dict(op="track.create", id="a", name="A"),
        dict(op="pattern.create", id="p", name="Pattern", bars=1),
        dict(op="clip.insert", id="c", track="a", pattern="p", tick=0),
    ]
    expected = [0] * FRAMES
    for i, tick in enumerate(ticks):
        commands.append(
            dict(
                op="note.insert",
                pattern="p",
                id=f"n{i}",
                sample="pulse",
                tick=tick,
                key=60,
                velocity=127,
            )
        )
        start = 25 * tick  # 48,000 frames/s * 0.5 s/beat / 960 ticks/beat
        for offset, value in TAPS.items():
            expected[start + offset] += value
    run("apply", "--stdin", "--project", project, body=dict(version=1, commands=commands))

    outputs = [project / "first.wav", project / "second.wav"]
    args = ["--project", project, "--rate", str(RATE)]
    for path in outputs:
        run("render", "--output", path, *args)
    assert outputs[0].read_bytes() == outputs[1].read_bytes(), "non-deterministic export"

    with wave.open(str(outputs[0]), "rb") as wav:
        assert wav.getparams()[:5] == (2, 2, RATE, FRAMES, "NONE")
        samples = struct.unpack(f"<{2 * FRAMES}h", wav.readframes(FRAMES))
    for i, target in enumerate(expected):
        left, right = samples[2 * i : 2 * i + 2]
        assert left == right == target, (name, i, left, right, target)

    stats = run("analyze", "peaks", *args)
    assert stats == run("analyze", "peaks", *args)
    peak = max(map(abs, samples)) / 32768
    rms = math.sqrt(sum(x * x for x in samples) / len(samples)) / 32768
    assert stats["peak"] == peak == 0.5
    assert math.isclose(stats["rms"], rms, abs_tol=1e-12)
    assert stats["clipped_frames"] == 0 and stats["frames"] == FRAMES


with tempfile.TemporaryDirectory(prefix="sig-waveform-") as tmp:
    root = Path(tmp)
    fixture = root / "pulse.wav"
    with wave.open(str(fixture), "wb") as wav:
        wav.setparams((1, 2, RATE, 1024, "NONE", "uncompressed"))
        wav.writeframes(struct.pack("<1024h", *(TAPS.get(i, 0) for i in range(1024))))
    scenario(root, fixture, "primary", [960])
    scenario(root, fixture, "boundaries", [0, 983, 2048, 3277])
print("Exact stereo samples, block boundaries, metering and repeat renders passed")
