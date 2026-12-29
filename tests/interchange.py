"""Use an independent format-0 byte fixture, then drive the real CLI and MCP."""

import json
import struct
import tempfile
from pathlib import Path

from studio import batch, cli, mcp_call, mcp_content, mcp_exchange, mcp_tool, read_pcm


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


def compose(root, sample):
    # Compose through sig_apply without any file grants or preexisting assets.
    project = root / "Notes.sigproj"
    cli("new", project)
    sound = dict(op="sound.create", id="score", name="Score", kind="midi")
    edits = [
        sound,
        dict(op="track.create", id="t", name="Lead"),
        dict(op="pattern.create", id="p", name="Theme", bars=1),
        dict(op="note.insert", id="n", pattern="p", sample="score", tick=0, key=60, velocity=90),
        dict(op="clip.insert", id="c", pattern="p", track="t", tick=0),
    ]
    bad = [dict(sound, id="x", kind=value) for value in ("", "wav", 1, None)]
    responses = mcp_exchange(
        project,
        *(mcp_tool(i, "apply", **batch([*edits, cmd])) for i, cmd in enumerate(bad)),
        mcp_tool(4, "apply", **batch(edits, expected_revision=0, request_id="score-1")),
        mcp_tool(5, "midi_export", output="score.mid", expected_revision=1),
    )
    for reply in responses[:-2]:
        assert mcp_content(reply, ok=False)["error"]["code"] == "invalid"
    added = mcp_content(responses[-2])
    assert added["request_id"] == "score-1" and added["revision"] == 1
    mcp_content(responses[-1])
    assert bytes.fromhex("90 3c 5a") in parts((project / "renders" / "score.mid").read_bytes())
    # Recording budget checks must ignore stale same-ID WAVs even under a placed note.
    orphan = project / "assets" / "score.wav"
    orphan.write_bytes(b"orphan")
    out = cli("--project", project, "audio", "import", sample, "--expected-revision", 1)
    assert out["revision"] == 2 and orphan.read_bytes() == b"orphan"


def piano(root, score, sample):
    project = root / "Piano.sigproj"
    cli("new", project)
    target = ("--project", project)
    load = (*target, "midi", "import", score, "--instrument")
    # Occupy the next editor-style ID before asking for a fresh keys sound.
    cli(*target, "sound", "add", "keys-2", "--kind", "keys-v1")
    keys = cli(*load, "keys-v1", "--muted")["sample"]
    assert keys != "keys-2"
    silent = cli(*load, "midi")["sample"]
    muted, part = cli(*target, "inspect")["clips"]
    (project / "assets" / f"{silent}.wav").write_bytes(sample.read_bytes())
    (project / "assets" / "keys-2.wav").write_bytes(b"orphan")
    assert cli(*target, "analyze", "peaks")["rms"] == 0

    # Audition the reassignment, then compare it to the original imported piano.
    manifest = project / "project.json"
    before = manifest.read_bytes()
    change = dict(op="note.replace_sample", pattern=part["pattern"], source=silent, sample="keys-2")
    proposal = batch([change], expected_revision=3)
    (draft,) = mcp_exchange(project, mcp_tool(1, "render", output="keys.wav", edits=proposal))
    assert mcp_content(draft)["audition"] and manifest.read_bytes() == before
    reference = read_pcm(project / "renders" / "keys.wav")
    assert any(reference)
    cli(*target, "clip", "mute", muted["id"], "off")
    cli(*target, "render", "--output", root / "piano.wav")
    assert read_pcm(root / "piano.wav") == reference
    cli(*target, "undo")
    assert cli(*target, "analyze", "peaks")["rms"] == 0
    cli(*target, "redo")
    cli(*target, "render", "--output", root / "redo.wav")
    assert read_pcm(root / "redo.wav") == reference


