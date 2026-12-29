"""Headless end-to-end tests for `sig export stems` CLI and API."""

import json
import math
import struct
import subprocess
import sys
import tempfile
import wave
from contextlib import ExitStack
from pathlib import Path

sig = Path(sys.argv[1]).resolve()


def run_json(*args, exit_code=0):
    proc = subprocess.run([sig, *args, "--json"], capture_output=True, timeout=20)
    assert proc.returncode == exit_code, (args, proc.returncode, proc.stdout, proc.stderr)
    assert proc.stderr == b"", proc.stderr
    obj = json.loads(proc.stdout)
    assert obj["ok"] == (exit_code == 0), obj
    return obj


def run_text(*args, exit_code=0):
    proc = subprocess.run([sig, *args], capture_output=True, timeout=20)
    assert proc.returncode == exit_code, (args, proc.returncode, proc.stdout, proc.stderr)
    return proc.stdout.decode(), proc.stderr.decode()


def read_wav(path, want_rate, want_frames):
    with wave.open(str(path), "rb") as w:
        assert w.getnchannels() == 2, path
        assert w.getsampwidth() == 2, path
        assert w.getframerate() == want_rate, (path, w.getframerate(), want_rate)
        assert w.getnframes() == want_frames, (path, w.getnframes(), want_frames)
        raw = w.readframes(want_frames)
    assert len(raw) == want_frames * 4
    return raw


def samples_i16(raw):
    return struct.unpack(f"<{len(raw) // 2}h", raw)


def print_feeds(project, directory, *options):
    info = run_json(
        "--project",
        project,
        "export",
        "stems",
        "--tap",
        "pre-master",
        "--output",
        directory,
        *options,
    )
    assert info["manifest"] == "manifest.json" and info["tap"] == "pre-master"
    manifest = json.loads((directory / info["manifest"]).read_bytes())
    assert info == dict(manifest, ok=True, output=str(directory), manifest="manifest.json")
    assert manifest["version"] == 1 and info["tracks"] == len(info["feeds"])
    assert info["files"] == [feed["file"] for feed in info["feeds"]]
    assert {f.name for f in directory.iterdir()} == {"manifest.json", *info["files"]}
    return manifest


def null_test(mix, directory, info, stats):
    """Sum the actual PCM files in integer precision, saturating only the final sum."""
    assert all(feed["clipped_frames"] == 0 for feed in info["feeds"])
    for key in ("peak", "rms", "clipped_frames"):
        assert info["sum_" + key] == stats[key], key
    with ExitStack() as stack:
        paths = [mix, *(directory / name for name in info["files"])]
        readers = [stack.enter_context(wave.open(str(path), "rb")) for path in paths]
        for reader in readers:
            assert reader.getparams()[:4] == (2, 2, info["rate"], info["frames"])
        peak = power = sum_peak = sum_power = 0
        for offset in range(0, info["frames"], 8192):
            count = min(8192, info["frames"] - offset)
            pcm = [samples_i16(reader.readframes(count)) for reader in readers]
            assert all(len(channels) == 2 * count for channels in pcm)
            for frame in zip(*pcm):
                mixed = sum(frame[1:])
                sum_peak = max(sum_peak, abs(mixed))
                sum_power += mixed * mixed
                delta = frame[0] - max(-32768, min(32767, mixed))
                peak = max(peak, abs(delta))
                power += delta * delta
    # Half an LSB per independently rounded feed, plus the reference mix.
    rms = math.sqrt(power / (2 * info["frames"]))
    assert peak <= (info["tracks"] + 1) // 2, (peak, rms)
    # Also check the unclamped sum against the render's floating-point
    # meters. In Sugar Voltage one frame exceeds unity before mastering.
    sum_rms = math.sqrt(sum_power / (2 * info["frames"]))
    assert abs(stats["peak"] * 32768 - sum_peak) <= info["tracks"] / 2
    assert abs(stats["rms"] * 32768 - sum_rms) <= info["tracks"] / 2
    print(
        f"{info['tracks']} feeds, {info['frames']} frames, null peak {peak} LSB, RMS {rms:.4f} LSB"
    )


