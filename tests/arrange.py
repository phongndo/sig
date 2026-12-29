"""CLI and MCP stdio equivalence tests for arrangement edits, schema 18,
clip mute/assign, pattern rename/resize, undo/redo, and ranged render/analyze."""

import json
import shutil
import struct
import subprocess
import sys
import tempfile
import wave
from pathlib import Path

SIG = str(Path(sys.argv[1]).resolve())
RATE, TEMPO_MILLI, BAR = 48_000, 106_000, 3840
SONG_TICKS, CAP_FRAMES = 8 * BAR, 30 * RATE  # 2x song = 61440 ticks (~36.23s > 30s)
META = {
    "io.modelcontextprotocol/protocolVersion": "2026-07-28",
    "io.modelcontextprotocol/clientCapabilities": {},
    "io.modelcontextprotocol/clientInfo": {"name": "sig-arrange-test", "version": "1"},
}


def cli(*args, exit_code=0):
    p = subprocess.run([SIG, *(str(a) for a in args), "--json"], capture_output=True, timeout=30)
    assert p.returncode == exit_code and p.stderr == b"", (args, p.returncode, p.stdout, p.stderr)
    obj = json.loads(p.stdout)
    assert obj["ok"] is (exit_code == 0), obj
    return obj


def mcp(project, name, ok=True, **args):
    req = {
        "jsonrpc": "2.0",
        "id": 1,
        "method": "tools/call",
        "params": {"_meta": META, "name": "sig_" + name, "arguments": args},
    }
    p = subprocess.run(
        [SIG, "mcp", "--project", str(project)],
        input=json.dumps(req).encode() + b"\n",
        capture_output=True,
        timeout=30,
        check=True,
    )
    assert p.stderr == b"", p.stderr
    res = json.loads(p.stdout.splitlines()[0])["result"]
    body = res["structuredContent"]
    assert (
        res["isError"] is (not ok)
        and body["ok"] is ok
        and json.loads(res["content"][0]["text"]) == body
    ), res
    return body


def apply_mcp(project, cmd, ok=True):
    return mcp(project, "apply", ok=ok, version=1, commands=[cmd])