def sample_free(root, score):
    # A single transaction provisions one sound shared by two populated channels.
    project = root / "Score.sigproj"
    cli("new", project)
    target = ("--project", project)
    manifest = project / "project.json"
    before = manifest.read_bytes()
    load = (*target, "midi", "import", score)
    cli(*load, exit_code=2)
    cli(*load, "--instrument", "piano", exit_code=2)
    cli(*load, "--instrument", "midi", "--sample", "lead", exit_code=2)
    cli(*load, "--instrument", "midi", "--expected-revision", 1, exit_code=3)
    opts = dict(
        path=score.name, instrument="keys-v1", expected_revision=0, muted=True, request_id="draft"
    )
    grants = ("--midi-dir", root)
    bad = [{}, {"instrument": None}, {"instrument": "wav"}, {**opts, "sample": "lead"}]
    replies = mcp_exchange(
        project,
        *(mcp_tool(i, "midi_import", **dict(args, path=score.name)) for i, args in enumerate(bad)),
        mcp_tool(4, "midi_import", **opts, dry_run=True),
        grants=grants,
    )
    for reply in replies[:-1]:
        assert mcp_content(reply, ok=False)["error"]["code"] == "invalid"
    assert mcp_content(replies[3], ok=False)["request_id"] == "draft"
    draft = mcp_content(replies[-1])
    assert draft["request_id"] == "draft"
    assert draft["dry_run"] and draft["tracks"] == 2 and draft["commands"] == draft["notes"] + 9
    assert manifest.read_bytes() == before
    committed = cli(*load, "--instrument", "keys-v1", "--muted", "--expected-revision", 0)
    sound = committed["sample"]
    assert committed["revision"] == 1 and sound == draft["sample"]
    head = json.loads(manifest.read_bytes())["project"]
    assert len(head["samples"]) == 1 and head["samples"][0]["kind"] == "keys-v1"
    assert {n["sample"] for p in head["patterns"] for n in p["notes"]} == {sound}
    assert all(c["muted"] for c in head["clips"])
    assert not any((project / "assets").iterdir())
    assert cli(*target, "inspect")["missing"] == []
    cli(*target, "undo")
    assert json.loads(manifest.read_bytes())["project"] == json.loads(before)["project"]
    cli(*target, "redo")
    assert json.loads(manifest.read_bytes())["project"] == head

    # Reuse the same ID, then import with fresh MIDI-only lanes through MCP.
    reused = cli(*load, "--sample", sound)
    assert "sample" not in reused and reused["commands"] == draft["commands"] - 1
    args = dict(path=score.name, instrument="midi")
    one, two, page = mcp_exchange(
        project,
        mcp_tool(1, "midi_import", **args, expected_revision=4),
        mcp_tool(2, "midi_import", **args, expected_revision=5),
        mcp_tool(3, "query", kind="samples", fields="id,kind,notes"),
        grants=grants,
    )
    ids = [sound, mcp_content(one)["sample"], mcp_content(two)["sample"]]
    rows = mcp_content(page)["items"]
    assert len(set(ids)) == 3 and [row["id"] for row in rows] == ids
    assert [row["kind"] for row in rows] == ["keys-v1", "midi", "midi"]
    assert [row["notes"] for row in rows] == [draft["notes"] * i for i in (2, 1, 1)]

    # Reserve the next generated ID, then fill all but one sound slot.
    fill = [
        dict(op="sound.create", id=f"midi-{i}", name=f"Layer {i}", kind="midi")
        for i in range(8, 260)
    ]
    cli(*target, "apply", "--stdin", data=json.dumps(batch(fill)).encode())
    made = cli(*load, "--instrument", "midi")["sample"]
    assert made not in {row["id"] for row in fill}
    saved = manifest.read_bytes()
    cli(*load, "--instrument", "midi", exit_code=2)
    assert manifest.read_bytes() == saved
    assert cli(*load, "--sample", made, "--dry-run")["dry_run"]


def format_one(*chunks):
    return struct.pack(">4sIHHH", b"MThd", 6, 1, len(chunks), 480) + b"".join(
        struct.pack(">4sI", b"MTrk", len(body)) + body for body in chunks
    )


