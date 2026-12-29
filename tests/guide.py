"""Tests for contextual CLI help (`sig help <cmd>`, `sig <cmd> --help`, `--json`)
and live schema derivation with zero manual drift."""

import json
import subprocess
import sys
import tempfile
from pathlib import Path

SIG = str(Path(sys.argv[1]).resolve())


def run_text(*args, exit_code=0):
    p = subprocess.run([SIG, *(str(a) for a in args)], capture_output=True, text=True, timeout=15)
    assert p.returncode == exit_code, (args, p.returncode, p.stdout, p.stderr)
    if exit_code == 0:
        assert p.stderr == "", p.stderr
    return p.stdout, p.stderr


def run_json(*args, exit_code=0):
    out, err = run_text(*args, "--json", exit_code=exit_code)
    assert err == "", err
    obj = json.loads(out)
    assert obj["ok"] is (exit_code == 0), obj
    return obj


def main():
    # 1. Existing --version smoke behavior unchanged; top-level --help / -h / help work.
    ver_out, _ = run_text("--version")
    assert ver_out.startswith("Sig ")
    ver_json = run_json("--version")
    assert ver_json["version"] and ver_json["help"] == ""

    top_text, _ = run_text("--help")
    for heading in ("Start:", "Inspect:", "Edit:", "Export:", "Serve:"):
        assert heading in top_text, (heading, top_text)
    assert run_text("-h")[0] == top_text and run_text("help")[0] == top_text

    top_json = run_json("--help")
    assert top_json == run_json("help") == run_json("-h")
    assert (
        top_json["version"] and top_json["help"] and top_json["schema_hint"] == "sig schema --json"
    )
    by_name = {c["name"]: c for c in top_json["commands"]}
    for required in (
        "new",
        "studio",
        "sketch",
        "fixture",
        "inspect",
        "query",
        "schema",
        "capabilities",
        "track",
        "mixer",
        "pattern",
        "sample",
        "note",
        "clip",
        "arrangement",
        "apply",
        "undo",
        "redo",
        "render",
        "export",
        "analyze",
        "midi",
        "mcp",
    ):
        assert required in by_name, required

    # 2. Every command supports both `sig help CMD` and `sig CMD --help` (human + --json).
    live_schema = run_json("schema")["commands"]
    for cmd in by_name:
        h1, _ = run_text("help", cmd)
        h2, _ = run_text(cmd, "--help")
        h3, _ = run_text(cmd, "-h")
        assert h1 == h2 == h3 and "Usage:" in h1 and "Examples:" in h1, (cmd, h1)
        assert "%!(" not in h1, (cmd, h1)

        j1 = run_json("help", cmd)
        j2 = run_json(cmd, "--help")
        assert j1 == j2 and j1["command"] == cmd and j1["usage"] and j1["examples"]
        assert j1["common_flags"] and j1["schema_hint"] == "sig schema --json"

    # 3. Specific topics: query, apply (with note.transform), render, export/stems, note.
    q = run_json("query", "--help")
    assert any("--fields" in f for f in q["flags"]) and any("--start-tick" in f for f in q["flags"])

    ap = run_json("help", "apply")
    assert any("note.transform" in ex for ex in ap["examples"])
    assert "note.transform" in run_text("help", "apply")[0]

    rn = run_json("render", "--help")
    assert any("--edits" in f for f in rn["flags"]) and any(
        "--start-tick" in f for f in rn["flags"]
    )

    # Alias `stems` and subcommand `export stems --help` resolve to `export`.
    ex = run_json("export", "--help")
    assert ex == run_json("export", "stems", "--help") == run_json("help", "stems")
    assert "stems" in ex["usage"]

    # Dotted canonical op names resolve cleanly (`note.transform` -> `note`, `project.tempo` -> `apply`).
    assert run_json("help", "note.transform")["command"] == "note"
    assert run_json("help", "project.tempo")["command"] == "apply"

    # --project before command still routes `--help` cleanly without touching disk.
    assert run_json("--project", "/nonexistent/Demo.sigproj", "render", "--help") == rn

    # 4. Zero manual drift: derived `operations` match live `sig schema --json` exactly.
    for cmd, prefix in (
        ("track", "track."),
        ("mixer", "mixer."),
        ("pattern", "pattern."),
        ("sample", "sample."),
        ("note", "note."),
        ("clip", "clip."),
        ("arrangement", "arrangement."),
    ):
        expected_ops = {op: fields for op, fields in live_schema.items() if op.startswith(prefix)}
        doc = run_json(cmd, "--help")
        assert doc["operations"] == expected_ops, (cmd, doc["operations"], expected_ops)
        txt = run_text(cmd, "--help")[0]
        for op, fields in expected_ops.items():
            signature = ", ".join(f"{name}: {kind}" for name, kind in sorted(fields.items()))
            assert f"{op:<20} {{{signature}}}" in txt, (cmd, op, txt)
    assert "note.transform" in run_json("note", "--help")["operations"]

    # 5. Execute the documented apply note.transform JSON example against a studio project.
    with tempfile.TemporaryDirectory(prefix="sig-guide-") as tmp:
        proj = Path(tmp) / "Afterglow.sigproj"
        run_json("studio", proj)
        ex = ap["examples"][0]
        payload = ex.split("'", 2)[1].encode()
        proc = subprocess.run(
            [SIG, "--project", str(proj), "apply", "--stdin", "--dry-run", "--json"],
            input=payload,
            capture_output=True,
            timeout=15,
        )
        assert proc.returncode == 0 and json.loads(proc.stdout)["ok"], (
            proc.returncode,
            proc.stdout,
            proc.stderr,
        )

    # 6. Unknown topic returns structured usage error (exit code 2).
    bad_out, bad_err = run_text("help", "nonexistent", exit_code=2)
    assert bad_out == "" and "unknown help topic" in bad_err
    bad_json = run_json("help", "nonexistent", exit_code=2)
    assert bad_json["error"]["code"] == "usage"
    assert run_json("nonexistent", "--help", exit_code=2)["error"]["code"] == "usage"

    print("Contextual CLI guide tests passed")


if __name__ == "__main__":
    main()
