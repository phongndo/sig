"""Exercise the installed sig process over real stdin/stdout pipes, without SDKs."""

import json
import subprocess
import sys
import tempfile
from pathlib import Path

SIG = str(Path(sys.argv[1]).resolve())
MODERN = "2026-07-28"
LEGACY = "2025-11-25"
PREFIX = "io.modelcontextprotocol/"
CLIENT = {"name": "sig-test", "version": "1"}
META = {
    PREFIX + "protocolVersion": MODERN,
    PREFIX + "clientCapabilities": {},
    PREFIX + "clientInfo": CLIENT,
}


def run(*args, data=b""):
    return subprocess.run(
        [SIG, *args], input=data, stdout=subprocess.PIPE, timeout=20, check=True
    ).stdout


def request(rid, method, **params):
    return {"jsonrpc": "2.0", "id": rid, "method": method, "params": params}


def modern(rid, method, **params):
    return request(rid, method, _meta=META, **params)


def tool(rid, tool_name, **args):
    return modern(rid, "tools/call", name="sig_" + tool_name, arguments=args)


def exchange(project, *frames, grants=()):
    payload = b"".join(
        (frame if isinstance(frame, bytes) else json.dumps(frame).encode()) + b"\n"
        for frame in frames
    )
    lines = run("mcp", "--project", project, *grants, data=payload).splitlines()
    # Raw frames here are malformed, so they have an unknown ID.
    ids = [
        None if isinstance(f, bytes) else f["id"]
        for f in frames
        if isinstance(f, bytes) or "id" in f
    ]
    replies = [json.loads(line) for line in lines]
    assert [r["id"] for r in replies] == ids, replies
    for reply in replies:
        assert reply["jsonrpc"] == "2.0"
        assert ("result" in reply) != ("error" in reply)
    return replies


def content(reply, ok=True):
    result = reply["result"]
    actual = result["structuredContent"]
    assert result["isError"] is not ok and actual["ok"] is ok, reply
    assert result["content"][0]["type"] == "text"
    assert json.loads(result["content"][0]["text"]) == actual
    return actual