def meter_map(root):
    # Two partial bars. The note track introduces 5/8 at tick 480 and
    # both chunks change to 3/4 at tick 1440. Track 1 carries a longer rest.
    source = root / "Bars.mid"
    source.write_bytes(
        format_one(
            bytes.fromhex("00 ff5804 07030c08 8170 ff5103 0f4240 8360 ff5804 03021808 8360 ff2f00"),
            bytes.fromhex(
                "00 9f3c55 8170 ff5804 05030c08 8360 ff5804 03021808 8170 8f3c00 00 ff2f00"
            ),
        )
    )
    changes = [
        dict(tick=480, numerator=5, denominator=8),
        dict(tick=1440, numerator=3, denominator=4),
    ]
    song = root / "Meters.sigproj"
    cli("new", song)
    cmd = ("--project", song)
    manifest = song / "project.json"

    def project():
        return json.loads(manifest.read_bytes())["project"]

    load = (*cmd, "midi", "import", source, "--instrument", "midi", "--source-track", 2)
    initial = manifest.read_bytes()
    preview = cli(*load, "--adopt-meter", "--adopt-tempo", "--dry-run")
    assert preview["source_meter"] == dict(numerator=7, denominator=8)
    assert preview["source_meter_changes"] == 2 and preview["source_end_tick"] == 2400
    assert preview["commands"] == 9  # Includes one tick-exact pattern resize.
    displaced = cli(*load, "--tick", 1, "--adopt-meter", exit_code=2)
    assert "tick 0" in displaced["error"]["message"]
    assert manifest.read_bytes() == initial
    cli(*load, "--tick", 1)
    assert not project().get("meter_points") and project()["patterns"][0]["length"] == 3840
    cli(*cmd, "undo")

    cli(*load, "--adopt-meter", "--adopt-tempo")
    p = project()
    assert p["meter_points"] == changes and p["meter"] == preview["source_meter"]
    assert p["patterns"][0]["length"] == 4320
    assert p["patterns"][0]["notes"][0]["duration"] == 1920
    cli(*cmd, "undo")
    assert not project().get("meter_points")
    cli(*cmd, "redo")
    assert project() == p

    # The tempo precedes the signature when both land at the same tick.
    out = root / "BarsOut.mid"
    info = cli(*cmd, "midi", "export", "--output", out)
    assert info["tempo_changes"] == 1 and info["meter_changes"] == 2
    raw = out.read_bytes()
    end = 22 + struct.unpack_from(">I", raw, 18)[0]
    assert raw[22:end].endswith(
        bytes.fromhex(
            "00 ff5103 07a120 00 ff5804 07030c08 8360 ff5103 0f4240"
            " 00 ff5804 05030c08 8740 ff5804 03021808 9640 ff2f00"
        )
    )
    restored = root / "BarCopy.sigproj"
    cli("new", restored)
    args = dict(path=out.name, instrument="midi", adopt_meter=True)
    bad, good = mcp_exchange(
        restored,
        mcp_tool(1, "midi_import", tick=1, **args),
        mcp_tool(2, "midi_import", expected_revision=0, **args),
        grants=("--midi-dir", root),
    )
    assert "tick 0" in mcp_content(bad, ok=False)["error"]["message"]
    assert mcp_content(good)["source_meter_changes"] == 2
    copy = json.loads((restored / "project.json").read_bytes())["project"]
    assert copy["meter_points"] == changes and not copy.get("tempo_points")
    assert copy["patterns"][0]["length"] == 4320

    # An offset import ends exactly on the next downbeat. One tick
    # later, padding must extend to the end of the following 3/4 bar.
    source.write_bytes(format_zero(bytes.fromhex("00 903c55 8360 803c00 00 ff2f00")))
    plain = (*cmd, "midi", "import", source, "--instrument", "midi")
    for at, length in [(480, 960), (481, 3839)]:
        cli(*plain, "--tick", at)
        assert project()["patterns"][-1]["length"] == length
        assert project()["meter_points"] == changes
    assert cli(*plain, "--adopt-meter", "--tick", 1)["source_meter_changes"] == 0
    assert not project().get("meter_points") and project()["tempo_points"] == p["tempo_points"]
    assert project()["meter"] == dict(numerator=4, denominator=4)


