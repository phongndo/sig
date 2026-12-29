"""Independent WAV clock checks for tempo edits, queries and saved take anchors."""

import json
import struct
import tempfile
import wave
from pathlib import Path

from query import cli_json as cli
from query import cli_text, mcp


def wav(path, count):
    with wave.open(str(path), "rb") as reader:
        assert reader.getparams()[:4] == (2, 2, 48000, count), reader.getparams()
        return reader.readframes(count)


def impulse(path, count=24, rate=48000):
    data = bytearray(4 * count)
    for frame in range(0, count, 311):
        struct.pack_into("<hh", data, 4 * frame, 10000 + frame % 50, -5000)
    with wave.open(str(path), "wb") as out:
        out.setparams((2, 2, rate, count, "NONE", ""))
        out.writeframes(data)


def transactions(root):
    song = root / "Pivots.sigproj"
    cli("new", song)
    scope = ("--project", song)
    manifest = song / "project.json"
    sample = root / "hit.wav"
    impulse(sample)
    cli(*scope, "sample", "import", sample, "--id", "hit")
    ops = [
        dict(op="track.create", id="a", name="Click"),
        dict(op="pattern.create", id="p", name="Bar", bars=1),
        dict(op="clip.insert", id="c", track="a", pattern="p", tick=0),
    ]
    for i in range(4):
        ops.append(
            dict(
                op="note.insert",
                pattern="p",
                id=f"n{i}",
                tick=i * 960,
                key=60,
                velocity=127,
                sample="hit",
            )
        )
    ops.extend(
        [
            dict(op="tempo.set", tick=1920, tempo_milli=240000),
            dict(op="tempo.set", tick=960, tempo_milli=60000),
        ]
    )
    request = dict(version=1, commands=ops, expected_revision=1)
    saved = manifest.read_bytes()
    mcp(song, "apply", dry_run=True, **request)
    assert manifest.read_bytes() == saved
    mcp(song, "apply", **request)
    assert mcp(song, "inspect")["tempo_changes"] == 2
    saved = manifest.read_bytes()
    assert b"elapsed" not in saved
    mcp(song, "apply", ok=False, **request)
    for bad in [
        dict(op="tempo.set", tick=0, tempo_milli=60000),
        dict(op="tempo.set", tick=1, tempo_milli=1000),
        dict(op="tempo.remove", tick=4),
        dict(op="tempo.remove", tick=0),
    ]:
        mcp(song, "apply", ok=False, version=1, commands=[dict(op="tempo.remove", tick=960), bad])
    assert manifest.read_bytes() == saved
    rows = [
        dict(tick=0, tempo_milli=120000, frame_48k=0),
        dict(tick=960, tempo_milli=60000, frame_48k=24000),
        dict(tick=1920, tempo_milli=240000, frame_48k=72000),
    ]
    data = cli(*scope, "tempo", "list")
    assert data == mcp(song, "query", kind="tempos") and data["items"] == rows
    assert mcp(song, "query", kind="tempos", start_tick=960, end_tick=1920)["items"] == rows[1:2]
    assert cli(*scope, "query", "tempos", "--fields", "tick", "--offset", 1, "--limit", 1)[
        "items"
    ] == [{"tick": 960}]
    assert mcp(song, "query", kind="tempos", start_tick=1921)["total"] == 0
    assert "60.000" in cli_text(*scope, "tempo", "list")

    out = root / "onsets.wav"
    cli(*scope, "render", "--output", out, "--rate", 48000)
    samples = wav(out, 96000)
    attacks = [
        i
        for i, (left, right) in enumerate(struct.iter_unpack("<hh", samples))
        if (left, right) != (0, 0)
    ]
    assert attacks == [0, 24000, 72000, 84000], attacks[:10]
    limited = mcp(song, "render", output="beat.wav", start_tick=960, end_tick=1920)
    assert limited["frames"] == 48000
    assert wav(song / "renders" / "beat.wav", 48000) == samples[24000 * 4 : 72000 * 4]

    cli(*scope, "tempo", "123.456", "--tick", 960, "--dry-run")
    assert manifest.read_bytes() == saved
    cli(*scope, "tempo", "123.456", "--tick", 960, "--expected-revision", 2)
    diff = cli(*scope, "diff", "undo")
    assert diff["total"] == 1 and diff["items"][0]["id"] == "960", diff
    assert diff["items"][0]["before"] == dict(tick=960, tempo_milli=123456)
    tempo = cli(*scope, "tempo", "list")
    assert tempo["items"][1]["tempo_milli"] == 123456
    cli(*scope, "undo")
    assert cli(*scope, "tempo", "list")["items"] == rows
    cli(*scope, "redo")
    assert cli(*scope, "tempo", "list")["items"] == tempo["items"]
    cli(*scope, "tempo", "remove", "--tick", 960)
    cli(*scope, "tempo", "90")
    assert cli(*scope, "tempo", "list")["items"] == [
        dict(tick=0, tempo_milli=90000, frame_48k=0),
        dict(tick=1920, tempo_milli=240000, frame_48k=64000),
    ]


