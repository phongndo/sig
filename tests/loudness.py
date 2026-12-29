"""Measure synthetic audio via the installed CLI. --ffmpeg opts into an independent reader."""

import json
import math
import struct
import subprocess
import sys
import tempfile
import wave
from pathlib import Path

SIG = Path(sys.argv[1]).resolve()
FIELDS = ("integrated_lufs", "momentary_max_lufs", "short_term_max_lufs", "true_peak_dbtp")


def run(*args, status=0):
    proc = subprocess.run(
        [SIG, *(str(arg) for arg in args), "--json"], capture_output=True, timeout=30
    )
    assert proc.returncode == status and not proc.stderr, (args, proc)
    data = json.loads(proc.stdout)
    assert data["ok"] == (status == 0), data
    return data


def make_project(root):
    # 2 s of quiet 100 Hz, 2 s of stereo and 1 s of left-only 1 kHz, 1 s of silence.
    # A short ramp keeps the true peak away from discontinuous edges.
    source = root / "tones.wav"
    rate = 48000
    buf = bytearray(6 * rate * 4)
    for i in range(5 * rate):
        quiet = i < 2 * rate
        amplitude, frequency = (200, 100) if quiet else (8000, 1000)
        envelope = min(i, abs(i - 2 * rate), 5 * rate - i, 480) / 480
        sample = round(amplitude * envelope * math.sin(math.tau * frequency * i / rate))
        struct.pack_into("<hh", buf, 4 * i, sample, sample if i < 4 * rate else 0)
    with wave.open(str(source), "wb") as stream:
        stream.setparams((2, 2, rate, 0, "NONE", ""))
        stream.writeframes(buf)
    project = root / "Analysis.sigproj"
    run("new", project)
    run(
        "--project",
        project,
        "audio",
        "import",
        source,
        "--expected-revision",
        0,
        "--id",
        "tone",
    )
    return project


def compare_ffmpeg(root, project, rate, result):
    """Use FFmpeg's independent ebur128 implementation on the rendered PCM16 mix."""
    output = root / "reference.wav"
    render = run("--project", project, "render", "--output", output, "--rate", rate)
    assert render["frames"] == result["frames"]
    proc = subprocess.run(
        [
            "ffprobe",
            "-v",
            "error",
            "-f",
            "lavfi",
            "-i",
            "amovie=reference.wav,ebur128=metadata=1:peak=true",
            "-show_entries",
            "frame_tags",
            "-of",
            "json",
        ],
        cwd=root,
        capture_output=True,
        check=True,
        timeout=30,
    )
    output.unlink()
    rows = [f["tags"] for f in json.loads(proc.stdout)["frames"] if "tags" in f]
    reference = [
        float(rows[-1]["lavfi.r128.I"]),
        max(float(row["lavfi.r128.M"]) for row in rows),
        max(float(row["lavfi.r128.S"]) for row in rows),
        20 * math.log10(float(rows[-1]["lavfi.r128.true_peak"])),
    ]
    differences = [abs(result[k] - ref) for k, ref in zip(FIELDS, reference, strict=True)]
    print(f"{rate} Hz   |Sig - FFmpeg| (I, M, S, TP)", *(f"{d:.5f}" for d in differences))
    # FFmpeg uses an integrated histogram and rounds linear peak metadata to .001.
    assert all(d < tol for d, tol in zip(differences, [0.11, 0.02, 0.02, 0.1], strict=True)), result


def main(root):
    project = make_project(root)
    before = (project / "project.json").read_bytes()
    files = set(project.rglob("*"))
    base = ("--project", project, "analyze")
    cmd = (*base, "loudness")
    report = run(*cmd, "--expected-revision", 1)
    peaks = run(*base, "peaks")
    assert not set(FIELDS) & peaks.keys() and peaks.items() <= report.items()
    assert report["frames"] == 288000 and report["rate"] == 48000
    assert report["blocks"] == 57 and 25 < report["gated_blocks"] < 40
    assert report["true_peak"] >= report["peak"] > 0
    assert abs(20 * math.log10(report["true_peak"]) - report["true_peak_dbtp"]) < 1e-9
    assert report["momentary_max_lufs"] > report["short_term_max_lufs"]
    human = subprocess.check_output([SIG, *cmd], text=True, timeout=30)
    assert human.count("LUFS") == 3 and "dBTP" in human

    # The selected region starts a fresh meter. Partial transitions and
    # previous loud material cannot fill an incomplete window or tint silence.
    segment = run(*cmd, "--from", 2, "--to", 3)
    assert segment == run(*cmd, "--start-tick", 3840, "--end-tick", 7680)
    assert segment["blocks"] == segment["gated_blocks"] == 17
    assert segment["short_term_max_lufs"] is None
    assert segment["integrated_lufs"] > report["integrated_lufs"]
    short = run(*cmd, "--start-tick", 3840, "--end-tick", 4607)
    assert short["blocks"] == short["gated_blocks"] == 0 and short["peak"] > 0
    assert all(short[k] is None for k in FIELDS[:3])
    quiet = run(*cmd, "--start-tick", 9600, "--end-tick", 11520)
    assert quiet["blocks"] == 7 and quiet["true_peak"] == 0
    assert all(quiet[k] is None for k in FIELDS)
    muted = run(*cmd, "--mute-lanes", "tone/tone")
    assert muted["audition"] and muted["peak"] == 0

    proposal = root / "edits.json"
    proposal.write_text(
        json.dumps(
            {
                "version": 1,
                "expected_revision": 1,
                "commands": [{"op": "mixer.mute", "track": "tone", "value": True}],
            }
        )
    )
    draft = run(*cmd, "--edits", proposal, "--listen-bus", "tone")
    assert draft["audition"] and draft["gated_blocks"] == 0
    assert all(draft[k] is None for k in FIELDS)
    # An unsaved double with +12 dB gain must exceed the PCM ceiling on the
    # float bus. Clamping before metering would conceal both this and clipping.
    proposal.write_text(
        json.dumps(
            {
                "version": 1,
                "expected_revision": 1,
                "commands": [
                    {
                        "op": "clip.duplicate",
                        "id": "double",
                        "source": "tone",
                        "tick": 0,
                        "linked": True,
                    },
                    {"op": "mixer.set", "track": "tone", "gain_db": 12, "pan": 0},
                ],
            }
        )
    )
    hot = run(*cmd, "--edits", proposal)
    assert hot["peak"] > 1 and hot["clipped_frames"] > 0 and hot["true_peak_dbtp"] > 0
    assert abs(hot["integrated_lufs"] - report["integrated_lufs"] - 18.0206) < 0.01
    assert run(*cmd, "--expected-revision", 0, status=3)["error"]["code"] == "conflict"
    for flags in (("--rate", 7999), ("--start-tick", 1), ("--output", root / "denied.wav")):
        run(*cmd, *flags, status=2)
    assert not (root / "denied.wav").exists()
    assert before == (project / "project.json").read_bytes()
    assert set(project.rglob("*")) == files
    if "--ffmpeg" in sys.argv:
        for rate in (8000, 44100, 48000, 96000, 192000):
            compare_ffmpeg(root, project, rate, run(*cmd, "--rate", rate))


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="sig loudness ") as tmp:
        main(Path(tmp))
    print("Loudness analysis passed")
