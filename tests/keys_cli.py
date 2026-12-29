"""Shortcut discovery, portability and preference safety through the real CLI."""

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path


def run(*args, code=0):
    result = subprocess.run(
        [sys.argv[1], "keys", *args, "--json"], timeout=10, capture_output=True, text=True
    )
    assert result.returncode == code and not result.stderr, (args, result)
    data = json.loads(result.stdout)
    assert data["ok"] == (code == 0), data
    return data.get("items", [])


with tempfile.TemporaryDirectory() as scratch:
    folder = Path(scratch) / "config"
    os.environ["SIG_CONFIG_HOME"] = str(folder)
    path = folder / "keys.json"
    defaults = {row["id"]: row for row in run("list")}
    assert defaults["view.settings"]["fixed"] and defaults["view.commands"]["fixed"]
    assert run("list", "LEGATO") == [defaults["notes.legato"]]
    assert not folder.exists()
    run("set", "unknown", "F6", code=2)
    run("set", "notes.legato", "Ctrl+Cmd+U", code=2)
    run("list", "--project", scratch, code=2)
    assert run("set", "notes.legato", "Ctrl+Shift+Y")[0]["chord"] == "Mod+Shift+Y"
    saved = path.read_bytes()
    assert json.loads(saved)["bindings"] == {"notes.legato": "Mod+Shift+Y"}
    run("set", "notes.reverse", "Cmd+Shift+Y", code=1)
    run("clear", "view.settings", code=1)
    run("set", "notes.reverse", "F1", code=1)
    assert path.read_bytes() == saved
    assert run("clear", "notes.legato")[0]["chord"] == ""
    run("set", "notes.reverse", "Mod+Shift+L")
    run("reset", "notes.legato", code=1)
    run("reset", "notes.reverse")
    assert run("reset", "notes.legato") == [defaults["notes.legato"]]
    path.write_bytes(b'{"version":9,"bindings":{}}')
    run("list", code=1)
    run("clear", "view.roll", code=1)
    assert json.loads(path.read_bytes())["version"] == 9
    assert run("reset") == list(defaults.values())
    if os.name != "nt":
        other = folder / "other"
        path.rename(other)
        path.symlink_to(other)
        run("reset", code=1)
        assert path.is_symlink() and other.is_file()
