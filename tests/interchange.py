"""Use an independent format-0 byte fixture, then drive the real CLI and MCP."""

import json
import struct
import tempfile
from pathlib import Path

from studio import batch, cli, mcp_call, mcp_content, mcp_exchange, mcp_tool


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


def parts(raw):
    # Compare the music independently of the conductor's tempo and meter.
    assert struct.unpack_from(">H", raw, 10)[0] == 2
    return raw[22 + struct.unpack_from(">I", raw, 18)[0] :]


def full_take():
    # Ten minutes at 120 BPM, 480 PPQ. Every delta fits in one byte.
    events = bytearray(bytes.fromhex("00 ff 58 04 07 03 18 08"))
    tick = 0
    for i in range(32768):
        ch = i % 16
        at = i * 576000 // 32768
        events.extend((at - tick, 0x90 | ch, 60, i % 127 + 1, 1, 0x80 | ch, 60, 0))
        tick = at + 1
    events.extend((576000 - tick, 0xFF, 0x2F, 0))
    return format_zero(events)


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
    cli(*command, "--muted=false", exit_code=2)
    cli(*source, "midi", "export", "--muted", "--output", root / "unwanted.mid", exit_code=2)
    check = cli(*command, "--muted", "--dry-run")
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
    # Crossing the public batch cap still yields one import receipt.
    full = root / "Full.mid"
    full.write_bytes(
        format_zero(
            bytes.fromhex("00 90 3c 50 01 80 3c 00") * 4088
            + bytes.fromhex("00 91 3c 50 01 81 3c 00 00 ff 2f 00")
        )
    )
    budget = (*source, "midi", "import", full, "--sample", "tone", "--adopt-meter")
    assert cli(*budget, "--dry-run")["commands"] == 4096
    assert cli(*budget, "--adopt-tempo", "--dry-run")["commands"] == 4097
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
        mcp_tool(7, "midi_import", muted=False, **opts),
        mcp_tool(8, "midi_import", **opts),
        mcp_tool(9, "midi_export", output="../escape.mid"),
        mcp_tool(10, "midi_export", output="take.mid", one_shot_ticks=480, expected_revision=3),
        mcp_tool(11, "midi_export", output="take.mid"),
        grants=("--midi-dir", root),
    )
    tools = {tool["name"]: tool for tool in replies[0]["result"]["tools"]}
    options = tools["sig_midi_import"]["inputSchema"]["properties"]
    export_options = tools["sig_midi_export"]["inputSchema"]["properties"]
    assert export_options["notes_only"]["type"] == "boolean"
    assert export_options["notes_only"]["default"] is False
    assert options["adopt_meter"]["type"] == "boolean"
    assert options["muted"]["type"] == "boolean" and options["muted"]["default"] is False
    for reply in replies[1:5]:
        mcp_content(reply, ok=False)
    preview = mcp_content(replies[5])
    assert preview["dry_run"] and preview["source_meter"] == seven and preview["commands"] == 7
    assert mcp_content(replies[6])["revision"] == 3
    assert mcp_content(replies[7], ok=False)["error"]["code"] == "conflict"
    assert mcp_content(replies[8], ok=False)["error"]["code"] == "denied"
    assert not (server / "escape.mid").exists()
    assert mcp_content(replies[9])["overlaps"] == 0
    assert "skipped_audio_clips" not in mcp_content(replies[9])
    assert mcp_content(replies[10], ok=False)["error"]["code"] == "io"

    for project in projects:
        info = cli("--project", project, "inspect")
        assert info["tempo_milli"] == 100000 and info["meter"] == seven
        assert info["patterns"][0]["length"] == 6720
        assert info["clip_count"] == 1 and info["clips"][0]["tick"] == 960
        assert not info["clips"][0]["muted"]
        assert info["tracks"][0]["name"] == "Piano"
        notes = cli("--project", project, "inspect", "--pattern", info["patterns"][0]["id"])[
            "notes"
        ]
        assert [(n["tick"], n["duration"], n["key"], n["velocity"]) for n in notes] == [
            (0, 480, 60, 90),
            (960, 960, 64, 88),
        ]
        assert cli("--project", project, "analyze", "peaks")["rms"] > 0

    # Keep a WAV and its editable notes without doubling the performance.
    target = ("--project", server)
    baseline, quiet, doubled = (root / f"{label}.wav" for label in ("before", "quiet", "double"))
    take = root / "take.wav"
    cli(*target, "render", "--output", take)
    original_clip = cli(*target, "inspect")["clips"][0]
    played = cli(*target, "inspect", "--pattern", original_clip["pattern"])["notes"]
    rev = cli(*target, "undo")["revision"]
    imported = cli(*target, "audio", "import", take, "--expected-revision", rev)
    midi_out = root / "notes.mid"
    export = (*target, "midi", "export", "--output", midi_out)
    assert "no MIDI notes" in cli(*export, "--notes-only", exit_code=2)["error"]["message"]
    assert not midi_out.exists()
    assert cli(*target, "render", "--output", baseline)["rms"] > 0
    opts = dict(path=score.name, sample="tone", tick=960, expected_revision=imported["revision"])
    before = (server / "project.json").read_bytes()
    *bad, preview = mcp_exchange(
        server,
        *(mcp_tool(i, "midi_import", muted=v, **opts) for i, v in enumerate((None, 1, "true"))),
        mcp_tool(3, "midi_import", muted=True, dry_run=True, **opts),
        grants=("--midi-dir", root),
    )
    for reply in bad:
        assert mcp_content(reply, ok=False)["error"]["message"] == "invalid muted"
    assert mcp_content(preview)["dry_run"] and (server / "project.json").read_bytes() == before
    (saved,) = mcp_exchange(
        server, mcp_tool(4, "midi_import", muted=True, **opts), grants=("--midi-dir", root)
    )
    assert mcp_content(saved)["revision"] == imported["revision"] + 1
    draft = cli(*target, "inspect")
    assert [c["muted"] for c in draft["clips"]] == [False, True]
    assert not draft["tracks"][-1]["muted"]
    clip = draft["clips"][-1]
    assert cli(*target, "inspect", "--pattern", clip["pattern"])["notes"] == played

    # A WAV and its muted score coexist. Only explicit notes-only export
    # should succeed, writing the original note track without a backing C4.
    mixed = (server / "project.json").read_bytes()
    assert "audio clips" in cli(*export, exit_code=2)["error"]["message"]
    cli(*export, "--notes-only", "--expected-revision", imported["revision"], exit_code=3)
    assert not midi_out.exists()
    written = cli(*export, "--notes-only")
    assert written["skipped_audio_clips"] == 1 and written["overlaps"] == 0
    *failures, success = mcp_exchange(
        server,
        *(
            mcp_tool(i, "midi_export", notes_only=v, output="notes.mid")
            for i, v in enumerate((False, 1, None, "true"))
        ),
        mcp_tool(4, "midi_export", notes_only=True, output="notes.mid"),
    )
    assert "audio clips" in mcp_content(failures[0], ok=False)["error"]["message"]
    for reply in failures[1:]:
        assert mcp_content(reply, ok=False)["error"]["message"] == "invalid notes_only"
    assert mcp_content(success)["skipped_audio_clips"] == 1
    assert midi_out.read_bytes() == (server / "renders" / "notes.mid").read_bytes()
    # Undo restored the default tempo and meter. Only the conductor differs.
    assert parts(midi_out.read_bytes()) == parts((server / "renders" / "take.mid").read_bytes())
    assert (server / "project.json").read_bytes() == mixed
    cli(*target, "render", "--output", quiet)
    assert quiet.read_bytes() == baseline.read_bytes()
    cli(*target, "clip", "mute", clip["id"], "off")
    cli(*target, "render", "--output", doubled)
    assert doubled.read_bytes() != baseline.read_bytes()

    out = root / "saved.mid"
    cli(*source, "midi", "export", "--output", out, "--one-shot-ticks", 480)
    exported = out.read_bytes()
    normal = root / "plain.mid"
    report = cli(
        *source, "midi", "export", "--output", normal, "--notes-only", "--one-shot-ticks", 480
    )
    assert report["skipped_audio_clips"] == 0
    assert normal.read_bytes() == exported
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

    # An empty score with one long sample ID. The user batch cap remains
    # independent of the importer even for a dry run.
    dense = root / "Dense.sigproj"
    take = root / "full-take.mid"
    take.write_bytes(full_take())
    sid = "s" * 64
    cli("new", dense)
    target = ("--project", dense)
    cli(*target, "sample", "import", sample, "--id", sid)
    path = dense / "project.json"
    before = path.read_bytes()
    edits = [dict(op="project.tempo", tempo_milli=120000)] * 4097
    for count, status in ((4096, 0), (4097, 2)):
        data = json.dumps(batch(edits[:count], dry_run=True)).encode()
        result = cli(*target, "apply", "--stdin", data=data, exit_code=status)
        if status:
            assert "4096 commands" in result["error"]["message"]
        else:
            assert result["commands"] == count

    args = dict(path=take.name, sample=sid, adopt_meter=True, adopt_tempo=True, tick=123)
    (preview,) = mcp_exchange(
        dense,
        mcp_tool(1, "midi_import", **args, dry_run=True, expected_revision=1),
        grants=("--midi-dir", root),
    )
    assert mcp_content(preview)["commands"] == 32768 + 3 * 16 + 2
    load = (*target, "midi", "import", take, "--sample", sid, "--adopt-meter", "--adopt-tempo")
    cli(*load, "--expected-revision", 0, exit_code=3)
    assert path.read_bytes() == before
    receipt = cli(*load, "--muted", "--tick", 123, "--expected-revision", 1)
    assert receipt["revision"] == 2 and receipt["tracks"] == 16 and receipt["notes"] == 32768
    assert receipt["commands"] == 32768 + 3 * 16 + 2
    committed = path.read_bytes()
    disk = json.loads(committed)
    assert len(disk["undo"]) == 2 and disk["undo"][-1]["project"] == json.loads(before)["project"]
    head = disk["project"]
    assert head["meter"] == seven
    assert len(head["clips"]) == 16 and all(c["tick"] == 123 and c["muted"] for c in head["clips"])
    assert len(head["patterns"]) == 16
    for ch, pattern in enumerate(head["patterns"]):
        assert pattern["length"] == 343 * 3360 and len(pattern["notes"]) == 2048
        for j, note in enumerate(pattern["notes"]):
            i = j * 16 + ch
            assert note == dict(
                id=f"m{j}",
                sample=sid,
                tick=2 * (i * 576000 // 32768),
                key=60,
                velocity=i % 127 + 1,
                duration=2,
            )
    overflow = cli(*target, "midi", "import", score, "--sample", sid, exit_code=2)
    assert "too many notes" in overflow["error"]["message"]
    assert path.read_bytes() == committed
    assert cli(*target, "undo")["revision"] == 3
    assert json.loads(path.read_bytes())["project"] == json.loads(before)["project"]
    assert cli(*target, "redo")["revision"] == 4
    assert json.loads(path.read_bytes())["project"] == head
    assert cli(*target, "inspect")["clip_count"] == 16
print("MIDI meter, duration, pedal, placement, muted clips, dense takes and MCP grants passed")
