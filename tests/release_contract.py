"""Exercise the packaged CLI, MCP server and editor with a generated stereo signal."""

import hashlib
import json
import struct
import subprocess
import tempfile
import wave
import zlib
from pathlib import Path, PureWindowsPath

RATE = 48_000
TICK = RATE * 60 // (120 * 960)
BAR = 7 * 480 * TICK  # 7/8 at 120 quarter notes per minute.
COMMON = {"numerator": 4, "denominator": 4}
SEVEN = {"numerator": 7, "denominator": 8}
PROJECT = "Meter test.sigproj"
META = {
    "io.modelcontextprotocol/protocolVersion": "2026-07-28",
    "io.modelcontextprotocol/clientCapabilities": {},
    "io.modelcontextprotocol/clientInfo": {"name": "sig-release", "version": "1"},
}


def pulses(left, right):
    pcm = bytearray(BAR * 4)
    for frame in (0, 511, 12_007, BAR - 1):
        struct.pack_into("<hh", pcm, frame * 4, left, right)
    return pcm


def check_audio(path, expected):
    with wave.open(str(path), "rb") as audio:
        frames = len(expected) // 4
        assert audio.getparams()[:5] == (2, 2, RATE, frames, "NONE"), (path, audio.getparams())
        actual = audio.readframes(frames)
    assert len(actual) == len(expected), (path, len(actual))
    if actual != expected:
        offset = next(i for i, value in enumerate(actual) if value != expected[i]) // 4
        got, want = (struct.unpack_from("<hh", data, offset * 4) for data in (actual, expected))
        raise AssertionError(f"{path.name} frame {offset}: got {got}, expected {want}")


def exchange(run, *calls):
    payload = b""
    for i, (tool, args) in enumerate(calls, 1):
        params = dict(_meta=META, name="sig_" + tool, arguments=args)
        message = dict(jsonrpc="2.0", id=i, method="tools/call", params=params)
        payload += json.dumps(message).encode() + b"\n"
    replies = run("mcp", "--project", PROJECT, data=payload).splitlines()
    assert len(replies) == len(calls), replies
    results = []
    for i, line in enumerate(replies, 1):
        reply = json.loads(line)
        assert reply["id"] == i and reply["jsonrpc"] == "2.0" and "result" in reply, reply
        result = reply["result"]
        body = result["structuredContent"]
        assert result["isError"] is (not body["ok"]), reply
        assert json.loads(result["content"][0]["text"]) == body, reply
        results.append(body)
    return results


def check_readers(root, cli, run):
    local = ("--project", PROJECT, "--expected-revision", "2")
    guard = dict(expected_revision=2)
    repeat = dict(op="arrangement.repeat", start_tick=0, end_tick=3360, copies=1)
    proposal = dict(version=1, commands=[repeat], **guard)
    (root / "repeat.json").write_text(json.dumps(proposal))
    history, diff, levels, edge, draft = exchange(
        run,
        ("history_list", guard),
        ("diff", dict(undo=1, limit=1, **guard)),
        ("loudness", guard),
        ("loudness", {"from": "1:7:479", "to": "2", **guard}),
        ("loudness", dict(edits=proposal, **guard)),
    )
    assert history == cli(*local, "history") and not history["redo"]
    assert [(s["steps"], s["tracks"]) for s in history["undo"]] == [(1, 1), (2, 0)]
    assert diff == cli(*local, "diff", "undo", "--limit", "1")
    assert diff["before"] == history["current"] and diff["after"] == history["undo"][0]
    assert diff["total"] == 6 and diff["has_more"] and diff["summary"]["route"]["removed"] == 2
    (change,) = diff["items"]
    assert change["before"]["meter"] == SEVEN and change["after"]["meter"] == COMMON

    measure = (*local, "analyze", "loudness")
    assert levels == cli(*measure, "--from", "1", "--to", "2")
    assert (levels["frames"], levels["blocks"], levels["gated_blocks"]) == (BAR, 14, 3)
    assert abs(levels["integrated_lufs"] + 54.561) < 0.01
    assert abs(levels["momentary_max_lufs"] + 52.008) < 0.01
    assert levels["short_term_max_lufs"] is None and levels["true_peak"] == 0.125
    assert edge == cli(*measure, "--start-tick", "3359", "--end-tick", "3360")
    assert edge["frames"] == TICK and edge["integrated_lufs"] is None
    assert abs(edge["true_peak_dbtp"] + 18.062) < 0.01
    # Repeating the bar completes a 3 s window and places two pulses side by side.
    assert draft == cli(*measure, "--edits", "repeat.json")
    assert draft["audition"] and draft["frames"] == BAR * 2 and draft["true_peak"] > draft["peak"]
    assert abs(draft["short_term_max_lufs"] + 57.141) < 0.01
    run(PROJECT, "--snapshot", "levels.png", "loudness", editor=True)
    image = (root / "levels.png").read_bytes()
    assert image.startswith(b"\x89PNG\r\n\x1a\n") and image[-8:-4] == b"IEND"
    assert struct.unpack_from(">II", image, 16) == (1440, 900)


