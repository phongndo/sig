"""End-to-end CLI and MCP integration tests for mixer routing, `query routes`, undo/redo and migration."""

import json
import subprocess
import sys
import tempfile
from pathlib import Path

SIG = str(Path(sys.argv[1]).resolve())
META = {
    "io.modelcontextprotocol/protocolVersion": "2026-07-28",
    "io.modelcontextprotocol/clientCapabilities": {},
    "io.modelcontextprotocol/clientInfo": {"name": "sig-routing-test", "version": "1"},
}


def cli_json(*args, data=None, exit_code=0):
    p = subprocess.run(
        [SIG, *(str(a) for a in args), "--json"], input=data, capture_output=True, timeout=30
    )
    assert p.returncode == exit_code and p.stderr == b"", (args, p.returncode, p.stdout, p.stderr)
    obj = json.loads(p.stdout)
    assert obj["ok"] is (exit_code == 0), obj
    return obj


def cli_text(*args, exit_code=0):
    p = subprocess.run([SIG, *(str(a) for a in args)], capture_output=True, text=True, timeout=30)
    assert p.returncode == exit_code, (args, p.returncode, p.stdout, p.stderr)
    if exit_code == 0:
        assert p.stderr == "", p.stderr
    return p.stdout


def mcp_raw(project, method, **params):
    req = {"jsonrpc": "2.0", "id": 1, "method": method, "params": {"_meta": META, **params}}
    p = subprocess.run(
        [SIG, "mcp", "--project", str(project)],
        input=json.dumps(req).encode() + b"\n",
        capture_output=True,
        timeout=30,
        check=True,
    )
    assert p.stderr == b"", p.stderr
    return json.loads(p.stdout.splitlines()[0])["result"]


def mcp(project, name, ok=True, **args):
    res = mcp_raw(project, "tools/call", name="sig_" + name, arguments=args)
    body = res["structuredContent"]
    assert (
        res["isError"] is (not ok)
        and body["ok"] is ok
        and json.loads(res["content"][0]["text"]) == body
    ), res
    return body


def apply_cli(project, commands, exit_code=0, **extra):
    payload = {"version": 1, "commands": commands, **extra}
    return cli_json(
        "--project",
        project,
        "apply",
        "--stdin",
        data=json.dumps(payload).encode(),
        exit_code=exit_code,
    )


def apply_mcp(project, commands, ok=True, **extra):
    return mcp(project, "apply", ok=ok, version=1, commands=commands, **extra)


def query_both(project, **kwargs):
    cli_args = ["--project", project, "query", "routes"]
    for k, v in kwargs.items():
        cli_args.extend(["--" + k.replace("_", "-"), str(v)])
    c = cli_json(*cli_args)
    m = mcp(project, "query", kind="routes", **kwargs)
    assert c == m, (c, m)
    return c


