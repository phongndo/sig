"""Check live MCP playback through a framed mock desktop session."""

import os
import tempfile
from pathlib import Path

from mcp.test import content, exchange, modern, tool
from transport_cli import MockTransportServer, cli, mock_runtime


def exercise(project):
    cli("new", project)
    before = (project / "project.json").read_bytes()
    listing, caps, denied = exchange(
        project, modern(1, "tools/list"), tool(2, "capabilities"), tool(3, "transport", op="play")
    )
    assert "sig_transport" not in {t["name"] for t in listing["result"]["tools"]}
    assert "transport" not in content(caps)["methods"]
    assert denied["error"]["code"] == -32602
    grants = ("--transport",)
    listing, caps, offline = exchange(
        project,
        modern(1, "tools/list"),
        tool(2, "capabilities"),
        tool(3, "transport", op="status"),
        grants=grants,
    )
    names = {t["name"] for t in listing["result"]["tools"]}
    assert "sig_transport" in names and "transport" in content(caps)["methods"]
    assert not names & {"sig_import", "sig_midi_import", "sig_new", "sig_library_list"}
    assert content(offline, False)["error"]["code"] == "unavailable"

    with MockTransportServer(project, revision=7) as server:
        invalid = [
            {},
            {"op": "open"},
            {"op": "record"},
            {"op": "click", "enabled": 1},
            {"op": "click", "db": 1},
            {"op": "click", "db": -8.5},
            {"op": "status", "db": -12},
            {"op": "play", "project": "."},
            {"op": "play", "version": 1},
            {"op": "play", "expected_revision": 7.0},
            {"op": "seek", "tick": 1.5},
            {"op": "seek", "tick": 1000000001},
            {"op": "seek"},
            {"op": "loop", "start_tick": 100, "end_tick": 100},
            {"op": "stop", "tick": 0},
        ]
        for reply in exchange(
            project, *(tool(i, "transport", **q) for i, q in enumerate(invalid)), grants=grants
        ):
            assert content(reply, False)["error"]["code"] == "invalid"
        assert not server.received
        status, stale, play, seek, loop = exchange(
            project,
            tool(0, "transport", op="status"),
            tool(1, "transport", op="play", expected_revision=0),
            tool(2, "transport", op="play", expected_revision=7, request_id="test"),
            tool(3, "transport", op="seek", tick=960),
            tool(4, "transport", op="loop", start_tick=0, end_tick=3840),
            grants=grants,
        )
        assert content(status)["revision"] == 7
        assert content(stale, False)["error"]["code"] == "conflict"
        assert content(play)["request_id"] == "test" and content(play)["state"]["playing"]
        assert content(seek)["state"]["tick"] == 960
        assert content(loop)["state"] == cli("--project", project, "transport", "status")["state"]
        assert [r["op"] for r in server.received] == [
            "status",
            "play",
            "play",
            "seek",
            "loop",
            "status",
        ]
        on, stale, query, off = exchange(
            project,
            tool(0, "transport", op="click", enabled=True, db=-20, expected_revision=7),
            tool(1, "transport", op="click", db=-10, expected_revision=6),
            tool(2, "transport", op="click"),
            tool(3, "transport", op="click", enabled=False),
            grants=grants,
        )
        assert content(on)["state"]["click"] == {"enabled": True, "db": -20}
        assert content(stale, False)["error"]["code"] == "conflict"
        assert content(query)["state"] == content(on)["state"]
        assert content(off)["state"]["click"] == {"enabled": False, "db": -20}
        assert content(off)["state"] == cli("--project", project, "transport", "click")["state"]

        server.grid = {"beat_ticks": 240, "bar_ticks": 1200}
        server.bar = {"number": 2, "start_tick": 480, "end_tick": 1100}
        (mapped,) = exchange(project, tool(1, "transport", op="status"), grants=grants)
        state = content(mapped)["state"]
        assert state["bar"] == server.bar and state["grid"] == server.grid
        assert state == cli("--project", project, "transport", "status")["state"]
    assert (project / "project.json").read_bytes() == before


if __name__ == "__main__" and os.name != "nt":
    with tempfile.TemporaryDirectory(prefix="sig-mcp-") as tmp:
        with mock_runtime():
            exercise(Path(tmp) / "Transport.sigproj")
    print("MCP live transport grant and mock IPC checks passed")