def check_automation_and_presets(root, cli, run, wet):
    local = ("--project", PROJECT)
    # Change only the left channel seven frames before the third pulse.
    points = [dict(tick=0, value=-6, shape="step"), dict(tick=480, value=0, shape="step")]
    lane = dict(op="automation.set", track="dry", parameter="gain_db", points=points)
    edit, page = exchange(
        run,
        ("apply", dict(version=1, commands=[lane], expected_revision=4)),
        ("query", dict(kind="automation", fields="tick,value,shape", expected_revision=5)),
    )
    assert edit["ok"] and edit["revision"] == 5 and page["items"] == points, (edit, page)
    cli(*local, "render", "--output", "step.wav", "--from", "1", "--to", "2")
    cut = 4 * TICK * 480
    quiet = pulses(round(4096 * 10 ** (-6 / 20)), wet)
    check_audio(root / "step.wav", quiet[:cut] + pulses(4096, wet)[cut:])

    # A parameter-only CLAP state, assembled independently of Sig. No module required.
    name = b"dev.sig.release"
    body = struct.pack("<8sBBH4I", b"SIGINST1", 1, 0, 0, len(name), 1, 0, 0)
    body += name + struct.pack("<Id", 10, 0.25)
    state = body + struct.pack("<I", zlib.crc32(body))
    source = root / "tone.sigstate"
    source.write_bytes(state)
    preset = (*local, "preset")
    imported = cli(
        *preset, "import", source.name, "--id", "tone", "--track", "dry", "--expected-revision", "5"
    )
    assert imported["revision"] == 6
    source.unlink()
    history, diff, undo, cleared = exchange(
        run,
        ("history_list", dict(expected_revision=6)),
        ("diff", dict(undo=1, expected_revision=6)),
        ("history", dict(action="undo", expected_revision=6)),
        ("query", dict(kind="presets", expected_revision=7)),
    )
    assert history["current"]["automation_lanes"] == history["current"]["plugin_presets"] == 1
    (change,) = diff["items"]
    assert (
        change["kind"] == "plugin_preset"
        and change["before"]["sha256"] == hashlib.sha256(state).hexdigest()
    )
    assert undo["ok"] and cleared["items"] == []
    assert cli(*local, "redo", "--expected-revision", "7")["revision"] == 8
    view = cli(*local, "inspect")
    assert not view["missing_presets"] and view["plugin_presets"] == [change["before"]]
    cli(*preset, "export", "tone", "--output", "recalled.sigstate")
    assert (root / "recalled.sigstate").read_bytes() == state


