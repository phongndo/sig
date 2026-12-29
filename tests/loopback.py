"""Exercise the cable calibration workflow with generated WAVs only."""

import hashlib
import json
import os
import random
import subprocess
import sys
import tempfile
import wave
from array import array
from pathlib import Path

SIG = Path(sys.argv[1]).resolve()
RATE = 48_000


def command(*args, code=0, human=False):
    p = subprocess.run(
        [SIG, *args, *([] if human else ["--json"])],
        cwd=root,
        env=env,
        capture_output=True,
        timeout=15,
    )
    assert p.returncode == code and not p.stderr, (args, p.returncode, p.stdout, p.stderr)
    if human:
        return p.stdout.decode()
    data = json.loads(p.stdout)
    assert data["ok"] == (code == 0), data
    return data


def take(samples, *args, channels=2, rate=RATE, reject=False):
    path = root / "Raw take.wav"
    samples = array("h", samples)
    if sys.byteorder == "big":
        samples.byteswap()
    with wave.open(str(path), "wb") as w:
        w.setparams((channels, 2, rate, 0, "NONE", ""))
        w.writeframes(samples.tobytes())
    original = path.read_bytes()
    report = command("loopback", "measure", path, *args, code=1 if reject else 0)
    assert path.read_bytes() == original
    if reject:
        assert "recommended_offset_frames" not in report and report["error"]["code"] == "loopback"
        return report["error"]["message"]
    return report


with tempfile.TemporaryDirectory(prefix="Sig calibration ") as tmp:
    root = Path(tmp).resolve()
    config = root / "config"
    env = dict(os.environ, SIG_CONFIG_HOME=str(config), HOME=str(root), USERPROFILE=str(root))
    command("settings", "set", "recording_offset_frames", "900")
    settings = config / "settings.json"
    before = settings.read_bytes()
    reference = root / "Probe.wav"
    info = command("loopback", "reference", reference)
    assert info["sample_rate"] == RATE and info["frames"] == 7 * RATE and info["channels"] == 2
    assert info["peak"] == 1 / 32 and info["probes"] == 5
    data = reference.read_bytes()
    # A change to the probe waveform would affect old calibration projects.
    assert (
        hashlib.sha256(data).hexdigest()
        == "fbc759e7698de12b2909bf8dd94cb538c7e579ec229346ab716ae9b3aeedfda4"
    )
    command("loopback", "reference", reference, code=1)
    assert reference.read_bytes() == data
    warning = command("loopback", "reference", "Copy.wav", human=True)
    assert "Feedback" in warning and "monitoring" in warning and "headphones" in warning
    assert (root / "Copy.wav").read_bytes() == data
    project = root / "Loop.sigproj"
    command("reference", reference, project, "--linear")
    rendered = root / "Render.wav"
    command("--project", project, "render", "--output", rendered)
    assert rendered.read_bytes() == data
    manifest = (project / "project.json").read_bytes()
    with wave.open(str(rendered), "rb") as w:
        stereo = array("h", w.readframes(w.getnframes()))
    if sys.byteorder == "big":
        stereo.byteswap()
    left, right = stereo[::2], stereo[1::2]
    assert max(stereo) == -min(stereo) == 1024 and left != right
    # The raw signal is 5 ms late. A -211 setting was in force at capture,
    # distinct from today's +900 and from the recommended absolute -240.
    late = array("h", [0]) * 480 + stereo
    report = take(late, "--offset", "-211")
    assert report["recommended_offset_frames"] == -240
    assert (report["applied_offset_frames"], report["placed_error_frames"]) == (-211, 29)
    for i, row in enumerate(report["channels"], 1):
        assert row["input_channel"] == row["output_channel"] == i
        assert row["probe_frames"] == [240] * 5 and row["min_correlation"] == 1
    # Shift the rendered take earlier and invert it. The cue uses output 2
    # regardless of which physical input socket captured it in mono.
    report = take((-x for x in right[117:]), "--channel", "2", channels=1)
    assert report["delay_frames"] == -117 and report["recommended_offset_frames"] == 117
    assert "placed_error_frames" not in report and "applied_offset_frames" not in report
    assert report["channels"][0]["inverted"]
    text = command("loopback", "measure", "Raw take.wav", "--channel", "2", human=True)
    assert "INVERTED" in text and "117" in text and "unchanged" in text

    mono = ("--channel", "1")
    assert "channel" in take(left, channels=1, reject=True)
    assert "swapped" in take(right, *mono, channels=1, reject=True)
    assert "bleed" in take(
        (a + b // 2 for a, b in zip(left, right)), *mono, channels=1, reject=True
    )
    assert "echo" in take(
        (a + left[i - 305] // 2 for i, a in enumerate(left)), *mono, channels=1, reject=True
    )
    assert "short" in take(stereo[: 6 * RATE], reject=True)
    assert "48 kHz" in take(stereo, rate=44100, reject=True)
    clipped = left[:]
    clipped[left.index(max(left))] = -32768
    assert "clip" in take(clipped, *mono, channels=1, reject=True)
    skew = stereo[:]
    skew[1::2] = array("h", [0]) * 10 + right[:-10]
    assert "disagree" in take(skew, reject=True)
    # A mis-trimmed two-second count, divergent clocks, late truncated
    # final probe and uncorrelated noise must not become recommendations.
    take(array("h", [0]) * (2 * RATE) + left, *mono, channels=1, reject=True)
    take((left[int(i * 0.9998)] for i in range(len(left))), *mono, channels=1, reject=True)
    take(array("h", [0]) * 24000 + left[: 6 * RATE - 24000], *mono, channels=1, reject=True)
    # Even one missing frame can still correlate well at the previous lag.
    last = max(i for i, x in enumerate(left) if x)
    short = array("h", [0]) * 24000 + left[:last]
    assert "short" in take(short, *mono, channels=1, reject=True)
    rng = random.Random(4)
    take((rng.randint(-1200, 1200) for _ in left), *mono, channels=1, reject=True)
    for flag in [
        ("--offset", "48001"),
        ("--channel", "0"),
        ("--project", project),
        ("--rate", "48000"),
    ]:
        command("loopback", "measure", reference, *flag, code=2)
    assert settings.read_bytes() == before and (project / "project.json").read_bytes() == manifest
    print("Offline loopback CLI, synthetic capture and rejection tests passed")
