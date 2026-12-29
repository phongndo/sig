"""Exercise mixed bars end to end against the frames of a fixed recording."""

import json
import tempfile
from pathlib import Path

from query import cli_json as cli
from query import cli_text, mcp
from tempo import impulse, wav


def change(tick, top, bottom):
    return dict(op="meter.set", tick=tick, numerator=top, denominator=bottom)


def check(root):
    song = root / "Pickup.sigproj"
    scope = ("--project", song)
    manifest = song / "project.json"
    cli("new", song)
    cli(*scope, "tempo", "60", "--tick", 1340)
    tape = root / "fixed.wav"
    impulse(tape, 240000)
    cli(*scope, "audio", "import", tape, "--expected-revision", 1)
    full = root / "original.wav"
    cli(*scope, "render", "--output", full, "--rate", 48000)
    original = wav(full, 240000)
    saved = manifest.read_bytes()
    # Bar 1 is a sixteenth pickup. Bar 2 has just 180 ticks of beat 7.
    # The last change lies beyond the audio but remains queryable and editable.
    request = dict(
        version=1,
        expected_revision=2,
        commands=[change(9060, 5, 16), change(240, 7, 8), change(3300, 3, 4)],
    )
    mcp(song, "apply", dry_run=True, **request)
    section = {"from": "2", "to": "3"}
    receipt = mcp(song, "render", output="preview.wav", edits=request, **section)
    # 120 BPM puts 25 frames in each tick, 60 BPM puts 50.
    assert receipt["frames"] == 125500, receipt
    excerpt = original[6000 * 4 : 131500 * 4]
    assert wav(song / "renders" / "preview.wav", 125500) == excerpt
    assert manifest.read_bytes() == saved

    mcp(song, "apply", **request)
    saved = manifest.read_bytes()
    assert mcp(song, "inspect")["meter_changes"] == 3
    assert "sig meter list" in cli_text(*scope, "inspect")
    assert cli(*scope, "inspect")["meter_changes"] == 3
    assert "bar" not in json.loads(saved)["project"]["meter_points"][0]
    rows = [
        (0, 1, 4, 4, 960, 3840, 0),
        (240, 2, 7, 8, 480, 3360, 6000),
        (3300, 3, 3, 4, 960, 2880, 131500),
        (9060, 5, 5, 16, 240, 1200, 419500),
    ]
    fields = "tick bar numerator denominator beat_ticks bar_ticks frame_48k".split()
    expected = [dict(zip(fields, row, strict=True)) for row in rows]
    page = cli(*scope, "meter", "list")
    assert page == mcp(song, "query", kind="meters")
    assert page["items"] == expected, page
    assert (
        mcp(song, "query", kind="meters", start_tick=240, end_tick=3300)["items"] == expected[1:2]
    )
    assert cli(*scope, "query", "meters", "--offset", 2, "--fields", "tick,bar", "--limit", 1)[
        "items"
    ] == [{"tick": 3300, "bar": 3}]
    mcp(song, "query", ok=False, kind="meters", search="bars")

    out = root / "bar.wav"
    cli(*scope, "render", "--from", 2, "--to", 3, "--output", out)
    assert wav(out, 125500) == excerpt
    last = {"from": "2:7:179", "to": "3"}
    assert mcp(song, "analyze", **last)["frames"] == 50
    for start in ("1:1:240", "1:2", "2:7:180", "2:8"):
        mcp(song, "analyze", ok=False, **{"from": start, "to": "3"})
    for bad in (
        change(0, 3, 4),
        change(1, 0, 8),
        change(1000000000, 3, 4),
        dict(op="meter.remove", tick=7),
    ):
        mcp(song, "apply", ok=False, version=1, commands=[dict(op="meter.remove", tick=240), bad])
    mcp(song, "apply", ok=False, **request)
    assert manifest.read_bytes() == saved

    cli(*scope, "meter", "2/4", "--tick", 240, "--dry-run")
    assert manifest.read_bytes() == saved
    cli(*scope, "meter", "2/4", "--tick", 240, "--expected-revision", 3)
    # Later marks get new bar numbers, never spurious diff operations.
    assert [r["bar"] for r in cli(*scope, "meter", "list")["items"]] == [1, 2, 4, 6]
    diff = cli(*scope, "diff", "undo")
    assert diff["total"] == 1 and diff["items"][0]["kind"] == "meter", diff
    assert diff["items"][0]["before"] == dict(tick=240, numerator=2, denominator=4)
    cli(*scope, "undo")
    assert cli(*scope, "meter", "list")["items"] == expected
    cli(*scope, "redo")
    cli(*scope, "meter", "remove", "--tick", 240)
    cli(*scope, "meter", "5/8", "--tick", 0)
    assert [r["bar"] for r in cli(*scope, "meter", "list")["items"]] == [1, 3, 5]
    final = root / "rebarred.wav"
    cli(*scope, "render", "--output", final)
    assert wav(final, 240000) == original


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="sig meters ") as folder:
        check(Path(folder))
    print(
        "Mixed meter edits, timed previews, shortened beats, history and recording alignment passed"
    )