def exercise(root, cli, run):
    cli("settings", "set", "audio_output", "@offline", "recording_count_in_bars", "2")
    settings = cli("settings", "show")["effective"]
    assert settings["recording_count_in_bars"] == 2 and settings["audio_output"] == "@offline"
    assert (
        cli("settings", "reset", "recording_count_in_bars")["settings"]["recording_count_in_bars"]
        == 0
    )

    project = root / PROJECT
    manifest = project / "project.json"
    local = ("--project", PROJECT)
    cli("new", PROJECT)
    blank = json.loads(manifest.read_bytes())
    caps = cli("capabilities")
    version = tuple(map(int, caps["version"].split(".")))
    schema = 14
    for since, number in [
        ((0, 10, 0), 15),
        ((0, 11, 0), 16),
        ((0, 12, 0), 17),
        ((0, 13, 0), 18),
        ((0, 14, 0), 19),
    ]:
        if version >= since:
            schema = number
    assert caps["schema"] == schema
    if schema >= 15:
        assert blank["project"].pop("freezes") == []
    if schema >= 16:
        assert blank["project"].pop("blends") == []
    assert blank["schema"] == schema and blank["project"]["meter"] == COMMON
    # A pre-meter project gains defaults on read and upgrades only after a successful edit.
    blank["schema"] = 9
    del blank["project"]["meter"]
    del blank["project"]["automation"], blank["project"]["plugin_presets"]
    legacy = json.dumps(blank).encode()
    manifest.write_bytes(legacy)
    assert cli(*local, "inspect")["meter"] == COMMON and manifest.read_bytes() == legacy
    with wave.open(str(root / "pulse.wav"), "wb") as source:
        source.setparams((2, 2, RATE, BAR, "NONE", ""))
        source.writeframes(pulses(4096, -8192))
    imported = cli(
        *local, "audio", "import", "pulse.wav", "--id", "pulse", "--expected-revision", "0"
    )
    assert imported["revision"] == 1 and imported["frames"] == BAR
    upgraded = json.loads(manifest.read_bytes())
    if schema >= 15:
        assert all(not snap["project"]["freezes"] for snap in [upgraded, *upgraded["undo"]])
    if schema >= 16:
        assert all(not snap["project"]["blends"] for snap in [upgraded, *upgraded["undo"]])
    assert upgraded["schema"] == schema and upgraded["project"]["meter"] == COMMON
    assert upgraded["project"]["automation"] == upgraded["project"]["plugin_presets"] == []
    (root / "pulse.wav").unlink()

    # Hard-pan the two paths to see any uncompensated lookahead on either
    # channel. Separate send and limiter gains make both stages observable.
    commands = [
        dict(op="project.meter", **SEVEN),
        dict(op="track.create", id="dry", name="Dry"),
        dict(op="track.create", id="wet", name="Return"),
        dict(op="mixer.route", track="pulse", output="dry"),
        dict(op="mixer.send", track="pulse", output="wet", gain_db=-6),
        dict(op="mixer.set", track="dry", pan=-1, gain_db=0),
        dict(op="mixer.set", track="wet", pan=1, gain_db=0),
        dict(op="effect.insert", track="wet", kind="limiter", id="cap", asset=""),
        dict(op="parameter.set", effect="cap", name="lookahead_ms", value=2),
        dict(op="parameter.set", effect="cap", name="drive_db", value=-6),
    ]
    batch = dict(version=1, expected_revision=1, commands=commands)
    edit, stale, view, routes, stats, edge = exchange(
        run,
        ("apply", batch),
        ("apply", batch),
        ("inspect", {}),
        ("query", {"kind": "routes"}),
        ("analyze", {"from": "1", "to": "2"}),
        ("render", {"output": "edge.wav", "from": "1:7:479", "to": "2"}),
    )
    assert edit["ok"] and edit["revision"] == 2, edit
    assert not stale["ok"] and stale["error"]["code"] == "conflict", stale
    saved = manifest.read_bytes()
    disk = json.loads(saved)
    assert disk["schema"] == schema and disk["revision"] == 2 and disk["project"]["meter"] == SEVEN
    assert [item["project"]["meter"] for item in disk["undo"]] == [COMMON, COMMON]
    assert view == cli(*local, "inspect") and view["meter"] == SEVEN
    assert (view["ppq"], view["beat_ticks"], view["bar_ticks"]) == (960, 480, 3360)
    assert routes == cli(*local, "query", "routes")
    assert routes["items"] == [
        dict(source="pulse", destination="dry", send=False, gain_db=0),
        dict(source="pulse", destination="wet", send=True, gain_db=-6),
    ]
    mix = cli(*local, "render", "--output", "mix.wav", "--from", "1", "--to", "2")
    assert stats["ok"] and mix["frames"] == BAR and mix["peak"] == 0.125, stats
    for key in ("rate", "frames", "peak", "rms", "clipped_frames", "revision"):
        assert mix[key] == stats[key], (key, mix, stats)
    assert edge["ok"] and edge["frames"] == TICK, edge
    wet = round(-8192 * 10 ** (-12 / 20))
    expected = pulses(4096, wet)
    check_audio(root / "mix.wav", expected)
    check_audio(project / "renders" / "edge.wav", expected[-4 * TICK :])
    stems = cli(*local, "export", "stems", "--output", "feeds", "--tap", "pre-master")
    assert stems["files"] == ["dry.wav", "wet.wav"] and stems["frames"] == BAR
    check_audio(root / "feeds/dry.wav", pulses(4096, 0))
    check_audio(root / "feeds/wet.wav", pulses(0, wet))
    check_readers(root, cli, run)
    assert manifest.read_bytes() == saved

    undone, before = exchange(
        run, ("history", {"action": "undo", "expected_revision": 2}), ("inspect", {})
    )
    assert undone["ok"] and before["revision"] == 3 and before["meter"] == COMMON
    assert cli(*local, "query", "routes")["items"] == []
    assert cli(*local, "redo", "--expected-revision", "3")["revision"] == 4
    assert cli(*local, "inspect") == dict(view, revision=4)
    assert cli(*local, "query", "routes") == dict(routes, revision=4)
    check_automation_and_presets(root, cli, run, wet)
    if schema >= 18:
        # Shorten the opening bar to one eighth. The 3/4 bar starts
        # seven frames before the third pulse and ends exactly at EOF.
        cli(*local, "meter", "3/4", "--tick", "480", "--expected-revision", "8")
        points, audio = exchange(
            run,
            ("query", dict(kind="meters", fields="tick,bar,frame_48k")),
            ("render", {"output": "pickup.wav", "from": "2", "to": "3"}),
        )
        assert points == cli(*local, "meter", "list", "--fields", "tick,bar,frame_48k")
        assert points["items"] == [
            dict(tick=0, bar=1, frame_48k=0),
            dict(tick=480, bar=2, frame_48k=480 * TICK),
        ]
        assert audio["frames"] == BAR - 480 * TICK
        check_audio(project / "renders" / "pickup.wav", expected[480 * 4 * TICK :])
        print("Mixed meter, pickup and sample-accurate MCP render passed")
    print(
        "Release CLI/MCP, settings, migration, 7/8 mix, stems, history, diff, "
        "loudness snapshot, automation and preset recall passed"
    )