def protocol(project):
    # Modern discovery is optional. Each request carries its own metadata.
    listing, discovery, caps = exchange(
        project,
        modern(0, "tools/list"),
        modern('a"b\nc', "server/discover"),
        modern(2, "tools/call", name="sig_capabilities"),
    )
    for reply in listing, discovery, caps:
        result = reply["result"]
        assert result["resultType"] == "complete"
        assert result["_meta"][PREFIX + "serverInfo"]["name"] == "sig"
    for reply in listing, discovery:
        assert reply["result"]["ttlMs"] >= 0
        assert reply["result"]["cacheScope"] == "private"
    assert MODERN in discovery["result"]["supportedVersions"]
    assert discovery["result"]["capabilities"] == {"tools": {}}
    tools = listing["result"]["tools"]
    assert {t["name"] for t in tools} == {
        "sig_capabilities",
        "sig_schema",
        "sig_inspect",
        "sig_query",
        "sig_apply",
        "sig_render",
        "sig_analyze",
        "sig_loudness",
        "sig_history",
        "sig_history_list",
        "sig_diff",
        "sig_midi_export",
        "sig_rack_save",
        "sig_rack_load",
    }
    assert all(t["inputSchema"]["type"] == "object" for t in tools)
    schemas = {t["name"]: t["inputSchema"] for t in tools}
    assert schemas["sig_loudness"] == schemas["sig_analyze"]
    readers = {t["name"]: t for t in tools if t["name"] in ("sig_query", "sig_inspect")}
    for reader in readers.values():
        assert reader["annotations"]["readOnlyHint"]
        assert reader["inputSchema"]["properties"]["limit"]["maximum"] == 512
        assert reader["outputSchema"]["type"] == "object"
    for item in tools:
        if item["name"] in ("sig_history_list", "sig_diff"):
            assert item["annotations"]["readOnlyHint"]
            assert item["outputSchema"]["type"] == "object"
    assert {"history_list", "diff"} <= set(content(caps)["methods"])

    # Bad envelopes retain a readable ID. Missing protocol fields are
    # rejected per request, even after a successful discovery.
    bad_method, bad_version, no_caps, retry = exchange(
        project,
        {"jsonrpc": "2.0", "id": "bad-method", "method": 7},
        {"jsonrpc": "1.0", "id": 0, "method": "tools/list"},
        request(1, "tools/list", _meta={PREFIX + "protocolVersion": MODERN}),
        request(
            2,
            "tools/list",
            _meta={PREFIX + "protocolVersion": MODERN, PREFIX + "clientCapabilities": {}},
        ),
    )
    assert bad_method["error"]["code"] == bad_version["error"]["code"] == -32600
    assert no_caps["error"]["code"] == -32602 and retry["result"]["tools"] == tools

    # Check legacy negotiation, including fallback, readiness and silent notifications.
    for offered in [LEGACY, "2025-06-18", "old"]:
        initialized, premature, ping, legacy_list, info = exchange(
            project,
            request(0, "initialize", clientInfo=CLIENT, protocolVersion=offered, capabilities={}),
            request(1, "tools/list"),
            {"jsonrpc": "2.0", "method": "notifications/initialized"},
            request(2, "ping"),
            request(3, "tools/list"),
            request(4, "tools/call", name="sig_capabilities"),
        )
        assert initialized["result"]["protocolVersion"] == (LEGACY if offered == "old" else offered)
        assert initialized["result"]["capabilities"] == {"tools": {}}
        assert premature["error"]["code"] == -32600
        assert ping["result"] == {}
        assert legacy_list["result"]["tools"] == tools
        assert content(info) == content(caps)

    # Framing recovers after an oversized line. Never execute a tool notification.
    replies = exchange(
        project,
        b" " * (2 << 20) + json.dumps(tool(9, "inspect")).encode(),
        b"{",
        b"[]",
        b"\xff",
        b'{"jsonrpc":"2.0","id":null,"method":"ping"}',
        request(1, "tools/list"),
        request(2, "server/discover", _meta={**META, PREFIX + "protocolVersion": "old"}),
        modern(3, "absent"),
        modern(4, "tools/list", cursor="invalid"),
        tool(5, "import", path="/etc/hosts"),
        modern(6, "tools/call", name="sig_inspect", arguments=[]),
        {
            "jsonrpc": "2.0",
            "method": "tools/call",
            "params": {"_meta": META, "name": "sig_history", "arguments": {"action": "undo"}},
        },
        modern(7, "tools/list"),
    )
    assert [r["error"]["code"] for r in replies[:-1]] == [
        -32600,
        -32700,
        -32600,
        -32700,
        -32600,
        -32602,
        -32022,
        -32601,
        -32602,
        -32602,
        -32602,
    ]
    assert replies[6]["error"]["data"]["supported"] == discovery["result"]["supportedVersions"]
    assert replies[-1]["result"]["tools"] == tools


def inspect(project, *args):
    return json.loads(run("inspect", "--project", project, "--json", *args))


