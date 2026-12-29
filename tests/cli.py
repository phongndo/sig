"""Exercise the installed interface in separate processes, including competing writers."""

import concurrent.futures
import fcntl
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

sig = Path(sys.argv[1]).resolve()
edits = Path("examples/edits.json").resolve()


def run(*args, data=None, exit_code=0):
    proc = subprocess.run([sig, *args, "--json"], input=data, capture_output=True, timeout=15)
    assert proc.returncode == exit_code, (args, proc.returncode, proc.stdout, proc.stderr)
    assert proc.stderr == b"", proc.stderr
    obj = json.loads(proc.stdout)
    assert obj["ok"] == (exit_code == 0)
    return obj


def batch(*commands, **extra):
    return json.dumps(dict(version=1, commands=commands, **extra)).encode()


def compete(i):
    body = batch(dict(op="track.rename", id="drums", name=str(i)), expected_revision=6)
    p = subprocess.run(
        [sig, "apply", "--stdin", "--json"], input=body, capture_output=True, timeout=10
    )
    result = json.loads(p.stdout)
    if not result["ok"]:
        assert p.returncode == 3 and result["error"]["code"] in ("busy", "conflict"), result
    return result["ok"]


with tempfile.TemporaryDirectory(prefix="sig tests ") as tmp:
    start = os.getcwd()
    # Keep the public creation example in sync with the complete on-disk schema.
    guide = Path("docs/project-format.md").read_text(encoding="utf-8")
    blank = json.loads(guide.split("```json\n", 1)[1].split("```", 1)[0])
    os.chdir(tmp)
    run("new", "Session")
    assert json.loads(Path("Session.sigproj/project.json").read_bytes()) == blank
    run("new", "Studio α")
    project = Path("Studio α.sigproj")
    assert run("inspect", "--project", project)["name"] == "Studio α"
    run("new", project, exit_code=1)
    original = (project / "project.json").read_bytes()
    Path("alias.sigproj").symlink_to(project, target_is_directory=True)
    for suffix in ("", "/", "///.", "/./"):
        alias = "alias.sigproj" + suffix
        for args in [("inspect",), ("track", "add", "denied")]:
            denied = run("--project", alias, *args, exit_code=1)
            assert denied["error"]["code"] == "project"
    assert (project / "project.json").read_bytes() == original
    assert run("inspect", "--project", str(project) + "/.")["revision"] == 0
    assert not list(project.glob(".sig-write-*"))
    run("fixture", "test signal.wav")
    os.chdir(project)
    run("track", "add", "drums", "--name", 'A "B"')
    run("pattern", "create", "intro", "--bars", "4")
    run("sample", "import", "../test signal.wav", "--id", "pulse")
    path = Path("project.json")
    before = path.read_bytes()
    assert run("apply", "--dry-run", edits)["dry_run"]
    assert path.read_bytes() == before
    assert run("apply", edits)["revision"] == 4
    before = path.read_bytes()
    assert run("apply", edits, exit_code=3)["revision"] == 4
    assert (
        run("inspect", "--pattern", "intro", "--offset", "1", "--limit", "1")["notes"][0]["id"]
        == "boundary"
    )
    rename = dict(op="track.rename", id="drums", name="New")
    for bad in [
        b"{",
        b"{}\x00",
        b"[" * 2000,
        b" " * (2**21 + 1),
        b'{"version":1,"version":1,"commands":[]}',
        batch(rename, dict(op="track.remove", id="drums")),
        batch(rename, dict(op="note.remove", id="start", pattern="missing")),
        batch(dict(rename, unused=1)),
        batch(rename, dry_run="false"),
        batch(rename, expected_revision=2**64 + 4),
        batch(rename, expected_revision=None),
        batch(dict(op="track.create", id="../track", name="invalid")),
        batch(dict(op="pattern.create", id="p", name="P", bars=2.3)),
        batch(dict(op="mixer.set", track="drums", gain_db=0, pan=1.2)),
    ]:
        run("apply", "--stdin", data=bad, exit_code=2)
        assert path.read_bytes() == before
    fd = os.open(".", os.O_RDONLY)
    fcntl.flock(fd, fcntl.LOCK_EX)
    assert run("undo", exit_code=3)["error"]["code"] == "busy"
    os.close(fd)
    assert run("undo")["revision"] == 5
    assert run("inspect")["clips"] == []
    assert run("redo")["revision"] == 6
    assert json.loads(path.read_bytes())["project"] == json.loads(before)["project"]
    with concurrent.futures.ThreadPoolExecutor(8) as pool:
        assert sum(pool.map(compete, range(16))) == 1
    assert run("inspect")["revision"] == 7
    run("note", "update", "intro", "beat", "--sample", "pulse", "--tick", "5")
    run("pattern", "clone", "intro", "verse")
    run("note", "remove", "intro", "start")
    assert run("inspect", "--pattern", "verse")["total"] == 3
    run("sample", "import", "../test signal.wav", "--id", "again")
    run("undo")
    run("sample", "import", "../test signal.wav", "--id", "again")
    run("redo", exit_code=2)
    run("render", "--output", "new.wav")
    run("render", "--output", "new.wav", exit_code=1)
    Path("assets/pulse.wav").unlink()
    assert run("inspect")["missing"] == ["pulse"]
    assert "pulse.wav" in run("analyze", "peaks", exit_code=1)["error"]["message"]
    os.chdir(start)