def take(root):
    song = root / "Take.sigproj"
    cli("new", song)
    scope = ("--project", song)
    sample = root / "tape.wav"
    impulse(sample, 96000)
    cli(*scope, "tempo", "60", "--tick", 1920)
    cli(
        *scope,
        "audio",
        "import",
        sample,
        "--id",
        "mic",
        "--start-tick",
        960,
        "--expected-revision",
        1,
    )
    cli(*scope, "render", "--output", root / "original.wav", "--rate", 48000)
    original = wav(root / "original.wav", 120000)
    cmds = [dict(op="clip.split", id="mic", right_id="next", frame=48000)]
    mcp(song, "apply", version=1, commands=cmds)
    assert mcp(song, "query", kind="clips", search="next")["items"][0]["tick"] == 2400
    # The split follows the recorded sound when moving the clock underneath it.
    cli(*scope, "tempo", "240", "--tick", 1920)
    assert cli(*scope, "query", "clips", "--search", "next")["items"][0]["tick"] == 3840
    cli(*scope, "render", "--output", root / "changed.wav", "--rate", 48000)
    assert wav(root / "changed.wav", 120000) == original
    assert any(original[24000 * 4 :]) and not any(original[: 24000 * 4])
    assert "elapsed" not in json.dumps(json.loads((song / "project.json").read_bytes()))


def frame_placement(root):
    song = root / "Placed.sigproj"
    cli("new", song)
    scope = ("--project", song)
    cli(*scope, "tempo", 20)
    cli(*scope, "tempo", 400, "--tick", 960)
    sample = root / "short.wav"
    load = (*scope, "audio", "import", sample, "--expected-revision")

    # A 48-frame pickup is shorter than a tick at song zero, but fits
    # six ticks here. Start one frame before the first fast tick ends.
    impulse(sample, 48)
    receipt = cli(*load, 2, "--start-frame", 144007)
    assert receipt["start_tick"] == 960 and receipt["start_frame"] == 144007
    out = root / "pickup.wav"
    cli(*scope, "render", "--output", out, "--rate", 48000)
    samples = wav(out, 144055)
    assert not any(samples[: 144007 * 4]) and any(samples[144007 * 4 : 144008 * 4])

    # Frame placement uses the file rate. Matching tick and frame
    # positions must produce identical nominal lengths and anchors.
    impulse(sample, 22050, 44100)
    cli(*load, 3, "--start-tick", 960)
    cli(*load, 4, "--start-frame", 132300)
    p = json.loads((song / "project.json").read_bytes())["project"]
    assert [pat["length"] for pat in p["patterns"]] == [6, 3200, 3200]
    assert [clip["tick"] for clip in p["clips"]] == [960, 960, 960]


def crossing_pickup(root):
    song = root / "Crossing.sigproj"
    cli("new", song)
    scope = ("--project", song)
    cli(*scope, "tempo", 20)
    cli(*scope, "tempo", 400, "--tick", 960)
    sample = root / "cross.wav"
    load = (*scope, "audio", "import", sample, "--expected-revision", 2, "--start-frame")
    # Frame 143999 is the final sample at 20 BPM. The next full tick
    # spans [144000, 144008), so the pickup needs at least nine frames.
    impulse(sample, 8)
    short = cli(*load, 143999, exit_code=2)
    assert "shorter than one tick" in short["error"]["message"]
    impulse(sample, 48)
    receipt = cli(*load, 143999)
    assert receipt["start_tick"] == 959 and receipt["start_frame"] == 143999
    out = root / "placed.wav"
    cli(*scope, "render", "--output", out, "--rate", 48000)
    data = wav(out, 144047)
    assert not any(data[: 143999 * 4]) and any(data[143999 * 4 : 144000 * 4])
    cli(*scope, "undo")
    cli(*scope, "tempo", "remove", "--tick", 960)
    last = 1_000_000_000 - 1
    cli(*scope, "tempo", 400, "--tick", last)
    pivot = last * 150
    edge = (*scope, "audio", "import", sample, "--expected-revision", 6, "--start-frame")
    impulse(sample, 9)
    late = cli(*edge, pivot, exit_code=2)
    assert "outside timeline" in late["error"]["message"]
    # No room for an unshifted nine-frame source at the final fast tick.
    short = cli(*edge, pivot - 1, exit_code=2)
    assert "shorter than one tick" in short["error"]["message"]
    impulse(sample, 8)
    assert cli(*edge, pivot)["start_tick"] == last


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="sig tempo ") as folder:
        transactions(Path(folder))
        take(Path(folder))
        frame_placement(Path(folder))
        crossing_pickup(Path(folder))
    print("Tempo maps, CLI and MCP edits, impulse positions and recording anchor checks passed")
