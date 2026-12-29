"""End-to-end CLI (JSON + human tabular) and MCP stdio tests for `sig query`."""

import json
import subprocess
import sys
import tempfile
from pathlib import Path

SIG = str(Path(sys.argv[1]).resolve())
BAR = 3840
META = {
    "io.modelcontextprotocol/protocolVersion": "2026-07-28",
    "io.modelcontextprotocol/clientCapabilities": {},
    "io.modelcontextprotocol/clientInfo": {"name": "sig-query-test", "version": "1"},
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


def main():
    with tempfile.TemporaryDirectory(prefix="sig-query-") as tmp:
        root = Path(tmp)
        proj = root / "Studio α.sigproj"
        cli_json("studio", proj)
        before_disk = (proj / "project.json").read_bytes()

        # 1. Capabilities and MCP tool discovery.
        assert "query" in cli_json("capabilities")["methods"]
        assert "query" in mcp(proj, "capabilities")["methods"]
        tools = {t["name"]: t["inputSchema"] for t in mcp_raw(proj, "tools/list")["tools"]}
        assert "sig_query" in tools and "kind" in tools["sig_query"]["required"]

        queries = cli_json("schema")["queries"]
        assert queries == mcp(proj, "schema")["queries"]
        assert set(queries) == set(tools["sig_query"]["properties"]["kind"]["enum"])
        for kind, spec in queries.items():
            assert spec["defaults"] == cli_json("--project", proj, "query", kind)["fields"]
            fields = ",".join(spec["fields"])
            page = cli_json("--project", proj, "query", kind, "--fields", fields, "--limit", 1)
            assert page == mcp(proj, "query", kind=kind, fields=fields, limit=1)
            if kind == "clips":
                assert page["items"][0]["audio"] is None
        page = cli_json("--project", proj, "inspect", "--offset", 100)
        assert not page["has_more"] and not page["returned"] and page["duration_ticks"] == 8 * BAR

        # 2. CLI --json and MCP sig_query parity.
        for kind, exp_total in (("tracks", 4), ("patterns", 7), ("samples", 8), ("clips", 14)):
            c = cli_json("--project", proj, "query", kind)
            m = mcp(proj, "query", kind=kind)
            assert c == m and c["kind"] == kind and c["total"] == exp_total
            assert c["returned"] == exp_total and not c["has_more"] and c["revision"] == 1

        # 3. Derived fields & strict projection (exact keys and column order).
        tr = cli_json("--project", proj, "query", "tracks", "--fields", "id,clips,gain_db,pan")
        assert tr == mcp(proj, "query", kind="tracks", fields="id,clips,gain_db,pan")
        assert tr["fields"] == ["id", "clips", "gain_db", "pan"]
        assert all(set(row) == {"id", "clips", "gain_db", "pan"} for row in tr["items"])
        assert {r["id"]: r["clips"] for r in tr["items"]} == {
            "kit": 4,
            "bass": 4,
            "chords": 2,
            "motif": 4,
        }

        pa = cli_json("--project", proj, "query", "patterns", "--fields", "id,clips,notes,length")
        assert {r["id"]: r["clips"] for r in pa["items"]}["main"] == 3

        sa = cli_json(
            "--project", proj, "query", "samples", "--fields", "id,notes,loop_start,loop_end"
        )
        assert {r["id"]: r["notes"] for r in sa["items"]}["pluck"] == 12
        assert {r["id"]: (r["loop_start"], r["loop_end"]) for r in sa["items"]}["keys"] == (
            19200,
            30448,
        )

        # 4. Case-insensitive search on ID and name.
        assert [
            r["id"]
            for r in cli_json("--project", proj, "query", "tracks", "--search", "PIANO")["items"]
        ] == ["chords"]
        assert [
            r["id"]
            for r in cli_json("--project", proj, "query", "patterns", "--search", "after")["items"]
        ] == ["air"]
        assert [
            r["id"]
            for r in cli_json("--project", proj, "query", "samples", "--search", "MALLET")["items"]
        ] == ["pluck"]
        assert [
            r["id"]
            for r in cli_json("--project", proj, "query", "clips", "--search", "AIR")["items"]
        ] == ["air-0", "air-4"]

        # 5. Clips filters: track, pattern, and half-open overlap [start_tick, end_tick).
        # air-0 spans [0, 15360), air-4 spans [15360, 30720), main-0 [0, 7680), main-2 [7680, 15360).
        ov = cli_json(
            "--project",
            proj,
            "query",
            "clips",
            "--start-tick",
            2 * BAR,
            "--end-tick",
            3 * BAR,
            "--fields",
            "id,tick,end_tick,length",
        )
        assert ov == mcp(
            proj,
            "query",
            kind="clips",
            start_tick=2 * BAR,
            end_tick=3 * BAR,
            fields="id,tick,end_tick,length",
        )
        ov_ids = {r["id"] for r in ov["items"]}
        assert "air-0" in ov_ids and "main-2" in ov_ids  # overlapping clips included
        assert "main-0" not in ov_ids and "air-4" not in ov_ids  # touching boundaries excluded
        assert all(r["end_tick"] == r["tick"] + r["length"] for r in ov["items"])

        kt = cli_json(
            "--project",
            proj,
            "query",
            "clips",
            "--track",
            "kit",
            "--pattern",
            "main",
            "--fields",
            "id,tick",
        )
        assert [r["id"] for r in kt["items"]] == ["main-0", "main-2", "main-4"]
        assert cli_json("--project", proj, "query", "clips", "--start-tick", 6 * BAR)["total"] == 4
        assert cli_json("--project", proj, "query", "clips", "--end-tick", BAR)["total"] == 3

        # 6. Notes filters: pattern, sample, start-tick/end-tick (note starts), search, cross-pattern.
        snare_all = cli_json(
            "--project",
            proj,
            "query",
            "notes",
            "--sample",
            "snare",
            "--fields",
            "pattern,id,tick,end_tick",
        )
        assert snare_all == mcp(
            proj, "query", kind="notes", sample="snare", fields="pattern,id,tick,end_tick"
        )
        assert {r["pattern"] for r in snare_all["items"]} == {"main", "fill"}
        # In `main`, snares are at steps 4, 12, 20, 28 -> ticks 960, 2880, 4800, 6720.
        snare_mid = cli_json(
            "--project",
            proj,
            "query",
            "notes",
            "--pattern",
            "main",
            "--sample",
            "snare",
            "--start-tick",
            960,
            "--end-tick",
            4800,
            "--fields",
            "id,tick,velocity",
        )
        assert [r["tick"] for r in snare_mid["items"]] == [960, 2880]  # 960 included, 4800 excluded
        first_id = snare_mid["items"][0]["id"]
        by_id = cli_json(
            "--project",
            proj,
            "query",
            "notes",
            "--pattern",
            "main",
            "--search",
            first_id.upper(),
            "--fields",
            "id",
        )
        assert any(r["id"] == first_id for r in by_id["items"])

        # 7. Deterministic pagination across all notes.
        all_notes = cli_json(
            "--project", proj, "query", "notes", "--limit", 512, "--fields", "pattern,id,tick"
        )
        paged, off = [], 0
        while True:
            page = cli_json(
                "--project",
                proj,
                "query",
                "notes",
                "--offset",
                off,
                "--limit",
                17,
                "--fields",
                "pattern,id,tick",
            )
            assert page == mcp(
                proj, "query", kind="notes", offset=off, limit=17, fields="pattern,id,tick"
            )
            assert page["total"] == all_notes["total"] and page["returned"] == len(page["items"])
            paged.extend(page["items"])
            if not page["has_more"]:
                break
            off += page["returned"]
        assert paged == all_notes["items"]
        empty_page = cli_json("--project", proj, "query", "notes", "--offset", 99999, "--limit", 10)
        assert (
            empty_page["items"] == [] and empty_page["returned"] == 0 and not empty_page["has_more"]
        )

        # 8. Compact human-readable tabular CLI output (default, projected, paginated, empty, UTF-8).
        tbl = cli_text(
            "--project",
            proj,
            "query",
            "notes",
            "--pattern",
            "call",
            "--fields",
            "id,tick,velocity",
            "--limit",
            2,
        )
        lines = tbl.splitlines()
        assert "Notes · revision 1 · 2/5 (offset 0, more)" in lines[0], lines
        assert lines[1].split() == ["ID", "TICK", "VELOCITY"]
        assert len(lines) == 4  # header + col headers + 2 rows
        none_out = cli_text("--project", proj, "query", "tracks", "--search", "nonexistent")
        assert "(no matches)" in none_out
        tr_txt = cli_text("--project", proj, "query", "tracks")
        assert "Tracks · revision 1 · 4/4" in tr_txt and "-7.0" in tr_txt and "0.00" in tr_txt

        # 9. Strict validation: bad kinds, bad fields, invalid filter combos, bad IDs/ranges/limits.
        cli_json("--project", proj, "query", exit_code=2)
        cli_json("--project", proj, "query", "notes", "extra", exit_code=2)
        bad_queries = [
            {"kind": "unknown"},
            {"kind": "tracks", "pattern": "main"},
            {"kind": "tracks", "track": "kit"},
            {"kind": "tracks", "sample": "kick"},
            {"kind": "tracks", "start_tick": 0},
            {"kind": "patterns", "track": "kit"},
            {"kind": "samples", "end_tick": 960},
            {"kind": "clips", "sample": "kick"},
            {"kind": "notes", "track": "kit"},
            {"kind": "notes", "pattern": "../bad"},
            {"kind": "notes", "pattern": "missing"},
            {"kind": "clips", "track": "missing"},
            {"kind": "notes", "sample": "missing"},
            {"kind": "notes", "start_tick": 960, "end_tick": 960},
            {"kind": "notes", "start_tick": 1920, "end_tick": 960},
            {"kind": "notes", "end_tick": 0},
            {"kind": "notes", "limit": 0},
            {"kind": "notes", "limit": 513},
            {"kind": "tracks", "fields": "id,velocity"},
            {"kind": "tracks", "fields": "id,id"},
            {"kind": "tracks", "fields": "id,"},
            {"kind": "tracks", "fields": ",id"},
            {"kind": "tracks", "search": "a\nb"},
            {"kind": "tracks", "search": "x" * 129},
        ]
        for q in bad_queries:
            mcp(proj, "query", ok=False, **q)
            cli_args = ["--project", proj, "query", q["kind"]]
            for k, v in q.items():
                if k == "kind":
                    continue
                cli_args.extend(["--" + k.replace("_", "-"), str(v)])
            cli_json(*cli_args, exit_code=2)

        # Read-only guarantee before mutation.
        assert (proj / "project.json").read_bytes() == before_disk

        # 10. Large note count (4000 notes) efficient windowing + UTF-8 track name alignment.
        cmds = [
            {"op": "track.rename", "id": "chords", "name": "Café Piano α"},
            {"op": "pattern.create", "id": "dense", "name": "Dense", "bars": 2},
        ]
        for i in range(4000):
            cmds.append(
                {
                    "op": "note.insert",
                    "pattern": "dense",
                    "id": f"d{i}",
                    "sample": "kick" if i % 2 == 0 else "hat",
                    "tick": (i * 3) % (2 * BAR),
                    "key": 60,
                    "velocity": 1 + (i % 127),
                }
            )
        cli_json(
            "--project",
            proj,
            "apply",
            "--stdin",
            data=json.dumps({"version": 1, "commands": cmds}).encode(),
        )
        big = cli_json(
            "--project",
            proj,
            "query",
            "notes",
            "--pattern",
            "dense",
            "--sample",
            "kick",
            "--start-tick",
            1000,
            "--end-tick",
            2000,
            "--fields",
            "id,tick,velocity",
            "--offset",
            10,
            "--limit",
            25,
        )
        assert big["returned"] == 25 and big["has_more"] and big["total"] > 35
        assert all(
            1000 <= r["tick"] < 2000 and set(r) == {"id", "tick", "velocity"} for r in big["items"]
        )
        utf8_tbl = cli_text("--project", proj, "query", "tracks", "--fields", "id,name,gain_db")
        assert "Café Piano α" in utf8_tbl

    print("Query CLI and MCP tests passed")


if __name__ == "__main__":
    main()
