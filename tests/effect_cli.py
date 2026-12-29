"""Shared CLI and MCP effects, typed parameters, transactions and undo."""

import tempfile
import wave
from pathlib import Path

from query import cli_json, cli_text, mcp, mcp_raw


def exercise(project):
    cli_json("studio", project)
    pre = ("--project", project)
    manifest = project / "project.json"

    def effect(*args, code=0):
        return cli_json(*pre, "effect", *args, exit_code=code)

    schema = cli_json("schema")
    assert schema == mcp(project, "schema")
    assert {
        "effect.insert",
        "effect.remove",
        "effect.move",
        "effect.bypass",
        "parameter.set",
    } <= schema["commands"].keys()
    params = {p["name"]: p for p in schema["effects"]["compressor"]}
    assert params["ratio"] == dict(name="ratio", unit=":1", minimum=1, maximum=100, initial=4)
    tools = {t["name"]: t for t in mcp_raw(project, "tools/list")["tools"]}
    assert "effects" in tools["sig_query"]["inputSchema"]["properties"]["kind"]["enum"]

    before = manifest.read_bytes()
    insert = ("insert", "kit", "compressor", "--id", "glue", "--set", "ratio=3,threshold_db=-28.5")
    assert effect(*insert, "--dry-run")["dry_run"]
    effect(*insert, "--expected-revision", "0", code=3)
    for args in [
        ("insert", "kit", "limiter", "--id", "wrong", "--asset", "kick"),
        ("insert", "@master", "convolver", "--id", "room", "--asset", ":unknown"),
        ("insert", "", "compressor", "--id", "empty"),
        ("insert", "kit", "compressor"),
        *[
            (*insert[:-1], value)
            for value in (
                "ratio=3,ratio=4",
                "ratio=3,unknown=1",
                "ratio=NaN",
                "mix=1.1",
                "ratio=3,",
                "ratio=",
                "ratio==2",
                "detector_hp=7",
            )
        ],
    ]:
        effect(*args, code=2)
    assert manifest.read_bytes() == before

    saved = effect(*insert, "--expected-revision", "1")
    assert saved["revision"] == 2 and saved["commands"] == 3
    assert cli_json(*pre, "undo")["revision"] == 3
    assert effect("list")["total"] == 0
    cli_json(*pre, "redo")
    glue = effect("list", "kit")["items"][0]
    assert glue["parameters"]["ratio"] == 3 and glue["parameters"]["attack_ms"] == 10
    assert "threshold_db" in cli_text(*pre, "effect", "list")

    # Interleave master/track inserts, then reorder within a single track.
    batch = [
        dict(op="effect.insert", track="", id="safe", kind="limiter", asset=""),
        dict(op="parameter.set", effect="safe", name="true_peak", value=1),
        dict(op="effect.insert", track="kit", id="room", kind="convolver", asset=":studio"),
        dict(op="parameter.set", effect="room", name="wet", value=0.15),
        dict(op="effect.move", id="room", index=0),
        dict(op="effect.bypass", id="room", value=True),
    ]
    assert mcp(project, "apply", version=1, commands=batch, expected_revision=4)["revision"] == 5
    assert effect("list") == mcp(project, "query", kind="effects")
    assert effect("list", "@master") == mcp(project, "query", kind="effects", track="@master")
    room, glue = effect("list", "kit")["items"]
    assert room["bypassed"] and room["asset"] == ":studio" and room["parameters"]["wet"] == 0.15
    assert room["index"] == 0 and glue["index"] == 1
    assert cli_json(*pre, "query", "effects", "--search", "COMP", "--fields", "id,index")[
        "items"
    ] == [{"id": "glue", "index": 1}]
    before = manifest.read_bytes()
    effect("insert", "@master", "compressor", "--id", "late", code=2)
    effect("move", "glue", "2", code=2)
    effect("set", "glue", "--set", "ratio=5,attack_ms=0", code=2)
    effect("bypass", "room", "off", "--expected-revision", "4", code=3)
    for bad in [
        dict(batch[0], track="@master"),
        dict(batch[1], value=0.5),
        dict(batch[4], index=0.1),
        dict(batch[5], value="false"),
    ]:
        mcp(project, "apply", ok=False, version=1, commands=[dict(batch[5], value=False), bad])
    assert manifest.read_bytes() == before

    effect("bypass", "room", "off")
    effect("set", "glue", "--set", "ratio=4,mix=0.5")
    effect("move", "glue", "0")
    assert effect("list", "kit")["items"][0]["parameters"]["ratio"] == 4
    effect("remove", "room")
    effect("insert", "kit", "convolver", "--id", "ir", "--asset", "kick")
    assert effect("list", "kit")["items"][1]["asset"] == "kick"
    effect("insert", "kit", "limiter", "--id", "cap", "--set", "lookahead_ms=2")
    applied = effect("list", "kit")["items"]
    assert applied[-1]["id"] == "cap" and applied[-1]["parameters"]["lookahead_ms"] == 2
    saved = manifest.read_bytes()
    effect("insert", "kit", "compressor", "--id", "late", code=2)
    effect("move", "cap", "0", code=2)
    assert manifest.read_bytes() == saved
    cli_json(*pre, "undo")
    assert effect("list", "kit")["total"] == 2
    cli_json(*pre, "redo")
    assert mcp(project, "query", kind="effects", track="kit")["items"] == applied
    # Exercise the real audio path with the same limited region in each adapter.
    stats = cli_json(*pre, "analyze", "peaks", "--start-tick", 0, "--end-tick", 960)
    assert stats == mcp(project, "analyze", start_tick=0, end_tick=960) and stats["peak"] > 0

    # Compare a wet, limited lane to an exact slice through a non-integral
    # tempo conversion, including the state from before the first sample.
    before = manifest.read_bytes()
    full, cut = project.parent / "full.wav", project.parent / "cut.wav"
    rev = stats["revision"]
    options = ("--rate", 8000, "--solo-lanes", "kit/kick", "--expected-revision", rev)
    for args in [
        ("--from", "2"),
        ("--to", "3"),
        ("--from", "2", "--to", "2"),
        ("--from", "1", "--to", "2", "--start-tick", 0),
        *(
            ("--from", text, "--to", "3")
            for text in (
                "0",
                "1:",
                "1:0",
                "1:5",
                "1:2:",
                "1:2:960",
                "1::3",
                "1:1:0:0",
                "-1",
                "+1",
                "1.5",
                "1_1",
            )
        ),
    ]:
        cli_json(*pre, "render", "--output", cut, *args, exit_code=2)
    cli_json(
        *pre,
        "render",
        "--output",
        cut,
        "--from",
        1,
        "--to",
        2,
        "--expected-revision",
        0,
        exit_code=3,
    )
    assert not cut.exists()
    cli_json(*pre, "render", "--output", full, *options)
    pos = ("--from", "2:1:117", "--to", "3")
    ticks = ("--start-tick", 3957, "--end-tick", 7680)
    result = cli_json(*pre, "render", "--output", cut, *pos, *options)
    alt = cli_json(*pre, "analyze", "peaks", *ticks, *options)
    assert alt == cli_json(*pre, "analyze", "peaks", *pos, *options)
    assert alt == mcp(
        project,
        "analyze",
        rate=8000,
        start_tick=3957,
        end_tick=7680,
        listen={"solo": [{"track": "kit", "sample": "kick"}]},
        expected_revision=rev,
    )
    for key in ("frames", "rate", "peak", "rms", "clipped_frames"):
        assert result[key] == alt[key]
    with wave.open(str(full)) as src, wave.open(str(cut)) as dst:
        src.setpos((3957 * 60_000 * 8000 + 106_000 * 480) // (106_000 * 960))
        assert src.readframes(dst.getnframes()) == dst.readframes(dst.getnframes())
    assert manifest.read_bytes() == before


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="sig-effects-") as tmp:
        exercise(Path(tmp) / "Chain.sigproj")
    print("Effects CLI and MCP transaction checks passed")