def tempo_map(root):
    # Three quarters in 6/8 at 100, 120 and 60 BPM. The first change arrives
    # in the second chunk, before the note ends. Both tracks declare tick 960.
    source = root / "Clock.mid"
    source.write_bytes(
        format_one(
            bytes.fromhex("00 ff5804 06032408 00 ff5103 0927c0 8740 ff5103 0f4240 8360 ff2f00"),
            bytes.fromhex(
                "8170 9f3c55 8170 ff5103 07a120 8360 ff5103 0f4240 8360 8f3c00 00 ff2f00"
            ),
        )
    )
    expected = [
        dict(tick=0, tempo_milli=100000, frame_48k=0),
        dict(tick=960, tempo_milli=120000, frame_48k=28800),
        dict(tick=1920, tempo_milli=60000, frame_48k=52800),
    ]
    project = root / "Tempo.sigproj"
    manifest = project / "project.json"
    cli("new", project)
    cmd = ("--project", project)
    cli(*cmd, "tempo", 90, "--tick", 10)
    query = (*cmd, "query", "tempos")
    original = cli(*query)["items"]
    assert [row["tick"] for row in original] == [0, 10]
    load = (*cmd, "midi", "import", source, "--instrument", "keys-v1", "--source-track", 2)
    before = manifest.read_bytes()
    draft = cli(*load, "--adopt-tempo", "--adopt-meter", "--dry-run")
    assert draft["source_tempo_changes"] == 2 and draft["source_tempo_milli"] == 100000
    assert draft["commands"] == 8  # The entire tempo map is a single edit.
    invalid = cli(*load, "--adopt-tempo", "--tick", 1, exit_code=2)
    assert "tick 0" in invalid["error"]["message"]
    conflict = root / "Conflict.mid"
    conflict.write_bytes(
        source.read_bytes().replace(bytes.fromhex("0f4240"), bytes.fromhex("0f4241"), 1)
    )
    cli(*cmd, "midi", "import", conflict, "--instrument", "midi", exit_code=2)
    assert manifest.read_bytes() == before

    shifted = cli(*load, "--tick", 55)
    assert shifted["source_tempo_changes"] == 2 and cli(*query)["items"] == original
    assert cli(*cmd, "inspect")["clips"][0]["tick"] == 55
    cli(*cmd, "undo")
    adopted = cli(*load, "--adopt-tempo", "--adopt-meter")
    assert adopted["commands"] == 8 and cli(*query)["items"] == expected
    assert cli(*cmd, "inspect")["tempo_changes"] == 2
    note = cli(*cmd, "query", "notes")["items"][0]
    assert (note["tick"], note["duration"]) == (480, 2400)
    # 6/8 spanning quarters at 100, 120 and 60 BPM. The first note
    # enters halfway through the first quarter on the adopted clock.
    wav = root / "Conductor.wav"
    cli(*cmd, "render", "--start-tick", 0, "--end-tick", 2880, "--output", wav)
    pcm = read_pcm(wav, 28800 + 24000 + 48000)
    assert not any(pcm[: 2 * 14400]) and any(pcm[2 * 14400 : 2 * 14416])
    cli(*cmd, "undo")
    assert cli(*query)["items"] == original and cli(*cmd, "inspect")["clips"] == []
    cli(*cmd, "redo")
    assert cli(*query)["items"] == expected
    out = root / "ClockOut.mid"
    assert cli(*cmd, "midi", "export", "--output", out)["tempo_changes"] == 2
    conductor = out.read_bytes()
    end = 22 + struct.unpack_from(">I", conductor, 18)[0]
    assert conductor[22:end].endswith(
        bytes.fromhex(
            "00 ff5103 0927c0 00 ff5804 06030c08 8740 ff5103 07a120 8740 ff5103 0f4240 8740 ff2f00"
        )
    )

    restored = root / "Restore.sigproj"
    cli("new", restored)
    args = dict(path=out.name, instrument="keys-v1", adopt_tempo=True, adopt_meter=True)
    bad, good = mcp_exchange(
        restored,
        mcp_tool(1, "midi_import", tick=1, **args),
        mcp_tool(2, "midi_import", expected_revision=0, **args),
        grants=("--midi-dir", root),
    )
    assert "tick 0" in mcp_content(bad, ok=False)["error"]["message"]
    assert mcp_content(good)["source_tempo_changes"] == 2
    assert cli("--project", restored, "query", "tempos")["items"] == expected

    # Adopting a file with only tick zero must clear every existing point.
    source.write_bytes(melody())
    single = cli(*cmd, "midi", "import", source, "--instrument", "midi", "--adopt-tempo")
    assert single["source_tempo_changes"] == 0 and cli(*query)["items"] == expected[:1]
    cli(*cmd, "undo")
    assert cli(*query)["items"] == expected