def test_discovery_and_canonical_routing(root):
    proj = root / "Mixer.sigproj"
    cli_json("new", proj)

    # 1. MCP tools/list exposes "routes" in sig_query kind enum; schema exposes mixer ops.
    tools = {t["name"]: t["inputSchema"] for t in mcp_raw(proj, "tools/list")["tools"]}
    assert "routes" in tools["sig_query"]["properties"]["kind"]["enum"]
    ops = cli_json("schema")["commands"]
    assert {"mixer.route", "mixer.send", "mixer.remove_send"}.issubset(ops)
    assert ops == mcp(proj, "schema")["commands"]

    # 2. Explicit routes only: tracks with default master routing do not appear in query routes.
    apply_cli(
        proj,
        [
            {"op": "track.create", "id": "drums", "name": "Drums"},
            {"op": "track.create", "id": "bass", "name": "Bass"},
            {"op": "track.create", "id": "sub", "name": "Sub"},
            {"op": "track.create", "id": "bus", "name": "Mix Bus"},
            {"op": "track.create", "id": "reverb", "name": "Reverb"},
            {"op": "track.create", "id": "delay", "name": "Delay"},
        ],
    )
    empty = query_both(proj)
    assert empty["fields"] == ["source", "destination", "send", "gain_db"]
    assert (
        empty["total"] == 0
        and empty["returned"] == 0
        and empty["items"] == []
        and not empty["has_more"]
    )

    # 3. Canonical CLI apply + MCP sig_apply for main routes, sends, updates and independent replacements.
    apply_cli(
        proj,
        [
            {"op": "mixer.route", "track": "drums", "output": "bus"},
            {"op": "mixer.route", "track": "bass", "output": "bus"},
            {"op": "mixer.send", "track": "drums", "output": "reverb", "gain_db": -6.5},
            {"op": "mixer.send", "track": "drums", "output": "delay", "gain_db": -12.0},
            {"op": "mixer.send", "track": "bus", "output": "reverb", "gain_db": -18.0},
        ],
    )
    rev_after_cli = query_both(proj)["revision"]

    apply_mcp(
        proj,
        [
            {"op": "mixer.send", "track": "bass", "output": "delay", "gain_db": -9.5},
            {
                "op": "mixer.send",
                "track": "drums",
                "output": "reverb",
                "gain_db": -4.5,
            },  # update gain in place
            {
                "op": "mixer.route",
                "track": "bass",
                "output": "sub",
            },  # replace main without touching bass->delay send
            {"op": "mixer.route", "track": "sub", "output": "bus"},
        ],
        expected_revision=rev_after_cli,
    )

    expected = [
        {"source": "drums", "destination": "bus", "send": False, "gain_db": 0},
        {"source": "bass", "destination": "sub", "send": False, "gain_db": 0},
        {"source": "drums", "destination": "reverb", "send": True, "gain_db": -4.5},
        {"source": "drums", "destination": "delay", "send": True, "gain_db": -12},
        {"source": "bus", "destination": "reverb", "send": True, "gain_db": -18},
        {"source": "bass", "destination": "delay", "send": True, "gain_db": -9.5},
        {"source": "sub", "destination": "bus", "send": False, "gain_db": 0},
    ]

    before_disk = (proj / "project.json").read_bytes()

    # 4. Query routes: full default, --fields, --track (source), --search (source/dest), pagination, tabular CLI.
    full = query_both(proj)
    assert full["total"] == 7 and full["returned"] == 7 and not full["has_more"]
    assert full["items"] == expected
    # Default-master tracks (reverb, delay) have no implicit master routes.
    assert query_both(proj, track="reverb")["items"] == []
    assert query_both(proj, track="delay")["items"] == []

    # --track filters by source only (bus has 1 outgoing send, not the 2 incoming routes).
    drums_q = query_both(proj, track="drums")
    assert [r["destination"] for r in drums_q["items"]] == ["bus", "reverb", "delay"]
    bus_q = query_both(proj, track="bus")
    assert bus_q["items"] == [
        {"source": "bus", "destination": "reverb", "send": True, "gain_db": -18}
    ]

    # --fields strict projection and column order.
    proj_q = query_both(proj, fields="destination,gain_db,send")
    assert proj_q["fields"] == ["destination", "gain_db", "send"]
    assert all(list(row.keys()) == ["destination", "gain_db", "send"] for row in proj_q["items"])

    # --search matches source and destination case-insensitively.
    rev_q = query_both(proj, search="REVERB", fields="source,destination")
    assert rev_q["items"] == [
        {"source": "drums", "destination": "reverb"},
        {"source": "bus", "destination": "reverb"},
    ]
    sub_q = query_both(proj, search="SuB", fields="source,destination")
    assert sub_q["items"] == [
        {"source": "bass", "destination": "sub"},
        {"source": "sub", "destination": "bus"},
    ]
    # Combined --track + --search.
    comb_q = query_both(proj, track="drums", search="DEL", fields="source,destination,gain_db")
    assert comb_q["items"] == [{"source": "drums", "destination": "delay", "gain_db": -12}]

    # Deterministic pagination across pages of size 2.
    paged, off = [], 0
    while True:
        page = query_both(proj, offset=off, limit=2, fields="source,destination,send,gain_db")
        assert page["total"] == 7 and page["returned"] == len(page["items"])
        paged.extend(page["items"])
        if not page["has_more"]:
            break
        off += page["returned"]
    assert paged == expected
    past = query_both(proj, offset=99, limit=5)
    assert past["items"] == [] and past["returned"] == 0 and not past["has_more"]

    # Human-readable CLI tabular output.
    tbl = cli_text("--project", proj, "query", "routes", "--track", "drums")
    lines = tbl.splitlines()
    assert f"revision {full['revision']} · 3/3" in lines[0], lines
    assert lines[1].split() == ["SOURCE", "DESTINATION", "SEND", "GAIN_DB"]
    assert len(lines) == 5 and "-4.5" in tbl and "-12.0" in tbl
    assert "(no matches)" in cli_text("--project", proj, "query", "routes", "--track", "reverb")

    # 5. Strict validation on query routes (CLI exit 2 and MCP isError).
    bad_queries = [
        {"pattern": "p1"},
        {"sample": "s1"},
        {"start_tick": 0},
        {"end_tick": 960},
        {"track": "../bad"},
        {"track": "missing"},
        {"fields": "id"},
        {"fields": "track"},
        {"fields": "source,source"},
        {"fields": "source,"},
        {"search": "a\nb"},
        {"search": "x" * 129},
        {"limit": 0},
        {"limit": 513},
    ]
    for q in bad_queries:
        mcp(proj, "query", ok=False, kind="routes", **q)
        args = ["--project", proj, "query", "routes"]
        for k, v in q.items():
            args.extend(["--" + k.replace("_", "-"), str(v)])
        cli_json(*args, exit_code=2)

    # Read-only guarantee: project.json untouched by queries.
    assert (proj / "project.json").read_bytes() == before_disk

    # 6. Invalid routing edits rejected atomically without mutating routes or revision.
    rev_before_bad = full["revision"]
    bad_batches = [
        [{"op": "mixer.route", "track": "bus", "output": "drums"}],  # main cycle
        [{"op": "mixer.send", "track": "reverb", "output": "drums", "gain_db": -6}],  # send cycle
        [{"op": "mixer.send", "track": "drums", "output": "bus", "gain_db": -6}],  # dup main+send
        [{"op": "mixer.route", "track": "drums", "output": "reverb"}],  # dup send+main
        [{"op": "mixer.send", "track": "drums", "output": "sub", "gain_db": 0.5}],  # gain > 0
        [{"op": "mixer.send", "track": "drums", "output": "sub", "gain_db": -121}],  # gain < -120
        [{"op": "mixer.route", "track": "drums", "output": "drums"}],  # self route
        [
            {"op": "mixer.remove_send", "track": "drums", "output": "bus"}
        ],  # target is main, not send
        [{"op": "mixer.remove_send", "track": "drums", "output": "sub"}],  # missing send
    ]
    for cmds in bad_batches:
        apply_cli(proj, cmds, exit_code=2)
        apply_mcp(proj, cmds, ok=False)
    after_bad = query_both(proj)
    assert after_bad["revision"] == rev_before_bad and after_bad["items"] == expected

    # 7. Track removal safety: never silently lose sends or main routes.
    # Removing a track referenced as source, main destination, or send-only destination must fail.
    for protected in ("drums", "bus", "reverb", "delay", "sub"):
        apply_cli(proj, [{"op": "track.remove", "id": protected}], exit_code=2)
        apply_mcp(proj, [{"op": "track.remove", "id": protected}], ok=False)
    assert query_both(proj)["items"] == expected

    # Clearing a track's main route to master preserves its sends, and still blocks removal while sends exist.
    apply_cli(proj, [{"op": "mixer.route", "track": "drums", "output": ""}])
    assert [r["destination"] for r in query_both(proj, track="drums")["items"]] == [
        "reverb",
        "delay",
    ]
    apply_cli(proj, [{"op": "track.remove", "id": "drums"}], exit_code=2)
    assert [r["destination"] for r in query_both(proj, track="drums")["items"]] == [
        "reverb",
        "delay",
    ]

    # Explicit removal of all referencing sends + track removal in one atomic batch succeeds cleanly.
    apply_mcp(
        proj,
        [
            {"op": "mixer.remove_send", "track": "drums", "output": "delay"},
            {"op": "mixer.remove_send", "track": "bass", "output": "delay"},
            {"op": "track.remove", "id": "delay"},
        ],
    )
    after_del = query_both(proj)["items"]
    assert all(r["source"] != "delay" and r["destination"] != "delay" for r in after_del)
    assert len(after_del) == 4  # bass->sub, drums->reverb, bus->reverb, sub->bus

    # 8. Undo & redo (CLI and MCP sig_history) restore and reapply exact routes & sends.
    mcp(proj, "history", action="undo")  # restores delay + both delay sends
    restored_delay = query_both(proj)["items"]
    assert {
        "source": "drums",
        "destination": "delay",
        "send": True,
        "gain_db": -12,
    } in restored_delay
    assert {
        "source": "bass",
        "destination": "delay",
        "send": True,
        "gain_db": -9.5,
    } in restored_delay
    assert len(restored_delay) == 6

    cli_json("--project", proj, "undo")  # restores drums->bus main route
    assert query_both(proj)["items"] == expected

    cli_json("--project", proj, "undo")  # undoes MCP apply batch back to CLI apply batch
    assert len(query_both(proj)["items"]) == 5

    mcp(proj, "history", action="redo")  # reapplies MCP apply batch
    assert query_both(proj)["items"] == expected

    cli_json("--project", proj, "redo")  # reapplies drums->"" clear
    assert len(query_both(proj)["items"]) == 6

    cli_json("--project", proj, "redo")  # reapplies delay removal batch
    assert query_both(proj)["items"] == after_del


