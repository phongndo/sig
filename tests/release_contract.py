"""Exercise a packaged CLI and its MCP server with a generated stereo test signal."""

import json
import struct
import subprocess
import tempfile
import wave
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
    assert blank["schema"] == 10 and blank["project"]["meter"] == COMMON
    # A pre-meter project gains defaults on read and upgrades only after a successful edit.
    blank["schema"] = 9
    del blank["project"]["meter"]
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
    assert upgraded["schema"] == 10 and upgraded["project"]["meter"] == COMMON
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
    assert disk["schema"] == 10 and disk["revision"] == 2 and disk["project"]["meter"] == SEVEN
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
    assert manifest.read_bytes() == saved

    undone, before = exchange(
        run, ("history", {"action": "undo", "expected_revision": 2}), ("inspect", {})
    )
    assert undone["ok"] and before["revision"] == 3 and before["meter"] == COMMON
    assert cli(*local, "query", "routes")["items"] == []
    assert cli(*local, "redo", "--expected-revision", "3")["revision"] == 4
    assert cli(*local, "inspect") == dict(view, revision=4)
    assert cli(*local, "query", "routes") == dict(routes, revision=4)
    print(
        "Release CLI/MCP, settings, schema 9 to 10, 7/8, compensated mix, stems and history passed"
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
        command = [wine, sig] if wine else [sig]

        def run(*args, data=b""):
            result = subprocess.run(
                [*command, *args],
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
