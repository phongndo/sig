"""Use an independent format-0 byte fixture, then drive the real CLI and MCP."""

import struct
import tempfile
from pathlib import Path

from studio import cli, mcp_call, mcp_content, mcp_exchange, mcp_tool


def melody():
    # 480 PPQ at 100 BPM. A note held by the pedal for 120 more ticks,
    # a second note via running status, then a rest to a full bar.
    events = bytes.fromhex("""
        00 ff 03 05 50 69 61 6e 6f
        00 ff 51 03 09 27 c0
        00 b0 40 7f
        00 90 3c 5a
        78 3c 00
        78 b0 40 00
        81 70 90 40 58
        83 60 40 00
        87 40 ff 2f 00
    """)
    return struct.pack(">4sIHHH4sI", b"MThd", 6, 0, 1, 480, b"MTrk", len(events)) + events


with tempfile.TemporaryDirectory(prefix="sig MIDI ") as name:
    root = Path(name)
    score = root / "Idea 1.mid"
    score.write_bytes(melody())
    (root / "bad.mid").write_bytes(melody()[:-1])
    (root / "alias.mid").symlink_to(score)
    sample = root / "s.wav"
    cli("fixture", sample)
    projects = [root / n / "Jam.sigproj" for n in ("local", "server")]
    for p in projects:
        p.parent.mkdir()
        cli("new", p)
        cli("--project", p, "sample", "import", sample, "--id", "tone")
        cli("--project", p, "sample", "loop", "tone", "20", "2160")

    local, server = projects
    source = ("--project", local)
    command = (*source, "midi", "import", score, "--sample", "tone", "--tick", 960)
    manifest = local / "project.json"
    original = manifest.read_bytes()
    check = cli(*command, "--dry-run")
    assert check["dry_run"] and check["tracks"] == 1 and check["notes"] == 2
    assert check["source_tempo_milli"] == 100000 and manifest.read_bytes() == original
    cli(*command)
    assert cli(*source, "inspect")["tempo_milli"] == 120000
    cli(*source, "undo")
    assert cli(*source, "inspect")["clip_count"] == 0
    cli(*command, "--adopt-tempo")
    assert cli(*source, "inspect")["tempo_milli"] == 100000

    opts = dict(path=score.name, sample="tone", adopt_tempo=True, expected_revision=2, tick=960)
    (denied,) = mcp_exchange(
        server, mcp_tool(0, "midi_import", **opts), grants=("--import-dir", root)
    )
    assert denied["error"]["code"] == -32602
    bad = ["bad.mid", "../Idea 1.mid", "alias.mid", "s.wav"]
    replies = mcp_exchange(
        server,
        mcp_call(1, "tools/list"),
        *(mcp_tool(i + 2, "midi_import", **dict(opts, path=leaf)) for i, leaf in enumerate(bad)),
        mcp_tool(6, "midi_import", dry_run=True, **opts),
        mcp_tool(7, "midi_import", **opts),
        mcp_tool(8, "midi_import", **opts),
        mcp_tool(9, "midi_export", output="../escape.mid"),
        mcp_tool(10, "midi_export", output="take.mid", one_shot_ticks=480, expected_revision=3),
        mcp_tool(11, "midi_export", output="take.mid"),
        grants=("--midi-dir", root),
    )
    assert "sig_midi_import" in {tool["name"] for tool in replies[0]["result"]["tools"]}
    for reply in replies[1:5]:
        mcp_content(reply, ok=False)
    assert mcp_content(replies[5])["dry_run"]
    assert mcp_content(replies[6])["revision"] == 3
    assert mcp_content(replies[7], ok=False)["error"]["code"] == "conflict"
    assert mcp_content(replies[8], ok=False)["error"]["code"] == "denied"
    assert not (server / "escape.mid").exists()
    assert mcp_content(replies[9])["overlaps"] == 0
    assert mcp_content(replies[10], ok=False)["error"]["code"] == "io"

    for project in projects:
        info = cli("--project", project, "inspect")
        assert info["clip_count"] == 1 and info["clips"][0]["tick"] == 960
        assert info["tracks"][0]["name"] == "Piano"
        notes = cli("--project", project, "inspect", "--pattern", info["patterns"][0]["id"])[
            "notes"
        ]
        assert [(n["tick"], n["duration"], n["key"], n["velocity"]) for n in notes] == [
            (0, 480, 60, 90),
            (960, 960, 64, 88),
        ]
        assert cli("--project", project, "analyze", "peaks")["rms"] > 0
    out = root / "saved.mid"
    cli(*source, "midi", "export", "--output", out, "--one-shot-ticks", 480)
    assert out.read_bytes() == (server / "renders" / "take.mid").read_bytes()
    assert struct.unpack(">4sIHHH", out.read_bytes()[:14]) == (b"MThd", 6, 1, 2, 960)
    cli(*source, "midi", "export", "--output", out, exit_code=1)
    before = manifest.read_bytes()
    cli(*source, "midi", "import", out, "--sample", "missing", exit_code=2)
    assert manifest.read_bytes() == before
    cli(*source, "midi", "import", out, "--sample", "tone")
    info = cli(*source, "inspect")
    roundtrip = cli(*source, "inspect", "--pattern", info["patterns"][-1]["id"])["notes"]
    assert [(n["tick"], n["duration"]) for n in roundtrip] == [(960, 480), (1920, 960)]
print("MIDI duration, pedal, placement, timing, rollback, interoperability and MCP grants passed")