print("CLI transactions, file safety and concurrent writers passed")


def durations():
    """Exercise schemas 1–17 in every history position, plus non-destructive gates."""
    with tempfile.TemporaryDirectory(prefix="sig durations ") as tmp:
        bundle = Path(tmp) / "Held.sigproj"
        run("new", bundle)
        run("fixture", Path(tmp) / "tone.wav")
        target = ("--project", bundle)
        run(*target, "sample", "import", Path(tmp) / "tone.wav", "--id", "tone")
        run(*target, "track", "add", "t")
        run(*target, "pattern", "create", "part", "--bars", "2")
        note = ("part", "n", "--sample", "tone", "--tick", "120")
        run(*target, "note", "insert", *note)
        run(*target, "clip", "insert", "c", "--track", "t", "--pattern", "part", "--tick", "0")
        run(*target, "track", "rename", "t", "Take")
        run(*target, "undo")
        path = bundle / "project.json"

        def head():
            return run(*target, "inspect", "--pattern", "part")["notes"][0]

        now = path.read_bytes()
        for legacy in range(1, 18):
            disk = json.loads(now)
            disk.pop("schema")
            disk["schema"] = legacy  # header order must not influence shape checks
            for version in [disk, *disk["undo"], *disk["redo"]]:
                if legacy < 16:
                    del version["project"]["blends"]
                if legacy < 15:
                    del version["project"]["freezes"]
                if legacy < 14:
                    for tr in version["project"]["tracks"]:
                        del tr["midi_channel"]
                if legacy < 12:
                    del version["project"]["plugin_presets"]
                if legacy < 11:
                    del version["project"]["automation"]
                if legacy < 10:
                    del version["project"]["meter"]
                if legacy < 9:
                    del version["project"]["audio_clips"]
                if legacy < 8:
                    for tr in version["project"]["tracks"]:
                        del tr["output_gain_db"]
                if legacy < 7:
                    del version["project"]["effects"]
                if legacy < 6:
                    del version["project"]["routes"]
                if legacy < 5:
                    for clip in version["project"]["clips"]:
                        del clip["muted"]
                if legacy < 4:
                    version.pop("reuse", None)
                if legacy >= 3:
                    continue
                for pattern in version["project"]["patterns"]:
                    for atom in pattern["notes"]:
                        del atom["duration"]
                for sample in version["project"]["samples"]:
                    del sample["loop_start"], sample["loop_end"]
                if legacy == 1:
                    for tr in version["project"]["tracks"]:
                        del tr["muted"], tr["solo"]
            old = json.dumps(disk).encode()
            path.write_bytes(old)
            assert head()["duration"] == 0
            assert path.read_bytes() == old
            run(*target, "redo")
            migrated = json.loads(path.read_bytes())
            assert (
                migrated["schema"] == 18
                and migrated["project"]["routes"] == []
                and head()["duration"] == 0
            )
            assert migrated["project"]["effects"] == []
            assert all(
                "kind" not in sample
                for snapshot in [migrated, *migrated["undo"]]
                for sample in snapshot["project"]["samples"]
            )
            assert all(
                t["output_gain_db"] == t["midi_channel"] == 0
                for snap in [migrated, *migrated["undo"]]
                for t in snap["project"]["tracks"]
            )
            assert not migrated["project"]["clips"][0]["muted"]
            assert all(x["reuse"] == [] for x in migrated["undo"])
            assert migrated["undo"][-1]["project"]["samples"][0]["loop_end"] == 0
            assert migrated["undo"][-1]["project"]["patterns"][0]["notes"][0]["duration"] == 0
            for field in ("loop_end", "duration"):
                malformed = json.loads(now)
                prev = malformed["redo"][0]["project"]
                items = prev["samples"] if field == "loop_end" else prev["patterns"][0]["notes"]
                del items[0][field]
                path.write_text(json.dumps(malformed))
                run(*target, "inspect", exit_code=1)
            for snapshot in [migrated, *migrated["undo"], *migrated["redo"]]:
                assert snapshot["project"]["meter"] == {"numerator": 4, "denominator": 4}
                assert snapshot["project"]["automation"] == []
                assert snapshot["project"]["plugin_presets"] == []
                assert snapshot["project"]["freezes"] == []
                assert snapshot["project"]["blends"] == []
            if legacy == 17:
                disk["redo"][0]["project"]["meter_points"] = []
            elif legacy == 16:
                disk["redo"][0]["project"]["tempo_points"] = []
            elif legacy == 15:
                disk["redo"][0]["project"]["blends"] = []
            elif legacy == 14:
                disk["redo"][0]["project"]["freezes"] = []
            elif legacy == 13:
                disk["redo"][0]["project"]["tracks"][0]["midi_channel"] = 0
            elif legacy == 12:
                disk["redo"][0]["project"]["samples"][0]["kind"] = "midi"
            elif legacy == 11:
                disk["redo"][0]["project"]["plugin_presets"] = []
            elif legacy == 10:
                disk["redo"][0]["project"]["automation"] = []
            elif legacy == 9:
                disk["redo"][0]["project"]["meter"] = {"numerator": 4, "denominator": 4}
            elif legacy == 8:
                disk["redo"][0]["project"]["audio_clips"] = []
            elif legacy == 7:
                disk["redo"][0]["project"]["tracks"][0]["output_gain_db"] = 0
            elif legacy == 6:
                disk["redo"][0]["project"]["effects"] = []
            elif legacy == 5:
                disk["redo"][0]["project"]["routes"] = []
            elif legacy == 4:
                disk["redo"][0]["project"]["clips"][0]["muted"] = False
            elif legacy == 3:
                disk["redo"][0]["reuse"] = []
            else:
                disk["redo"][0]["project"]["patterns"][0]["notes"][0]["duration"] = 0
            path.write_text(json.dumps(disk))
            run(*target, "inspect", exit_code=1)
        path.write_bytes(now)
        assert run("schema")["commands"]["note.insert"]["duration"] == "integer?"
        run(*target, "note", "duration", "part", "n", "--duration", "960")
        run(*target, "note", "update", *note, "--velocity", "74")
        assert head()["duration"] == 960 and head()["velocity"] == 74
        run(*target, "note", "update", *note, "--duration", "0")
        assert head()["duration"] == 0
        run(*target, "undo")
        assert head()["duration"] == 960
        loop = dict(op="sample.loop", sample="tone", loop_start=80, loop_end=2400)
        gate = dict(op="note.duration", pattern="part", id="n", duration=7560)
        dry = batch(loop, gate, dry_run=True)
        before = path.read_bytes()
        result = run(*target, "apply", "--stdin", data=dry)
        assert result["dry_run"] and result["revision"] == json.loads(before)["revision"]
        for command in (
            dict(loop, loop_end=2401),
            dict(loop, loop_start=2399),
            dict(loop, loop_start=2, loop_end=0),
            dict(loop, sample="missing"),
            dict(gate, duration=None),
            dict(gate, duration=-1),
            dict(gate, duration=7561),
            dict(gate, id="gone"),
            dict(gate, duration=0.5),
            dict(gate, duration="42"),
            dict(
                op="note.insert",
                pattern="part",
                id="x",
                tick=24,
                key=60,
                sample="tone",
                velocity=127,
                duration=None,
            ),
        ):
            for dry_run in (False, True):
                run(
                    *target,
                    "apply",
                    "--stdin",
                    data=batch(loop, gate, command, dry_run=dry_run),
                    exit_code=2,
                )
            assert path.read_bytes() == before
        run(*target, "apply", "--stdin", data=batch(loop, gate))
        assert head()["duration"] == 7560
        quant = dict(
            op="note.quantize",
            pattern="part",
            sample="tone",
            grid=240,
            from_tick=0,
            to_tick=3840,
            strength=100,
        )
        run(*target, "apply", "--stdin", data=batch(quant))
        assert head()["tick"] == 120  # the full gate must still fit
        run(*target, "sample", "loop", "tone", "0", "0")
        assert run(*target, "inspect")["samples"][0]["loop_end"] == 0
        run(*target, "sample", "loop", "tone", "128", "2048")
        assert run(*target, "inspect")["samples"][0]["loop_start"] == 128
        kit = Path(tmp) / "Kit.sigproj"
        run(*target, "sketch", kit)
        assert run("--project", kit, "inspect")["samples"] == run(*target, "inspect")["samples"]


durations()
print("Versioned held notes, migration, quantization, sample loops and rollback passed")
