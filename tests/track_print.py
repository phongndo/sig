"""Reversible channel effects through the real CLI and MCP, with synthetic modules only."""

import hashlib
import json
import os
import shutil
import struct
import tempfile
import wave
from pathlib import Path

from query import cli_text, mcp, mcp_raw

from pluginhost import build_fixture, fixture, read, run, stale_bounce


def exercise(folder, kind, module):
    assert "--print-effect" in run("help", kind)["usage"]
    assert "print.bypass" in run("help", "print")["operations"]
    project = folder / "Song.sigproj"
    manifest = project / "project.json"
    run("new", project)
    env = dict(os.environ, SIG_CONFIG_HOME=str(folder / "config"), SIG_TEST_FREEZE="delay")

    def call(*args, code=0):
        return run("--project", project, *args, code=code, env=env)

    def edit(*commands):
        return mcp(project, "apply", version=1, commands=list(commands))["revision"]

    def pin(revision):
        return "--expected-revision", str(revision)

    # Two simultaneous voices exceed unity before the external processor.
    # It halves their sum, then the mixer takes a quarter of that print.
    source = folder / "pulse.wav"
    pcm = (24576, -14080)
    with wave.open(str(source), "wb") as wav:
        wav.setparams((2, 2, 48000, 1025, "NONE", ""))
        wav.writeframes(struct.pack("<hh", *pcm) * 1025)
    call("sample", "import", source, "--id", "hit")
    edit(
        dict(op="track.create", id="src", name="Pulse"),
        dict(op="track.create", id="bus", name="Bus"),
        dict(op="mixer.route", track="src", output="bus"),
        dict(op="mixer.set", track="src", gain_db=-12.041199826559248, pan=0),
        dict(op="pattern.create", id="p", name="Hit", bars=1),
        dict(op="note.insert", id="n", pattern="p", tick=0, key=60, velocity=127, sample="hit"),
        dict(op="clip.insert", id="a", track="src", pattern="p", tick=0),
        dict(op="clip.insert", id="b", track="src", pattern="p", tick=0),
    )
    info = run(kind, "inspect", module)
    gain, tone = info["id"], info["classes"][1]["id"]
    for preset, plugin, setting in [
        ("half", gain, "1=0.5"),
        ("full", gain, "1=1"),
        ("synth", tone, "10=0.5"),
    ]:
        state = folder / f"{preset}.sigstate"
        run(kind, "save-state", module, "--plugin-id", plugin, "--set", setting, "--output", state)
        rev = call("preset", "import", state, "--id", preset)["revision"]

    bounce = [kind, "bounce", module]
    row = [*bounce, "--track", "src"]
    effects = [*row, "--preset", "half"]
    commit = [*effects, "--print-effect"]
    out = folder / "stage.wav"
    preview = ["--pre-insert", "--output", out]
    before, files = manifest.read_bytes(), set(project.rglob("*"))
    call(*commit, code=2)
    call(*commit, *pin(rev - 1), code=3)
    call(*row, "--print-effect", *pin(rev), code=2)
    call(*effects, "--pre-insert", *pin(rev), code=2)
    call(*commit, *preview, *pin(rev), code=2)
    call(*commit, "--output", out, *pin(rev), code=2)
    call(*commit, "--plugin-id", tone, *pin(rev), code=1)
    for flags in (
        ["--in-mix"],
        ["--freeze"],
        ["--lane", "hit"],
        ["--state", state],
        ["--rate", "44100"],
        ["--dry-run"],
        ["--set", "1=1"],
        ["--notes", "60:100:0:100"],
        ["--score", source],
    ):
        call(*commit, *flags, *pin(rev), code=2)
    for action in (preview, ["--print-effect"]):
        call(*bounce, "--track", "bus", "--preset", "half", *action, *pin(rev), code=2)
        error = call(*row, "--preset", "full", *action, *pin(rev), code=1)
        assert "1025 clipped frames" in error["error"]["message"], error
        error = call(*row, "--preset", "synth", *action, *pin(rev), code=1)
        assert "no stereo audio input" in error["error"]["message"], error
    guarded = ["--project", project, *commit, *pin(rev)]
    stale_bounce(manifest, folder, guarded, freeze=True)
    # Embed the rendezvous helper's equal-length replacement marker in
    # ordinary PCM. This time only the media changes, never the manifest.
    raw = project / "assets" / "hit.wav"
    data = raw.read_bytes()
    raw.write_bytes(data[:44] + b'"Song"' + data[50:])
    stale_bounce(raw, folder, guarded, freeze=True)
    raw.write_bytes(data)
    assert not out.exists() and manifest.read_bytes() == before and set(project.rglob("*")) == files

    # The effect delay must be trimmed once, keeping all three tail frames.
    report = call(*effects, *preview, "--plugin-id", gain, "--rate", "48000", *pin(rev))
    assert (report["revision"], report["tap"], report["track"], report["id"]) == (
        rev,
        "pre-insert",
        "src",
        gain,
    )
    assert (report["input_frames"], report["latency_frames"], report["tail_frames"]) == (
        1025,
        512,
        3,
    )
    assert read(out, 48000, 1028) == [pcm] * 1025 + [(0, 0)] * 3
    digest = hashlib.sha256(out.read_bytes()).hexdigest()
    call(*effects, *preview, *pin(rev), code=1)
    assert manifest.read_bytes() == before and set(project.rglob("*")) == files
    reply = call(*commit, "--rate", "48000", *pin(rev))
    assert (reply["revision"], reply["commands"], reply["track"], reply["preset"]) == (
        rev + 1,
        1,
        "src",
        "half",
    )
    assert reply["frames"] == 1028 and reply["wav_sha256"] == digest
    assert reply["media_sha256"] == report["media_sha256"]
    rev = reply["revision"]
    asset = project / "assets" / (digest + ".freeze.wav")
    assert set(project.rglob("*")) == files | {asset} and asset.read_bytes() == out.read_bytes()
    assert json.loads(manifest.read_bytes())["undo"][-1]["project"] == json.loads(before)["project"]
    # A second bounce reads the original source, never the attached print.
    again = folder / "again.wav"
    call(*effects, "--pre-insert", "--output", again, *pin(rev))
    assert again.read_bytes() == out.read_bytes()
    fields = "track,preset,wav_sha256,media_sha256,source_sha256"
    query = call("query", "prints", "--fields", fields, "--track", "src")
    assert query == mcp(project, "query", kind="prints", track="src", fields=fields)
    assert query["items"] == [{field: reply[field] for field in fields.split(",")}]
    assert call("query", "prints", "--search", "HALF")["total"] == 1
    assert call("query", "prints", "--fields", "missing")["items"] == [dict(missing=False)]
    assert call("query", "prints", "--offset", "1")["items"] == []
    assert call("query", "prints", "--track", "bus")["total"] == 0
    call("query", "prints", "--sample", "hit", code=2)
    assert call("history")["current"]["prints"] == 1
    (item,) = call("diff", "undo")["items"]
    assert (item["kind"], item["id"], item["change"]) == ("print", "src", "removed")
    assert item["before"]["wav_sha256"] == digest
    assert "ready" in cli_text("--project", project, "query", "prints")

    def status(state):
        result = call("query", "prints")["items"]
        assert result == call("inspect")["prints"]
        assert len(result) == 1 and result[0]["state"] == state, result
        return result[0]

    assert status("ready")["current"]
    assert call("print", "bypass", "src", "--dry-run", *pin(rev))["dry_run"]
    call("print", "remove", "src", *pin(rev - 1), code=3)
    call("preset", "remove", "half", code=2)
    call("print", "bypass", "src", *pin(rev))
    assert status("bypassed")["bypassed"]
    call("print", "enable", "src")
    assert status("ready")["current"]
    call("print", "remove", "src")
    assert call("query", "prints")["total"] == 0
    call("undo")
    assert status("ready")["current"]
    call("redo")
    assert call("query", "prints")["total"] == 0
    call("undo")
    edit(dict(op="mixer.set", track="src", gain_db=-6.020599913279624, pan=0))
    assert status("ready")["current"]
    adjusted = folder / "fader.wav"
    call("render", "--output", adjusted)
    assert read(adjusted, 48000, 96000)[:1025] == [(12288, -7040)] * 1025
    call("undo")
    changed = edit(dict(op="clip.mute", id="b", value=True))
    assert not status("stale")["current"]
    refused = folder / "refused.wav"
    call("render", "--output", refused, code=1)
    assert not refused.exists()
    replacement = call(*commit, *pin(changed))
    assert replacement["wav_sha256"] != digest and status("ready")["current"]
    (update,) = mcp(project, "diff", undo=1)["items"]
    assert (update["kind"], update["id"], update["change"]) == ("print", "src", "updated")
    call("undo")
    assert not status("stale")["current"]
    call("undo")
    raw.write_bytes(data[:-1] + bytes([data[-1] ^ 1]))
    assert not status("stale")["current"]
    raw.write_bytes(data)
    asset.unlink()
    assert status("missing")["missing"]
    # The quick status checks length. Playback must also check the digest.
    audio = out.read_bytes()
    asset.write_bytes(audio[:-1] + bytes([audio[-1] ^ 1]))
    call("render", "--output", refused, code=1)
    call(*commit, *pin(call("inspect")["revision"]), code=2)
    assert not refused.exists() and asset.read_bytes() != audio
    asset.write_bytes(audio)
    assert status("ready")["current"]
    call("template", "save", "Channel")
    (template,) = run("template", "list", env=env)["templates"]
    assert template["prints"] == 1
    copy = folder / "Recall.sigproj"
    run("template", "new", "Channel", copy, env=env)
    assert run("--project", copy, "query", "prints")["items"][0]["state"] == "ready"
    portable = folder / "Shared.sigproj"
    shutil.copytree(project, portable, ignore=shutil.ignore_patterns("*.sigstate"))
    agent(portable)