def sugar_voltage(tmp):
    project = tmp / "Sugar Voltage.sigproj"
    run_json("studio", project, "--style", "hyperhouse")
    original = (project / "project.json").read_bytes()
    directory = tmp / "sugar-feeds"
    info = print_feeds(project, directory, "--expected-revision", "1")
    assert info["revision"] == 1 and info["tracks"] == 8 and info["omitted"] == []
    assert info["feeds"][-1]["track"] == "space" and info["feeds"][-1]["rms"] > 0
    edits = tmp / "bypass.json"
    edits.write_text(
        json.dumps(
            {
                "version": 1,
                "commands": [
                    {"op": "effect.bypass", "id": "guard", "value": True},
                ],
            }
        )
    )
    # Compare against the normal render path with a transient limiter bypass.
    mix = tmp / "sugar.wav"
    render = ("--project", project, "render", "--edits", edits)
    stats = run_json(*render, "--output", mix)
    assert info["frames"] == stats["frames"] and info["rate"] == 48000
    null_test(mix, directory, info, stats)

    # A wet-only return with four sends, no clips and a tail after the last bar.
    wet = tmp / "wet.wav"
    run_json(*render, "--listen-bus", "space", "--output", wet)
    # Soloing changes voice assignment and hence float accumulation order.
    with wave.open(str(wet), "rb") as ref, wave.open(str(directory / "space.wav"), "rb") as feed:
        assert ref.getparams() == feed.getparams()
        for _ in range(0, info["frames"], 8192):
            pairs = zip(samples_i16(ref.readframes(8192)), samples_i16(feed.readframes(8192)))
            assert all(abs(a - b) <= 1 for a, b in pairs)
    assert info["frames"] > round(24 * 4 * 48000 * 60 / 134)
    section = tmp / "sugar-part"
    cut = print_feeds(project, section, "--from", "5:2:19", "--to", "6:3:25")
    assert cut["start_frame"] == round(cut["start_tick"] * 48000 * 60 / (134 * 960))
    assert cut["start_frame"] + cut["frames"] == round(cut["end_tick"] * 48000 * 60 / (134 * 960))
    for name in info["files"]:
        with wave.open(str(directory / name), "rb") as reader:
            reader.setpos(cut["start_frame"])
            assert reader.readframes(cut["frames"]) == read_wav(
                section / name, 48000, cut["frames"]
            ), name
    assert (project / "project.json").read_bytes() == original


def publication_failure(project, directory):
    if sys.platform == "win32":
        return
    # Each 1-tick WAV fits. Fail the final manifest write after the WAVs
    # commit. The file size limit applies only in the dedicated child.
    limit = """import os, resource, signal, sys
signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
resource.setrlimit(resource.RLIMIT_FSIZE, (256, 256))
os.execv(sys.argv[1], sys.argv[1:])"""
    result = subprocess.run(
        [
            sys.executable,
            "-c",
            limit,
            sig,
            "--project",
            project,
            "export",
            "stems",
            "--tap",
            "pre-master",
            "--start-tick",
            "0",
            "--end-tick",
            "1",
            "--rate",
            "8000",
            "--output",
            directory,
            "--json",
        ],
        capture_output=True,
        timeout=20,
    )
    assert result.returncode == 1 and not result.stderr, result
    assert json.loads(result.stdout)["error"]["message"] == "incomplete write", result
    assert not directory.exists()


