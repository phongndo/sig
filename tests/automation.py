"""One automation workflow through the CLI, MCP and an independent PCM reader."""

import json
import struct
import tempfile
import wave
from pathlib import Path

from query import cli_json, cli_text, mcp


def lane(parameter, *points):
    return dict(
        op="automation.set",
        track="strings",
        parameter=parameter,
        points=[dict(tick=t, value=v, shape=s) for t, v, s in points],
    )


def check_render(file):
    # Constant stereo source at 120 BPM. One tick equals 25 frames.
    with wave.open(str(file), "rb") as reader:
        assert reader.getparams()[:4] == (2, 2, 48_000, 96_000)
        frames = reader.readframes(96_000)
    for i, (left, right) in enumerate(struct.iter_unpack("<hh", frames)):
        tick = i / 25
        if tick < 19:
            db = 0
        elif tick < 961:
            db = -18 + 12 * (tick - 19) / (961 - 19)
        else:
            db = -6 if tick < 1921 else -12
        pan = -1 + tick / 960 if tick < 1920 else 1
        level = 8192 * 10 ** (db / 20)
        assert abs(left - level * min(1, 1 - pan)) <= 1, (i, left, db, pan)
        assert abs(right - level * min(1, 1 + pan)) <= 1, (i, right, db, pan)


