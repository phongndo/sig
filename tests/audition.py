"""CLI and MCP stdio integration tests for pattern-scoped note.replace_sample
and non-mutating render/analyze auditioning."""

import json
import subprocess
import sys
import tempfile
import wave
from pathlib import Path

SIG = str(Path(sys.argv[1]).resolve())
RATE, REGION = 48_000, 2 * 3840  # 2 bars (~4.53s) covering main-0 and call-1
META = {
    "io.modelcontextprotocol/protocolVersion": "2026-07-28",
    "io.modelcontextprotocol/clientCapabilities": {},
    "io.modelcontextprotocol/clientInfo": {"name": "sig-audition-test", "version": "1"},
}


def cli(*args, exit_code=0):
    p = subprocess.run([SIG, *(str(a) for a in args), "--json"], capture_output=True, timeout=30)
    assert p.returncode == exit_code and p.stderr == b"", (args, p.returncode, p.stdout, p.stderr)
    obj = json.loads(p.stdout)
    assert obj["ok"] is (exit_code == 0), obj
    return obj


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


def wav_pcm(path, expected_frames):
    with wave.open(str(path), "rb") as w:
        assert w.getparams()[:5] == (2, 2, RATE, expected_frames, "NONE"), w.getparams()
        return w.readframes(expected_frames)


def meter(res):
    return (res["rate"], res["frames"], res["peak"], res["rms"], res["clipped_frames"])


def notes_of(project, pat):
    return cli("--project", project, "inspect", "--pattern", pat, "--limit", 512)["notes"]