def submix(project, tmp):
    p = ("--project", project)
    setup = tmp / "routes.json"
    setup.write_text(
        json.dumps(
            {
                "version": 1,
                "commands": [
                    {"op": "mixer.solo", "track": "bass", "value": False},
                    {"op": "track.create", "id": "bus", "name": "Submix"},
                    {"op": "track.create", "id": "verb", "name": "Room"},
                    {"op": "mixer.route", "track": "drums", "output": "bus"},
                    {"op": "mixer.route", "track": "bass", "output": "bus"},
                    {"op": "mixer.set", "track": "bus", "gain_db": -4, "pan": 0.25},
                    {"op": "mixer.send", "track": "bus", "output": "verb", "gain_db": -12},
                    {"op": "mixer.output_gain", "track": "drums", "gain_db": -2.25},
                    {"op": "mixer.output_gain", "track": "bus", "gain_db": -9.5},
                    {"op": "mixer.output_gain", "track": "verb", "gain_db": -3},
                    {
                        "op": "effect.insert",
                        "track": "bus",
                        "id": "glue",
                        "kind": "compressor",
                        "asset": "",
                    },
                    {
                        "op": "effect.insert",
                        "track": "verb",
                        "id": "room",
                        "kind": "convolver",
                        "asset": ":studio",
                    },
                    {"op": "parameter.set", "effect": "room", "name": "wet", "value": 1},
                ],
            }
        )
    )
    run_json(*p, "apply", setup)
    directory = tmp / "bus-feeds"
    info = print_feeds(project, directory)
    assert info["files"] == ["empty.wav", "bus.wav", "verb.wav"]
    assert info["omitted"] == [
        {"track": "drums", "reason": "routed", "destination": "bus"},
        {"track": "bass", "reason": "routed", "destination": "bus"},
        {"track": "pad", "reason": "muted"},
    ]
    assert info["feeds"][0]["peak"] == 0
    mix = tmp / "bus-mix.wav"
    stats = run_json(*p, "render", "--output", mix)
    null_test(mix, directory, info, stats)
    # A saved solo on a return retains its upstream signal and drops the dry output.
    run_json(*p, "mixer", "solo", "verb", "on")
    solo = tmp / "bus-solo"
    saved = print_feeds(project, solo)
    assert saved["files"] == ["verb.wav"]
    assert saved["omitted"][-1] == {"track": "bus", "reason": "solo-excluded"}
    assert (solo / "verb.wav").read_bytes() == (directory / "verb.wav").read_bytes()
    run_json(*p, "mixer", "mute", "verb", "on")
    silent = print_feeds(project, tmp / "no-feeds")
    assert silent["files"] == [] and len(silent["omitted"]) == 6
    run_json(*p, "undo")


