"""End-to-end CLI tests for `sig mixer` (list, mute, solo, set, bus, output, send, remove-send)."""

import json
import subprocess
import sys
import tempfile
from pathlib import Path

SIG = str(Path(sys.argv[1]).resolve())


def cli(*args, machine=True, exit_code=0):
    cmd = [SIG, *(str(a) for a in args)]
    if machine:
        cmd.append("--json")
    p = subprocess.run(cmd, capture_output=True, text=True, timeout=20)
    assert p.returncode == exit_code, (cmd, p.returncode, p.stdout, p.stderr)
    if machine:
        assert p.stderr == "", p.stderr
        obj = json.loads(p.stdout)
        assert obj["ok"] is (exit_code == 0), obj
        return obj
    if exit_code == 0:
        assert p.stderr == "", p.stderr
    return p.stdout, p.stderr


def tracks_by_id(proj):
    return {t["id"]: t for t in cli("--project", proj, "mixer", "list")["tracks"]}


def main():
    with tempfile.TemporaryDirectory(prefix="sig-mixer-cli-") as tmp:
        proj = Path(tmp) / "Afterglow.sigproj"
        cli("studio", proj)
        cli("--project", proj, "track", "add", "bus", "--name", "Drum Bus")

        # 1. mixer list (JSON + human tabular).
        lst = cli("--project", proj, "mixer", "list")
        assert lst["revision"] == 2 and len(lst["tracks"]) == 5
        by_id = {t["id"]: t for t in lst["tracks"]}
        assert by_id["kit"]["output"] == "@master" and by_id["kit"]["sends"] == []
        assert by_id["chords"]["gain_db"] == -14 and by_id["chords"]["pan"] == -0.16

        txt, _ = cli("--project", proj, "mixer", "list", machine=False)
        assert "Mixer · Afterglow · revision 2 · 5 tracks" in txt
        assert "@master" in txt and "-14.0" in txt and "-0.16" in txt

        # 2. mixer mute / solo on|off with --expected-revision.
        assert (
            cli("--project", proj, "mixer", "mute", "bass", "on", "--expected-revision", "2")[
                "revision"
            ]
            == 3
        )
        assert cli("--project", proj, "mixer", "solo", "kit", "on")["revision"] == 4
        t = tracks_by_id(proj)
        assert t["bass"]["muted"] is True and t["kit"]["solo"] is True
        assert cli("--project", proj, "mixer", "mute", "bass", "off")["revision"] == 5
        assert cli("--project", proj, "mixer", "solo", "kit", "off")["revision"] == 6

        # 3. mixer set: --gain only preserves pan; --pan only preserves gain; both work together.
        assert cli("--project", proj, "mixer", "set", "chords", "--gain", "-3.5")["revision"] == 7
        t = tracks_by_id(proj)
        assert t["chords"]["gain_db"] == -3.5 and t["chords"]["pan"] == -0.16

        assert cli("--project", proj, "mixer", "set", "chords", "--pan", "0.25")["revision"] == 8
        t = tracks_by_id(proj)
        assert t["chords"]["gain_db"] == -3.5 and t["chords"]["pan"] == 0.25

        assert (
            cli(
                "--project",
                proj,
                "mixer",
                "set",
                "kit",
                "--gain",
                "-3",
                "--pan",
                "0.2",
                "--expected-revision",
                "8",
            )["revision"]
            == 9
        )
        t = tracks_by_id(proj)
        assert t["kit"]["gain_db"] == -3 and t["kit"]["pan"] == 0.2

        # Stale --expected-revision on single-field set returns exit 3 (conflict) without mutating.
        c = cli(
            "--project",
            proj,
            "mixer",
            "set",
            "kit",
            "--gain",
            "-1",
            "--expected-revision",
            "1",
            exit_code=3,
        )
        assert c["error"]["code"] == "conflict" and tracks_by_id(proj)["kit"]["gain_db"] == -3

        # 4. mixer output TRACK DEST and @master sentinel.
        assert cli("--project", proj, "mixer", "output", "kit", "bus")["revision"] == 10
        assert tracks_by_id(proj)["kit"]["output"] == "bus"
        # Cycle kit -> bus -> kit rejected cleanly by routing validator.
        cli("--project", proj, "mixer", "output", "bus", "kit", exit_code=2)
        assert cli("--project", proj, "mixer", "output", "kit", "@master")["revision"] == 11
        assert tracks_by_id(proj)["kit"]["output"] == "@master"

        # 5. mixer send (default -12 dB and explicit --gain -6) + mixer remove-send.
        assert cli("--project", proj, "mixer", "send", "motif", "bus")["revision"] == 12
        assert tracks_by_id(proj)["motif"]["sends"] == [{"output": "bus", "gain_db": -12}]
        assert (
            cli("--project", proj, "mixer", "send", "motif", "bus", "--gain", "-6")["revision"]
            == 13
        )
        assert tracks_by_id(proj)["motif"]["sends"] == [{"output": "bus", "gain_db": -6}]

        txt2, _ = cli("--project", proj, "mixer", "list", machine=False)
        assert "bus (-6.0)" in txt2

        assert cli("--project", proj, "mixer", "remove-send", "motif", "bus")["revision"] == 14
        assert tracks_by_id(proj)["motif"]["sends"] == []
        cli("--project", proj, "mixer", "remove-send", "motif", "bus", exit_code=2)  # unknown send

        # 6. Strict CLI validation (exit code 2).
        for bad in (
            ("mixer",),
            ("mixer", "bogus"),
            ("mixer", "list", "extra"),
            ("mixer", "list", "--expected-revision", "14"),
            ("mixer", "mute", "kit", "maybe"),
            ("mixer", "solo", "kit"),
            ("mixer", "set", "kit"),
            ("mixer", "set", "kit", "--gain", "nan"),
            ("mixer", "set", "kit", "--gain", "20"),
            ("mixer", "set", "kit", "--pan", "1.5"),
            ("mixer", "set", "missing", "--gain", "-3"),
            ("mixer", "output", "kit", "@unknown"),
            ("mixer", "output", "kit", "kit"),
            ("mixer", "send", "kit", "bus", "--gain", "3"),
            ("mixer", "send", "kit", "bus", "--pan", "0"),
            ("mixer", "remove-send", "kit"),
        ):
            cli("--project", proj, *bad, exit_code=2)

        # A bus goes in series before an existing main output, in one revision.
        api = ("--project", proj, "mixer")
        cli(*api, "send", "kit", "motif", "--gain", "-5")
        made = cli(
            *api, "bus", "kit", "--id", "drums", "--name", "Drum group", "--expected-revision", "15"
        )
        assert made["revision"] == 16 and made["commands"] == 2
        nested = cli(*api, "bus", "kit", "--id", "drums2")
        assert nested["revision"] == 17 and nested["commands"] == 3
        t = tracks_by_id(proj)
        assert t["kit"]["output"] == "drums2" and t["drums2"]["output"] == "drums"
        assert t["drums"]["name"] == "Drum group" and t["drums"]["output"] == "@master"
        assert t["drums2"]["gain_db"] == 0 and t["drums2"]["name"] == "drums2"
        assert t["kit"]["sends"] == [{"output": "motif", "gain_db": -5}]
        cli(*api, "bus", "kit", "--id", "x", "--expected-revision", "15", exit_code=3)
        for bad in (
            ("kit",),
            ("kit", "--id", "drums"),
            ("bad", "--id", "x"),
            ("kit", "--id", "x", "--pan", "0"),
            ("kit", "--id", "@master"),
        ):
            cli(*api, "bus", *bad, exit_code=2)
        assert cli(*api, "list")["revision"] == 17
        cli("--project", proj, "undo")
        t = tracks_by_id(proj)
        assert "drums2" not in t and t["kit"]["output"] == "drums"
        cli("--project", proj, "redo")
        assert tracks_by_id(proj)["kit"]["output"] == "drums2"

    print("Mixer CLI tests passed")


if __name__ == "__main__":
    main()
