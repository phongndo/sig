"""Bounded revision feed over real process pipes and atomic saves."""

import hashlib
import json
import os
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

SIG = Path(sys.argv[1]).resolve()


def test(project):
    manifest = project / "project.json"
    base = [SIG, "--project", project]

    def run(*args, code=0, human=False, data=None):
        cmd = [*base, *map(str, args)]
        if not human:
            cmd.append("--json")
        p = subprocess.run(cmd, input=data, text=True, timeout=10, capture_output=True)
        assert p.returncode == code, (args, p.returncode, p.stdout, p.stderr)
        if human:
            return p.stdout, p.stderr
        assert p.stderr == ""
        rows = [json.loads(line) for line in p.stdout.splitlines()]
        assert rows and rows[-1]["ok"] == (code == 0), rows
        assert all(row["ok"] for row in rows[:-1])
        return rows

    def stream(limit=2, timeout_ms=5000):
        return subprocess.Popen(
            [*base, "watch", "--json", "--limit", str(limit), "--timeout-ms", str(timeout_ms)],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )

    def identity():
        return hashlib.sha256(manifest.read_bytes()).hexdigest()

    def replace(data):
        # Even a writer preserving timestamps must invalidate the old head.
        stamp = manifest.stat().st_mtime_ns
        tmp = project / "stage"
        tmp.write_bytes(data)
        os.utime(tmp, ns=(stamp, stamp))
        os.replace(tmp, manifest)

    assert run("watch", code=1)[0]["error"]["code"] == "project"
    subprocess.run([SIG, "new", project], check=True, capture_output=True, timeout=10)
    initial = manifest.read_bytes()
    (head,) = run("watch")
    assert head["event"] == "head" and head["revision"] == head["skipped"] == 0
    assert head["event_id"] == identity() and head["clips"] == 0 and "project" not in head
    assert head["meter"] == {"numerator": 4, "denominator": 4}
    assert run("--after", 0, "watch", "--help")[0]["command"] == "watch"
    assert run("watch", "--after", 1, code=3)[0]["revision"] == 0
    for args in (
        ("watch", "extra"),
        ("watch", "--limit", 0),
        ("watch", "--limit", 257),
        ("watch", "--after", -1),
        ("watch", "--after", 2**53),
        ("watch", "--after-id", identity()),
        ("watch", "--after", 0, "--after-id", "D" * 64),
        ("watch", "--timeout-ms", -1),
        ("watch", "--timeout-ms", 600001),
        ("watch", "--timeout-ms", 0, "--timeout-ms", 1),
        ("watch", "--expected-revision", 0),
        ("inspect", "--after", 0),
    ):
        assert run(*args, code=2)[0]["error"]["code"] == "usage"
    out, err = run("watch", "--timeout-ms", 0, human=True)
    assert out.startswith("r0 ") and err == ""
    out, err = run("watch", "--limit", 2, "--timeout-ms", 0, code=4, human=True)
    assert len(out.splitlines()) == 1 and "timed out" in err
    got, end = run("watch", "--limit", 2, "--timeout-ms", 120, code=4)
    assert got == head and end["error"]["code"] == "timeout" and end["revision"] == 0
    if os.name == "posix":
        import fcntl

        fd = os.open(project, os.O_RDONLY)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            assert run("watch") == [head]
        finally:
            os.close(fd)
    assert manifest.read_bytes() == initial
    with stream(timeout_ms=250) as w:
        assert json.loads(w.stdout.readline()) == head
        replace(initial)
        out, err = w.communicate(timeout=5)
        assert w.returncode == 4 and err == b"" and json.loads(out)["error"]["code"] == "timeout"

    def create(i):
        batch = dict(
            version=1,
            expected_revision=0,
            request_id=f"track-{i}",
            commands=[dict(op="track.create", id="room", name="Room")],
        )
        p = subprocess.run(
            [*base, "apply", "--stdin", "--json"],
            input=json.dumps(batch),
            text=True,
            capture_output=True,
            timeout=10,
        )
        assert p.returncode in (0, 3), (p.stdout, p.stderr)
        return p.returncode == 0

    with stream(3) as w:
        assert json.loads(w.stdout.readline()) == head
        with ThreadPoolExecutor(max_workers=4) as pool:
            results = list(pool.map(create, range(4)))
        assert sum(results) == 1
        first = json.loads(w.stdout.readline())
        assert first["origin"] == "cli" and first["request_id"] == f"track-{results.index(True)}"
        assert first["tracks"] == first["revision"] == 1 and first["event_id"] == identity()
        meta = {
            "io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientCapabilities": {},
            "io.modelcontextprotocol/clientInfo": {"name": "sig-watch", "version": "1"},
        }
        batch = dict(
            version=1,
            expected_revision=1,
            request_id="meter",
            commands=[dict(op="project.meter", numerator=7, denominator=8)],
        )
        params = dict(_meta=meta, name="sig_apply", arguments=batch)
        rpc = dict(jsonrpc="2.0", id=1, method="tools/call", params=params)
        p = subprocess.run(
            [*base, "mcp"],
            input=json.dumps(rpc) + "\n",
            timeout=10,
            text=True,
            capture_output=True,
            check=True,
        )
        assert not json.loads(p.stdout)["result"]["isError"], p.stdout
        out, err = w.communicate(timeout=10)
        assert w.returncode == 0 and err == b""
        second = json.loads(out)
        assert second["revision"] == 2 and second["event_id"] == identity()
        assert second["origin"] == "mcp" and second["request_id"] == "meter"
        assert second["meter"] == {"numerator": 7, "denominator": 8}

    # Both commits precede registration. No waiting for a third one.
    run("undo")
    run("redo")
    (event,) = run("watch", "--after", 2, "--after-id", second["event_id"], "--timeout-ms", 0)
    assert event["event"] == "change" and event["revision"] == 4 and event["skipped"] == 1
    assert event["undo_depth"] == 2 and event["redo_depth"] == 0
    out, err = run("watch", "--after", 2, human=True)
    assert out.startswith("r4 ") and "skipped 1" in out and err == ""
    assert run("watch", "--after", 4, "--timeout-ms", 0, code=4)[0]["revision"] == 4

    with stream() as w:
        assert json.loads(w.stdout.readline())["revision"] == 4
        w.stdout.close()
        run("tempo", 125)
        assert w.wait(timeout=3) != 0
    current = manifest.read_bytes()
    saved = identity()
    for data, code in (
        (current.replace(b'"Room"', b'"Zoom"', 1), 3),
        (initial, 3),
        (b"{", 1),
    ):
        with stream() as w:
            assert json.loads(w.stdout.readline())["revision"] == 5
            replace(data)
            out, err = w.communicate(timeout=10)
            assert w.returncode == code and err == b"" and not json.loads(out)["ok"]
        if code == 3:
            (failure,) = run("watch", "--after", 5, "--after-id", saved, "--timeout-ms", 0, code=3)
            assert failure["error"]["code"] == "conflict"
        else:
            # A caller-supplied digest cannot skip validation on the first read.
            (failure,) = run(
                "watch", "--after", 5, "--after-id", identity(), "--timeout-ms", 0, code=1
            )
            assert failure["error"]["code"] == "project"
        replace(current)
    assert identity() == saved


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as root:
        test(Path(root) / "Feed test.sigproj")
    print("Revision feed, writers, MCP, cursor, atomic replacement and disconnect passed")
