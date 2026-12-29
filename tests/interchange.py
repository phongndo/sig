"""Use an independent format-0 byte fixture, then drive the real CLI and MCP."""

import struct
import tempfile
from pathlib import Path

from studio import cli, mcp_call, mcp_content, mcp_exchange, mcp_tool


def format_zero(events):
    return struct.pack(">4sIHHH4sI", b"MThd", 6, 0, 1, 480, b"MTrk", len(events)) + events


def melody(prefix=b""):
    # 480 PPQ at 100 BPM. A note held by the pedal for 120 more ticks,
    # a second note via running status, then a rest to four quarters.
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
    return format_zero(prefix + events)


with tempfile.TemporaryDirectory(prefix="sig MIDI ") as name:
    root = Path(name)
    score = root / "Idea 1.mid"
    common = dict(numerator=4, denominator=4)
    seven = dict(numerator=7, denominator=8)
    signature = bytes.fromhex("00 ff 58 04 07 03 18 08")
    score.write_bytes(melody(signature))
    omitted = root / "Common.mid"
    omitted.write_bytes(melody())
    changing = root / "Changing.mid"
    changing.write_bytes(
        format_zero(signature + bytes.fromhex("01 ff 58 04 03 02 18 08 00 ff 2f 00"))
    )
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
    load = (*source, "midi", "import", score, "--sample", "tone")
    command = (*load, "--tick", 960)
    manifest = local / "project.json"
    original = manifest.read_bytes()
    check = cli(*command, "--dry-run")
    assert check["dry_run"] and check["tracks"] == 1 and check["notes"] == 2
    assert check["source_tempo_milli"] == 100000 and check["source_meter"] == seven
    # The trailing rest takes the score to 3840 ticks. This fits one
    # common-time bar, or two 7/8 bars (6720 ticks) if adopting the meter.
    latest = 1_000_000_000 - 6720
    assert cli(*load, "--tick", latest, "--adopt-meter", "--dry-run")["commands"] == 6
    cli(*load, "--tick", latest + 1, "--adopt-meter", exit_code=2)
    assert cli(*load, "--tick", latest + 1, "--dry-run")["commands"] == 5
    fail = cli(*source, "midi", "import", changing, "--sample", "tone", exit_code=2)
    assert "changing time signature" in fail["error"]["message"], fail
    # Two parts with 4089 notes leave space for just one project edit.
    full = root / "Full.mid"
    full.write_bytes(
        format_zero(
            bytes.fromhex("00 90 3c 50 01 80 3c 00") * 4088
            + bytes.fromhex("00 91 3c 50 01 81 3c 00 00 ff 2f 00")
        )
    )
    budget = (*source, "midi", "import", full, "--sample", "tone", "--adopt-meter")
    assert cli(*budget, "--dry-run")["commands"] == 4096
    cli(*budget, "--adopt-tempo", exit_code=2)
    assert manifest.read_bytes() == original
    cli(*command)
    kept = cli(*source, "inspect")
    assert kept["tempo_milli"] == 120000 and kept["meter"] == common
    assert kept["patterns"][0]["length"] == 3840
    cli(*source, "undo")
    assert cli(*source, "inspect")["clip_count"] == 0
    cli(*command, "--adopt-tempo")
    tempo_only = cli(*source, "inspect")
    assert tempo_only["tempo_milli"] == 100000 and tempo_only["meter"] == common
    cli(*source, "undo")
    assert cli(*command, "--adopt-tempo", "--adopt-meter")["commands"] == 7
    cli(*source, "undo")
    undone = cli(*source, "inspect")
    assert undone["tempo_milli"] == 120000 and undone["meter"] == common
    assert undone["clip_count"] == 0
    cli(*source, "redo")

    opts = dict(
        path=score.name,
        sample="tone",
        adopt_tempo=True,
        adopt_meter=True,
        expected_revision=2,
        tick=960,
    )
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
    tools = {tool["name"]: tool for tool in replies[0]["result"]["tools"]}
    options = tools["sig_midi_import"]["inputSchema"]["properties"]
    assert options["adopt_meter"]["type"] == "boolean"
    for reply in replies[1:5]:
        mcp_content(reply, ok=False)
    preview = mcp_content(replies[5])
    assert preview["dry_run"] and preview["source_meter"] == seven and preview["commands"] == 7
    assert mcp_content(replies[6])["revision"] == 3
    assert mcp_content(replies[7], ok=False)["error"]["code"] == "conflict"
    assert mcp_content(replies[8], ok=False)["error"]["code"] == "denied"
    assert not (server / "escape.mid").exists()
    assert mcp_content(replies[9])["overlaps"] == 0
    assert mcp_content(replies[10], ok=False)["error"]["code"] == "io"

    for project in projects:
        info = cli("--project", project, "inspect")
        assert info["tempo_milli"] == 100000 and info["meter"] == seven
        assert info["patterns"][0]["length"] == 6720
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
    exported = out.read_bytes()
    assert exported == (server / "renders" / "take.mid").read_bytes()
    assert struct.unpack(">4sIHHH", exported[:14]) == (b"MThd", 6, 1, 2, 960)
    # Check the actual conductor bytes without using Sig's reader. A click
    # on every eighth note is 12 MIDI clocks, independent of division.
    tag, size = struct.unpack_from(">4sI", exported, 14)
    conductor = exported[22 : 22 + size]
    assert tag == b"MTrk" and conductor.count(b"\xff\x58") == 1
    assert conductor.endswith(bytes.fromhex("00 ff 58 04 07 03 0c 08 00 ff 2f 00"))
    cli(*source, "midi", "export", "--output", out, exit_code=1)
    before = manifest.read_bytes()
    cli(*source, "midi", "import", out, "--sample", "missing", exit_code=2)
    assert manifest.read_bytes() == before
    cli(*source, "midi", "import", out, "--sample", "tone")
    info = cli(*source, "inspect")
    roundtrip = cli(*source, "inspect", "--pattern", info["patterns"][-1]["id"])["notes"]
    assert [(n["tick"], n["duration"]) for n in roundtrip] == [(960, 480), (1920, 960)]
    # An omitted declaration defaults to common time. Keeping the
    # existing project signature still pads to two 7/8 bars.
    plain = (*source, "midi", "import", omitted, "--sample", "tone")
    assert cli(*plain)["source_meter"] == common
    kept = cli(*source, "inspect")
    assert kept["meter"] == seven and kept["patterns"][-1]["length"] == 6720
    cli(*plain, "--adopt-meter")
    reset = cli(*source, "inspect")
    assert reset["meter"] == common and reset["tempo_milli"] == 100000
    assert [p["length"] for p in reset["patterns"][-2:]] == [6720, 3840]
print("MIDI meter, duration, pedal, placement, rollback, interoperability and MCP grants passed")
