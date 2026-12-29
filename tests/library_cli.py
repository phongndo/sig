"""Cross-project WAV transfers and the opt-in MCP sample library."""

import json
import os
import subprocess
import tempfile
from pathlib import Path
from unittest.mock import patch

from mcp.test import SIG, content, exchange, modern, tool


def cli(*args, code=0):
    result = subprocess.run(
        [SIG, *map(str, args), "--json"], capture_output=True, text=True, timeout=15
    )
    assert result.returncode == code and not result.stderr, (args, result)
    data = json.loads(result.stdout)
    assert data["ok"] == (code == 0), data
    return data


def exercise(tmp, library):
    src, dst = tmp / "Source.sigproj", tmp / "Destination.sigproj"
    for project in src, dst:
        cli("new", project)
    source, target = ("--project", src), ("--project", dst)
    assert cli("library", "list")["items"] == [] and not library.exists()
    bad = tmp / "bad.wav"
    bad.write_bytes(b"not a WAV")
    cli("library", "add", bad, code=2)
    assert not library.exists()
    sample = tmp / "Snare.wav"
    cli("fixture", sample, "--kind", "snare")
    raw = sample.read_bytes()
    assert cli("library", "add", sample)["path"] == sample.name
    cli("library", "add", sample, code=2)
    (library / "Hits").mkdir()
    cli(*source, "sample", "import", sample, "--id", "kit")
    before = (src / "project.json").read_bytes()
    cli(*source, "library", "save", "kit", "--expected-revision", 0, code=3)
    assert not (library / "kit.wav").exists()
    cli(*source, "library", "save", "kit", "--as", "Hits/Soft Snare.WAV", "--expected-revision", 1)
    assert (src / "project.json").read_bytes() == before
    assert (library / "Hits/Soft Snare.WAV").read_bytes() == raw
    page = cli("library", "list", "--search", "sNaRe", "--limit", 1)
    assert page["total"] == 2 and page["has_more"]
    assert page["items"] == [{"path": "Hits/Soft Snare.WAV", "bytes": len(raw)}]
    assert cli("library", "list", "--offset", 1)["items"][0]["path"] == sample.name
    cli("library", "list", "--limit", 513, code=2)
    cli("library", "add", sample, "--as", "../escape.wav", code=2)
    assert not (tmp / "escape.wav").exists()
    # Same-ID media from an abandoned take must not leak through a virtual lane.
    cli(*source, "sound", "add", "score", "--kind", "midi")
    (src / "assets" / "score.wav").write_bytes(raw)
    cli(*source, "library", "save", "score", code=2)
    assert not (library / "score.wav").exists()

    # Neither the default directory nor an unrelated import grant enables MCP use.
    for grants in [(), ("--import-dir", tmp)]:
        tools, caps, denied = exchange(
            dst,
            modern(1, "tools/list"),
            tool(2, "capabilities"),
            tool(3, "library_list"),
            grants=grants,
        )
        assert not any(t["name"].startswith("sig_library") for t in tools["result"]["tools"])
        assert "library_list" not in content(caps)["methods"]
        assert denied["error"]["code"] == -32602

    grants = ("--library-dir", library)
    with patch.dict(os.environ, {"SIG_SAMPLE_LIBRARY": str(tmp / "unrelated")}):
        tools, caps, listing, denied = exchange(
            dst,
            modern(1, "tools/list"),
            tool(2, "capabilities"),
            tool(3, "library_list", search="snare hits"),
            tool(4, "library_save", id="x"),
            grants=grants,
        )
    names = {t["name"] for t in tools["result"]["tools"]}
    assert {"sig_library_list", "sig_library_use"} <= names
    assert not names & {"sig_import", "sig_library_save", "sig_library_add", "sig_transport"}
    assert {"library_use", "library_list"} <= set(content(caps)["methods"])
    assert denied["error"]["code"] == -32602
    assert content(listing)["items"] == page["items"]
    before = (dst / "project.json").read_bytes()
    (library / ".hidden.wav").write_bytes(raw)
    (library / "bad.wav").write_bytes(b"not audio")
    paths = [
        "../Snare.wav",
        str(sample),
        "Hits/../Snare.wav",
        ".hidden.wav",
        "Hits\\Snare.wav",
        "bad.wav",
        "",
        "Snare.wav\0foo",
    ]
    if os.name != "nt":
        (library / "link.wav").symlink_to(sample)
        (library / "alias").symlink_to(tmp, target_is_directory=True)
        paths += ["link.wav", "alias/Snare.wav"]
        rejected = subprocess.run(
            [SIG, "mcp", "--project", dst, "--library-dir", library / "alias"],
            input=b"",
            capture_output=True,
            timeout=10,
        )
        assert rejected.returncode == 2 and b"library-dir" in rejected.stderr
    base = dict(id="new", path=sample.name, expected_revision=0)
    cases = [dict(base, path=path) for path in paths] + [
        dict(base, id="../oops"),
        dict(base, library_dir=str(tmp)),
        dict(base, expected_revision=0.0),
        dict(base, expected_revision=1),
        dict(id="new", path=sample.name),
        dict(id="new", expected_revision=0),
    ]
    replies = exchange(
        dst, *(tool(i, "library_use", **case) for i, case in enumerate(cases)), grants=grants
    )
    for r in replies:
        assert content(r, False)["error"]["code"] in ("invalid", "conflict")
    assert (dst / "project.json").read_bytes() == before
    assert not list((dst / "assets").iterdir())

    # MCP and CLI read and mutate one project, with one portable asset per ID.
    used, stale, query = exchange(
        dst,
        tool(1, "library_use", **base),
        tool(2, "library_use", **dict(base, id="again")),
        tool(3, "query", kind="samples"),
        grants=grants,
    )
    assert content(used)["revision"] == 1
    assert content(stale, False)["error"]["code"] == "conflict"
    assert content(query) == cli(*target, "query", "samples")
    assert cli(*target, "undo")["revision"] == 2
    assert cli(*target, "query", "samples")["total"] == 0
    assert (
        cli(*target, "library", "use", sample.name, "--id", "new", "--expected-revision", 2)[
            "revision"
        ]
        == 3
    )
    (library / sample.name).unlink()
    assert (dst / "assets/new.wav").read_bytes() == raw
    assert cli(*target, "inspect")["missing"] == []


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="sig-library-") as tmp:
        library = Path(tmp) / "Samples"
        with patch.dict(os.environ, {"SIG_SAMPLE_LIBRARY": str(library)}):
            exercise(Path(tmp), library)
    print("Sample library CLI and MCP checks passed")