def test_migrated_legacy_manifests(root):
    legacy_cases = [
        (
            "v1",
            {
                "schema": 1,
                "revision": 2,
                "project": {
                    "name": "Legacy1",
                    "tempo_milli": 120000,
                    "tracks": [
                        {"id": "a", "name": "A", "gain_db": 0, "pan": 0},
                        {"id": "b", "name": "B", "gain_db": 0, "pan": 0},
                    ],
                    "patterns": [],
                    "clips": [],
                    "samples": [],
                },
                "undo": [
                    {
                        "project": {
                            "name": "Legacy1",
                            "tempo_milli": 120000,
                            "tracks": [{"id": "a", "name": "A", "gain_db": 0, "pan": 0}],
                            "patterns": [],
                            "clips": [],
                            "samples": [],
                        },
                        "origin": "cli",
                        "request_id": "",
                    }
                ],
                "redo": [],
                "origin": "cli",
                "request_id": "",
            },
        ),
        (
            "v2",
            {
                "schema": 2,
                "revision": 2,
                "project": {
                    "name": "Legacy2",
                    "tempo_milli": 120000,
                    "tracks": [
                        {
                            "id": "a",
                            "name": "A",
                            "gain_db": 0,
                            "pan": 0,
                            "muted": False,
                            "solo": False,
                        },
                        {
                            "id": "b",
                            "name": "B",
                            "gain_db": 0,
                            "pan": 0,
                            "muted": False,
                            "solo": False,
                        },
                    ],
                    "patterns": [],
                    "clips": [],
                    "samples": [],
                },
                "undo": [
                    {
                        "project": {
                            "name": "Legacy2",
                            "tempo_milli": 120000,
                            "tracks": [
                                {
                                    "id": "a",
                                    "name": "A",
                                    "gain_db": 0,
                                    "pan": 0,
                                    "muted": False,
                                    "solo": False,
                                }
                            ],
                            "patterns": [],
                            "clips": [],
                            "samples": [],
                        },
                        "origin": "cli",
                        "request_id": "",
                    }
                ],
                "redo": [],
                "origin": "cli",
                "request_id": "",
            },
        ),
        (
            "v3",
            {
                "schema": 3,
                "revision": 2,
                "project": {
                    "name": "Legacy3",
                    "tempo_milli": 120000,
                    "tracks": [
                        {
                            "id": "a",
                            "name": "A",
                            "gain_db": 0,
                            "pan": 0,
                            "muted": False,
                            "solo": False,
                        },
                        {
                            "id": "b",
                            "name": "B",
                            "gain_db": 0,
                            "pan": 0,
                            "muted": False,
                            "solo": False,
                        },
                    ],
                    "patterns": [{"id": "p", "name": "P", "length": 3840, "notes": []}],
                    "clips": [{"id": "c", "track": "a", "pattern": "p", "tick": 0}],
                    "samples": [],
                },
                "undo": [
                    {
                        "project": {
                            "name": "Legacy3",
                            "tempo_milli": 120000,
                            "tracks": [
                                {
                                    "id": "a",
                                    "name": "A",
                                    "gain_db": 0,
                                    "pan": 0,
                                    "muted": False,
                                    "solo": False,
                                }
                            ],
                            "patterns": [],
                            "clips": [],
                            "samples": [],
                        },
                        "origin": "cli",
                        "request_id": "",
                    }
                ],
                "redo": [],
                "origin": "cli",
                "request_id": "",
            },
        ),
        (
            "v4",
            {
                "schema": 4,
                "revision": 2,
                "project": {
                    "name": "Legacy4",
                    "tempo_milli": 120000,
                    "tracks": [
                        {
                            "id": "a",
                            "name": "A",
                            "gain_db": 0,
                            "pan": 0,
                            "muted": False,
                            "solo": False,
                        },
                        {
                            "id": "b",
                            "name": "B",
                            "gain_db": 0,
                            "pan": 0,
                            "muted": False,
                            "solo": False,
                        },
                    ],
                    "patterns": [],
                    "clips": [],
                    "samples": [],
                },
                "undo": [
                    {
                        "project": {
                            "name": "Legacy4",
                            "tempo_milli": 120000,
                            "tracks": [
                                {
                                    "id": "a",
                                    "name": "A",
                                    "gain_db": 0,
                                    "pan": 0,
                                    "muted": False,
                                    "solo": False,
                                }
                            ],
                            "patterns": [],
                            "clips": [],
                            "samples": [],
                        },
                        "origin": "cli",
                        "request_id": "",
                        "reuse": [],
                    }
                ],
                "redo": [],
                "origin": "cli",
                "request_id": "",
            },
        ),
        (
            "v5",
            {
                "schema": 5,
                "revision": 2,
                "project": {
                    "name": "Legacy5",
                    "tempo_milli": 120000,
                    "tracks": [
                        {
                            "id": "a",
                            "name": "A",
                            "gain_db": 0,
                            "pan": 0,
                            "muted": False,
                            "solo": False,
                        },
                        {
                            "id": "b",
                            "name": "B",
                            "gain_db": 0,
                            "pan": 0,
                            "muted": False,
                            "solo": False,
                        },
                    ],
                    "patterns": [],
                    "clips": [],
                    "samples": [],
                },
                "undo": [
                    {
                        "project": {
                            "name": "Legacy5",
                            "tempo_milli": 120000,
                            "tracks": [
                                {
                                    "id": "a",
                                    "name": "A",
                                    "gain_db": 0,
                                    "pan": 0,
                                    "muted": False,
                                    "solo": False,
                                }
                            ],
                            "patterns": [],
                            "clips": [],
                            "samples": [],
                        },
                        "origin": "cli",
                        "request_id": "",
                        "reuse": [],
                    }
                ],
                "redo": [],
                "origin": "cli",
                "request_id": "",
            },
        ),
    ]

    for tag, doc in legacy_cases:
        proj = root / f"Legacy-{tag}.sigproj"
        proj.mkdir()
        raw = json.dumps(doc, separators=(",", ":")).encode()
        (proj / "project.json").write_bytes(raw)

        # Read-only query routes succeeds with empty routes and does not mutate disk manifest.
        q = query_both(proj)
        assert q["revision"] == 2 and q["total"] == 0 and q["items"] == []
        assert (proj / "project.json").read_bytes() == raw

        # Adding a send upgrades disk manifest cleanly to schema 18 with routes on head + undo history.
        apply_cli(proj, [{"op": "mixer.send", "track": "a", "output": "b", "gain_db": -7.5}])
        upgraded = json.loads((proj / "project.json").read_text())
        assert upgraded["schema"] == 19
        assert upgraded["project"]["routes"] == [
            {"source": "a", "destination": "b", "gain_db": -7.5, "send": True}
        ]
        assert len(upgraded["undo"]) == 2
        assert all(entry["project"]["routes"] == [] for entry in upgraded["undo"])

        # Track removal still protects the newly added send on a migrated project.
        apply_cli(proj, [{"op": "track.remove", "id": "b"}], exit_code=2)
        assert len(query_both(proj)["items"]) == 1

        # Undo into pre-migration snapshot and redo back preserves send with zero loss.
        cli_json("--project", proj, "undo")
        assert query_both(proj)["items"] == []
        cli_json("--project", proj, "undo")  # reaches legacy undo entry (only track "a")
        assert len(cli_json("--project", proj, "query", "tracks")["items"]) == 1
        assert query_both(proj)["items"] == []

        mcp(proj, "history", action="redo")
        mcp(proj, "history", action="redo")
        assert query_both(proj)["items"] == [
            {"source": "a", "destination": "b", "send": True, "gain_db": -7.5}
        ]


def main():
    with tempfile.TemporaryDirectory(prefix="sig-routing-") as tmp:
        root = Path(tmp)
        test_discovery_and_canonical_routing(root)
        test_migrated_legacy_manifests(root)
    print("Routing CLI and MCP integration tests passed")


if __name__ == "__main__":
    main()