def verify_release(sig, parent, env, wine=None):
    """Inherit the caller's library paths and optional isolated Wine prefix."""
    if not __debug__:
        raise RuntimeError("Release checks require Python assertions")
    with tempfile.TemporaryDirectory(prefix="Sig checks ", dir=parent) as tmp:
        root = Path(tmp).resolve()
        if wine:
            # The Windows smoke runner owns this new, temporary Wine prefix.
            assert Path(env["WINEPREFIX"]).resolve().is_relative_to(parent.resolve())
        config = PureWindowsPath(r"C:\SigContract") if wine else root / "config"
        private = dict(
            env,
            HOME=str(root),
            TMPDIR=str(root),
            SIG_CONFIG_HOME=str(config),
            SIG_SAMPLE_LIBRARY=str(config / "Samples"),
            SIG_PLUGIN_DIR=str(config / "Plugins"),
        )
        launcher = [wine] if wine else []
        sig = Path(sig)
        desktop = sig.with_name("sig-editor" + sig.suffix)

        def run(*args, data=b"", editor=False):
            result = subprocess.run(
                [*launcher, desktop if editor else sig, *args],
                cwd=root,
                env=private,
                timeout=45,
                capture_output=True,
                input=data,
            )
            assert result.returncode == 0, (args, result.stdout, result.stderr)
            assert b"/nix/store/" not in result.stderr, result.stderr
            return result.stdout

        def cli(*args):
            result = json.loads(run(*args, "--json"))
            assert result["ok"], (args, result)
            return result

        exercise(root, cli, run)