def select_parts(root, sample):
    # Four bars in 6/8 at 80 BPM. Two channels on track 2, channel 2 also on track 3.
    score = root / "Band.mid"
    score.write_bytes(
        format_one(
            bytes.fromhex("00 ff5804 06032408 00 ff5103 0b71b0 ad00 ff2f00"),
            bytes.fromhex("00 ff0304 42616e64 78 913c22 78 813c00 8170 992478 78 892400 00 ff2f00"),
            bytes.fromhex("00 ff0303 506164 00 913c38 78 813c00 00 ff2f00"),
        )
    )
    project = root / "Parts.sigproj"
    cli("new", project)
    cmd = ("--project", project)
    cli(*cmd, "track", "add", "kit")
    cli(*cmd, "mixer", "set", "kit", "--gain", -7, "--pan", 0.25)
    load = (*cmd, "midi", "import", score, "--instrument", "keys-v1")
    manifest = project / "project.json"
    original = manifest.read_bytes()
    all_parts = cli(*load, "--dry-run")
    assert all_parts["source_ppq"] == 480 and all_parts["source_end_tick"] == 11520
    assert all_parts["source_parts"] == all_parts["tracks"] == 3
    assert [(p["source_track"], p["channel"], p["name"]) for p in all_parts["parts"]] == [
        (2, 2, "Band"),
        (2, 10, "Band"),
        (3, 2, "Pad"),
    ]
    assert cli(*load, "--source-track", 2, "--dry-run")["tracks"] == 2
    assert cli(*load, "--channel", 2, "--dry-run")["tracks"] == 2
    for flags in [
        ("--track", "kit"),
        ("--track", "kit", "--channel", 2),
        ("--channel", 10, "--track", "missing"),
        ("--source-track", 0),
        ("--source-track", 1),
        ("--source-track", 130),
        ("--channel", 0),
        ("--channel", 17),
        ("--source-track", 3, "--channel", 10),
    ]:
        cli(*load, *flags, exit_code=2)
    selected = (
        *load,
        "--track",
        "kit",
        "--channel",
        10,
        "--source-track",
        2,
        "--tick",
        60,
        "--expected-revision",
        2,
    )
    draft = cli(*selected, "--dry-run")
    opts = dict(
        path=score.name,
        instrument="keys-v1",
        track="kit",
        channel=10,
        source_track=2,
        tick=60,
        expected_revision=2,
    )
    invalid = [dict(opts, source_track=v) for v in [True, 1.5, None, "2", 0]]
    invalid.extend([dict(opts, channel=False), dict(opts, track=42), dict(opts, channel=17)])
    *rejected, preview = mcp_exchange(
        project,
        *(mcp_tool(i, "midi_import", **bad) for i, bad in enumerate(invalid)),
        mcp_tool(99, "midi_import", dry_run=True, **opts),
        grants=("--midi-dir", root),
    )
    for reply in rejected:
        mcp_content(reply, ok=False)
    assert dict(mcp_content(preview), origin="cli") == draft
    assert manifest.read_bytes() == original
    result = cli(*selected)
    assert result["parts"] == draft["parts"] and result["commands"] == 4
    (part,) = result["parts"]
    assert part == dict(
        source_track=2,
        channel=10,
        export_channel=1,
        channel_mismatch=True,
        notes=1,
        name="Band",
        sample=result["sample"],
        track="kit",
        pattern="midi-3-1",
        clip="midi-3-1",
    )
    committed = manifest.read_bytes()
    p = json.loads(committed)["project"]
    assert p["tracks"] == json.loads(original)["project"]["tracks"]
    assert p["tempo_milli"] == 120000 and p["meter"] == dict(numerator=4, denominator=4)
    assert len(p["clips"]) == 1 and p["clips"][0]["tick"] == 60
    pattern = p["patterns"][0]
    assert pattern["length"] == 11520 and pattern["notes"][0]["tick"] == 960
    assert pattern["notes"][0]["velocity"] == 120 and pattern["notes"][0]["key"] == 36
    cli(*selected, exit_code=3)
    assert manifest.read_bytes() == committed
    cli(*cmd, "undo")
    assert json.loads(manifest.read_bytes())["project"] == json.loads(original)["project"]
    cli(*cmd, "redo")
    assert json.loads(manifest.read_bytes())["project"] == p

    # A later skipped recording cannot stretch a notes-only export. The
    # original placement at tick 60 ends at 11580, encoded as VLQ DA 3C.
    cli(*cmd, "audio", "import", sample, "--start-tick", 40000, "--expected-revision", 5)
    subset = root / "OnlyNotes.mid"
    exported = cli(*cmd, "midi", "export", "--notes-only", "--output", subset)
    assert exported["skipped_audio_clips"] == 1
    raw = subset.read_bytes()
    length = struct.unpack_from(">I", raw, 18)[0]
    assert raw[22 : 22 + length].endswith(bytes.fromhex("da3c ff2f00"))

    # A muted or layered destination keeps its assignment. Changing the
    # track channel updates both events and leaves timing untouched.
    legacy_events = bytes.fromhex("877c 902478 8170 802400 00ff2f00")
    assert parts(raw).endswith(legacy_events)
    change = (*cmd, "track", "set-channel", "kit")
    prior = manifest.read_bytes()
    cli(*change, 10, "--dry-run", "--expected-revision", 6)
    cli(*change, 10, "--expected-revision", 5, exit_code=3)
    for bad in (-1, 17, "0.5", "none"):
        cli(*change, bad, exit_code=2)
    assert manifest.read_bytes() == prior
    cli(*change, 10, "--expected-revision", 6)
    query = (*cmd, "query", "tracks", "--fields", "id,midi_channel")
    assert cli(*query)["items"][0] == dict(id="kit", midi_channel=10)
    for channel in (2, 10):
        check = cli(*load, "--track", "kit", "--source-track", 2, "--channel", channel, "--dry-run")
        (part,) = check["parts"]
        assert part["export_channel"] == 10 and part["channel_mismatch"] == (channel != 10)
    assigned = root / "Kit.mid"
    cli(*cmd, "midi", "export", "--notes-only", "--output", assigned)
    events = bytes.fromhex("877c 992478 8170 892400 00ff2f00")
    assert assigned.read_bytes() == raw.removesuffix(legacy_events) + events
    cli(*cmd, "undo")
    assert cli(*query)["items"][0]["midi_channel"] == 0
    cli(*cmd, "redo")
    assert cli(*query)["items"][0]["midi_channel"] == 10
    cli(*change, 0)
    reset = root / "Reset.mid"
    cli(*cmd, "midi", "export", "--notes-only", "--output", reset)
    assert reset.read_bytes() == raw

    # Import/export into clean projects repeatedly. Leading and trailing time
    # survive, including the rest after the last selected note.
    for generation in range(3):
        project = root / f"Round{generation}.sigproj"
        cli("new", project)
        cmd = ("--project", project)
        r = cli(
            *cmd, "midi", "import", score, "--instrument", "midi", "--adopt-meter", "--adopt-tempo"
        )
        assert r["source_end_tick"] == 11520 and r["notes"] == 3
        assert [part["channel"] for part in r["parts"]] == [2, 10, 2]
        assert [part["export_channel"] for part in r["parts"]] == [2, 10, 2]
        assert not any(part["channel_mismatch"] for part in r["parts"])
        doc = json.loads((project / "project.json").read_bytes())["project"]
        assert doc["meter"] == dict(numerator=6, denominator=8) and doc["tempo_milli"] == 80000
        assert [pat["length"] for pat in doc["patterns"]] == [11520] * 3
        assert [pat["notes"][0]["tick"] for pat in doc["patterns"]] == [240, 960, 0]
        score = root / f"Round{generation}.mid"
        cli(*cmd, "midi", "export", "--output", score)
        raw = score.read_bytes()
        size = struct.unpack_from(">I", raw, 18)[0]
        assert raw[22 : 22 + size].endswith(bytes.fromhex("da00 ff2f00"))