def agent(project):
    """No plug-in binary or state file is needed to use an existing print."""
    docs = mcp(project, "schema")["commands"]
    assert docs["print.bypass"] == {"track": "string", "value": "boolean"}
    assert docs["print.remove"] == {"track": "string"}
    tools = {t["name"]: t for t in mcp_raw(project, "tools/list")["tools"]}
    assert "sig_track_print" not in tools
    for schema in ("inputSchema", "outputSchema"):
        assert "prints" in tools["sig_query"][schema]["properties"]["kind"]["enum"]
    mcp(
        project,
        "apply",
        ok=False,
        version=1,
        commands=[dict(op="track.print", track="src", preset="half")],
    )
    assert mcp(project, "inspect")["missing_presets"]
    for name, factor in [("wet", 1), ("dry", 2)]:
        if name == "dry":
            mcp(
                project,
                "apply",
                version=1,
                commands=[dict(op="print.bypass", track="src", value=True)],
            )
        output = f"{name}.wav"
        mcp(project, "render", output=output, rate=48000)
        audio = read(project / "renders" / output, 48000, 96000)
        assert audio == [(6144 * factor, -3520 * factor)] * 1025 + [(0, 0)] * (96000 - 1025)
    mcp(project, "apply", version=1, commands=[dict(op="print.remove", track="src")])
    assert mcp(project, "query", kind="prints")["items"] == []


if __name__ == "__main__":
    for kind in ("clap", "vst3"):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            exercise(root, kind, fixture(root, kind, build_fixture(root, kind)))
    print("Channel print CLI and MCP passed")