def edits(project, other):
    before = inspect(project)
    batch = dict(
        version=1,
        request_id="edit-001",
        expected_revision=before["revision"],
        commands=[
            dict(op="track.create", id="drums", name='Room "Écho"'),
            dict(op="pattern.create", id="intro", name="Intro", bars=1),
            dict(op="clip.insert", id="first", track="drums", pattern="intro", tick=0),
            dict(
                op="note.insert",
                id="hit",
                pattern="intro",
                sample="kick",
                tick=120,
                key=60,
                velocity=100,
            ),
        ],
    )
    preview, absent, bad_target = exchange(
        project,
        tool(1, "diff", edits=batch, limit=2),
        tool(2, "diff", redo=1),
        tool(3, "diff", undo=1, edits=batch),
    )
    draft = content(preview)
    assert draft["after"]["request_id"] == "edit-001"
    assert draft["after"]["origin"] == "mcp" and draft["has_more"] and draft["total"] == 4
    content(absent, False)
    content(bad_target, False)
    schema, dry, no_change, applied, conflict, state, notes, render, stats = exchange(
        project,
        tool(1, "schema"),
        tool(2, "apply", dry_run=True, **batch),
        tool(3, "inspect"),
        tool(4, "apply", **batch),
        tool(5, "apply", **{**batch, "request_id": "stale"}),
        tool(6, "inspect"),
        tool(7, "inspect", pattern="intro", offset=0, limit=1),
        tool(8, "render", output="preview.wav", rate=44100),
        tool(9, "analyze", rate=44100),
    )
    assert "note.insert" in json.dumps(content(schema))
    content(dry)
    assert content(no_change) == before
    content(applied)
    content(conflict, ok=False)
    assert content(state) == inspect(project)
    assert content(state)["revision"] == before["revision"] + 1
    assert "hit" in json.dumps(content(notes))
    content(render)
    assert "rms" in json.dumps(content(stats))
    measured, denied = exchange(
        project,
        tool(10, "loudness", rate=44100),
        tool(11, "loudness", output="denied.wav"),
    )
    report = content(measured)
    assert report["true_peak"] >= report["peak"] > 0
    assert content(stats).items() <= report.items()
    content(denied, ok=False)
    assert not (project / "renders" / "denied.wav").exists()

    # Replay the same changes into an independent project and compare actual audio.
    run("apply", "--project", other, "--stdin", "--json", data=json.dumps(batch).encode())
    wav = other / "cli.wav"
    run("render", "--project", other, "--output", wav, "--rate", "44100")
    assert wav.read_bytes() == (project / "renders" / "preview.wav").read_bytes()
    cli_notes = inspect(other, "--pattern", "intro", "--limit", "1")
    mcp_notes = content(notes).copy()
    # Client attribution can differ even when musical edits are identical.
    for page in (cli_notes, mcp_notes):
        page.pop("origin", None)
    assert cli_notes == mcp_notes

    current = before["revision"] + 1
    stack, diff, old, stale_page = exchange(
        project,
        tool(1, "history_list", expected_revision=current),
        tool(2, "diff", undo=1, expected_revision=current),
        tool(3, "diff", edits=batch),
        tool(4, "diff", undo=1, offset=2, expected_revision=current - 1),
    )
    assert content(stack)["current"]["request_id"] == "edit-001"
    assert content(diff) == json.loads(run("diff", "undo", "--project", project, "--json"))
    assert content(old, False)["request_id"] == "edit-001"
    assert content(stale_page, False)["error"]["code"] == "conflict"
    rejected, bad, stale, undo, redo = exchange(
        project,
        tool(1, "render", output="../../escape.wav"),
        tool(2, "history", action="import"),
        tool(3, "history", action="undo", expected_revision=before["revision"]),
        tool(4, "history", action="undo"),
        tool(5, "history", action="redo"),
    )
    assert not (project.parent / "escape.wav").exists()
    for reply in rejected, bad, stale:
        content(reply, ok=False)
    content(undo)
    content(redo)
    assert inspect(project)["revision"] == before["revision"] + 3


