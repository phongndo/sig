"""End-to-end CLI and MCP stdio regression tests for `sig studio`, equivalent MCP
reconstruction and edits, mixer mute/solo, pattern linkage vs clone, WAV metering,
and undo/redo."""

import json
import math
import subprocess
import sys
import tempfile
import wave
from array import array
from pathlib import Path

SIG = str(Path(sys.argv[1]).resolve())
RATE = 48_000
TEMPO_MILLI = 106_000
BAR = 3840
MODERN = "2026-07-28"
PREFIX = "io.modelcontextprotocol/"
META = {
    PREFIX + "protocolVersion": MODERN,
    PREFIX + "clientCapabilities": {},
    PREFIX + "clientInfo": {"name": "sig-studio-test", "version": "1"},
}


def cli(*args, data=None, exit_code=0):
    proc = subprocess.run(
        [SIG, *(str(a) for a in args), "--json"],
        input=data,
        capture_output=True,
        timeout=20,
    )
    assert proc.returncode == exit_code, (args, proc.returncode, proc.stdout, proc.stderr)
    assert proc.stderr == b"", proc.stderr
    obj = json.loads(proc.stdout)
    assert obj["ok"] is (exit_code == 0), obj
    return obj


def mcp_call(rid, method, **params):
    return {"jsonrpc": "2.0", "id": rid, "method": method, "params": {"_meta": META, **params}}


def mcp_tool(rid, tool_name, **arguments):
    return mcp_call(rid, "tools/call", name="sig_" + tool_name, arguments=arguments)


def mcp_exchange(project, *frames, grants=()):
    payload = b"".join(json.dumps(f).encode() + b"\n" for f in frames)
    out = subprocess.run(
        [SIG, "mcp", "--project", str(project), *(str(g) for g in grants)],
        input=payload,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=20,
        check=True,
    )
    assert out.stderr == b"", out.stderr
    replies = [json.loads(line) for line in out.stdout.splitlines()]
    assert [r["id"] for r in replies] == [f["id"] for f in frames], replies
    for reply in replies:
        assert reply["jsonrpc"] == "2.0"
        assert ("result" in reply) != ("error" in reply)
    return replies


def mcp_content(reply, ok=True):
    result = reply["result"]
    assert result["resultType"] == "complete"
    assert result["_meta"][PREFIX + "serverInfo"]["name"] == "sig"
    body = result["structuredContent"]
    assert result["isError"] is not ok and body["ok"] is ok, reply
    assert result["content"][0]["type"] == "text"
    assert json.loads(result["content"][0]["text"]) == body
    return body


def batch(commands, *, expected_revision=None, request_id=None, dry_run=None):
    obj = {"version": 1, "commands": list(commands)}
    if expected_revision is not None:
        obj["expected_revision"] = expected_revision
    if request_id is not None:
        obj["request_id"] = request_id
    if dry_run is not None:
        obj["dry_run"] = dry_run
    return obj


