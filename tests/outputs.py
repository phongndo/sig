"""Transactional multi-destination mixer routing and independent level checks."""

import json
import struct
import tempfile
import wave
from pathlib import Path

from mixer_cli import cli, tracks_by_id


def read(path):
    with wave.open(str(path), "rb") as reader:
        frames = reader.getnframes()
        assert reader.getparams()[:3] == (2, 2, 48000)
        return struct.unpack(f"<{2 * frames}h", reader.readframes(frames))


def main(tmp):
    project, pulse = tmp / "Paths.sigproj", tmp / "pulse.wav"
    cli("new", project)
    cli("fixture", pulse)
    p = ("--project", project)
    cli(*p, "sample", "import", pulse, "--id", "pulse")
    setup = tmp / "setup.json"
    setup.write_text(
        json.dumps(
            {
                "version": 1,
                "commands": [
                    *[dict(op="track.create", id=x, name=x) for x in ("src", "a", "b", "c")],
                    dict(op="mixer.set", track="src", gain_db=-12, pan=0),
                    dict(op="pattern.create", id="pat", name="Tap", bars=1),
                    dict(
                        op="note.insert",
                        id="n",
                        pattern="pat",
                        tick=0,
                        key=60,
                        velocity=127,
                        sample="pulse",
                    ),
                    dict(op="clip.insert", id="clip", track="src", pattern="pat", tick=0),
                ],
            }
        )
    )
    rev = cli(*p, "apply", setup)["revision"]
    file = project / "project.json"
    command = (*p, "mixer", "outputs")
    src = (*command, "src")

    def render(name):
        wav = tmp / f"{name}.wav"
        info = cli(*p, "render", "--output", wav, "--from", 1, "--to", "1:2")
        assert info["clipped_frames"] == 0 and info["peak"] > 0
        return read(wav)

    def check(result, *routes):
        assert result["track"] == "src"
        assert result["outputs"] == [
            dict(output=target, gain_db=gain, primary=i == 0)
            for i, (target, gain) in enumerate(routes)
        ]
        if not result["dry_run"]:
            state = tracks_by_id(project)["src"]
            assert state["output"] == routes[0][0]
            assert state["output_gain_db"] == routes[0][1]
            assert {s["output"]: s["gain_db"] for s in state["sends"]} == dict(routes[1:])
            tracks = cli(*p, "query", "tracks", "--fields", "id,output_gain_db")
            assert {x["id"]: x["output_gain_db"] for x in tracks["items"]}["src"] == routes[0][1]

    base = render("single")
    before = file.read_bytes()
    draft = cli(*src, "a,b", "--dry-run", "--expected-revision", rev)
    check(draft, ("a", 0), ("b", 0))
    assert draft["revision"] == rev and draft["dry_run"] and file.read_bytes() == before
    assigned = cli(*src, "a,b", "--expected-revision", rev)
    assert assigned["revision"] == rev + 1 and not assigned["dry_run"]
    check(assigned, ("a", 0), ("b", 0))
    both = render("double")
    assert max(abs(2 * x - y) for x, y in zip(base, both, strict=True)) <= 1

    unchanged = file.read_bytes()
    again = cli(*src, "a,b")
    assert again["commands"] == 0 and again["revision"] == rev + 1
    cli(*src, "a,b", "--expected-revision", rev, exit_code=3)
    for spec in (
        "a,a",
        "a:-1,a:-4",
        "src",
        "miss",
        "@master,@master",
        "a:",
        "a:1",
        "a:-121",
        "a:NaN",
        "a:Inf",
        "a:-1:b",
        "a,,b",
        ",a",
        "a,",
        "a, b",
    ):
        cli(*src, spec, exit_code=2)
    cli(*src, "a", "--gain", -6, exit_code=2)
    cli(*command, "unknown", "a", exit_code=2)
    for flags in ((), ("--dry-run",)):
        failure = cli(*command, "a", "b,src", *flags, exit_code=2)
        assert "cycle" in failure["error"]["message"]
    assert file.read_bytes() == unchanged
    cli(*p, "undo")
    assert render("undo") == base
    assert tracks_by_id(project)["src"]["sends"] == []

    # Promote a send, demote the previous primary, then bring back the master.
    cli(*p, "mixer", "send", "src", "b", "--gain", -9.5)
    check(cli(*src, "a:-3,b,c:-12"), ("a", -3), ("b", -9.5), ("c", -12))
    check(cli(*src, "b,a,c"), ("b", -9.5), ("a", -3), ("c", -12))
    check(cli(*src, "a,b,@master:-6,c"), ("@master", -6), ("a", -3), ("b", -9.5), ("c", -12))
    check(cli(*src, "@master"), ("@master", -6))
    attenuated = render("attenuated")
    assert max(abs(10 ** (-6 / 20) * x - y) for x, y in zip(base, attenuated, strict=True)) < 1
    stems = tmp / "feeds"
    cli(*p, "export", "stems", "--output", stems, "--tap", "pre-master", "--from", 1, "--to", "1:2")
    assert read(stems / "src.wav") == attenuated
    check(cli(*src, "b"), ("b", 0))
    assert render("new") == base
    text, _ = cli(*src, "b:-120,a", "--dry-run", machine=False)
    assert "Validated" in text and "-120" in text and "Send" in text

    check(cli(*src, "a:-4,c:-6"), ("a", -4), ("c", -6))
    pre_bus = render("pre-bus")
    cli(*p, "mixer", "bus", "src", "--id", "group")
    state = tracks_by_id(project)
    assert state["src"]["output"] == "group" and state["src"]["output_gain_db"] == -4
    assert state["src"]["sends"] == [dict(output="c", gain_db=-6)]
    assert state["group"]["output"] == "a" and state["group"]["output_gain_db"] == 0
    assert render("post-bus") == pre_bus


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="sig-outputs-") as directory:
        main(Path(directory))
    print("Multi-output mixer checks passed")
