"""A layout or theme is a user setting. It must survive piping without a project."""

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

sig = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(prefix="sig layout ") as tmp:
    home = Path(tmp) / "settings"
    env = dict(os.environ, SIG_CONFIG_HOME=str(home))

    def run(*args, body=b"", fail=False):
        p = subprocess.run(
            [sig, *args, "--json"], cwd=tmp, input=body, capture_output=True, env=env
        )
        assert (p.returncode != 0) == fail, (args, p.stdout, p.stderr)
        result = json.loads(p.stdout)
        if fail:
            assert not result["ok"]
        return result

    for family in ("theme", "workspace"):
        data = run(family, "list")
        assert data["ok"] and "Studio" in data["presets"]
        assert run(family, "show") == run(family, "show", "studio")
        assert not home.exists()
    assert run("theme", "use", "Fjord") == run("theme", "show", "fjord")
    saved = run("theme", "set", "playhead", "#f8aB30")
    assert saved["playhead"] == "#f8ab30" and saved["base"] == "fjord"
    assert run("theme", "set", "track7", "#172533")["tracks"][6] == "#172533"
    assert run("theme", "set", "sample2", "#aabbcc")["samples"][1] == "#aabbcc"
    active = (home / "theme.json").read_bytes()
    for bad in (b"{}", b'{"version":1,"bad":"#123456"}', b"_" * 16385):
        run("theme", "load", "-", body=bad, fail=True)
    run("theme", "set", "warn", "oops", fail=True)
    assert active == (home / "theme.json").read_bytes()
    assert run("theme", "load", "-", body=json.dumps(saved).encode()) == saved
    assert run("theme", "reset") == {"version": 1, "base": "studio"}

    mix = run("workspace", "show", "mix")
    assert run("workspace", "save", "drum-room", "-", body=json.dumps(mix).encode()) == mix
    assert run("workspace", "list")["custom"] == ["drum-room"]
    assert run("workspace", "use", "drum-room") == mix == run("workspace", "show")
    run("workspace", "save", "drum-room", "-", body=b"{}", fail=True)
    for name in ("../escape", "current", "mix", "a/b"):
        run("workspace", "save", name, "-", body=json.dumps(mix).encode(), fail=True)
    assert run("workspace", "show", "drum-room") == mix
    run("workspace", "remove", "drum-room")
    assert run("workspace", "show") == mix
    assert run("workspace", "reset") == run("workspace", "show", "Studio")
    assert not list(Path(tmp).rglob("*.sigproj"))
print("Theme, workspace, bounded stdin and settings isolation passed")
