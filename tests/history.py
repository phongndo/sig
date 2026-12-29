"""Read-only snapshot navigation and musical diffs through the installed CLI."""

import json
import subprocess
import sys
import tempfile
from pathlib import Path

SIG = Path(sys.argv[1]).resolve()


def cli(*args, code=0, text=False):
    cmd = [SIG, *map(str, args)]
    if not text:
        cmd.append("--json")
    p = subprocess.run(cmd, timeout=15, capture_output=True, text=True)
    assert p.returncode == code, (args, p.stdout, p.stderr)
    if text:
        return p.stdout
    result = json.loads(p.stdout)
    assert result["ok"] == (code == 0)
    return result


def test(root):
    path = root / "Session.sigproj"
    manifest = path / "project.json"
    project = ["--project", path]
    sample = root / "kick.wav"
    proposal = root / "edit.json"

    def call(*args, **kw):
        return cli(*project, *args, **kw)

    def batch(r, tag, commands):
        return dict(version=1, request_id=tag, expected_revision=r, commands=commands)

    cli("new", path)
    initial = call("history")
    assert initial["revision"] == 0 and initial["undo"] == initial["redo"] == []
    call("diff", "undo", code=2)
    cli("fixture", sample)
    call("audio", "import", sample, "--id", "kick", "--expected-revision", 0)
    note = dict(id="hit", sample="kick", tick=240, key=60, velocity=70, duration=119)
    seed = [
        dict(op="track.create", id="kit", name="Room"),
        dict(op="mixer.send", track="kit", output="kick", gain_db=-20),
        dict(op="pattern.create", id="a", name="Intro", bars=1),
        dict(op="note.insert", pattern="a", **note),
        dict(op="pattern.clone", source="a", id="b", name="Verse"),
        dict(op="clip.insert", id="one", track="kit", pattern="a", tick=120),
    ]
    for fx in ("first", "second", "third"):
        seed.append(dict(op="effect.insert", track="kit", kind="compressor", id=fx, asset=""))
    proposal.write_text(json.dumps(batch(1, "seed", seed)))
    call("apply", proposal)
    before = manifest.read_bytes(), manifest.stat().st_mtime_ns
    changes = [
        dict(op="project.meter", numerator=7, denominator=8),
        dict(op="project.tempo", tempo_milli=110250),
        dict(op="mixer.set", track="kit", gain_db=-5.25, pan=0.5),
        dict(op="mixer.send", track="kit", output="kick", gain_db=-12),
        dict(op="parameter.set", effect="first", name="ratio", value=2.5),
        dict(op="clip.move", id="one", track="kit", tick=600),
        dict(op="clip.fade", id="kick", fade_in=100, fade_out=200),
        dict(op="pattern.rename", id="b", name="Verse 2"),
        dict(op="note.update", pattern="a", **dict(note, key=64, velocity=90, tick=300)),
        dict(op="note.remove", pattern="b", id="hit"),
        dict(op="note.insert", pattern="b", **dict(note, id="last")),
    ]
    draft = batch(2, "make-space", changes)
    proposal.write_text(json.dumps(draft))
    diff = ["diff", "--edits", proposal]
    preview = call(*diff, "--expected-revision", 2)
    assert preview["total"] == preview["returned"] == 10 and not preview["has_more"], preview[
        "summary"
    ]
    assert preview["target"] == "edits" and preview["revision"] == 2
    assert preview["before"]["request_id"] == "seed"
    assert preview["after"]["request_id"] == "make-space"
    assert preview["summary"]["note"] == dict(added=1, removed=1, updated=1, moved=0)
    found = {(i["kind"], i.get("pattern"), i.get("id")): i for i in preview["items"]}
    assert found["project", None, None]["after"]["meter"] == dict(numerator=7, denominator=8)
    assert found["note", "a", "hit"]["before"] == note
    assert found["note", "a", "hit"]["after"]["key"] == 64
    assert found["note", "b", "hit"]["after"] is None
    assert found["note", "b", "last"]["before"] is None
    assert found["clip", None, "one"]["after"]["tick"] == 600
    assert found["audio_clip", None, "kick"]["after"]["fade_out"] == 200
    assert found["track", None, "kit"]["after"]["gain_db"] == -5.25
    assert found["route", None, "kit>kick"]["after"]["gain_db"] == -12
    assert found["effect", None, "first"]["after"]["parameters"] == [dict(name="ratio", value=2.5)]
    assert "notes" not in found["pattern", None, "b"]["after"]
    pages = []
    while True:
        page = call(*diff, "--limit", 3, "--offset", len(pages), "--expected-revision", 2)
        assert page["summary"] == preview["summary"] and 0 < page["returned"] <= 3
        pages.extend(page["items"])
        if not page["has_more"]:
            break
    assert pages == preview["items"]
    assert call(*diff, "--offset", 99999)["items"] == []
    assert "velocity 70 → 90" in call(*diff, text=True)
    for args in [("history",), diff, ("query", "notes"), ("inspect",)]:
        error = call(*args, "--expected-revision", 1, code=3)
        assert error["revision"] == 2 and error["error"]["code"] == "conflict"
    for args in [
        (),
        ("undo", 0),
        ("redo",),
        ("undo", 17),
        ("undo", "--edits", proposal),
        ("undo", "--limit", 129),
        ("undo", "--limit", 0),
        ("undo", "--offset", -1),
    ]:
        call("diff", *args, code=2)
    proposal.write_text(json.dumps(dict(draft, expected_revision=0)))
    assert call(*diff, code=3)["request_id"] == "make-space"
    proposal.write_text(json.dumps(dict(draft, commands=[*changes, dict(op="invalid")])))
    assert call(*diff, code=2)["request_id"] == "make-space"
    proposal.write_text(
        json.dumps(batch(2, "noop", [dict(op="project.tempo", tempo_milli=120000)]))
    )
    noop = call(*diff)
    assert noop["total"] == 0 and noop["summary"] == {} and noop["items"] == []
    proposal.write_text(
        json.dumps(batch(2, "rotate", [dict(op="effect.move", id="first", index=2)]))
    )
    moved = call(*diff)["items"]
    assert len(moved) == 1 and moved[0]["change"] == "moved" and moved[0]["id"] == "first"
    assert (moved[0]["before_index"], moved[0]["after_index"]) == (0, 2)
    assert "1 change   ·   rotate" in call(*diff, text=True)
    assert before == (manifest.read_bytes(), manifest.stat().st_mtime_ns)

    proposal.write_text(json.dumps(draft))
    call("apply", proposal)
    stack = call("history", "--expected-revision", 3)
    assert [v["steps"] for v in stack["undo"]] == [1, 2, 3]
    assert stack["undo"][0]["request_id"] == "seed"
    assert all("revision" not in entry for entry in stack["undo"])
    assert "make-space" in call("history", text=True)
    assert call("diff", "undo", 2)["after"]["tracks"] == 1
    call("undo", "--expected-revision", 3)
    assert call("history")["redo"][0]["request_id"] == "make-space"
    assert call("diff", "redo", "--expected-revision", 4)["items"] == pages
    call("redo", "--expected-revision", 4)
    assert call("history")["revision"] == 5
    assert call("diff", "undo")["items"][0]["after"]["meter"] == dict(numerator=4, denominator=4)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="sig history ") as tmp:
        test(Path(tmp))
    print("Snapshot history, proposal and paged musical diff passed")
