"""Portable saved sounds and metadata-only MCP edits without a plug-in binary."""

import hashlib
import os
import struct
import tempfile
import wave
import zlib
from pathlib import Path

from query import cli_json, cli_text, mcp, mcp_raw

CLAP = "dev.Sig.Tone"
VST3 = "BA43010274724D0EA6ED32719D412F71"
FIELDS = "id,name,track,format,class_id,sha256,bytes"


def snapshot(class_id, level):
    # Independent SIGINST1 writer. Opaque components may contain arbitrary bytes.
    name = class_id.encode()
    kind = 2 if class_id == VST3 else 1
    blob = b"\x00opaque\xff"
    header = struct.pack("<8sBBH4I", b"SIGINST1", kind, 1, 0, len(name), 1, len(blob), 0)
    body = header + name + struct.pack("<Id", 10, level) + blob
    return body + struct.pack("<I", zlib.crc32(body))


def digest(data):
    return hashlib.sha256(data).hexdigest()


def exercise(root):
    config = root / "settings"
    os.environ.update(SIG_CONFIG_HOME=str(config), HOME=str(root), USERPROFILE=str(root))
    project = root / "Song.sigproj"
    manifest = project / "project.json"
    assets = project / "assets"
    source, output = root / "Original.sigstate", root / "Export.sigstate"
    soft, bright, wet = snapshot(CLAP, 0.25), snapshot(CLAP, 0.75), snapshot(VST3, 0.5)

    def call(*args, **kw):
        return cli_json("--project", project, *args, **kw)

    def preset(*args, **kw):
        return call("preset", *args, **kw)

    cli_json("new", project)
    call("track", "add", "keys")
    before = manifest.read_bytes()
    for bad in [
        b"",
        soft[:-1],
        soft[:-4] + bytes(4),
        snapshot("bad\nclass", 1),
        snapshot(CLAP, float("nan")),
    ]:
        source.write_bytes(bad)
        preset("import", source, "--id", "bad", exit_code=2)
    assert manifest.read_bytes() == before and not list(assets.iterdir())

    source.write_bytes(soft)
    preset("import", source, "--id", "lead", "--name", "Soft lead", "--track", "keys")
    preset("import", source, "--id", "copy")
    source.write_bytes(wet)
    preset("import", source, "--id", "room")
    assert len(list(assets.iterdir())) == 2
    overview = call("inspect")
    assert overview == mcp(project, "inspect") and overview["missing_presets"] == []
    lead = dict(
        id="lead",
        name="Soft lead",
        track="keys",
        format="clap",
        class_id=CLAP,
        sha256=digest(soft),
        bytes=len(soft),
    )
    assert overview["plugin_presets"][0] == lead
    assert preset("list", "--track", "keys", "--fields", FIELDS)["items"] == [lead]
    page = call("query", "presets", "--fields", FIELDS, "--limit", 2)
    assert page == mcp(project, "query", kind="presets", fields=FIELDS, limit=2)
    assert (
        page["total"] == 3 and page["has_more"] and page["items"] == overview["plugin_presets"][:2]
    )
    assert call("query", "presets", "--search", "VST3")["items"][0]["class_id"] == VST3

    # A replacement is revision guarded and keeps the original name and assignment.
    source.write_bytes(bright)
    replace = ["import", source, "--id", "lead"]
    before = manifest.read_bytes()
    preset(*replace, exit_code=2)
    preset(*replace, "--replace", exit_code=2)
    preset(*replace, "--replace", "--expected-revision", 3, exit_code=3)
    assert manifest.read_bytes() == before and len(list(assets.iterdir())) == 2
    preset(*replace, "--replace", "--expected-revision", 4)
    source.unlink()
    diff = call("diff", "undo")
    assert diff == mcp(project, "diff", undo=1)
    (change,) = diff["items"]
    assert change["kind"] == "plugin_preset" and change["after"] == lead
    assert change["before"] == dict(lead, sha256=digest(bright))
    call("undo")
    preset("export", "lead", "--output", output)
    call("redo")
    preset("export", "lead", "--output", output, exit_code=1)
    assert output.read_bytes() == soft
    after = call("inspect")["plugin_presets"]
    assert [item["sha256"] for item in after[:2]] == [digest(bright), digest(soft)]

    # The agent can edit references, never import, export or run modules.
    tools = {tool["name"] for tool in mcp_raw(project, "tools/list")["tools"]}
    assert {"sig_preset_import", "sig_preset_export", "sig_clap", "sig_vst3"}.isdisjoint(tools)
    assert {"preset_import", "preset_export"}.isdisjoint(mcp(project, "capabilities")["methods"])
    schema = mcp(project, "schema")
    assert {op for op in schema["commands"] if op.startswith("preset.")} == {
        "preset.assign",
        "preset.rename",
        "preset.remove",
    }
    edits = [
        dict(op="preset.remove", id="copy"),
        dict(op="preset.assign", id="room", track="keys"),
        dict(op="preset.rename", id="room", name="Live room"),
    ]
    before = manifest.read_bytes()
    for op in ["preset.import", "preset.export", "preset.open"]:
        bad = [*edits, dict(op=op, id="lead", path=str(output))]
        mcp(project, "apply", ok=False, version=1, commands=bad)
    batch = dict(version=1, expected_revision=7, commands=edits)
    assert mcp(project, "diff", edits=batch)["summary"]["plugin_preset"]["removed"] == 1
    assert manifest.read_bytes() == before
    assert mcp(project, "apply", **batch)["revision"] == 8
    assert mcp(project, "apply", ok=False, **batch)["error"]["code"] == "conflict"
    assert mcp(project, "history_list")["current"]["plugin_presets"] == 2
    room = preset("list", "--track", "keys")["items"][1]
    assert room["id"] == "room" and room["name"] == "Live room"
    preset("detach", "room")
    assert preset("list", "--track", "keys")["total"] == 1
    preset("assign", "room", "keys")
    preset("rename", "room", "Wide")
    rows = call("inspect")["plugin_presets"]
    assert rows[1]["name"] == "Wide" and rows[1]["track"] == "keys"

    # No plug-in binary is present. Assignment and recall metadata remain
    # available to either client without loading code or granting a path.
    assert schema["commands"]["sound.preset"] == {"sample": "string", "preset": "string"}
    call("sound", "add", "part", "--kind", "midi")
    call("pattern", "create", "score")
    call("note", "insert", "score", "n", "--sample", "part", "--tick", 0)
    rev = call("clip", "insert", "c", "--track", "keys", "--pattern", "score", "--tick", 0)[
        "revision"
    ]
    link = dict(op="sound.preset", sample="part", preset="room")
    proposal = dict(version=1, expected_revision=rev, commands=[link])
    before = manifest.read_bytes()
    for bad in [
        dict(op="sound.preset", sample="part"),
        dict(link, preset=None),
        dict(link, path=str(output)),
        dict(link, preset="missing"),
    ]:
        mcp(project, "apply", ok=False, version=1, commands=[bad])
    call("sound", "preset", "part", exit_code=2)
    call("sound", "preset", "part", "room", "--expected-revision", rev - 1, exit_code=3)
    assert call("sound", "preset", "part", "room", "--dry-run")["dry_run"]
    assert mcp(project, "apply", **proposal, dry_run=True)["dry_run"]
    (item,) = mcp(project, "diff", edits=proposal)["items"]
    assert item["kind"] == "sample" and "preset" not in item["before"]
    assert item["after"] == dict(item["before"], preset="room")
    assert manifest.read_bytes() == before
    assert (
        call("sound", "preset", "part", "room", "--expected-revision", rev)["revision"] == rev + 1
    )
    assert "(preset room)" in cli_text("--project", project, "inspect")
    fields = "id,preset"
    linked = call("query", "samples", "--fields", fields)
    assert linked == mcp(project, "query", kind="samples", fields=fields)
    assert linked["items"] == [dict(id="part", preset="room")]
    assert call("diff", "undo") == mcp(project, "diff", undo=1)
    before = manifest.read_bytes()
    blocked = preset("remove", "room", exit_code=2)
    assert (
        blocked["error"]["message"]
        == "commands[0]: detach the preset from MIDI sounds before removing it"
    )
    blocked = preset(
        "import", output, "--id", "room", "--replace", "--expected-revision", rev + 1, exit_code=2
    )
    assert (
        blocked["error"]["message"]
        == "commands[0]: detach the preset from MIDI sounds before changing its plug-in class"
    )
    assert manifest.read_bytes() == before
    call("sound", "detach", "part")
    assert call("query", "samples", "--fields", fields)["items"][0]["preset"] == ""
    call("undo")
    assert mcp(project, "inspect")["samples"] == [item["after"]]
    call("redo")
    assert "preset" not in call("inspect")["samples"][0]
    mcp(project, "apply", version=1, commands=[link])
    assert call("inspect")["samples"] == [item["after"]]

    kit = root / "Kit.sigproj"
    call("sketch", kit)
    sketch = cli_json("--project", kit, "inspect")
    assert sketch["samples"] == [item["before"]] and not sketch["plugin_presets"]

    # The old asset remains for undo. Only current, verified states enter a template.
    bank = {digest(data) + ".sigstate": data for data in [bright, wet]}
    for name, flags in [("Song", []), ("Setup", ["--setup-only"])]:
        template = Path(call("template", "save", name, *flags)["path"])
        assert {p.name: p.read_bytes() for p in (template / "assets").iterdir()} == bank

    # A different, valid state of equal size passes inspection but fails full verification.
    # Corrupt the second asset so failure must also roll back the first copy.
    asset = assets / (digest(wet) + ".sigstate")
    before = manifest.read_bytes()
    asset.write_bytes(snapshot(VST3, 0.75))
    assert call("inspect")["missing_presets"] == []
    preset("export", "room", "--output", source, exit_code=1)
    call("template", "save", "Damaged", exit_code=1)
    assert not source.exists() and not (config / "templates" / "Damaged.sigtemplate").exists()
    asset.write_bytes(b"x")
    assert call("inspect")["missing_presets"] == ["room"]
    asset.unlink()
    assert mcp(project, "inspect")["missing_presets"] == ["room"]
    # Even with the state gone, an ordinary agent render of the only
    # placed note stays silent and does not need a native host.
    mcp(project, "render", output="silent.wav")
    with wave.open(str(project / "renders" / "silent.wav"), "rb") as audio:
        frames = audio.getnframes()
        assert frames > 0 and not any(audio.readframes(frames))
    if os.name != "nt":
        source.write_bytes(wet)
        asset.symlink_to(source)
        preset("export", "room", "--output", root / "Alias.sigstate", exit_code=1)
        assert call("inspect")["missing_presets"] == ["room"]
    assert manifest.read_bytes() == before
    assert call("inspect")["samples"] == [item["after"]]
    mcp(
        project,
        "apply",
        version=1,
        commands=[dict(link, preset=""), dict(op="preset.remove", id="room")],
    )
    assert "preset" not in call("inspect")["samples"][0]
    call("undo")
    assert call("inspect")["samples"] == [item["after"]]

    for name in ["Song", "Setup"]:
        fresh = root / f"Fresh {name}.sigproj"
        cli_json("template", "new", name, fresh)
        cloned = cli_json("--project", fresh, "inspect")
        assert cloned["revision"] == 0 and cloned["plugin_presets"] == rows
        assert cloned["samples"] == [item["after"]]
        assert {p.name: p.read_bytes() for p in (fresh / "assets").iterdir()} == bank
        cli_json("--project", fresh, "preset", "import", output, "--id", "soft")
        assert mcp(fresh, "query", kind="presets", search=CLAP)["total"] == 2
        cli_json("--project", fresh, "preset", "remove", "soft")
        assert mcp(fresh, "inspect")["plugin_presets"] == rows


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="sig-presets-") as tmp:
        exercise(Path(tmp))
    print("Preset import, replacement, MCP edits and portable templates passed")