def main():
    assert "stems" in run_json("capabilities")["methods"]
    assert any("--tap source|pre-master" in flag for flag in run_json("help", "stems")["flags"])

    with tempfile.TemporaryDirectory(prefix="sig stems ") as tmp_str:
        tmp = Path(tmp_str)
        outside = tmp / "keep.txt"
        outside.write_bytes(b"preserve-outside")

        project = tmp / "Mix.sigproj"
        run_json("new", project)
        p = ("--project", project)

        kick = tmp / "kick.wav"
        sub = tmp / "sub.wav"
        run_json("fixture", kick, "--kind", "kick")
        run_json("fixture", sub, "--kind", "sub")
        run_json(*p, "sample", "import", kick, "--id", "kick")
        run_json(*p, "sample", "import", sub, "--id", "sub")

        batch = {
            "version": 1,
            "commands": [
                {"op": "track.create", "id": "drums", "name": "Drums"},
                {"op": "track.create", "id": "bass", "name": "Bass"},
                {"op": "track.create", "id": "pad", "name": "Pad"},
                {"op": "track.create", "id": "empty", "name": "Empty"},
                {"op": "mixer.set", "track": "drums", "gain_db": -3, "pan": -0.5},
                {"op": "mixer.set", "track": "bass", "gain_db": -2, "pan": 0.4},
                {"op": "mixer.mute", "track": "pad", "value": True},
                {"op": "pattern.create", "id": "p_drums", "name": "Drums", "bars": 1},
                {"op": "pattern.create", "id": "p_bass", "name": "Bass", "bars": 1},
                {"op": "pattern.create", "id": "p_pad", "name": "Pad", "bars": 1},
                {
                    "op": "note.insert",
                    "pattern": "p_drums",
                    "id": "d0",
                    "sample": "kick",
                    "tick": 0,
                    "key": 60,
                    "velocity": 120,
                },
                {
                    "op": "note.insert",
                    "pattern": "p_drums",
                    "id": "d1",
                    "sample": "kick",
                    "tick": 960,
                    "key": 60,
                    "velocity": 100,
                },
                {
                    "op": "note.insert",
                    "pattern": "p_bass",
                    "id": "b0",
                    "sample": "sub",
                    "tick": 120,
                    "key": 60,
                    "velocity": 115,
                },
                {
                    "op": "note.insert",
                    "pattern": "p_bass",
                    "id": "b1",
                    "sample": "sub",
                    "tick": 3600,
                    "key": 60,
                    "velocity": 110,
                },
                {
                    "op": "note.insert",
                    "pattern": "p_pad",
                    "id": "m0",
                    "sample": "sub",
                    "tick": 0,
                    "key": 60,
                    "velocity": 127,
                },
                {
                    "op": "clip.insert",
                    "id": "c_drums_on",
                    "track": "drums",
                    "pattern": "p_drums",
                    "tick": 0,
                },
                {
                    "op": "clip.insert",
                    "id": "c_drums_off",
                    "track": "drums",
                    "pattern": "p_drums",
                    "tick": 3840,
                },
                {"op": "clip.mute", "id": "c_drums_off", "value": True},
                {
                    "op": "clip.insert",
                    "id": "c_bass",
                    "track": "bass",
                    "pattern": "p_bass",
                    "tick": 0,
                },
                {"op": "clip.insert", "id": "c_pad", "track": "pad", "pattern": "p_pad", "tick": 0},
            ],
        }
        batch_file = tmp / "setup.json"
        batch_file.write_text(json.dumps(batch))
        applied = run_json(*p, "apply", batch_file)
        rev = applied["revision"]

        # 1. Full stem export (--json) verified independently against full mix WAV.
        mix_wav = tmp / "mix.wav"
        mix_info = run_json(*p, "render", "--output", mix_wav, "--rate", "44100")
        stems_dir = tmp / "stems-full"
        stem_info = run_json(*p, "export", "stems", "--output", stems_dir, "--rate", "44100")
        assert stem_info["revision"] == rev
        assert stem_info["output"] == str(stems_dir)
        assert stem_info["tracks"] == 4
        assert stem_info["frames"] == mix_info["frames"]
        assert stem_info["rate"] == 44100
        assert stem_info["start_tick"] == 0 and stem_info["end_tick"] == 0
        assert stem_info["files"] == ["drums.wav", "bass.wav", "pad.wav", "empty.wav"]
        assert sorted(x.name for x in stems_dir.iterdir()) == sorted(stem_info["files"])

        mix_raw = read_wav(mix_wav, 44100, mix_info["frames"])
        stem_raws = {
            name: read_wav(stems_dir / name, 44100, stem_info["frames"])
            for name in stem_info["files"]
        }
        assert all(b == 0 for b in stem_raws["pad.wav"])
        assert all(b == 0 for b in stem_raws["empty.wav"])
        assert any(b != 0 for b in stem_raws["drums.wav"])
        assert any(b != 0 for b in stem_raws["bass.wav"])

        # Independent sample-sum verification proves alignment and absence of normalization.
        mix_s = samples_i16(mix_raw)
        drums_s = samples_i16(stem_raws["drums.wav"])
        bass_s = samples_i16(stem_raws["bass.wav"])
        max_diff = max(
            abs(max(-32768, min(32767, d + b)) - m) for d, b, m in zip(drums_s, bass_s, mix_s)
        )
        assert max_diff <= 2, f"stem sum diverged from full mix by {max_diff} LSB"

        plain = tmp / "plain"
        taps = print_feeds(project, plain, "--rate", "44100")
        assert taps["files"] == ["drums.wav", "bass.wav", "empty.wav"]
        for name in taps["files"]:
            assert (plain / name).read_bytes() == (stems_dir / name).read_bytes()
        explicit = tmp / "explicit-source"
        source = run_json(
            *p, "export", "stems", "--tap", "source", "--output", explicit, "--rate", "44100"
        )
        assert source == dict(stem_info, output=str(explicit))
        for name in source["files"]:
            assert (explicit / name).read_bytes() == (stems_dir / name).read_bytes()
        publication_failure(project, tmp / "rollback")
        run_json(*p, "mixer", "set", "drums", "--gain", "12")
        loud = tmp / "loud"
        output, errors = run_text(
            *p,
            "export",
            "stems",
            "--tap",
            "pre-master",
            "--to",
            "1:2",
            "--from",
            "1",
            "--output",
            loud,
        )
        assert "drums.wav" in output and "clipped frames" in output and not errors
        assert "Sum exceeds unity" in output
        drum = json.loads((loud / "manifest.json").read_bytes())["feeds"][0]
        assert drum["peak"] > 1 and drum["clipped_frames"] > 0
        run_json(*p, "undo")

        # 2. Human-readable CLI output (without --json).
        human_dir = tmp / "stems-human"
        out, err = run_text(*p, "export", "stems", "--output", human_dir, "--rate", "48000")
        assert err == ""
        assert str(human_dir) in out and "4 tracks" in out and "48000 Hz" in out
        for name in stem_info["files"]:
            assert (human_dir / name).is_file()

        # 3. Range export (--start-tick / --end-tick) matches exact slice of full stems.
        range_dir = tmp / "stems-range"
        range_mix = tmp / "mix-range.wav"
        rmix = run_json(
            *p,
            "render",
            "--output",
            range_mix,
            "--rate",
            "44100",
            "--start-tick",
            "240",
            "--end-tick",
            "1920",
        )
        rinfo = run_json(
            *p,
            "export",
            "stems",
            "--output",
            range_dir,
            "--rate",
            "44100",
            "--start-tick",
            "240",
            "--end-tick",
            "1920",
        )
        musical_dir = tmp / "stems-musical"
        musical = run_json(
            *p,
            "export",
            "stems",
            "--output",
            musical_dir,
            "--rate",
            "44100",
            "--from",
            "1:1:240",
            "--to",
            "1:3",
        )
        assert musical == dict(rinfo, output=str(musical_dir))
        assert rinfo["frames"] == rmix["frames"]
        assert rinfo["start_tick"] == 240 and rinfo["end_tick"] == 1920
        # 240 ticks @ 120 BPM, 44100 Hz = round(240 * 60000 * 44100 / (120000 * 960)) = 5513 frames.
        start_frame = (240 * 60000 * 44100 + (120000 * 960) // 2) // (120000 * 960)
        end_frame = (1920 * 60000 * 44100 + (120000 * 960) // 2) // (120000 * 960)
        assert rinfo["frames"] == end_frame - start_frame
        for name in rinfo["files"]:
            rraw = read_wav(range_dir / name, 44100, rinfo["frames"])
            assert rraw == stem_raws[name][4 * start_frame : 4 * end_frame], name

        # 4. Solo routing reflected in stems.
        run_json(*p, "mixer", "solo", "bass", "on")
        solo_mix = tmp / "mix-solo.wav"
        smix = run_json(*p, "render", "--output", solo_mix, "--rate", "44100")
        solo_dir = tmp / "stems-solo"
        sinfo = run_json(*p, "export", "stems", "--output", solo_dir, "--rate", "44100")
        assert sinfo["frames"] == smix["frames"]
        assert read_wav(solo_dir / "bass.wav", 44100, sinfo["frames"]) == read_wav(
            solo_mix, 44100, smix["frames"]
        )
        for silent in ("drums.wav", "pad.wav", "empty.wav"):
            assert all(b == 0 for b in read_wav(solo_dir / silent, 44100, sinfo["frames"]))

        # 5. CLI validation & flag rejection (exit 2).
        dummy_edits = tmp / "edits.json"
        dummy_edits.write_text('{"version":1,"commands":[]}')
        for bad_args in [
            ("export",),
            ("export", "other", "--output", tmp / "nope"),
            ("export", "stems"),
            ("export", "stems", "--tap", "master", "--output", tmp / "nope"),
            ("render", "--tap", "pre-master", "--output", tmp / "nope"),
            ("export", "stems", "--output", tmp / "nope", "--edits", dummy_edits),
            ("export", "stems", "--output", tmp / "nope", "--rate", "1000"),
            ("export", "stems", "--output", tmp / "nope", "--rate", "500000"),
            ("export", "stems", "--output", tmp / "nope", "--start-tick", "960"),
            ("export", "stems", "--output", tmp / "nope", "--end-tick", "960"),
            (
                "export",
                "stems",
                "--output",
                tmp / "nope",
                "--start-tick",
                "960",
                "--end-tick",
                "960",
            ),
            (
                "export",
                "stems",
                "--output",
                tmp / "nope",
                "--start-tick",
                "960",
                "--end-tick",
                "480",
            ),
            ("export", "stems", "--output", "/"),
            ("export", "stems", "--output", "."),
            ("export", "stems", "--output", ".."),
            ("export", "stems", "--output", f"{tmp}/."),
            ("export", "stems", "--output", f"{tmp}/.."),
        ]:
            run_json(*p, *bad_args, exit_code=2)
        run_json(
            *p,
            "export",
            "stems",
            "--tap",
            "pre-master",
            "--output",
            tmp / "nope",
            "--expected-revision",
            str(rev),
            exit_code=3,
        )
        assert not (tmp / "nope").exists()

        # 6. Overwrite refusal and symlink safety (exit 1).
        sentinel = b"existing-data"
        existing_dir = tmp / "existing-dir"
        existing_dir.mkdir()
        (existing_dir / "keep.wav").write_bytes(sentinel)
        run_json(*p, "export", "stems", "--output", existing_dir, exit_code=1)
        run_json(
            *p, "export", "stems", "--tap", "pre-master", "--output", existing_dir, exit_code=1
        )
        run_json(*p, "export", "stems", "--output", f"{existing_dir}/", exit_code=1)
        assert (existing_dir / "keep.wav").read_bytes() == sentinel

        existing_file = tmp / "existing-file"
        existing_file.write_bytes(sentinel)
        run_json(*p, "export", "stems", "--output", existing_file, exit_code=1)
        assert existing_file.read_bytes() == sentinel

        real_dir = tmp / "real-dir"
        real_dir.mkdir()
        sym_dir = tmp / "sym-dir"
        sym_dir.symlink_to(real_dir, target_is_directory=True)
        run_json(*p, "export", "stems", "--output", sym_dir, exit_code=1)
        run_json(*p, "export", "stems", "--output", f"{sym_dir}/", exit_code=1)
        run_json(*p, "export", "stems", "--output", sym_dir / "child", exit_code=1)
        run_json(
            *p, "export", "stems", "--tap", "pre-master", "--output", sym_dir / "child", exit_code=1
        )
        assert list(real_dir.iterdir()) == []

        dangling_target = tmp / "never-created"
        sym_dangling = tmp / "sym-dangling"
        sym_dangling.symlink_to(dangling_target)
        run_json(*p, "export", "stems", "--output", sym_dangling, exit_code=1)
        assert not dangling_target.exists()

        submix(project, tmp)

        # 7. Missing asset preflight leaves no output directory and preserves outside files.
        (project / "assets" / "sub.wav").unlink()
        missing_out = tmp / "missing-asset-stems"
        miss_err = run_json(*p, "export", "stems", "--output", missing_out, exit_code=1)
        assert "sub.wav" in miss_err["error"]["message"]
        run_json(*p, "export", "stems", "--tap", "pre-master", "--output", missing_out, exit_code=1)
        assert not missing_out.exists()
        assert outside.read_bytes() == b"preserve-outside"
        sugar_voltage(tmp)

    print("CLI and API stem export tests passed")


if __name__ == "__main__":
    main()