def test(root):
    project = root / "Strings.sigproj"
    manifest = project / "project.json"
    file = root / "level.wav"
    with wave.open(str(file), "wb") as writer:
        writer.setparams((2, 2, 48_000, 96_000, "NONE", ""))
        writer.writeframes(struct.pack("<hh", 8192, 8192) * 96_000)

    def call(*args, **kwargs):
        return cli_json("--project", project, *args, **kwargs)

    cli_json("new", project)
    call("audio", "import", file, "--id", "strings", "--expected-revision", 0)
    schema = mcp(project, "schema")
    assert schema == cli_json("schema")
    assert schema["commands"]["automation.set"]["points"] == "automation_point[]"
    assert schema["automation"]["parameters"] == {"gain_db": [-120, 12], "pan": [-1, 1]}
    assert schema["automation"]["shapes"] == ["step", "linear"]
    assert "automation.set" in cli_text("help", "automation")

    before = manifest.read_bytes()
    gain = ("automation", "set", "strings", "gain_db", "19:-18", "961:-6:step", "1921:-12")
    assert call(*gain, "--dry-run", "--expected-revision", 1)["dry_run"]
    assert manifest.read_bytes() == before
    call(*gain, "--expected-revision", 1)
    call(*gain, "--expected-revision", 1, exit_code=3)
    pan = lane("pan", (0, -1, "linear"), (1920, 1, "step"))
    edit = dict(version=1, expected_revision=2, request_id="pan-take", commands=[pan])
    before = manifest.read_bytes()
    preview = mcp(project, "diff", edits=edit, limit=1)
    assert preview["total"] == 3 and preview["summary"]["automation_point"]["added"] == 2
    assert preview["items"][0]["after"] == dict(track="strings", parameter="pan", bypassed=False)
    assert manifest.read_bytes() == before
    assert mcp(project, "apply", **edit)["revision"] == 3
    assert mcp(project, "apply", ok=False, **edit)["error"]["code"] == "conflict"
    state = call("inspect")
    assert state == mcp(project, "inspect")
    assert state["automation"] == [
        dict(
            track="strings",
            parameter="gain_db",
            bypassed=False,
            points=3,
            first_tick=19,
            last_tick=1921,
        ),
        dict(
            track="strings", parameter="pan", bypassed=False, points=2, first_tick=0, last_tick=1920
        ),
    ]
    assert "curve" in cli_text("--project", project, "inspect")
    assert mcp(project, "history_list")["current"]["automation_lanes"] == 2
    page = call(
        "query",
        "automation",
        "--track",
        "strings",
        "--parameter",
        "gain_db",
        "--start-tick",
        19,
        "--end-tick",
        1921,
        "--fields",
        "tick,shape,index,value",
        "--limit",
        1,
        "--offset",
        1,
    )
    assert page == mcp(
        project,
        "query",
        kind="automation",
        track="strings",
        parameter="gain_db",
        start_tick=19,
        end_tick=1921,
        fields="tick,shape,index,value",
        limit=1,
        offset=1,
    )
    assert page["total"] == 2 and page["items"] == [dict(tick=961, shape="step", index=1, value=-6)]
    assert call("query", "automation", "--search", "PAN")["total"] == 2
    assert call("query", "automation", "--fields", "track_name", "--limit", 1)["items"][0][
        "track_name"
    ]
    call("query", "tracks", "--parameter", "gain_db", exit_code=2)
    call("query", "automation", "--parameter", "delay", exit_code=2)

    call("render", "--output", root / "automation.wav")
    check_render(root / "automation.wav")
    call("automation", "bypass", "strings", "pan", "on")
    assert call("diff", "undo")["total"] == 1
    call("automation", "set", "strings", "pan", "240:0.5", "1920:1")
    assert call("inspect")["automation"][1]["bypassed"]
    delta = call("diff", "undo")
    assert delta == mcp(project, "diff", undo=1)
    assert delta["summary"]["automation_point"] == dict(added=1, removed=1, updated=1, moved=0)
    assert [item["id"] for item in delta["items"]] == [
        "strings/pan@0",
        "strings/pan@240",
        "strings/pan@1920",
    ]
    assert delta["items"][-1]["before"]["shape"] == "linear"
    call("automation", "remove", "strings", "pan")
    assert call("query", "automation", "--parameter", "pan")["total"] == 0
    call("undo")
    assert call("query", "automation", "--parameter", "pan")["total"] == 2
    call("redo")

    # An invalid second command must never commit the first.
    saved = manifest.read_bytes()
    for bad in [
        dict(pan, points=[]),
        dict(pan, points=[None]),
        dict(pan, points=[dict(pan["points"][0], extra=0)]),
        dict(pan, points=[dict(pan["points"][0], tick="1")]),
        dict(pan, points=[dict(pan["points"][0], value=True)]),
        dict(pan, points=[dict(tick=0, value=0)]),
        lane("pan", (1, 0, "curve")),
        lane("pan", (0, 1.1, "linear")),
        lane("pan", (0, 0, "step"), (0, 1, "step")),
        lane("gain_db", (1, -120.1, "linear")),
        dict(pan, track="no-track"),
        dict(pan, parameter="level"),
        dict(pan, bypassed=1),
    ]:
        body = dict(
            version=1,
            commands=[dict(op="track.rename", id="strings", name="Should roll back"), bad],
        )
        error = call("apply", "--stdin", data=json.dumps(body).encode(), exit_code=2)["error"]
        assert "commands[1]" in error["message"], (bad, error)
        assert manifest.read_bytes() == saved
    for bad in ("17:", "a:-1", "12:nan", "1:2:step:3", "24:2:", "9999999999999999999999999:0"):
        call("automation", "set", "strings", "gain_db", bad, exit_code=2)
    assert manifest.read_bytes() == saved

    # Exercise the real MCP frame/manifest budgets and an incomplete last page.
    points = [dict(tick=i, shape="linear", value=(i % 9 - 4) / 4) for i in range(2048)]
    full = dict(pan, points=points)
    rev = call("inspect")["revision"]
    res = mcp(project, "apply", version=1, expected_revision=rev, commands=[full])
    page = mcp(
        project,
        "query",
        kind="automation",
        parameter="pan",
        offset=1999,
        limit=128,
        fields="tick,value,shape",
        expected_revision=res["revision"],
    )
    assert page["items"] == points[1999:] and not page["has_more"]
    last = mcp(project, "diff", undo=1, offset=2047, limit=2, expected_revision=res["revision"])
    assert last["total"] == 2049 and not last["has_more"]
    assert [item["before"]["tick"] for item in last["items"]] == [2046, 2047]
    saved = manifest.read_bytes()
    for cmds in [
        [dict(full, points=points + [dict(tick=2048, value=0, shape="step")])],
        [full] * 17,
    ]:
        error = mcp(project, "apply", ok=False, version=1, commands=cmds)["error"]
        assert error["code"] == "invalid" and "points" in error["message"], error
    assert manifest.read_bytes() == saved

    # Replace two points by one without uploading the other 2,046.
    patch = ("automation", "splice", "strings", "pan", "--start-tick", 1999, "--end-tick", 2001)
    call(*patch, "1999:-0.75:step", "--expected-revision", rev + 1)
    local = call(
        "query",
        "automation",
        "--parameter",
        "pan",
        "--start-tick",
        1998,
        "--end-tick",
        2002,
        "--fields",
        "tick,value,shape",
    )
    assert local["items"] == [
        points[1998],
        dict(tick=1999, value=-0.75, shape="step"),
        points[2001],
    ]
    call(*patch)
    remaining = call("query", "automation", "--parameter", "pan", "--limit", 1)
    assert remaining["total"] == 2046
    saved = manifest.read_bytes()
    call(*patch, "2001:0.5", exit_code=2)
    call(*patch, exit_code=2)
    call("automation", "splice", "strings", "pan", "0:1", exit_code=2)
    assert manifest.read_bytes() == saved

    last_tick = 1_000_000_000
    tail = dict(
        op="automation.splice",
        track="strings",
        parameter="pan",
        start_tick=last_tick,
        end_tick=last_tick + 1,
        points=[dict(tick=last_tick, value=0.25, shape="step")],
    )
    mcp(project, "apply", version=1, expected_revision=remaining["revision"], commands=[tail])
    end = mcp(
        project,
        "query",
        kind="automation",
        fields="tick,shape,value",
        start_tick=last_tick,
        end_tick=last_tick + 1,
    )
    assert end["items"] == tail["points"]
    mcp(project, "apply", version=1, commands=[dict(tail, points=[])])
    assert call("query", "automation", "--start-tick", last_tick)["total"] == 0


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="sig-automation-") as tmp:
        test(Path(tmp))
    print("Automation CLI, MCP, diff, rollback and sample-by-sample stereo render passed")