def full_parts(root):
    # 128 populated parts need 129 SMF tracks on output with the conductor.
    body = bytearray()
    for channel in range(16):
        body.extend([0, 0x90 + channel, 60, 89, 1, 0x80 + channel, 60, 0])
    body.extend(bytes.fromhex("00 ff2f00"))
    source = root / "Full-parts.mid"
    source.write_bytes(format_one(*([body] * 8)))
    project = root / "Full-parts.sigproj"
    cli("new", project)
    made = cli("--project", project, "midi", "import", source, "--instrument", "midi")
    assert len(made["parts"]) == 128
    dest = root / "Packed.mid"
    cli("--project", project, "midi", "export", "--output", dest)
    assert struct.unpack_from(">H", dest.read_bytes(), 10)[0] == 129
    fresh = root / "Packed.sigproj"
    cli("new", fresh)
    load = ("--project", fresh, "midi", "import", dest, "--instrument", "midi")
    last = cli(*load, "--source-track", 129, "--dry-run")
    assert (
        last["source_parts"] == 128
        and last["notes"] == 1
        and last["parts"][0]["source_track"] == 129
    )
    assert [part["channel"] for part in cli(*load)["parts"]] == list(range(1, 17)) * 8


def expressive_part(root):
    # Independent format-0 fixture. Channel 3, 480 PPQ. Bend between
    # release and attack at tick 96. The pedal remains down at EOT.
    source = root / "Wheel.mid"
    source.write_bytes(
        format_zero(
            bytes.fromhex("""
        00 b20119 00 e25562 00 923c60 00 d218
        30 b2407f 30 823c00 00 e20040 00 924068
        30 824000 30 ff2f00
    """)
        )
    )
    project = root / "Touch.sigproj"
    cli("new", project)
    cmd = ("--project", project)
    manifest = project / "project.json"
    load = (*cmd, "midi", "import", source, "--instrument", "midi", "--muted")
    plain = cli(*load)
    assert "expression_events" not in plain
    assert [n["duration"] for n in cli(*cmd, "query", "notes")["items"]] == [384, 192]
    cli(*cmd, "undo")
    original = manifest.read_bytes()
    draft = cli(*load, "--expression", "--dry-run")
    assert manifest.read_bytes() == original
    made = cli(*load, "--expression", "--expected-revision", 2)
    assert draft["parts"] == made["parts"]
    (part,) = made["parts"]
    pattern = part["pattern"]
    assert made["expression_events"] == part["expression_events"] == 6
    assert [n["duration"] for n in cli(*cmd, "query", "notes")["items"]] == [192, 96]
    query = (*cmd, "query", "expression", "--pattern", pattern)
    rows = cli(*query, "--expected-revision", 3)["items"]
    assert [e["id"] for e in rows] == [f"e{i}" for i in range(6)]
    assert [(e["tick"], e["kind"], e["value"], e["phase"]) for e in rows] == [
        (0, "mod", 25, "before"),
        (0, "bend", 12629, "before"),
        (0, "pressure", 24, "after"),
        (96, "sustain", 127, "before"),
        (192, "bend", 8192, "attack"),
        (384, "sustain", 0, "before"),
    ]
    page = cli(*query, "--start-tick", 96, "--end-tick", 384, "--offset", 1, "--limit", 1)
    assert page["total"] == 2 and page["items"] == rows[4:5]
    dest = root / "Wire.mid"
    cli(*cmd, "midi", "export", "--output", dest)
    # The release stays at tick 192. Neutralize the two non-neutral
    # controllers at the padded end, 3456 ticks (VLQ 9b 00) after EOT.
    assert parts(dest.read_bytes()).endswith(
        bytes.fromhex("""
        00 b20119 00 e25562 00 923c60 00 d218
        60 b2407f 60 823c00 00 e20040 00 924068
        60 824000 60 b24000 9b00 b20100 00 d200 00 ff2f00
    """)
    )

    # Refuse ambiguous controller routing in both preview and commit.
    prior = manifest.read_bytes()
    for flags in [(), ("--track", part["track"], "--dry-run")]:
        cli(*load, "--expression", *flags, exit_code=2)
    assert manifest.read_bytes() == prior
    edit = (*cmd, "expression")
    flags = ("--tick", 3840, "--kind", "bend", "--phase", "after", "--value", 0)
    cli(*edit, "insert", pattern, "end", *flags)
    cli(*cmd, "pattern", "clone", pattern, "second")
    cli(*edit, "update", "second", "e1", *flags)
    cli(*edit, "remove", "second", "e0")
    assert cli(*query)["items"][:6] == rows
    clone = cli(*cmd, "query", "expression", "--pattern", "second")["items"]
    assert clone[0]["id"] == "e1" and clone[0]["value"] == 0
    cli(*cmd, "undo")
    assert cli(*cmd, "query", "expression", "--pattern", "second")["items"][0] == dict(
        rows[0], pattern="second"
    )
    cli(*cmd, "redo")
    assert cli(*cmd, "query", "expression", "--pattern", "second")["items"] == clone
    stored = manifest.read_bytes()
    event = dict(
        op="expression.update",
        pattern=pattern,
        id="e1",
        kind="pressure",
        phase="before",
        tick=1,
        value=64,
    )
    for issue in [
        dict(value=True),
        dict(value=128),
        dict(value="1"),
        dict(value=-1),
        dict(tick=3841),
        dict(phase="on"),
        dict(kind="cc"),
        dict(id="unknown"),
    ]:
        cmds = [dict(op="expression.remove", pattern=pattern, id="e0"), dict(event, **issue)]
        cli(*cmd, "apply", "--stdin", data=json.dumps(batch(cmds)).encode(), exit_code=2)
    assert manifest.read_bytes() == stored
    for issue in [
        dict(value=16384),
        dict(tick=-1),
        dict(id="e0"),
        dict(kind=None),
        dict(phase="play"),
    ]:
        disk = json.loads(stored)
        disk["undo"][-1]["project"]["patterns"][0]["expression"][1].update(issue)
        manifest.write_text(json.dumps(disk))
        cli(*cmd, "inspect", exit_code=1)
    manifest.write_bytes(stored)