def frame_at(tick):
    return (tick * 60_000 * RATE + (TEMPO_MILLI * 960) // 2) // (TEMPO_MILLI * 960)


def wav_pcm(path, expected_frames):
    with wave.open(str(path), "rb") as w:
        assert w.getparams()[:5] == (2, 2, RATE, expected_frames, "NONE"), w.getparams()
        return w.readframes(expected_frames)


def meter(res):
    return (res["rate"], res["frames"], res["peak"], res["rms"], res["clipped_frames"])


def time_signatures(root):
    project = root / "Meter.sigproj"
    local = ("--project", project)
    cli("studio", project)
    cli(*local, "tempo", "120.125")
    assert mcp(project, "inspect")["tempo_milli"] == 120_125
    cli(*local, "tempo", "120")
    path = project / "project.json"
    before = path.read_bytes()
    initial = cli(*local, "inspect")
    assert initial["meter"] == {"numerator": 4, "denominator": 4}
    for bad in ("0/4", "7/3", "1/0", "17/8", "9/2", "7/8/1", "a"):
        cli(*local, "meter", bad, exit_code=2)
    cli(*local, "meter", "5/4", "--expected-revision", 0, exit_code=3)
    assert cli(*local, "meter", "7/8", "--dry-run")["dry_run"]
    assert before == path.read_bytes()
    cli(*local, "meter", "7/8", "--expected-revision", initial["revision"])
    view = mcp(project, "inspect")
    assert view == cli(*local, "inspect")
    assert view["meter"] == {"numerator": 7, "denominator": 8}
    assert (view["bar_ticks"], view["beat_ticks"]) == (3360, 480)
    for field in ("clips", "patterns", "tracks", "samples"):
        assert initial[field] == view[field]
    saved = path.read_bytes()
    out = root / "7-8.wav"
    audio = cli(*local, "render", "--from", 1, "--to", 2, "--output", out)
    assert audio["frames"] == 84_000 and audio["peak"] > 0
    pcm = wav_pcm(out, 84_000)
    assert meter(audio) == meter(mcp(project, "analyze", **{"from": "1", "to": "2"}))
    tail = mcp(project, "render", output="last.wav", **{"from": "1:7:479", "to": "2"})
    assert tail["frames"] == 25
    assert wav_pcm(project / "renders" / "last.wav", 25) == pcm[-100:]
    for bad in ("1:8", "1:1:480", "0", "1:0", "2", "1:1:-1"):
        cli(*local, "analyze", "peaks", "--from", bad, "--to", 2, exit_code=2)
    mcp(project, "analyze", ok=False, **{"from": "1", "to": "2", "start_tick": 0, "end_tick": 10})
    edits = {"version": 1, "commands": [{"op": "project.meter", "numerator": 3, "denominator": 4}]}
    draft = root / "change.json"
    draft.write_text(json.dumps(edits))
    args = ("--from", 1, "--to", 2, "--edits", draft)
    preview = cli(*local, "analyze", "peaks", *args)
    assert preview["frames"] == 72_000
    assert meter(preview) == meter(mcp(project, "analyze", edits=edits, **{"from": "1", "to": "2"}))
    assert path.read_bytes() == saved
    mcp(project, "history", action="undo")
    assert cli(*local, "inspect")["bar_ticks"] == BAR
    cli(*local, "redo")
    assert cli(*local, "inspect")["bar_ticks"] == 3360
    # Each creation reads the draft's meter at its place in the transaction.
    edits["commands"].insert(0, {"op": "pattern.create", "id": "odd", "name": "Odd", "bars": 2})
    edits["commands"].append({"op": "pattern.create", "id": "waltz", "name": "Waltz", "bars": 2})
    mcp(project, "apply", **edits)
    assert [p["length"] for p in cli(*local, "inspect")["patterns"][-2:]] == [6720, 5760]
    cli(*local, "undo")
    assert cli(*local, "inspect")["patterns"] == initial["patterns"]
    # Broken signatures must be rejected even if only a redo entry is affected.
    disk = path.read_bytes()
    for m in (None, {}, {"numerator": 0, "denominator": 0}, {"numerator": 3, "denominator": 1}):
        invalid = json.loads(disk)
        invalid["redo"][0]["project"]["meter"] = m
        path.write_text(json.dumps(invalid))
        cli(*local, "inspect", exit_code=1)
    path.write_bytes(disk)


def linear_clips(root):
    # Use both adapters against the same project, including stale command guards.
    project = root / "Linear.sigproj"
    cli("new", project)
    manifest = project / "project.json"
    local = ("--project", project)
    cli(*local, "track", "add", "t")
    before = manifest.read_bytes()
    draft = (
        "clip",
        "create",
        "a",
        "--track",
        "t",
        "--tick",
        300,
        "--length",
        510,
        "--name",
        "Part",
    )
    assert cli(*local, *draft, "--dry-run", "--expected-revision", 1)["dry_run"]
    cli(*local, *draft, "--expected-revision", 0, exit_code=3)
    assert manifest.read_bytes() == before
    cli(*local, *draft, "--expected-revision", 1)
    apply_mcp(project, dict(op="clip.duplicate", source="a", id="b", linked=True))
    cli(*local, "clip", "duplicate", "a", "c", "--tick", 15, "--linked")
    cli(*local, "clip", "resize", "b", "--length", 240, "--pattern", "cut")
    cli(*local, "clip", "duplicate", "b", "d", "--offset", -240)
    apply_mcp(project, dict(op="clip.resize", id="d", length=1920))
    result = mcp(project, "inspect")
    assert result == cli(*local, "inspect")
    assert [(c["id"], c["pattern"], c["tick"]) for c in result["clips"]] == [
        ("a", "a", 300),
        ("b", "cut", 810),
        ("c", "a", 15),
        ("d", "d", 570),
    ]
    assert [(p["id"], p["length"]) for p in result["patterns"]] == [
        ("a", 510),
        ("cut", 240),
        ("d", 1920),
    ]
    before = manifest.read_bytes()
    cli(*local, "clip", "resize", "a", "--length", 12, "--linked", exit_code=2)
    cli(*local, "clip", "duplicate", "b", "z", "--tick", 0, "--offset", 0, exit_code=2)
    for fields in (
        {"pattern": None},
        {"track": False},
        {"linked": 1},
        {"offset": "0"},
        {"linked": True, "pattern": "ignored"},
        {"pattern": ""},
    ):
        apply_mcp(project, dict(op="clip.duplicate", source="a", id="z", **fields), ok=False)
    assert manifest.read_bytes() == before
    mcp(project, "history", action="undo")
    assert cli(*local, "inspect")["patterns"][-1]["length"] == 240

    cli(*local, "track", "add", "dest")
    before = manifest.read_bytes()
    retrack = ("clip", "retrack", "a", "--track", "dest")
    assert cli(*local, *retrack, "--dry-run")["dry_run"]
    cli(*local, *retrack, "--expected-revision", 0, exit_code=3)
    cli(*local, *retrack, "--tick", 0, exit_code=2)
    apply_mcp(project, dict(op="clip.retrack", id="a", track="missing"), ok=False)
    assert manifest.read_bytes() == before
    cli(*local, *retrack)
    original = result["clips"][0]
    assert mcp(project, "inspect")["clips"][0] == {**original, "track": "dest"}
    apply_mcp(project, dict(op="clip.retrack", id="a", track="t"))
    assert cli(*local, "inspect")["clips"][0] == original


def audio_joins(root):
    project = root / "Exact.sigproj"
    local = ("--project", project)
    cli("new", project)
    path = root / "hot.wav"
    with wave.open(str(path), "wb") as out:
        out.setparams((2, 2, RATE, 101, "NONE", ""))
        out.writeframes(bytes.fromhex("006000a0") * 101)
    cli(*local, "audio", "import", path, "--id", "a", "--expected-revision", 0)
    sample = root / "sample.wav"
    cli(*local, "render", "--output", sample)
    pcm = wav_pcm(sample, 101)

    # An older manifest with an ordinary nonnegative anchor upgrades on commit.
    manifest = project / "project.json"
    old = json.loads(manifest.read_bytes())
    old["schema"] = 14
    for snapshot in [old, *old["undo"], *old["redo"]]:
        assert snapshot["project"].pop("freezes") == []
        assert snapshot["project"].pop("blends") == []
    manifest.write_text(json.dumps(old))
    before = manifest.read_bytes()
    op = ("clip", "duplicate", "a", "b", "--linked")
    assert cli(*local, *op, "--dry-run")["dry_run"]
    assert manifest.read_bytes() == before
    cli(*local, *op)
    assert json.loads(manifest.read_bytes())["schema"] == 18
    apply_mcp(project, dict(op="clip.duplicate", source="b", id="c"))
    joined = root / "joined.wav"
    result = cli(*local, "render", "--output", joined)
    assert result["clipped_frames"] == 0
    assert wav_pcm(joined, 303) == pcm * 3

    # Explicit offsets and ticks still align to the requested grid.
    cli(*local, "clip", "duplicate", "c", "d", "--offset", 4)
    apply_mcp(project, dict(op="clip.duplicate", source="d", id="e", tick=16))
    clips = cli(*local, "inspect")["clips"]
    assert [c["tick"] for c in clips] == [0, 4, 8, 12, 16]
    assert [c["origin_frame"] for c in cli(*local, "inspect")["audio_clips"]] == [
        0,
        -101,
        -202,
        0,
        0,
    ]


def blend_takes(root, source, dry, rev):
    project = shutil.copytree(source, root / "Blend.sigproj")
    peer = shutil.copytree(source, root / "Blend-agent.sigproj")
    local = ("--project", project)
    manifest = project / "project.json"
    before = manifest.read_bytes()
    op = dict(op="clip.comp", id="b", ids=["a", "b"], start_tick=1, end_tick=600)
    blend = dict(**op, from_take="a", crossfade_ms=5)
    batch = dict(version=1, expected_revision=rev, commands=[blend])
    args = (*local, "clip", "comp", "b", "--ids", "a,b", "--start-tick", 1, "--end-tick", 600)
    flags = ("--from-take", "a", "--crossfade-ms", 5)
    for invalid in (flags[:2], flags[2:], (*flags[:3], "5.0"), (*flags, *flags)):
        cli(*args, *invalid, exit_code=2)
    cli(*local, "clip", "mute", "a", "on", *flags, exit_code=2)
    cli(*args, *flags, "--expected-revision", rev - 1, exit_code=3)
    assert cli(*args, *flags, "--dry-run", "--expected-revision", rev)["dry_run"]
    for invalid in (
        dict(**op, from_take="a"),
        dict(**op, crossfade_ms=5),
        dict(blend, from_take=""),
        dict(blend, from_take="b"),
        dict(blend, from_take=None),
        dict(blend, crossfade_ms=0),
        dict(blend, crossfade_ms=101),
        dict(blend, crossfade_ms="5"),
        dict(blend, ids=["a", "b", "take-1"]),
        dict(blend, start_tick=216, crossfade_ms=100),  # 200 ms needs 202.
    ):
        apply_mcp(project, invalid, ok=False)
    unmute = dict(op="clip.mute", id="b", value=False)
    mcp(project, "apply", ok=False, version=1, commands=[unmute, blend])
    mcp(
        project,
        "apply",
        ok=False,
        version=1,
        commands=[blend, dict(op="clip.retrack", id="b", track="a")],
    )
    draft = mcp(project, "diff", edits=batch)
    assert draft["summary"]["blend"]["added"] == 1
    assert (draft["before"]["blends"], draft["after"]["blends"]) == (0, 1)
    mcp(project, "render", output="blend.wav", edits=batch)
    pcm = wav_pcm(project / "renders/blend.wav", RATE)
    assert manifest.read_bytes() == before

    # A starts on frame 25, B starts one output frame later. The common
    # window has two 240-frame ramps. A's own fade and the backing stay.
    first, end = 26, 15000
    assert pcm[: first * 4] == dry[: first * 4] and pcm[end * 4 :] == dry[end * 4 :]
    for i in range(first, end):
        t = min(i - first, end - 1 - i, 239) / 239
        gain = t * t * (3 - 2 * t)
        a = min(1, (i + 17) / 10000)
        want = 1024 + 4096 * a * a * (3 - 2 * a) * (1 - gain) - 8192 * gain
        left, right = struct.unpack_from("<hh", pcm, 4 * i)
        assert abs(left - want) <= 1 and left == -right, (i, left, right, want)

    saved = cli(*args, *flags, "--expected-revision", rev)
    assert mcp(peer, "apply", **batch) == {**saved, "origin": "mcp"}
    view = cli(*local, "inspect")
    assert view == mcp(peer, "inspect") and view["clip_count"] == 7
    pair = {"from": "a", "to": "b", "start_tick": 1, "end_tick": 600, "milliseconds": 5}
    assert view["blends"] == [pair] and not any(
        c["muted"] for c in view["clips"] if c["id"] in ("a", "b")
    )
    for offset, clip in enumerate(view["clips"]):
        expected = [pair] if clip["id"] in ("a", "b") else []
        assert mcp(project, "inspect", limit=1, offset=offset)["blends"] == expected
    out = root / "blend-committed.wav"
    cli(*local, "render", "--output", out)
    assert wav_pcm(out, RATE) == pcm
    # The blend is independent of the mixer and clip mutes. Muting B
    # leaves the existing fades and backing, without bringing A back.
    muted = dict(version=1, commands=[dict(op="clip.mute", id="b", value=True)])
    mcp(project, "render", output="muted.wav", edits=muted)
    solo = wav_pcm(project / "renders/muted.wav", RATE)
    assert solo[4000:8000] == struct.pack("<hh", 1024, -1024) * 1000
    assert solo[4 * end :] == dry[4 * end :]
    query = (*local, "query", "blends")
    row = dict(pair, from_track="a", to_track="b")
    assert cli(*query, "--track", "a", "--start-tick", 599)["items"] == [row]
    assert mcp(project, "query", kind="blends", track="b", search="B")["items"] == [row]
    for invalid in (("--track", "take-1"), ("--end-tick", 1), ("--start-tick", 600)):
        assert cli(*query, *invalid)["items"] == []
    cli(*query, "--expected-revision", rev, exit_code=3)
    cli(*query, "--pattern", "a", exit_code=2)
    cli(*query, "--fields", "from,from", exit_code=2)

    # Removing a center dissolves the pair. The other clip keeps its
    # explicit mute state. Undo recovers both clips and the blend.
    apply_mcp(peer, dict(op="clip.remove", id="b"))
    removed = mcp(peer, "inspect")
    assert not removed["blends"]
    assert not next(c for c in removed["clips"] if c["id"] == "a")["muted"]
    mcp(peer, "history", action="undo")
    assert mcp(peer, "inspect")["blends"] == [pair]

    # Changing the ramp updates one pair without adding cuts. Removing it
    # restores a hard choice, and both operations survive undo and redo.
    apply_mcp(project, dict(blend, crossfade_ms=10))
    diff = cli(*local, "diff", "undo")
    assert diff == mcp(project, "diff", undo=1) and diff["total"] == 1
    changed = diff["items"][0]
    assert (changed["kind"], changed["id"], changed["change"]) == ("blend", "a>b", "updated")
    assert changed["before"] == dict(pair, milliseconds=10) and changed["after"] == pair
    cli(*args)
    history = cli(*local, "history")
    assert history == mcp(project, "history_list")
    assert (history["current"]["blends"], history["undo"][0]["blends"]) == (0, 1)
    assert cli(*query)["total"] == 0
    assert {
        c["id"]: c["muted"] for c in cli(*local, "inspect")["clips"] if c["id"] in ("a", "b")
    } == {"a": True, "b": False}
    mcp(project, "history", action="undo")
    assert cli(*query)["items"] == [dict(row, milliseconds=10)]
    cli(*local, "redo")
    assert cli(*query)["total"] == 0
    cli(*local, "undo")
    cli(*local, "undo")
    apply_mcp(project, blend)
    assert cli(*local, "inspect")["clip_count"] == 7
    other = dict(
        blend,
        ids=["take-5", "take-3"],
        id="take-5",
        from_take="take-3",
        start_tick=700,
        end_tick=940,
    )
    apply_mcp(project, other)
    assert cli(*query, "--limit", 1)["has_more"]
    page = cli(*query, "--fields", "from,to", "--track", "b", "--offset", 1, "--limit", 1)
    assert page == mcp(
        project, "query", kind="blends", fields="from,to", track="b", offset=1, limit=1
    )
    assert page["items"] == [{"from": "take-3", "to": "take-5"}] and not page["has_more"]


def comp_takes(root):
    topic = cli("clip", "comp", "--help")
    assert cli("help", "clip.comp") == topic
    assert cli("clip", "comp", "--from-take", "a", "--crossfade-ms", 5, "--help") == topic
    assert any("--from-take " in s and "--crossfade-ms " in s for s in topic["examples"])
    assert any("clip comp " in s and "--ids " in s for s in topic["examples"])
    assert topic["operations"]["clip.comp"] == {
        "id": "string",
        "ids": "string[]",
        "start_tick": "integer",
        "end_tick": "integer",
        "from_take": "string?",
        "crossfade_ms": "integer?",
    }
    project, peer = root / "Comp.sigproj", root / "Peer.sigproj"
    local = ("--project", project)
    manifest = project / "project.json"
    cli("new", project)
    # 'take-1' is unrelated backing and also reserves the first generated ID.
    for revision, (name, rate, size, start, value) in enumerate(
        (
            ("a", RATE, 48017, -17, 4096),
            ("b", 44100, 33075, 0, -8192),
            ("take-1", RATE, RATE, 0, 1024),
        )
    ):
        path = root / f"{name}.wav"
        with wave.open(str(path), "wb") as out:
            out.setparams((2, 2, rate, size, "NONE", ""))
            out.writeframes(struct.pack("<hh", value, -value) * size)
        cli(
            *local,
            "audio",
            "import",
            path,
            "--id",
            name,
            "--start-frame",
            start,
            "--expected-revision",
            revision,
        )
    # The first cut lands inside A's attack. B should be silent outside the comp.
    rev = mcp(
        project,
        "apply",
        version=1,
        commands=[
            dict(op="clip.fade", id="a", fade_in=10000, fade_out=0),
            dict(op="clip.mute", id="b", value=True),
        ],
    )["revision"]
    before = manifest.read_bytes()
    shutil.copytree(project, peer)
    original = root / "dry.wav"
    cli(*local, "render", "--output", original)
    dry = wav_pcm(original, RATE)
    blend_takes(root, project, dry, rev)
    op = dict(op="clip.comp", id="b", ids=["a", "b"], start_tick=216, end_tick=600)
    batch = dict(version=1, expected_revision=rev, commands=[op])
    flags = ("--ids", "a,b", "--start-tick", 216, "--end-tick", 600)
    args = (*local, "clip", "comp", "b")
    for invalid in (
        (),
        flags[:-2],
        (*flags, "--track", "a"),
        (*flags, "extra"),
        (*flags, "--ids", "a,b"),
        ("--ids", "a,,b", *flags[2:]),
        ("--ids", ",".join(["a"] * 33), *flags[2:]),
    ):
        cli(*args, *invalid, exit_code=2)
    cli(*args, *flags, "--expected-revision", rev - 1, exit_code=3)
    assert cli(*args, *flags, "--expected-revision", rev, "--dry-run")["dry_run"]
    assert mcp(project, "apply", **batch, dry_run=True)["dry_run"]
    for invalid in (
        dict(ids=["b"]),
        dict(ids=["b", "b"]),
        dict(ids=["b"] + [f"extra-{i}" for i in range(32)]),
        dict(ids=["b", "missing"]),
        dict(ids=["a", "take-1"]),
        dict(ids="a,b"),
        dict(ids=["a", 2]),
        dict(start_tick=-1),
        dict(start_tick=600),
        dict(end_tick=1),
        dict(end_tick=1441),  # B ends at tick 1440.
    ):
        apply_mcp(project, {**op, **invalid}, ok=False)
    # Run against the draft as it stands at each step of the batch.
    mcp(
        project,
        "apply",
        ok=False,
        version=1,
        commands=[dict(op="clip.retrack", id="b", track="a"), op],
    )
    mcp(
        project,
        "apply",
        ok=False,
        version=1,
        commands=[op, dict(op="clip.mute", id="missing", value=True)],
    )
    # An ordinary pattern clip has no recorded source interval.
    pattern = dict(op="clip.create", id="notes", track="a", tick=0, length=1920)
    mcp(project, "apply", ok=False, version=1, commands=[pattern, {**op, "ids": ["notes", "b"]}])
    offline = project / "assets/b.wav"
    offline.rename(root / "offline.wav")
    apply_mcp(project, op, ok=False)
    (root / "offline.wav").rename(offline)

    # 120 BPM gives 25 output frames per tick. The chosen cuts round down
    # at 44.1 kHz and resume on the same output frames as the 48 kHz cuts.
    expected = dry[: 5400 * 4] + struct.pack("<hh", -7168, 7168) * 9600 + dry[15000 * 4 :]
    proposal = mcp(project, "render", output="proposal.wav", edits=batch)
    assert proposal["audition"] and proposal["revision"] == rev
    assert wav_pcm(project / "renders/proposal.wav", RATE) == expected
    # Tick 1 rounds to frame 25 on A but frame 23 on B (output frame
    # 26). Exactly one frame of backing remains between the hard cuts.
    early = {**batch, "commands": [{**op, "start_tick": 1, "end_tick": 216}]}
    mcp(project, "render", output="early.wav", edits=early)
    edge = struct.pack("<hh", 1024, -1024) + struct.pack("<hh", -7168, 7168) * (5400 - 26)
    assert wav_pcm(project / "renders/early.wav", RATE) == dry[: 25 * 4] + edge + dry[5400 * 4 :]
    assert manifest.read_bytes() == before

    saved = cli(*args, *flags, "--expected-revision", rev)
    assert saved["revision"] == rev + 1 and saved["commands"] == 1
    assert saved["origin"] == "cli" and not saved["dry_run"]
    assert mcp(peer, "apply", **batch) == {**saved, "origin": "mcp"}
    picked = manifest.read_bytes()
    result = json.loads(picked)["project"]
    assert result == json.loads((peer / "project.json").read_bytes())["project"]
    pieces = {a["id"]: a for a in result["audio_clips"]}
    assert {c["id"]: c["muted"] for c in result["clips"]} == {
        "take-1": False,
        "a": True,
        "b": False,
        "take-2": False,
        "take-3": False,
        "take-4": True,
        "take-5": True,
    }
    assert [(pieces[k]["start_frame"], pieces[k]["end_frame"]) for k in ("a", "b")] == [
        (5417, 15017),
        (4961, 13781),
    ]
    mcp(project, "render", output="chosen.wav")
    assert wav_pcm(project / "renders/chosen.wav", RATE) == expected
    assert mcp(project, "apply", **batch, ok=False)["error"]["code"] == "conflict"
    assert manifest.read_bytes() == picked
    cli(*local, "undo")
    assert json.loads(manifest.read_bytes())["project"] == json.loads(before)["project"]
    mcp(project, "history", action="redo")
    assert json.loads(manifest.read_bytes())["project"] == result
    apply_mcp(project, op)
    assert json.loads(manifest.read_bytes())["project"] == result
    cli(*local, "clip", "comp", "a", *flags)
    assert cli(*local, "inspect")["clip_count"] == 7
    mcp(project, "render", output="restored.wav")
    assert wav_pcm(project / "renders/restored.wav", RATE) == dry
    for asset in (project / "assets").glob("*.wav"):
        assert asset.read_bytes() == (root / asset.name).read_bytes()


def main():
    with tempfile.TemporaryDirectory(prefix="sig-arrange-") as tmp:
        root = Path(tmp)
        comp_takes(root)
        linear_clips(root)
        audio_joins(root)
        time_signatures(root)
        p_cli, p_mcp = root / "cli" / "Afterglow.sigproj", root / "mcp" / "Afterglow.sigproj"
        p_cli.parent.mkdir()
        p_mcp.parent.mkdir()
        cli("studio", p_cli)
        cli("studio", p_mcp)

        # Schema 16 on disk, capabilities, and CLI/MCP schema parity.
        for proj in (p_cli, p_mcp):
            assert json.loads((proj / "project.json").read_bytes())["schema"] == 18
        assert cli("capabilities")["schema"] == mcp(p_mcp, "capabilities")["schema"] == 18
        schema = cli("schema")["commands"]
        assert schema == mcp(p_mcp, "schema")["commands"]
        assert schema["clip.create"]["pattern"] == "string?"
        assert schema["clip.duplicate"]["linked"] == "boolean?"
        assert schema["clip.resize"]["length"] == "integer"
        assert schema["clip.retrack"] == {"id": "string", "track": "string"}
        for op in (
            "arrangement.repeat",
            "clip.mute",
            "clip.assign",
            "pattern.rename",
            "pattern.resize",
        ):
            assert op in schema, op

        # Reject invalid repeats: [0,2*BAR) crosses air-0 [0,4*BAR); [0,4*BAR) overlaps [4*BAR,8*BAR).
        for start, end in ((0, 2 * BAR), (0, 4 * BAR)):
            cli(
                "--project",
                p_cli,
                "arrangement",
                "repeat",
                "--start-tick",
                start,
                "--end-tick",
                end,
                "--copies",
                1,
                exit_code=2,
            )
            apply_mcp(
                p_mcp,
                {"op": "arrangement.repeat", "start_tick": start, "end_tick": end, "copies": 1},
                ok=False,
            )
        assert (
            cli("--project", p_cli, "inspect")["revision"] == mcp(p_mcp, "inspect")["revision"] == 1
        )

        # 1. arrangement.repeat whole song [0, 30720) -> 14 linked copies (28 clips).
        cli(
            "--project",
            p_cli,
            "arrangement",
            "repeat",
            "--start-tick",
            0,
            "--end-tick",
            SONG_TICKS,
            "--copies",
            1,
        )
        apply_mcp(
            p_mcp,
            {"op": "arrangement.repeat", "start_tick": 0, "end_tick": SONG_TICKS, "copies": 1},
        )
        insp = cli("--project", p_cli, "inspect")
        assert insp["clip_count"] == 28 and insp == mcp(p_mcp, "inspect")
        copies = {c["id"]: c for c in insp["clips"][14:]}
        assert set(copies) == {f"section-{i}" for i in range(1, 15)}
        assert (
            copies["section-1"]["pattern"] == "main" and copies["section-1"]["tick"] == SONG_TICKS
        )

        # 2. clip.mute toggles one repeated instance (leaving linked main-0 unmuted) and alters audio.
        unmuted_rms = cli(
            "--project",
            p_cli,
            "analyze",
            "peaks",
            "--start-tick",
            SONG_TICKS,
            "--end-tick",
            SONG_TICKS + 2 * BAR,
        )["rms"]
        for val, flag in ((True, "on"), (False, "off"), (True, "on")):
            cli("--project", p_cli, "clip", "mute", "section-1", flag)
            apply_mcp(p_mcp, {"op": "clip.mute", "id": "section-1", "value": val})
            c = {x["id"]: x for x in cli("--project", p_cli, "inspect")["clips"]}
            assert c["section-1"]["muted"] is val and not c["main-0"]["muted"]
        assert (
            cli(
                "--project",
                p_cli,
                "analyze",
                "peaks",
                "--start-tick",
                SONG_TICKS,
                "--end-tick",
                SONG_TICKS + 2 * BAR,
            )["rms"]
            < unmuted_rms
        )

        # 3. pattern.rename and 4. pattern.resize (rejects cutting notes at 3360+480=3840).
        cli("--project", p_cli, "pattern", "rename", "call", "Lead Call")
        apply_mcp(p_mcp, {"op": "pattern.rename", "id": "call", "name": "Lead Call"})
        for bad_len in (3600, 1920):
            cli("--project", p_cli, "pattern", "resize", "call", "--length", bad_len, exit_code=2)
            apply_mcp(p_mcp, {"op": "pattern.resize", "id": "call", "length": bad_len}, ok=False)
        cli("--project", p_cli, "pattern", "resize", "call", "--length", 4800)
        apply_mcp(p_mcp, {"op": "pattern.resize", "id": "call", "length": 4800})

        # 5. clip.assign preserves clip IDs, track, and tick.
        before_ids = [c["id"] for c in cli("--project", p_cli, "inspect")["clips"]]
        cli("--project", p_cli, "clip", "assign", "main-2", "--pattern", "fill")
        apply_mcp(p_mcp, {"op": "clip.assign", "id": "main-2", "pattern": "fill"})

        # CLI/MCP equivalence + fresh-process reload + disk schema 18.
        after = cli("--project", p_cli, "inspect")
        assert after == mcp(p_mcp, "inspect") and [c["id"] for c in after["clips"]] == before_ids
        c_map = {c["id"]: c for c in after["clips"]}
        p_map = {p["id"]: p for p in after["patterns"]}
        assert c_map["main-2"]["pattern"] == "fill" and c_map["main-2"]["tick"] == 2 * BAR
        assert c_map["section-1"]["muted"] is True and c_map["main-0"]["muted"] is False
        assert p_map["call"]["name"] == "Lead Call" and p_map["call"]["length"] == 4800
        d_cli = json.loads((p_cli / "project.json").read_bytes())
        d_mcp = json.loads((p_mcp / "project.json").read_bytes())
        assert d_cli["schema"] == d_mcp["schema"] == 18 and d_cli["project"] == d_mcp["project"]

        # Undo/redo across all 7 edit transactions on both CLI and MCP.
        for _ in range(7):
            cli("--project", p_cli, "undo")
            mcp(p_mcp, "history", action="undo")
        rev = cli("--project", p_cli, "inspect")
        assert (
            rev == mcp(p_mcp, "inspect")
            and rev["clip_count"] == 14
            and {p["id"]: p for p in rev["patterns"]}["call"]["name"] == "Call"
        )
        for _ in range(7):
            cli("--project", p_cli, "redo")
            mcp(p_mcp, "history", action="redo")
        restored = cli("--project", p_cli, "inspect")
        assert (
            restored == mcp(p_mcp, "inspect")
            and restored["clips"] == after["clips"]
            and restored["patterns"] == after["patterns"]
        )

        # Reject malformed/out-of-bounds tick ranges.
        cli("--project", p_cli, "analyze", "peaks", "--start-tick", 0, exit_code=2)
        cli(
            "--project",
            p_cli,
            "analyze",
            "peaks",
            "--start-tick",
            BAR,
            "--end-tick",
            BAR,
            exit_code=2,
        )
        cli(
            "--project",
            p_cli,
            "analyze",
            "peaks",
            "--start-tick",
            0,
            "--end-tick",
            2 * SONG_TICKS + BAR,
            exit_code=1,
        )
        mcp(p_mcp, "analyze", ok=False, start_tick=0)
        mcp(p_mcp, "render", ok=False, output="bad.wav", start_tick=BAR, end_tick=BAR)
        mcp(p_mcp, "analyze", ok=False, start_tick=0, end_tick=2 * SONG_TICKS + BAR)

        # Full render/analyze vs 30s MCP preview cap (cap applies to preview, NOT analysis).
        full_wav = root / "full.wav"
        full = cli("--project", p_cli, "render", "--output", full_wav)
        full_pcm = wav_pcm(full_wav, full["frames"])
        assert full["frames"] > CAP_FRAMES and not full["preview"]
        assert meter(cli("--project", p_cli, "analyze", "peaks")) == meter(full)
        assert meter(mcp(p_mcp, "analyze")) == meter(full)

        mcp_full = mcp(p_mcp, "render", output="full.wav")
        assert mcp_full["preview"] is True and mcp_full["frames"] == CAP_FRAMES
        assert wav_pcm(p_mcp / "renders" / "full.wav", CAP_FRAMES) == full_pcm[: CAP_FRAMES * 4]

        span = 2 * SONG_TICKS
        span_frames = frame_at(span)
        assert span_frames > CAP_FRAMES
        assert mcp(p_mcp, "analyze", start_tick=0, end_tick=span)["frames"] == span_frames
        assert (
            cli("--project", p_cli, "analyze", "peaks", "--start-tick", 0, "--end-tick", span)[
                "frames"
            ]
            == span_frames
        )
        mcp_over = mcp(p_mcp, "render", output="over.wav", start_tick=0, end_tick=span)
        assert (
            mcp_over["preview"] is True
            and mcp_over["frames"] == CAP_FRAMES
            and wav_pcm(p_mcp / "renders" / "over.wav", CAP_FRAMES) == full_pcm[: CAP_FRAMES * 4]
        )

        # Exact sliced PCM vs complete render across repeat boundary + muted section-1.
        s_tick, e_tick = 4 * BAR, 10 * BAR  # [15360, 38400), ~13.58s < 30s
        f0, f1 = frame_at(s_tick), frame_at(e_tick)
        slice_wav = root / "slice.wav"
        c_sl = cli(
            "--project",
            p_cli,
            "render",
            "--output",
            slice_wav,
            "--start-tick",
            s_tick,
            "--end-tick",
            e_tick,
        )
        m_sl = mcp(p_mcp, "render", output="slice.wav", start_tick=s_tick, end_tick=e_tick)
        c_an = cli(
            "--project", p_cli, "analyze", "peaks", "--start-tick", s_tick, "--end-tick", e_tick
        )
        m_an = mcp(p_mcp, "analyze", start_tick=s_tick, end_tick=e_tick)
        assert (
            meter(c_sl) == meter(m_sl) == meter(c_an) == meter(m_an) and c_sl["frames"] == f1 - f0
        )
        expected_pcm = full_pcm[f0 * 4 : f1 * 4]
        assert wav_pcm(slice_wav, f1 - f0) == expected_pcm
        assert wav_pcm(p_mcp / "renders" / "slice.wav", f1 - f0) == expected_pcm

    print("Arrangement CLI and MCP equivalence tests passed")


if __name__ == "__main__":
    main()