def frame_at(tick):
    denom = TEMPO_MILLI * 960
    return (tick * 60_000 * RATE + denom // 2) // denom


def read_pcm(path, expected_frames=None):
    with wave.open(str(path), "rb") as w:
        ch, width, rate, frames, comp, _ = w.getparams()
        assert (ch, width, rate, comp) == (2, 2, RATE, "NONE"), w.getparams()
        if expected_frames is not None:
            assert frames == expected_frames, (frames, expected_frames)
        assert frames > 0
        samples = array("h")
        samples.frombytes(w.readframes(frames))
        if sys.byteorder != "little":
            samples.byteswap()
    assert len(samples) == 2 * frames
    return samples


def measure_wav(path, expected_frames=None):
    samples = read_pcm(path, expected_frames)
    lo, hi = min(samples), max(samples)
    peak = max(abs(lo), abs(hi)) / 32768.0
    if lo == 0 and hi == 0:
        rms, clipped, stereo_diff = 0.0, 0, False
    else:
        rms = math.sqrt(sum(x * x for x in samples) / len(samples)) / 32768.0
        clipped = (
            0
            if (lo > -32767 and hi < 32767)
            else sum(
                1
                for i in range(0, len(samples), 2)
                if abs(samples[i]) >= 32767 or abs(samples[i + 1]) >= 32767
            )
        )
        stereo_diff = samples[0::2] != samples[1::2]
    return samples, peak, rms, clipped, stereo_diff


def track_map(project):
    disk = json.loads((project / "project.json").read_text())
    assert disk["schema"] == 16
    by_disk = {t["id"]: t for t in disk["project"]["tracks"]}
    by_cli = {t["id"]: t for t in cli("inspect", "--project", project)["tracks"]}
    assert by_disk == by_cli
    return by_disk


def check_sync(cli_proj, mcp_proj):
    c_ins = cli("inspect", "--project", cli_proj)
    m_ins = cli("inspect", "--project", mcp_proj)
    assert c_ins == m_ins
    c_disk = json.loads((cli_proj / "project.json").read_text())
    m_disk = json.loads((mcp_proj / "project.json").read_text())
    assert c_disk["schema"] == m_disk["schema"] == 16
    assert c_disk["revision"] == m_disk["revision"] == c_ins["revision"]
    assert c_disk["project"] == m_disk["project"]
    return c_ins


def apply_both(cli_proj, mcp_proj, payload, *, dry_run=False):
    cli_args = ("apply", "--project", cli_proj, "--stdin") + (("--dry-run",) if dry_run else ())
    c_resp = cli(*cli_args, data=json.dumps(payload).encode())
    mcp_args = {**payload, "dry_run": True} if dry_run else payload
    (m_reply,) = mcp_exchange(mcp_proj, mcp_tool(1, "apply", **mcp_args))
    m_resp = mcp_content(m_reply)
    assert c_resp["origin"] == "cli" and m_resp["origin"] == "mcp"
    assert {k: v for k, v in c_resp.items() if k != "origin"} == {
        k: v for k, v in m_resp.items() if k != "origin"
    }
    return c_resp, m_resp


def render_both(cli_proj, mcp_proj, cli_wav, mcp_name):
    c_ren = cli("render", "--project", cli_proj, "--output", cli_wav, "--rate", RATE)
    (m_reply,) = mcp_exchange(mcp_proj, mcp_tool(1, "render", output=mcp_name, rate=RATE))
    m_ren = mcp_content(m_reply)
    assert c_ren["preview"] is False and m_ren["preview"] is True
    assert m_ren["output"] == f"renders/{mcp_name}"
    for key in ("revision", "rate", "frames", "peak", "rms", "clipped_frames"):
        assert c_ren[key] == m_ren[key], (key, c_ren, m_ren)
    raw = cli_wav.read_bytes()
    assert raw == (mcp_proj / "renders" / mcp_name).read_bytes()
    return c_ren, raw


def test_studio_and_nonoverwrite(root):
    cli_target = root / "cli" / "Session"
    mcp_target = root / "mcp" / "Session"
    cli_target.parent.mkdir()
    mcp_target.parent.mkdir()

    c_created = cli("studio", cli_target)
    m_created = cli("studio", mcp_target)
    cli_proj = root / "cli" / "Session.sigproj"
    mcp_proj = root / "mcp" / "Session.sigproj"
    assert Path(c_created["path"]) == cli_proj and c_created["revision"] == 1
    assert Path(m_created["path"]) == mcp_proj and m_created["revision"] == 1
    assert (cli_proj / "project.json").read_bytes() == (mcp_proj / "project.json").read_bytes()

    ins = check_sync(cli_proj, mcp_proj)
    assert ins["name"] == "Session"
    assert ins["revision"] == 1 and ins["tempo_milli"] == TEMPO_MILLI and ins["ppq"] == 960
    assert ins["missing"] == [] and ins["clip_count"] == 14
    assert [t["id"] for t in ins["tracks"]] == ["kit", "bass", "chords", "motif"]
    assert all(t["muted"] is False and t["solo"] is False for t in ins["tracks"])
    assert [p["id"] for p in ins["patterns"]] == [
        "main",
        "fill",
        "low",
        "lift",
        "air",
        "call",
        "answer",
    ]
    assert len(ins["samples"]) == 8
    for s in ins["samples"]:
        assert (cli_proj / "assets" / f"{s['id']}.wav").is_file()

    # Non-overwrite: repeated studio calls (with or without .sigproj) fail without modifying files.
    before_manifest = (cli_proj / "project.json").read_bytes()
    before_assets = {p.name: p.read_bytes() for p in (cli_proj / "assets").iterdir()}
    for target in (cli_target, cli_proj):
        err = cli("studio", target, exit_code=1)
        assert err["error"]["code"] == "io"
    assert (cli_proj / "project.json").read_bytes() == before_manifest
    assert {p.name: p.read_bytes() for p in (cli_proj / "assets").iterdir()} == before_assets
    return cli_proj, mcp_proj


def test_wav_export_and_mcp_rebuild(cli_proj, mcp_proj, root):
    base_wav = root / "base.wav"
    stats, base_bytes = render_both(cli_proj, mcp_proj, base_wav, "base.wav")

    # Render non-overwrite on both CLI and MCP.
    assert (
        cli("render", "--project", cli_proj, "--output", base_wav, "--rate", RATE, exit_code=1)[
            "ok"
        ]
        is False
    )
    assert base_wav.read_bytes() == base_bytes
    (dup_mcp,) = mcp_exchange(mcp_proj, mcp_tool(1, "render", output="base.wav", rate=RATE))
    mcp_content(dup_mcp, ok=False)

    # CLI analyze and MCP sig_analyze agree with render stats.
    c_stats = cli("analyze", "peaks", "--project", cli_proj, "--rate", RATE)
    (m_stats_reply,) = mcp_exchange(mcp_proj, mcp_tool(1, "analyze", rate=RATE))
    m_stats = mcp_content(m_stats_reply)
    for key in ("revision", "rate", "frames", "peak", "rms", "clipped_frames"):
        assert stats[key] == c_stats[key] == m_stats[key], key

    # Independent PCM16 WAV measurement: audible, stereo, zero clips, matches reported meters.
    _, peak, rms, clipped, stereo_diff = measure_wav(base_wav, expected_frames=stats["frames"])
    assert stats["frames"] >= frame_at(8 * BAR)
    assert 0.05 < peak < 1.0 and rms > 0.01
    assert clipped == 0 and stats["clipped_frames"] == 0
    assert stereo_diff is True
    assert math.isclose(peak, stats["peak"], abs_tol=1e-4)
    assert math.isclose(rms, stats["rms"], abs_tol=1e-4)

    # Reconstruct the studio arrangement via real MCP sig_new + sig_import + sig_apply.
    disk = json.loads((cli_proj / "project.json").read_text())["project"]
    rebuilt = root / "rebuilt" / "Session.sigproj"
    rebuilt.parent.mkdir()
    commands = [{"op": "project.tempo", "tempo_milli": disk["tempo_milli"]}]
    for sample in disk["samples"]:
        if sample["loop_end"]:
            commands.append(
                {
                    "op": "sample.loop",
                    "sample": sample["id"],
                    "loop_start": sample["loop_start"],
                    "loop_end": sample["loop_end"],
                }
            )
    for t in disk["tracks"]:
        commands.append({"op": "track.create", "id": t["id"], "name": t["name"]})
        commands.append(
            {"op": "mixer.set", "track": t["id"], "gain_db": t["gain_db"], "pan": t["pan"]}
        )
    for p in disk["patterns"]:
        commands.append(
            {"op": "pattern.create", "id": p["id"], "name": p["name"], "bars": p["length"] // BAR}
        )
        for n in p["notes"]:
            commands.append({"op": "note.insert", "pattern": p["id"], **n})
    for c in disk["clips"]:
        commands.append({"op": "clip.insert", **c})

    frames = [mcp_tool(1, "new", name=disk["name"])]
    rid = 2
    for s in disk["samples"]:
        frames.append(mcp_tool(rid, "import", path=f"{s['id']}.wav", id=s["id"]))
        rid += 1
    frames.append(
        mcp_tool(
            rid,
            "apply",
            **batch(commands, expected_revision=len(disk["samples"]), request_id="studio-mcp"),
        )
    )
    frames.append(mcp_tool(rid + 1, "render", output="rebuilt.wav", rate=RATE))
    replies = mcp_exchange(
        rebuilt,
        *frames,
        grants=("--allow-new", "--import-dir", cli_proj / "assets"),
    )
    for r in replies:
        mcp_content(r)
    assert (rebuilt / "renders" / "rebuilt.wav").read_bytes() == base_bytes
    return base_bytes, stats


def test_schema_and_apply_contract(cli_proj, mcp_proj):
    cli_schema = cli("schema")
    cli_caps = cli("capabilities")
    listing, schema_r, caps_r, studio_err = mcp_exchange(
        mcp_proj,
        mcp_call(1, "tools/list"),
        mcp_tool(2, "schema"),
        mcp_tool(3, "capabilities"),
        mcp_tool(4, "studio", name="Denied"),
    )
    mcp_schema = mcp_content(schema_r)
    mcp_caps = mcp_content(caps_r)
    assert cli_schema == mcp_schema
    cmds = mcp_schema["commands"]
    assert cmds["mixer.mute"] == {"track": "string", "value": "boolean"}
    assert cmds["mixer.solo"] == {"track": "string", "value": "boolean"}
    assert cmds["mixer.set"] == {"track": "string", "gain_db": "number", "pan": "number"}
    assert cmds["pattern.clone"] == {"id": "string", "name": "string", "source": "string"}

    # MCP does not expose `sig_studio`; CLI capabilities include local `new`/`import`.
    tools = {t["name"]: t for t in listing["result"]["tools"]}
    assert "sig_studio" not in tools and studio_err["error"]["code"] == -32602
    assert set(tools["sig_apply"]["inputSchema"]["properties"]) == {
        "version",
        "request_id",
        "expected_revision",
        "dry_run",
        "commands",
    }
    assert "new" in cli_caps["methods"] and "import" in cli_caps["methods"]
    assert "new" not in mcp_caps["methods"] and "import" not in mcp_caps["methods"]
    for method in ("studio", "sketch", "fixture"):
        assert method in cli_caps["methods"] and method not in mcp_caps["methods"]

    # Dry-run apply returns matching fields except origin and leaves manifests untouched.
    c_before = (cli_proj / "project.json").read_bytes()
    m_before = (mcp_proj / "project.json").read_bytes()
    c_dry, m_dry = apply_both(
        cli_proj,
        mcp_proj,
        batch(
            [{"op": "mixer.mute", "track": "kit", "value": True}],
            expected_revision=1,
            request_id="dry-1",
        ),
        dry_run=True,
    )
    assert c_dry["dry_run"] is True and m_dry["dry_run"] is True and c_dry["request_id"] == "dry-1"
    assert (cli_proj / "project.json").read_bytes() == c_before
    assert (mcp_proj / "project.json").read_bytes() == m_before

    # Invalid mixer op fields fail on both CLI and MCP without touching disk.
    for bad_cmd in (
        {"op": "mixer.mute", "track": "kit", "muted": True},
        {"op": "mixer.mute", "track": "kit", "value": 1},
        {"op": "mixer.solo", "track": "kit", "value": True, "extra": 0},
        {"op": "mixer.solo", "track": "missing", "value": True},
    ):
        payload = batch([bad_cmd], expected_revision=1, request_id="bad")
        c_err = cli(
            "apply",
            "--project",
            cli_proj,
            "--stdin",
            data=json.dumps(payload).encode(),
            exit_code=2,
        )
        (m_err,) = mcp_exchange(mcp_proj, mcp_tool(1, "apply", **payload))
        m_body = mcp_content(m_err, ok=False)
        assert c_err["error"]["code"] == m_body["error"]["code"] == "invalid"
    assert (cli_proj / "project.json").read_bytes() == c_before
    assert (mcp_proj / "project.json").read_bytes() == m_before


def test_mixer_persistence_and_history(cli_proj, mcp_proj, root, base_bytes, base_stats):
    # 1. Mute kit (rev 2)
    apply_both(
        cli_proj,
        mcp_proj,
        batch(
            [{"op": "mixer.mute", "track": "kit", "value": True}],
            expected_revision=1,
            request_id="mix-1",
        ),
    )
    check_sync(cli_proj, mcp_proj)
    assert track_map(cli_proj)["kit"]["muted"] is True
    (m_ins_r,) = mcp_exchange(mcp_proj, mcp_tool(1, "inspect"))
    assert {t["id"]: t for t in mcp_content(m_ins_r)["tracks"]}["kit"]["muted"] is True
    muted_kit = cli("analyze", "peaks", "--project", cli_proj, "--rate", RATE)
    assert (
        muted_kit["peak"] > 0
        and muted_kit["clipped_frames"] == 0
        and muted_kit["rms"] != base_stats["rms"]
    )

    # 2. Solo bass while kit is muted (rev 3)
    apply_both(
        cli_proj,
        mcp_proj,
        batch(
            [{"op": "mixer.solo", "track": "bass", "value": True}],
            expected_revision=2,
            request_id="mix-2",
        ),
    )
    check_sync(cli_proj, mcp_proj)
    assert (
        track_map(cli_proj)["bass"]["solo"] is True and track_map(mcp_proj)["bass"]["solo"] is True
    )
    bass_stats, bass_bytes = render_both(
        cli_proj, mcp_proj, root / "bass-solo.wav", "bass-solo.wav"
    )
    _, peak, rms, clipped, _ = measure_wav(
        root / "bass-solo.wav", expected_frames=bass_stats["frames"]
    )
    assert peak > 0.01 and rms > 0.005 and clipped == 0 and bass_stats["rms"] != muted_kit["rms"]

    # 3. Mute soloed bass (rev 4): mute takes precedence over solo -> silence.
    apply_both(
        cli_proj,
        mcp_proj,
        batch(
            [{"op": "mixer.mute", "track": "bass", "value": True}],
            expected_revision=3,
            request_id="mix-3",
        ),
    )
    check_sync(cli_proj, mcp_proj)
    assert (
        track_map(cli_proj)["bass"]["muted"] is True and track_map(cli_proj)["bass"]["solo"] is True
    )
    silent_stats, _ = render_both(cli_proj, mcp_proj, root / "silent.wav", "silent.wav")
    samples, peak, rms, clipped, _ = measure_wav(
        root / "silent.wav", expected_frames=silent_stats["frames"]
    )
    assert (
        silent_stats["peak"] == 0.0
        and silent_stats["rms"] == 0.0
        and silent_stats["clipped_frames"] == 0
    )
    assert peak == 0.0 and rms == 0.0 and clipped == 0 and not any(samples)

    # 4. Unmute+unsolo bass and mute all other tracks (rev 5): matches bass-solo WAV exactly.
    apply_both(
        cli_proj,
        mcp_proj,
        batch(
            [
                {"op": "mixer.mute", "track": "bass", "value": False},
                {"op": "mixer.solo", "track": "bass", "value": False},
                {"op": "mixer.mute", "track": "chords", "value": True},
                {"op": "mixer.mute", "track": "motif", "value": True},
            ],
            expected_revision=4,
            request_id="mix-4",
        ),
    )
    check_sync(cli_proj, mcp_proj)
    _, bass_via_mutes = render_both(cli_proj, mcp_proj, root / "bass-mutes.wav", "bass-mutes.wav")
    assert bass_via_mutes == bass_bytes

    # 5. Stale revision guard and undo/redo across CLI and MCP.
    stale_payload = batch(
        [{"op": "mixer.mute", "track": "kit", "value": False}], expected_revision=1
    )
    assert (
        cli(
            "apply",
            "--project",
            cli_proj,
            "--stdin",
            data=json.dumps(stale_payload).encode(),
            exit_code=3,
        )["error"]["code"]
        == "conflict"
    )
    (stale_hist,) = mcp_exchange(
        mcp_proj, mcp_tool(1, "history", action="undo", expected_revision=1)
    )
    assert mcp_content(stale_hist, ok=False)["error"]["code"] == "conflict"

    for expected_rev in (6, 7, 8, 9):
        c_u = cli("undo", "--project", cli_proj)
        (m_u_reply,) = mcp_exchange(
            mcp_proj, mcp_tool(1, "history", action="undo", expected_revision=expected_rev - 1)
        )
        m_u = mcp_content(m_u_reply)
        assert c_u["revision"] == m_u["revision"] == expected_rev
        assert c_u["origin"] == "cli" and m_u["origin"] == "mcp"
        if expected_rev == 6:
            assert (
                track_map(cli_proj)["bass"]["muted"] is True
                and track_map(cli_proj)["bass"]["solo"] is True
            )
            assert cli("analyze", "peaks", "--project", cli_proj, "--rate", RATE)["peak"] == 0.0

    check_sync(cli_proj, mcp_proj)
    assert all(not t["muted"] and not t["solo"] for t in track_map(cli_proj).values())
    _, restored_bytes = render_both(cli_proj, mcp_proj, root / "restored.wav", "restored.wav")
    assert restored_bytes == base_bytes

    for expected_rev in (10, 11):
        c_r = cli("redo", "--project", cli_proj)
        (m_r_reply,) = mcp_exchange(
            mcp_proj, mcp_tool(1, "history", action="redo", expected_revision=expected_rev - 1)
        )
        assert c_r["revision"] == mcp_content(m_r_reply)["revision"] == expected_rev
    check_sync(cli_proj, mcp_proj)
    assert (
        track_map(cli_proj)["kit"]["muted"] is True and track_map(cli_proj)["bass"]["solo"] is True
    )
    assert (
        cli("analyze", "peaks", "--project", cli_proj, "--rate", RATE)["rms"] == bass_stats["rms"]
    )

    # Return to clean unmuted studio state (rev 13).
    for expected_rev in (12, 13):
        cli("undo", "--project", cli_proj)
        (r,) = mcp_exchange(
            mcp_proj, mcp_tool(1, "history", action="undo", expected_revision=expected_rev - 1)
        )
        assert mcp_content(r)["revision"] == expected_rev
    check_sync(cli_proj, mcp_proj)


def bar_slices(samples):
    # Stereo PCM16 slices for bars [0..2), [2..4), [4..6) — the three `main` clip slots.
    bounds = [frame_at(b * BAR) * 2 for b in (0, 2, 4, 6)]
    return [samples[bounds[i] : bounds[i + 1]] for i in range(3)]


def test_linkage_clone_and_history(cli_proj, mcp_proj, root):
    # Solo kit so bars 0-1, 2-3, 4-5 cleanly carry `main-0`, `main-2`, `main-4`.
    apply_both(
        cli_proj,
        mcp_proj,
        batch(
            [{"op": "mixer.solo", "track": "kit", "value": True}],
            expected_revision=13,
            request_id="kit-solo",
        ),
    )
    render_both(cli_proj, mcp_proj, root / "kit-base.wav", "kit-base.wav")
    s_base = bar_slices(read_pcm(root / "kit-base.wav"))

    # Linked edit: inserting into `main` propagates to all 3 linked clips (bars 0, 2, 4).
    apply_both(
        cli_proj,
        mcp_proj,
        batch(
            [
                {
                    "op": "note.insert",
                    "pattern": "main",
                    "id": "link_hit",
                    "sample": "hat",
                    "tick": 960,
                    "key": 60,
                    "velocity": 127,
                }
            ],
            expected_revision=14,
            request_id="link-edit",
        ),
    )
    check_sync(cli_proj, mcp_proj)
    assert (
        cli("inspect", "--project", cli_proj, "--pattern", "main", "--limit", "64")["total"] == 42
    )
    _, linked_bytes = render_both(cli_proj, mcp_proj, root / "kit-linked.wav", "kit-linked.wav")
    s_linked = bar_slices(read_pcm(root / "kit-linked.wav"))
    assert all(s_linked[i] != s_base[i] for i in range(3)), "linked edit must affect all 3 clips"

    # Clone `main` -> `main_alt` and repoint only `main-4`: identical audio before diverging.
    apply_both(
        cli_proj,
        mcp_proj,
        batch(
            [
                {"op": "pattern.clone", "source": "main", "id": "main_alt", "name": "Variation"},
                {"op": "clip.remove", "id": "main-4"},
                {
                    "op": "clip.insert",
                    "id": "main-4",
                    "track": "kit",
                    "pattern": "main_alt",
                    "tick": 4 * BAR,
                },
            ],
            expected_revision=15,
            request_id="clone-repoint",
        ),
    )
    check_sync(cli_proj, mcp_proj)
    assert (
        cli("inspect", "--project", cli_proj, "--pattern", "main_alt", "--limit", "64")["notes"]
        == (cli("inspect", "--project", cli_proj, "--pattern", "main", "--limit", "64")["notes"])
    )
    _, cloned_bytes = render_both(cli_proj, mcp_proj, root / "kit-cloned.wav", "kit-cloned.wav")
    assert cloned_bytes == linked_bytes

    # Edit cloned pattern only: bar 4-5 changes; linked bars 0-1 and 2-3 remain identical.
    apply_both(
        cli_proj,
        mcp_proj,
        batch(
            [
                {
                    "op": "note.insert",
                    "pattern": "main_alt",
                    "id": "clone_hit",
                    "sample": "snare",
                    "tick": 1440,
                    "key": 64,
                    "velocity": 120,
                }
            ],
            expected_revision=16,
            request_id="clone-diverge",
        ),
    )
    check_sync(cli_proj, mcp_proj)
    assert (
        cli("inspect", "--project", cli_proj, "--pattern", "main", "--limit", "64")["total"] == 42
    )
    assert (
        cli("inspect", "--project", cli_proj, "--pattern", "main_alt", "--limit", "64")["total"]
        == 43
    )
    _, clone_edit_bytes = render_both(
        cli_proj, mcp_proj, root / "kit-clone-edit.wav", "kit-clone-edit.wav"
    )
    s_clone = bar_slices(read_pcm(root / "kit-clone-edit.wav"))
    assert s_clone[0] == s_linked[0] and s_clone[1] == s_linked[1] and s_clone[2] != s_linked[2]

    # Edit original `main` only: linked bars 0-1 and 2-3 change together; cloned bar 4-5 stays identical.
    apply_both(
        cli_proj,
        mcp_proj,
        batch(
            [
                {
                    "op": "note.insert",
                    "pattern": "main",
                    "id": "orig_hit",
                    "sample": "hat",
                    "tick": 1920,
                    "key": 67,
                    "velocity": 127,
                }
            ],
            expected_revision=17,
            request_id="orig-diverge",
        ),
    )
    check_sync(cli_proj, mcp_proj)
    main_ids = {
        n["id"]
        for n in cli("inspect", "--project", cli_proj, "--pattern", "main", "--limit", "64")[
            "notes"
        ]
    }
    alt_ids = {
        n["id"]
        for n in cli("inspect", "--project", cli_proj, "--pattern", "main_alt", "--limit", "64")[
            "notes"
        ]
    }
    assert "orig_hit" in main_ids and "clone_hit" not in main_ids
    assert "clone_hit" in alt_ids and "orig_hit" not in alt_ids
    orig_stats, orig_edit_bytes = render_both(
        cli_proj, mcp_proj, root / "kit-orig-edit.wav", "kit-orig-edit.wav"
    )
    samples, _, _, clipped, _ = measure_wav(
        root / "kit-orig-edit.wav", expected_frames=orig_stats["frames"]
    )
    assert clipped == 0 and orig_stats["clipped_frames"] == 0
    s_orig = bar_slices(samples)
    assert s_orig[0] != s_clone[0] and s_orig[1] != s_clone[1] and s_orig[2] == s_clone[2]

    # Undo/redo on diverged pattern edit restores exact notes and WAV bytes.
    cli("undo", "--project", cli_proj)
    (u_reply,) = mcp_exchange(mcp_proj, mcp_tool(1, "history", action="undo", expected_revision=18))
    assert mcp_content(u_reply)["revision"] == 19
    check_sync(cli_proj, mcp_proj)
    assert (
        cli("inspect", "--project", cli_proj, "--pattern", "main", "--limit", "64")["total"] == 42
    )
    assert (
        cli("inspect", "--project", cli_proj, "--pattern", "main_alt", "--limit", "64")["total"]
        == 43
    )
    _, undo_bytes = render_both(cli_proj, mcp_proj, root / "kit-undo.wav", "kit-undo.wav")
    assert undo_bytes == clone_edit_bytes

    cli("redo", "--project", cli_proj)
    (r_reply,) = mcp_exchange(mcp_proj, mcp_tool(1, "history", action="redo", expected_revision=19))
    assert mcp_content(r_reply)["revision"] == 20
    check_sync(cli_proj, mcp_proj)
    _, redo_bytes = render_both(cli_proj, mcp_proj, root / "kit-redo.wav", "kit-redo.wav")
    assert redo_bytes == orig_edit_bytes


def test_hyperhouse(root):
    project = root / "Sugar Voltage.sigproj"
    cli("studio", project, "--style", "fast-ish", exit_code=2)
    assert not project.exists()
    cli("studio", project, "--style", "hyperhouse")
    before = (project / "project.json").read_bytes()
    saved = json.loads(before)["project"]
    assert saved["tempo_milli"] == 134000
    assert len(saved["tracks"]) == 8 and len(saved["samples"]) == 12
    assert len(saved["clips"]) == 50 and len(saved["patterns"]) == 19
    assert sum(len(p["notes"]) for p in saved["patterns"]) == 417
    assert {e["kind"] for e in saved["effects"]} == {"convolver", "compressor", "limiter"}
    assert all(r["destination"] == "space" and r["send"] for r in saved["routes"])
    assert len(saved["routes"]) == 4
    cli("studio", project, "--style", "hyperhouse", exit_code=1)
    assert (project / "project.json").read_bytes() == before
    args = ["--project", project, "render", "--start-tick", 0, "--end-tick", 2 * BAR]
    first = root / "hook.wav"
    stats = cli(*args, "--output", first)
    assert stats["clipped_frames"] == 0 and 0.14 < stats["rms"] < 0.35
    with wave.open(str(first)) as f:
        assert f.getnchannels() == 2 and f.getsampwidth() == 2
        assert f.getnframes() == round(8 * 60 * RATE / 134)
        audio = array("h", f.readframes(f.getnframes()))
        if sys.byteorder != "little":
            audio.byteswap()
        assert audio[::2] != audio[1::2]
    replay = root / "again.wav"
    cli(*args, "--output", replay)
    assert first.read_bytes() == replay.read_bytes()


def main():
    with tempfile.TemporaryDirectory(prefix="sig studio ") as tmp:
        root = Path(tmp)
        test_hyperhouse(root)
        cli_proj, mcp_proj = test_studio_and_nonoverwrite(root)
        before = (cli_proj / "project.json").read_bytes()
        kit = root / "Kit sketch.sigproj"
        cli("--project", cli_proj, "sketch", kit)
        assert (cli_proj / "project.json").read_bytes() == before
        fresh = cli("--project", kit, "inspect")
        assert len(fresh["tracks"]) == 4 and len(fresh["samples"]) == 8
        assert all(p["notes"] == 0 and p["length"] == BAR * 2 for p in fresh["patterns"])
        cli("--project", kit, "mixer", "mute", "kit", "on")
        cli("--project", kit, "mixer", "solo", "bass", "on")
        flags = cli("--project", kit, "inspect")["tracks"]
        assert flags[0]["muted"] and flags[1]["solo"]
        base_bytes, base_stats = test_wav_export_and_mcp_rebuild(cli_proj, mcp_proj, root)
        test_schema_and_apply_contract(cli_proj, mcp_proj)
        test_mixer_persistence_and_history(cli_proj, mcp_proj, root, base_bytes, base_stats)
        test_linkage_clone_and_history(cli_proj, mcp_proj, root)
    print("Studio CLI, MCP equivalence, mixer mute/solo, linkage/clone and undo/redo passed")


if __name__ == "__main__":
    main()