with tempfile.TemporaryDirectory(prefix="sig MIDI ") as name:
    root = Path(name)
    meter_map(root)
    tempo_map(root)
    expressive_part(root)
    score = root / "Idea 1.mid"
    common = dict(numerator=4, denominator=4)
    seven = dict(numerator=7, denominator=8)
    signature = bytes.fromhex("00 ff 58 04 07 03 18 08")
    score.write_bytes(melody(signature))
    omitted = root / "Common.mid"
    omitted.write_bytes(melody())
    conflict = root / "SignatureConflict.mid"
    conflict.write_bytes(
        format_zero(signature + bytes.fromhex("00 ff 58 04 03 02 18 08 00 ff 2f 00"))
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
    assert cli(*load, "--tick", latest, "--adopt-meter", "--dry-run")["commands"] == 7
    cli(*load, "--tick", latest + 1, "--adopt-meter", exit_code=2)
    assert cli(*load, "--tick", latest + 1, "--dry-run")["commands"] == 6
    fail = cli(*source, "midi", "import", conflict, "--sample", "tone", exit_code=2)
    assert "conflicting MIDI time signatures" in fail["error"]["message"], fail
    # Crossing the public batch cap still yields one import receipt.
    full = root / "Full.mid"
    full.write_bytes(
        format_zero(
            bytes.fromhex("00 90 3c 50 01 80 3c 00") * 4086
            + bytes.fromhex("00 91 3c 50 01 81 3c 00 00 ff 2f 00")
        )
    )
    select_parts(root, sample)
    full_parts(root)
    compose(root, sample)
    piano(root, score, sample)
    sample_free(root, full)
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
    assert cli(*command, "--adopt-tempo", "--adopt-meter")["commands"] == 8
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
    assert preview["dry_run"] and preview["source_meter"] == seven and preview["commands"] == 8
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
    # Leading rest (960 ticks) + two bars of 7/8 (6720) = VLQ BC 00.
    assert conductor.endswith(bytes.fromhex("00 ff 58 04 07 03 0c 08 bc 00 ff 2f 00"))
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

    # Full take of 128 simultaneous voices at every onset. Each channel
    # repeats the same chord, played softly to leave headroom for unison.
    assert cli("capabilities")["voices"] == 128
    chord = bytearray()
    for status in (0x90, 0x80):
        for i in range(128):
            delta = 15 if status == 0x80 and i == 0 else 0
            chord.extend((delta, status | (i // 8), 48 + i % 8, 2))
    poly = root / "Polyphonic.sigproj"
    notes = root / "chords.mid"
    notes.write_bytes(format_zero(chord * 256 + b"\x00\xff\x2f\x00"))
    cli("new", poly)
    target = ("--project", poly)
    result = cli(*target, "midi", "import", notes, "--instrument", "keys-v1")
    assert result["tracks"] == 16 and result["notes"] == 32768
    stats = cli(*target, "render", "--output", root / "chords.wav")
    assert stats["rms"] > 0 and stats["clipped_frames"] == 0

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
    assert mcp_content(preview)["commands"] == 32768 + 4 * 16 + 2
    load = (*target, "midi", "import", take, "--sample", sid, "--adopt-meter", "--adopt-tempo")
    cli(*load, "--expected-revision", 0, exit_code=3)
    assert path.read_bytes() == before
    receipt = cli(*load, "--muted", "--tick", 123, "--expected-revision", 1)
    assert receipt["revision"] == 2 and receipt["tracks"] == 16 and receipt["notes"] == 32768
    assert receipt["commands"] == 32768 + 4 * 16 + 2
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
    # Fill to the 65,536-note orchestral limit, then verify overflow is rejected atomically.
    receipt2 = cli(*load, "--muted", "--tick", 123, "--expected-revision", 2)
    assert receipt2["revision"] == 3 and receipt2["notes"] == 32768
    committed2 = path.read_bytes()
    overflow = cli(*target, "midi", "import", score, "--sample", sid, exit_code=2)
    assert "too many notes" in overflow["error"]["message"]
    assert path.read_bytes() == committed2
    assert cli(*target, "undo")["revision"] == 4
    assert cli(*target, "undo")["revision"] == 5
    assert json.loads(path.read_bytes())["project"] == json.loads(before)["project"]
    assert cli(*target, "redo")["revision"] == 6
    assert json.loads(path.read_bytes())["project"] == head
    assert cli(*target, "inspect")["clip_count"] == 16
print("MIDI tempo and meter maps, duration, pedal, placement, dense takes and MCP grants passed")
