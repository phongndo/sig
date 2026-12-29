"""Full and setup-only snapshots, independent media, and fresh history."""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import wave
from pathlib import Path

sig = Path(sys.argv[1]).resolve()


def exercise(root):
    config = root / "test user"
    env = dict(os.environ, SIG_CONFIG_HOME=str(config), HOME=str(root), USERPROFILE=str(root))

    def cli(*args, code=0):
        result = subprocess.run(
            [sig, *args, "--json"], cwd=root, env=env, capture_output=True, timeout=15
        )
        assert result.returncode == code and not result.stderr, (args, result)
        data = json.loads(result.stdout)
        assert data["ok"] == (code == 0), data
        return data

    source = root / "Original.sigproj"
    cli("studio", source)
    assert cli("template", "list")["templates"] == []
    p = ("--project", source)
    cli(*p, "mixer", "bus", "kit", "--id", "drums")
    cli(*p, "mixer", "send", "bass", "drums", "--gain", "-9")
    cli(*p, "track", "set-channel", "kit", "10")
    pattern = cli(*p, "query", "patterns", "--limit", "1")["items"][0]["id"]
    cli(
        *p,
        "expression",
        "insert",
        pattern,
        "wheel",
        "--kind",
        "mod",
        "--phase",
        "before",
        "--tick",
        "5",
        "--value",
        "75",
    )
    cli(*p, "automation", "set", "drums", "pan", "0:-1", "960:1")
    edit = cli(
        *p,
        "effect",
        "insert",
        "drums",
        "compressor",
        "--id",
        "glue",
        "--set",
        "threshold_db=-18,ratio=3.5",
    )
    revision = edit["revision"]
    cli(*p, "render", "--output", "original.wav", "--from", "1", "--to", "2")
    before = (source / "project.json").read_bytes()
    (source / "assets" / "unreferenced.wav").write_bytes(b"skip")
    (source / "script.lua").write_text("error('never copy user code')")
    (source / "renders" / "preview.wav").write_bytes(b"skip")
    for bad in ("", "../escape", "x/y", "tail ", ".hidden"):
        cli(*p, "template", "save", bad, code=2)
    for args in (
        ("template", "list", "--setup-only"),
        (*p, "template", "list"),
        ("template", "new", "x", "bad", "--setup-only"),
        (*p, "template", "save", "x", "--gain", "-4"),
    ):
        cli(*args, code=2)
    save = (*p, "template", "save", "Session 01")
    conflict = cli(*save, "--expected-revision", "0", code=3)
    assert conflict["error"]["code"] == "conflict" and conflict["revision"] == revision
    info = cli(*save, "--expected-revision", str(revision))
    assert not info["setup_only"] and info["revision"] == revision
    template = Path(info["path"])
    assert template == config / "templates" / "Session 01.sigtemplate"
    assert {f.name for f in template.iterdir()} == {"project.json", "assets", "renders"}
    assert not list((template / "renders").iterdir())
    assert len(list((template / "assets").iterdir())) == 8
    cli(*save, code=1)
    assert cli(*p, "template", "save", "My setup", "--setup-only")["setup_only"]
    assert before == (source / "project.json").read_bytes()
    shutil.rmtree(source)
    setup, song = cli("template", "list")["templates"]
    assert song["name"] == "Session 01" and song["error"] == ""
    assert song["notes"] > 0 and song["effects"] == 1 and song["routes"] == 2
    assert setup["name"] == "My setup" and setup["notes"] == 0 and setup["clips"] == 4
    assert setup["tracks"] == song["tracks"] == 5
    assert setup["samples"] == song["samples"] == 8
    assert setup["tempo_milli"] == song["tempo_milli"] == 106000
    new = cli("template", "new", "Session 01", "Fresh take")
    assert new["path"] == "Fresh take.sigproj" and new["revision"] == 0
    fresh = root / new["path"]
    state = json.loads((fresh / "project.json").read_bytes())
    assert state["revision"] == 0 and not state["undo"] and not state["redo"]
    expected = json.loads(before)["project"]
    assert {t["id"]: t["midi_channel"] for t in expected["tracks"]}["kit"] == 10
    expected["name"] = "Fresh take"
    assert state["project"] == expected
    cli("--project", fresh, "render", "--output", "copy.wav", "--from", "1", "--to", "2")
    assert (root / "original.wav").read_bytes() == (root / "copy.wav").read_bytes()
    cli("--project", fresh, "mixer", "mute", "kit", "on")
    (fresh / "assets" / "kick.wav").write_bytes(b"damaged only this copy")
    cli("template", "new", "Session 01", fresh, code=1)
    cli("template", "new", "Session 01", "Again.sigproj")
    assert cli("--project", "Again.sigproj", "inspect")["revision"] == 0
    cli("template", "new", "My setup", "Blank")
    blank = json.loads((root / "Blank.sigproj" / "project.json").read_bytes())["project"]
    assert len(expected["automation"]) == 1 and blank["automation"] == []
    assert expected["patterns"][0]["expression"][0]["id"] == "wheel"
    assert not any(p.get("expression") for p in blank["patterns"])
    for key in ("tracks", "samples", "effects", "routes", "tempo_milli"):
        assert blank[key] == expected[key]
    assert all(clip["track"] != "drums" and clip["tick"] == 0 for clip in blank["clips"])
    # Longer project WAVs use the same streaming budget in both copy directions.
    long_file = fresh / "assets" / "kick.wav"
    with wave.open(str(long_file), "wb") as wav:
        wav.setparams((2, 2, 48000, 0, "NONE", ""))
        block = bytes(256 * 1024)
        for _ in range(65):
            wav.writeframesraw(block)
    cli("--project", fresh, "template", "save", "Wide")
    cli("template", "new", "Wide", "Large")
    assert (
        root / "Large.sigproj" / "assets" / "kick.wav"
    ).stat().st_size == long_file.stat().st_size
    (template / "assets" / "keys.wav").unlink()
    cli("template", "new", "Session 01", "Missing audio", code=1)
    assert not (root / "Missing audio.sigproj").exists()
    (template / "project.json").write_text("{}")
    assert cli("template", "list")["templates"][1]["error"]
    cli("template", "new", "Session 01", "Malformed", code=1)
    assert not (root / "Malformed.sigproj").exists()

    # Virtual sounds have no corresponding media, even if an old WAV exists.
    source = root / "Keys.sigproj"
    p = ("--project", source)
    cli("new", source)
    add = (*p, "sound", "add", "keys", "--kind", "keys-v1", "--name", "Guide")
    assert cli(*add, "--dry-run")["revision"] == 0
    assert cli(*add, "--expected-revision", "0")["revision"] == 1
    cli(*add, "--expected-revision", "0", code=3)
    cli(*p, "sound", "add", "score", "--kind", "midi")
    rows = cli(*p, "query", "samples")["items"]
    assert [(r["kind"], r["name"]) for r in rows] == [("keys-v1", "Guide"), ("midi", "score")]
    assets = source / "assets"
    assets.rmdir()
    cli(*p, "template", "save", "No media", "--setup-only")
    cli("template", "new", "No media", "Setup")
    assets.mkdir()
    (assets / "keys.wav").write_bytes(b"orphan")
    cli(*p, "sketch", "Kit")
    cli(*p, "template", "save", "Score")
    cli("template", "new", "Score", "Copy")
    for name in ("Setup", "Kit", "Copy"):
        path = root / f"{name}.sigproj"
        assert cli("--project", path, "query", "samples")["items"] == rows
        assert not any((path / "assets").iterdir())

    # A missing WAV after one successful copy must clean up the right file.
    cli("fixture", "test.wav")
    for sid in ("first", "last"):
        cli(*p, "sample", "import", "test.wav", "--id", sid)
    (assets / "last.wav").unlink()
    assert cli(*p, "inspect")["missing"] == ["last"]
    cli(*p, "template", "save", "Partial", code=1)
    assert not (config / "templates" / "Partial.sigtemplate").exists()
    assert (assets / "keys.wav").read_bytes() == b"orphan"


with tempfile.TemporaryDirectory(prefix="sig-templates-") as tmp:
    exercise(Path(tmp).resolve())