def main():
    with tempfile.TemporaryDirectory(prefix="sig mcp ") as tmp:
        root = Path(tmp)
        sample = root / "sample.wav"
        run("fixture", sample)
        projects = [root / name / "Session.sigproj" for name in ("agent", "cli")]
        agent, cli = projects
        agent.parent.mkdir()
        cli.parent.mkdir()
        run("new", cli)
        run("sample", "import", sample, "--id", "kick", "--project", cli)
        (root / "link.wav").symlink_to(sample)
        listing, created, duplicate, escape, link, imported = exchange(
            agent,
            modern(1, "tools/list"),
            tool(2, "new", name="Session"),
            tool(3, "new", name="Overwrite"),
            tool(4, "import", path="../sample.wav", id="kick"),
            tool(5, "import", path="link.wav", id="kick"),
            tool(6, "import", path="sample.wav", id="kick", expected_revision=0),
            grants=("--allow-new", "--import-dir", root),
        )
        tools = [t["name"] for t in listing["result"]["tools"]]
        assert "sig_query" in tools and "sig_new" in tools and "sig_import" in tools
        assert "sig_audio_import" in tools
        assert "sig_midi_import" not in tools and len(tools) == len(set(tools))
        content(created)
        for failure in duplicate, escape, link:
            content(failure, ok=False)
        assert content(imported)["revision"] == 1
        assert inspect(cli) == inspect(agent)
        protocol(projects[0])
        edits(*projects)

        takes = root / "Takes.sigproj"
        run("new", takes)
        method = "audio_import"
        (unavailable,) = exchange(takes, tool(1, method, path="sample.wav", expected_revision=0))
        assert unavailable["error"]["code"] == -32602
        caps, missing, escaped, absolute, linked, other, stale, placed = exchange(
            takes,
            tool(1, "capabilities"),
            tool(2, method, path="sample.wav"),
            tool(3, method, path="../sample.wav", expected_revision=0),
            tool(4, method, path=str(sample), expected_revision=0),
            tool(5, method, path="link.wav", expected_revision=0),
            tool(6, method, path="unapproved.mp3", expected_revision=0),
            tool(7, method, path="sample.wav", expected_revision=1),
            tool(8, method, path="sample.wav", id="lead", start_tick=31, expected_revision=0),
            grants=("--import-dir", root),
        )
        assert method in content(caps)["methods"]
        assert content(missing, False)["error"]["code"] == "invalid"
        for failed in (escaped, absolute, linked, other):
            content(failed, False)
        assert content(stale, False)["error"]["code"] == "conflict"
        result = content(placed)
        assert result["revision"] == 1 and result["clip"] == "lead" and result["start_tick"] == 31
        assert list((takes / "assets").iterdir()) == [takes / "assets/lead.wav"]

        # A split changes the project page count. Trimming just the right
        # side changes its end without resizing the shared source pattern.
        end = result["frames"] * 3 // 4
        edited, first, second, rows = exchange(
            takes,
            tool(
                1,
                "apply",
                version=1,
                expected_revision=1,
                commands=[
                    dict(op="clip.split", id="lead", right_id="tail", frame=end // 2),
                    dict(op="clip.trim", id="tail", start_frame=end // 2, end_frame=end),
                    dict(op="clip.fade", id="tail", fade_in=0, fade_out=64),
                ],
            ),
            tool(2, "inspect", limit=1),
            tool(3, "inspect", limit=1, offset=1),
            tool(4, "query", kind="clips", fields="id,track_name,pattern_name,tick,end_tick,audio"),
        )
        assert content(edited)["revision"] == 2
        a, b = content(first), content(second)
        assert a["clip_count"] == 2 and a["returned"] == b["returned"] == 1
        assert a["has_more"] and not b["has_more"] and b["offset"] == 1
        clips = {r["id"]: r for r in content(rows)["items"]}
        tail = clips["tail"]
        assert a["duration_ticks"] == b["duration_ticks"] == tail["end_tick"]
        assert tail["audio"]["end_frame"] == end and tail["audio"]["fade_out"] == 64
        assert tail["audio"] in a["audio_clips"] + b["audio_clips"]
        assert tail["track_name"] == a["tracks"][0]["name"]
        assert tail["pattern_name"] == a["patterns"][0]["name"]

        invalid, before, moved, again = exchange(
            takes,
            tool(1, method, path="sample.wav", start_tick=0, start_frame=12, expected_revision=2),
            tool(2, method, path="sample.wav", id="dub", start_frame=-7, expected_revision=2),
            tool(
                3,
                "apply",
                version=1,
                expected_revision=3,
                commands=[dict(op="clip.align", id="dub", frame=47)],
            ),
            tool(4, "inspect"),
            grants=("--import-dir", root),
        )
        assert content(invalid, False)["error"]["code"] == "invalid"
        assert content(before)["source_start"] == 7 and content(before)["start_frame"] == 0
        assert content(moved)["revision"] == 4
        dub = next(c for c in content(again)["audio_clips"] if c["id"] == "dub")
        assert dub["start_frame"] == 7
        # Rate and project tempo determine the absolute frame of the integer tick.
        anchor = (dub["origin_tick"] * dub["rate"] + 960) // 1920
        assert anchor + dub["start_frame"] - dub["origin_frame"] == 47
        missing, layer, state = exchange(
            takes,
            tool(1, method, path="sample.wav", track="absent", id="voice", expected_revision=4),
            tool(2, method, path="sample.wav", track="lead", id="voice", expected_revision=4),
            tool(3, "inspect"),
            grants=("--import-dir", root),
        )
        assert content(missing, False)["error"]["code"] == "invalid"
        assert content(layer)["track"] == "lead" and content(layer)["commands"] == 6
        assert content(state)["tracks"] == content(again)["tracks"]
        assert content(state)["clips"][-1]["track"] == "lead"
    print("MCP stdio and CLI equivalence passed")


if __name__ == "__main__":
    main()