def main():
    with tempfile.TemporaryDirectory(prefix="sig-audition-") as tmp:
        root = Path(tmp)
        p_cli, p_mcp = root / "cli" / "Afterglow.sigproj", root / "mcp" / "Afterglow.sigproj"
        p_cli.parent.mkdir()
        p_mcp.parent.mkdir()
        cli("studio", p_cli)
        cli("studio", p_mcp)

        # 1. Command and MCP tool discovery.
        schema = cli("schema")["commands"]
        assert schema == mcp(p_mcp, "schema")["commands"]
        assert schema["note.replace_sample"] == {
            "pattern": "string",
            "source": "string",
            "sample": "string",
        }
        tools = {
            t["name"]: t["inputSchema"]["properties"] for t in mcp_raw(p_mcp, "tools/list")["tools"]
        }
        assert "edits" in tools["sig_render"] and "edits" in tools["sig_analyze"]

        # 2. Unedited baseline over short region [0, 7680).
        base_wav = root / "base.wav"
        base_cli = cli(
            "--project",
            p_cli,
            "render",
            "--output",
            base_wav,
            "--start-tick",
            0,
            "--end-tick",
            REGION,
        )
        base_mcp = mcp(p_mcp, "render", output="base.wav", start_tick=0, end_tick=REGION)
        base_ana = mcp(p_mcp, "analyze", start_tick=0, end_tick=REGION)
        for r in (base_cli, base_mcp, base_ana):
            assert r["revision"] == 1 and not r.get("audition") and meter(r) == meter(base_cli)
        disk_cli = (p_cli / "project.json").read_bytes()
        disk_mcp = (p_mcp / "project.json").read_bytes()

        # A monitor is scoped to one call and resolved against the audition draft.
        kick = {"track": "kit", "sample": "kick"}
        snare = {"track": "kit", "sample": "snare"}
        assert "listen" in tools["sig_render"] and "listen" in tools["sig_analyze"]
        flags = ("--start-tick", 0, "--end-tick", REGION)
        isolated = cli("--project", p_cli, "analyze", "peaks", "--solo-lanes", "kit/kick", *flags)
        assert isolated["audition"] and 0 < isolated["peak"] and meter(isolated) != meter(base_cli)
        options = {"bus": "kit", "solo": [kick, snare], "mute": [snare]}
        heard = mcp(
            p_mcp, "render", output="isolated.wav", start_tick=0, end_tick=REGION, listen=options
        )
        out = root / "isolated.wav"
        exported = cli(
            "--project",
            p_cli,
            "render",
            "--output",
            out,
            "--listen-bus",
            "kit",
            "--solo-lanes",
            "kit/kick,kit/snare",
            "--mute-lanes",
            "kit/snare",
            *flags,
        )
        assert meter(isolated) == meter(heard) == meter(exported)
        assert out.read_bytes() == (p_mcp / "renders" / "isolated.wav").read_bytes()
        muted = mcp(p_mcp, "analyze", listen={"solo": [kick], "mute": [kick]})
        assert muted["peak"] == muted["rms"] == 0 and muted["audition"]
        proposal = {"version": 1, "commands": [{"op": "mixer.mute", "track": "kit", "value": True}]}
        assert mcp(p_mcp, "analyze", edits=proposal, listen=options)["peak"] == 0
        for invalid in (
            {},
            {"bus": "missing"},
            {"solo": []},
            {"solo": [kick, kick]},
            {"solo": [dict(kick, extra=True)]},
            {"mute": [{"track": "kit"}]},
            {"bus": None},
            {"solo": "kit/kick"},
            {"other": True},
        ):
            res = mcp(p_mcp, "render", ok=False, output="never.wav", listen=invalid)
            assert res["error"]["code"] == "invalid", res
        assert not (p_mcp / "renders" / "never.wav").exists()
        cli("--project", p_cli, "analyze", "peaks", "--solo-lanes", "kit", exit_code=2)
        cli("--project", p_cli, "inspect", "--listen-bus", "kit", exit_code=2)
        assert meter(mcp(p_mcp, "analyze", start_tick=0, end_tick=REGION)) == meter(base_cli)
        assert (p_cli / "project.json").read_bytes() == disk_cli
        assert (p_mcp / "project.json").read_bytes() == disk_mcp

        # 3. Non-mutating CLI & MCP audition (including reusing a dry_run envelope).
        edits_obj = {
            "version": 1,
            "expected_revision": 1,
            "dry_run": True,
            "commands": [
                {
                    "op": "note.replace_sample",
                    "pattern": "main",
                    "source": "snare",
                    "sample": "clap",
                },
                {
                    "op": "note.replace_sample",
                    "pattern": "call",
                    "source": "pluck",
                    "sample": "keys",
                },
                {"op": "mixer.mute", "track": "bass", "value": True},
            ],
        }
        edits_file = root / "edits.json"
        edits_file.write_text(json.dumps(edits_obj))
        aud_wav = root / "aud.wav"
        a_cr = cli(
            "--project",
            p_cli,
            "render",
            "--edits",
            edits_file,
            "--output",
            aud_wav,
            "--start-tick",
            0,
            "--end-tick",
            REGION,
        )
        a_ca = cli(
            "--project",
            p_cli,
            "analyze",
            "peaks",
            "--edits",
            edits_file,
            "--start-tick",
            0,
            "--end-tick",
            REGION,
        )
        a_mr = mcp(
            p_mcp, "render", output="aud.wav", start_tick=0, end_tick=REGION, edits=edits_obj
        )
        a_ma = mcp(p_mcp, "analyze", start_tick=0, end_tick=REGION, edits=edits_obj)
        for r in (a_cr, a_ca, a_mr, a_ma):
            assert r["revision"] == 1 and r.get("audition") is True and meter(r) == meter(a_cr)
        assert meter(a_cr) != meter(base_cli)
        aud_pcm = wav_pcm(aud_wav, a_cr["frames"])
        assert wav_pcm(p_mcp / "renders" / "aud.wav", a_mr["frames"]) == aud_pcm
        assert (p_cli / "project.json").read_bytes() == disk_cli and (
            p_mcp / "project.json"
        ).read_bytes() == disk_mcp
        assert (
            cli("--project", p_cli, "inspect")["revision"] == mcp(p_mcp, "inspect")["revision"] == 1
        )
        d_cli = json.loads(disk_cli)
        assert d_cli["revision"] == 1 and len(d_cli["undo"]) == 1 and len(d_cli["redo"]) == 0
        cli("--project", p_cli, "redo", exit_code=2)
        mcp(p_mcp, "history", ok=False, action="redo")

        # 4. Stale revision rejected with conflict before writing any WAV output.
        stale = {**edits_obj, "expected_revision": 99}
        stale_file = root / "stale.json"
        stale_file.write_text(json.dumps(stale))
        stale_wav = root / "stale.wav"
        assert (
            cli(
                "--project",
                p_cli,
                "render",
                "--edits",
                stale_file,
                "--output",
                stale_wav,
                exit_code=3,
            )["error"]["code"]
            == "conflict"
        )
        assert not stale_wav.exists()
        assert (
            cli("--project", p_cli, "analyze", "peaks", "--edits", stale_file, exit_code=3)[
                "error"
            ]["code"]
            == "conflict"
        )
        assert (
            mcp(p_mcp, "render", ok=False, output="stale1.wav", edits=stale)["error"]["code"]
            == "conflict"
        )
        assert (
            mcp(
                p_mcp,
                "render",
                ok=False,
                output="stale2.wav",
                expected_revision=99,
                edits=edits_obj,
            )["error"]["code"]
            == "conflict"
        )
        assert mcp(p_mcp, "analyze", ok=False, edits=stale)["error"]["code"] == "conflict"
        assert (
            not (p_mcp / "renders" / "stale1.wav").exists()
            and not (p_mcp / "renders" / "stale2.wav").exists()
        )

        # 5. Malformed proposals rejected without writing WAV or mutating project.
        cli("--project", p_cli, "inspect", "--edits", edits_file, exit_code=2)
        bad_json = root / "bad.json"
        bad_json.write_bytes(b"{")
        bad_wav = root / "bad.wav"
        cli("--project", p_cli, "render", "--edits", bad_json, "--output", bad_wav, exit_code=2)
        assert not bad_wav.exists()
        bad_proposals = [
            {"commands": [{"op": "mixer.mute", "track": "bass", "value": True}]},
            {"version": 1, "commands": []},
            {
                "version": 1,
                "extra": 1,
                "commands": [{"op": "mixer.mute", "track": "bass", "value": True}],
            },
            {"version": 1, "commands": [{"op": "unknown.op"}]},
            {
                "version": 1,
                "commands": [
                    {
                        "op": "note.replace_sample",
                        "pattern": "main",
                        "source": "snare",
                        "sample": "snare",
                    }
                ],
            },
            {
                "version": 1,
                "commands": [
                    {
                        "op": "note.replace_sample",
                        "pattern": "call",
                        "source": "kick",
                        "sample": "snare",
                    }
                ],
            },
        ]
        for i, prop in enumerate(bad_proposals):
            f = root / f"bad_{i}.json"
            f.write_text(json.dumps(prop))
            cli("--project", p_cli, "render", "--edits", f, "--output", bad_wav, exit_code=2)
            cli("--project", p_cli, "analyze", "peaks", "--edits", f, exit_code=2)
            mcp(p_mcp, "render", ok=False, output=f"bad{i}.wav", edits=prop)
            mcp(p_mcp, "analyze", ok=False, edits=prop)
            assert not bad_wav.exists() and not (p_mcp / "renders" / f"bad{i}.wav").exists()
        assert (p_cli / "project.json").read_bytes() == disk_cli and (
            p_mcp / "project.json"
        ).read_bytes() == disk_mcp

        # 6. Direct note.replace_sample validation, commit on CLI & MCP, and note preservation.
        for pat, src, dst in (
            ("main", "snare", "snare"),
            ("main", "snare", "missing"),
            ("main", "missing", "clap"),
            ("missing", "snare", "clap"),
            ("call", "kick", "snare"),
        ):
            cli("--project", p_cli, "note", "replace-sample", pat, src, dst, exit_code=2)
            mcp(
                p_mcp,
                "apply",
                ok=False,
                version=1,
                commands=[
                    {"op": "note.replace_sample", "pattern": pat, "source": src, "sample": dst}
                ],
            )

        orig_main, orig_fill = notes_of(p_cli, "main"), notes_of(p_cli, "fill")
        orig_call, orig_answer = notes_of(p_cli, "call"), notes_of(p_cli, "answer")
        cli("--project", p_cli, "note", "replace-sample", "main", "snare", "clap")
        cli("--project", p_cli, "note", "replace-sample", "call", "pluck", "keys")
        cli("--project", p_cli, "mixer", "mute", "bass", "on")
        for cmd in edits_obj["commands"]:
            mcp(p_mcp, "apply", version=1, commands=[cmd])

        assert cli("--project", p_cli, "inspect") == mcp(p_mcp, "inspect")
        new_main, new_call = notes_of(p_cli, "main"), notes_of(p_cli, "call")
        assert new_main == [
            {**n, "sample": "clap" if n["sample"] == "snare" else n["sample"]} for n in orig_main
        ]
        assert new_call == [{**n, "sample": "keys"} for n in orig_call]
        assert all(n["duration"] > 0 for n in new_call)
        assert notes_of(p_cli, "fill") == orig_fill and notes_of(p_cli, "answer") == orig_answer

        # 7. Committed render & analyze match audition bit-for-bit without audition flag.
        c_wav = root / "committed.wav"
        c_cr = cli(
            "--project", p_cli, "render", "--output", c_wav, "--start-tick", 0, "--end-tick", REGION
        )
        c_ca = cli("--project", p_cli, "analyze", "peaks", "--start-tick", 0, "--end-tick", REGION)
        c_mr = mcp(p_mcp, "render", output="committed.wav", start_tick=0, end_tick=REGION)
        c_ma = mcp(p_mcp, "analyze", start_tick=0, end_tick=REGION)
        for r in (c_cr, c_ca, c_mr, c_ma):
            assert r["revision"] == 4 and not r.get("audition") and meter(r) == meter(a_cr)
        assert (
            wav_pcm(c_wav, c_cr["frames"])
            == aud_pcm
            == wav_pcm(p_mcp / "renders" / "committed.wav", c_mr["frames"])
        )

        # 8. Undo/redo round-trip restores original and replaced samples identically.
        for action, exp_main, exp_call in (
            ("undo", orig_main, orig_call),
            ("redo", new_main, new_call),
        ):
            for _ in range(3):
                cli("--project", p_cli, action)
                mcp(p_mcp, "history", action=action)
            assert notes_of(p_cli, "main") == exp_main and notes_of(p_cli, "call") == exp_call
            assert cli("--project", p_cli, "inspect") == mcp(p_mcp, "inspect")

    print("Audition and note.replace_sample CLI/MCP tests passed")


if __name__ == "__main__":
    main()
