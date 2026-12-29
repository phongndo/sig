"""Measure the real isolated _listen worker against a synthetic callback clock.

Build Sig with -o:speed in the repository’s development shell. Try
python3 tests/listen_jitter.py build/sig --seconds 10 --repeats 3 --extra 0 2
Add --busy for twelve parallel compressors and two convolvers. To force
underruns, request a lead below the callback size. For a 640-frame default
at 512 frames, try --frames 512 --extra -3 --seconds 2 --repeats 1.

By default, no audio devices. --device opens the actual default output
and sends silence. This mode measures arrival at the consuming engine
block, excluding hardware buffering. It leaves wake_us and refill_us empty.
Device period and rate determine engine bursts and queue lead. Listen normally
connects to a running output. Add --cold-start to include device startup.

Each line of JSON is a fresh process and shared page.
After at least one second of warmup, each pass measures whole callback
periods. Repeat order reverses each pass. --extra adjusts the production
lead by a signed number of 128-frame blocks. Quantiles use nearest ranks.
Wake is callback deadline lateness. Compressed intervals are shorter than
75% of the nominal period. Refill runs from callback exit to the first
observation of the target depth being restored. It includes polling delay.
Its count excludes any outstanding target at the end of measurement.
Control is measured to the changed sample on the virtual output clock,
including both delays (301 processor + 192 master), excluding hardware.
"""

import argparse
import json
import os
import struct
import subprocess
import sys
import tempfile
import wave
from pathlib import Path


def song(cli, base, env, seconds, busy):
    project = base / "Test.sigproj"

    def run(*args):
        result = subprocess.run(
            [cli, *args, "--json"], env=env, cwd=base, timeout=20, capture_output=True
        )
        if result.returncode:
            raise SystemExit(result.stdout.decode() + result.stderr.decode())
        return json.loads(result.stdout)

    run("new", project)
    source = base / "probe.wav"
    with wave.open(str(source), "wb") as wav:
        wav.setparams((2, 2, 48000, 0, "NONE", ""))
        # The left channel is a known level marker. The right excites the racks.
        block = b"".join(struct.pack("<hh", 8192, (i * 557) % 8192 - 4096) for i in range(48000))
        for _ in range(seconds + 3):
            wav.writeframesraw(block)
    run("--project", project, "sample", "import", source, "--id", "pulse")
    commands = [
        dict(op="project.tempo", tempo_milli=100000),
        dict(op="project.meter", numerator=7, denominator=8),
        dict(op="track.create", id="src", name="Probe"),
        dict(op="pattern.create", id="p", name="Pulse", bars=1),
        dict(op="note.insert", id="n", pattern="p", tick=0, key=60, velocity=127, sample="pulse"),
        dict(op="clip.insert", id="clip", track="src", pattern="p", tick=0),
        dict(op="effect.insert", track="", id="master", kind="limiter", asset=""),
    ]
    if busy:
        for i in range(12):
            row = f"room{i}"
            commands.extend(
                [
                    dict(op="track.create", id=row, name=row),
                    dict(op="clip.insert", id=f"c{i}", track=row, pattern="p", tick=0),
                    dict(op="mixer.set", track=row, gain_db=-24, pan=1),
                    dict(op="effect.insert", track=row, id=f"comp{i}", kind="compressor", asset=""),
                ]
            )
            if i < 2:
                commands.append(
                    dict(
                        op="effect.insert",
                        track=row,
                        id=f"verb{i}",
                        kind="convolver",
                        asset=(":studio", ":hall")[i],
                    )
                )
    edits = base / "edit.json"
    edits.write_text(json.dumps(dict(version=1, commands=commands)))
    revision = run("--project", project, "apply", edits)["revision"]
    expected = base / "base.json"
    expected.write_bytes((project / "project.json").read_bytes())
    return project, str(revision), expected


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("sig", type=Path)
    parser.add_argument("--seconds", type=int, default=8)
    parser.add_argument("--repeats", type=int, default=2)
    parser.add_argument(
        "--frames", type=int, nargs="+", choices=(64, 128, 256, 512, 1024), default=[128, 256, 512]
    )
    parser.add_argument("--extra", type=int, nargs="+", default=[0])
    parser.add_argument("--busy", action="store_true")
    parser.add_argument("--device", action="store_true", help="use the default output silently")
    parser.add_argument("--cold-start", action="store_true", help="attach before device start")
    args = parser.parse_args()
    if args.cold_start and not args.device:
        parser.error("--cold-start requires --device")
    if not 2 <= args.seconds <= 60 or not 1 <= args.repeats <= 10:
        parser.error("expected 2..60 seconds and 1..10 repeats")
    if any(not -31 <= n <= 31 for n in args.extra):
        parser.error("expected a queue adjustment of -31..31 blocks")
    from pluginhost import fixture

    cli = args.sig.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="sig-jitter-") as tmp:
        base = Path(tmp).resolve()
        env = dict(
            os.environ,
            HOME=str(base),
            CFFIXED_USER_HOME=str(base),
            TMPDIR=str(base),
            SIG_CONFIG_HOME=str(base / "profile"),
            SDL_VIDEODRIVER="dummy",
            SDL_AUDIODRIVER="dummy",
        )
        project = song(cli, base, env, args.seconds, args.busy)
        probe = base / ("probe.exe" if os.name == "nt" else "probe")
        subprocess.run(
            [
                "odin",
                "build",
                "tests/listen_jitter",
                "-vet",
                "-o:speed",
                f"-define:SIG_LISTEN_DEVICE={str(args.device).lower()}",
                f"-define:SIG_LISTEN_COLD={str(args.cold_start).lower()}",
                f"-out:{probe}",
            ],
            check=True,
            env=env,
            timeout=90,
        )
        if args.device and sys.platform == "darwin":
            if b"sig-coreaudio-buffer-readback-v1" not in probe.read_bytes():
                raise SystemExit("Use the pinned Sig Nix shell for a read-only CoreAudio buffer")
        modules = {}
        for kind in ("clap", "vst3"):
            binary = base / f"{kind}.bin"
            subprocess.run(
                [
                    "odin",
                    "build",
                    f"tests/{kind}host/fixture",
                    "-build-mode:shared",
                    "-o:speed",
                    f"-out:{binary}",
                ],
                check=True,
                env=env,
                timeout=90,
            )
            modules[kind] = fixture(base, kind, binary)
        runs = [(b, k, extra) for b in args.frames for k in modules for extra in args.extra]
        for r in range(args.repeats):
            for frames, kind, extra in runs if r % 2 == 0 else reversed(runs):
                call = [
                    probe,
                    cli,
                    kind,
                    modules[kind],
                    *project,
                    str(frames),
                    str(extra),
                    str(args.seconds),
                ]
                raw = subprocess.check_output(call, cwd=base, env=env, timeout=args.seconds + 20)
                print(json.dumps(dict(run=r + 1, busy=args.busy, **json.loads(raw))), flush=True)


if __name__ == "__main__":
    main()
