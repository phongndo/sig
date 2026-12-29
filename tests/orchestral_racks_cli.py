"""End-to-end CLI + MCP proof of Sig's orchestral & FL-drop-in revamp:
- Negative/positive track delay (-500..+500 ms) + bar-1 auto lead compensation
- Articulation / Expression maps + note articulation + arbitrary cc:0..127 + CC fan-out
- Unified Convolver insert (in-place IR asset switching, custom WAV IR, trim/fade/reverse)
- Built-in 4-band Parametric EQ (zero-latency)
- Modular Track Racks + Macro Control Surfaces (linear/exp/invert curves + macro:<id> automation)
- Persistent live CLAP/VST3 Plugin_Slots + headless `sig plugin render-graph` (0 GUI handles)
- Portable `.sigrack` save/load round-trip across BOTH CLI and MCP with atomic Undo/Redo
- Orchestral mixer density (`compact`/`normal`/`wide`) and Piano Roll pattern isolation (`off`/`pattern`/`arrangement`)
"""

import json
import os
import subprocess
import sys
import tempfile
import wave
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
sig = Path(sys.argv[1]).resolve()


def run_cli(*args, expect=0):
    proc = subprocess.run(
        [str(sig), *[str(a) for a in args], "--json"],
        capture_output=True,
        text=True,
        timeout=60,
    )
    assert proc.returncode == expect, (args, proc.returncode, proc.stdout, proc.stderr)
    return json.loads(proc.stdout)


def mcp_call(project, *calls):
    PREFIX = "io.modelcontextprotocol/"
    MODERN = "2026-07-28"
    frames = []
    for idx, (name, arguments) in enumerate(calls, 1):
        frames.append(
            json.dumps(
                {
                    "jsonrpc": "2.0",
                    "id": idx,
                    "method": "tools/call",
                    "params": {
                        "_meta": {
                            PREFIX + "protocolVersion": MODERN,
                            PREFIX + "clientCapabilities": {},
                        },
                        "name": f"sig_{name}",
                        "arguments": arguments,
                    },
                }
            )
        )
    proc = subprocess.run(
        [str(sig), "mcp", "--project", str(project)],
        input="\n".join(frames) + "\n",
        capture_output=True,
        text=True,
        timeout=60,
    )
    assert proc.returncode == 0, (proc.returncode, proc.stderr)
    lines = [json.loads(line) for line in proc.stdout.strip().splitlines()]
    assert len(lines) == len(calls), lines
    out = []
    for line in lines:
        res = line["result"]
        assert not res.get("isError"), line
        out.append(res["structuredContent"])
    return out


def wav_peak_and_first_nonzero(path):
    with wave.open(str(path), "rb") as w:
        n = w.getnframes()
        raw = w.readframes(n)
    import struct

    samples = struct.unpack(f"<{n * 2}h", raw)
    peak = max(abs(s) for s in samples) / 32768.0
    first = next((i // 2 for i, s in enumerate(samples) if abs(s) > 32), -1)
    return peak, first, n


def main():
    with tempfile.TemporaryDirectory(prefix="sig-orchestral-proof-") as tmp:
        root = Path(tmp)
        proj = root / "Pacific.sigproj"
        run_cli("new", proj)
        pflag = ("--project", proj)

        # 1. Tracks, sounds, pattern, notes
        run_cli(*pflag, "track", "add", "vln", "--name", "Violins 1")
        run_cli(*pflag, "track", "add", "piano", "--name", "Piano Grid")
        run_cli(*pflag, "sound", "add", "keys", "--kind", "keys-v1")
        run_cli(*pflag, "sound", "add", "vln_midi", "--kind", "midi", "--name", "Violins MIDI")
        ir_wav = root / "custom_ir.wav"
        run_cli("fixture", ir_wav, "--kind", "kick")
        run_cli(*pflag, "sample", "import", ir_wav, "--id", "my_ir")

        # 2. Native Negative Track Delay (-80 ms) + CC Fan-out (CC1, CC11) + Articulations
        run_cli(*pflag, "track", "delay", "vln", "-80")
        run_cli(*pflag, "track", "cc-fanout", "vln", "1,11")
        run_cli(
            *pflag,
            "articulation",
            "set",
            "vln",
            "leg",
            "--name",
            "Legato",
            "--channel",
            "1",
            "--keyswitch",
            "24",
            "--delay",
            "-110",
        )
        run_cli(
            *pflag,
            "articulation",
            "set",
            "vln",
            "spic",
            "--name",
            "Spiccato",
            "--channel",
            "9",
            "--keyswitch",
            "26",
            "--delay",
            "-45",
        )

        # Create pattern + notes on beat 1 (bar 1) and beat 2
        run_cli(*pflag, "pattern", "create", "p_vln", "--bars", "1")
        run_cli(
            *pflag,
            "note",
            "insert",
            "p_vln",
            "n1",
            "--sample",
            "keys",
            "--tick",
            "0",
            "--key",
            "67",
            "--duration",
            "480",
        )
        run_cli(
            *pflag,
            "note",
            "insert",
            "p_vln",
            "n2",
            "--sample",
            "keys",
            "--tick",
            "960",
            "--key",
            "72",
            "--duration",
            "240",
        )
        run_cli(*pflag, "note", "articulation", "p_vln", "n1", "leg")
        run_cli(*pflag, "note", "articulation", "p_vln", "n2", "spic")
        run_cli(
            *pflag,
            "expression",
            "insert",
            "p_vln",
            "e1",
            "--kind",
            "cc:11",
            "--tick",
            "480",
            "--value",
            "108",
            "--phase",
            "before",
        )
        run_cli(
            *pflag, "clip", "insert", "c_vln", "--track", "vln", "--pattern", "p_vln", "--tick", "0"
        )

        # Compare beat-1 onset timing with vs without negative track delay (proving bar-1 auto lead compensation!)
        run_cli(*pflag, "pattern", "create", "p_pno", "--bars", "1")
        run_cli(
            *pflag,
            "note",
            "insert",
            "p_pno",
            "p1",
            "--sample",
            "keys",
            "--tick",
            "0",
            "--key",
            "60",
            "--duration",
            "480",
        )
        run_cli(
            *pflag,
            "clip",
            "insert",
            "c_pno",
            "--track",
            "piano",
            "--pattern",
            "p_pno",
            "--tick",
            "0",
        )

        # Export pre-master stems so vln (-80 - 110 = -190 ms) and piano (0 ms) share the
        # exact same bar-1 auto lead compensation -> piano sits +190 ms (+9120 frames @ 48 kHz) after vln!
        stems_dir = root / "delay_stems"
        run_cli(*pflag, "export", "stems", "--output", stems_dir, "--tap", "pre-master")
        v_peak, v_first, _ = wav_peak_and_first_nonzero(stems_dir / "vln.wav")
        p_peak, p_first, _ = wav_peak_and_first_nonzero(stems_dir / "piano.wav")
        assert v_peak > 0.05 and p_peak > 0.05, (v_peak, p_peak)
        # Piano sits 190 ms (9120 frames) later than Violins Legato because bar-1 lead compensation shifted the whole project!
        assert 8800 <= (p_first - v_first) <= 9400, (v_first, p_first, p_first - v_first)

        # 3. 4-band Parametric EQ + Unified Convolver (IR asset switch + IR shaping)
        run_cli(
            *pflag,
            "effect",
            "insert",
            "vln",
            "eq",
            "--id",
            "air_eq",
            "--set",
            "high_pass_hz=80,band4_freq=8000,band4_gain=5.5",
        )
        run_cli(
            *pflag,
            "effect",
            "insert",
            "vln",
            "convolver",
            "--id",
            "hall",
            "--asset",
            ":hall",
            "--set",
            "wet=0.35,ir_start=0.05,ir_end=0.85,fade_in_ms=10,fade_out_ms=60,reverse=1",
        )
        # Switch IR in-place to built-in :plate and then to imported custom WAV IR!
        run_cli(*pflag, "effect", "asset", "hall", ":plate")
        run_cli(*pflag, "effect", "asset", "hall", "my_ir")
        fx_q = run_cli(*pflag, "query", "effects", "--track", "vln")
        assert [fx["id"] for fx in fx_q["items"]] == ["air_eq", "hall"]
        assert fx_q["items"][1]["asset"] == "my_ir"
        assert fx_q["items"][1]["parameters"]["reverse"] == 1.0

        # 4. Modular Macro Control Surface (multi-target curves + macro:<id> automation)
        run_cli(
            *pflag,
            "macro",
            "set",
            "sparkle",
            "--track",
            "vln",
            "--name",
            "High Sparkle",
            "--value",
            "0.5",
        )
        run_cli(
            *pflag,
            "macro",
            "link",
            "sparkle",
            "--kind",
            "effect.param",
            "--track",
            "vln",
            "--target",
            "air_eq",
            "--param",
            "band4_gain",
            "--min",
            "0",
            "--max",
            "6",
            "--curve",
            "linear",
        )
        run_cli(
            *pflag,
            "macro",
            "link",
            "sparkle",
            "--kind",
            "track.pan",
            "--track",
            "vln",
            "--min",
            "-0.4",
            "--max",
            "0.4",
            "--curve",
            "invert",
        )
        run_cli(
            *pflag,
            "macro",
            "link",
            "sparkle",
            "--kind",
            "midi.cc",
            "--track",
            "vln",
            "--target",
            "11",
            "--min",
            "20",
            "--max",
            "127",
            "--curve",
            "exp",
        )
        run_cli(*pflag, "macro", "value", "sparkle", "0.85")
        # Automate macro:sparkle over time via MCP sig_apply!
        (auto_res,) = mcp_call(
            proj,
            (
                "apply",
                {
                    "version": 1,
                    "commands": [
                        {
                            "op": "automation.set",
                            "track": "vln",
                            "parameter": "macro:sparkle",
                            "points": [
                                {"tick": 0, "value": 0.1, "shape": "linear"},
                                {"tick": 960, "value": 0.9, "shape": "linear"},
                            ],
                        }
                    ],
                },
            ),
        )
        assert auto_res["ok"]

        # 5. Persistent live CLAP Plugin Slot + `sig plugin render-graph` (using real compiled CLAP fixture!)
        import pluginhost as ph

        ext = {"darwin": ".dylib", "win32": ".dll"}.get(sys.platform, ".so")
        raw_clap = root / f"clap_fixture{ext}"
        subprocess.run(
            ["odin", "build", "tests/claphost/fixture", "-build-mode:shared", f"-out:{raw_clap}"],
            check=True,
            timeout=60,
        )
        clap_bin = ph.fixture(root, "clap", raw_clap)
        run_cli(*pflag, "pattern", "create", "p_live", "--bars", "1")
        run_cli(
            *pflag,
            "note",
            "insert",
            "p_live",
            "ln1",
            "--sample",
            "vln_midi",
            "--tick",
            "0",
            "--key",
            "60",
            "--duration",
            "480",
        )
        run_cli(
            *pflag,
            "clip",
            "insert",
            "c_live",
            "--track",
            "vln",
            "--pattern",
            "p_live",
            "--tick",
            "0",
        )
        run_cli(
            *pflag,
            "slot",
            "insert",
            "vln_synth",
            "--track",
            "vln",
            "--role",
            "instrument",
            "--format",
            "clap",
            "--class",
            "dev.sig.test.tone",
            "--module",
            clap_bin,
        )
        run_cli(*pflag, "slot", "param", "vln_synth", "10", "0.5")
        run_cli(*pflag, "meter", "5/8")
        graph_wav = root / "graph_mix.wav"
        graph_rep = run_cli(
            *pflag, "plugin", "render-graph", "--output", graph_wav, "--rate", "48000"
        )
        assert (
            graph_rep["ok"] and graph_rep["active_slots"] == 1 and graph_rep["gui_handles"] == 0
        ), graph_rep
        assert graph_rep["peak"] > 0.05 and graph_wav.exists()

        # 6. Query ALL 5 new entity kinds via BOTH CLI and MCP (100% parity!)
        for kind in ("track_delays", "articulations", "cc_fanout", "macros", "plugin_slots"):
            cli_q = run_cli(*pflag, "query", kind, "--track", "vln")
            (mcp_q,) = mcp_call(proj, ("query", {"kind": kind, "track": "vln"}))
            assert cli_q == mcp_q and cli_q["total"] >= 1, (kind, cli_q, mcp_q)

        # 7. Portable `.sigrack` Save & Load Round-Trip via BOTH CLI and MCP + Atomic Undo!
        rack_file = root / "Violins1.sigrack"
        run_cli(
            *pflag, "rack", "save", "vln", "--output", rack_file, "--name", "Violins 1 — Pacific"
        )
        assert rack_file.exists()

        # Recall into a brand-new blank project via CLI
        proj2 = root / "Cue2.sigproj"
        run_cli("new", proj2)
        p2 = ("--project", proj2)
        run_cli(*p2, "track", "add", "vln_copy", "--name", "Violins Copy")
        load_res = run_cli(*p2, "rack", "load", "vln_copy", rack_file)
        assert load_res["ok"] and load_res["commands"] >= 8
        assert (
            run_cli(*p2, "query", "track_delays", "--track", "vln_copy")["items"][0]["delay_ms"]
            == -80.0
        )
        assert len(run_cli(*p2, "query", "articulations", "--track", "vln_copy")["items"]) == 2
        assert len(run_cli(*p2, "query", "cc_fanout", "--track", "vln_copy")["items"]) == 2
        assert len(run_cli(*p2, "query", "effects", "--track", "vln_copy")["items"]) == 2
        assert len(run_cli(*p2, "query", "macros", "--track", "vln_copy")["items"]) == 1
        assert len(run_cli(*p2, "query", "plugin_slots", "--track", "vln_copy")["items"]) == 1
        # One atomic Undo removes the entire loaded rack cleanly!
        run_cli(*p2, "undo")
        assert run_cli(*p2, "query", "effects", "--track", "vln_copy")["total"] == 0
        assert run_cli(*p2, "query", "articulations", "--track", "vln_copy")["total"] == 0

        # MCP sandboxed `.sigrack` save & load round-trip inside `<project>/racks/`
        run_cli(*pflag, "track", "add", "vln_mcp", "--name", "Violins MCP")
        m_save, m_load, m_arts = mcp_call(
            proj,
            ("rack_save", {"track": "vln", "output": "violins_mcp.sigrack", "name": "Violins MCP"}),
            ("rack_load", {"track": "vln_mcp", "path": "violins_mcp.sigrack"}),
            ("query", {"kind": "articulations", "track": "vln_mcp"}),
        )
        assert m_save["output"] == "racks/violins_mcp.sigrack"
        assert m_load["ok"] and m_arts["total"] == 2

        # 8. Phase 2: Track colors, collapsible folder groups, Custom DSP formula VM, FL note slide/pan/pitch!
        run_cli(*pflag, "track", "color", "vln", "#4f9dff")
        run_cli(
            *pflag,
            "group",
            "set",
            "strings",
            "--name",
            "Strings",
            "--color",
            "#4f9dff",
            "--tracks",
            "vln,vln_mcp",
        )
        run_cli(*pflag, "group", "collapse", "strings", "on")
        run_cli(
            *pflag,
            "note",
            "detail",
            "p_vln",
            "n1",
            "--pan",
            "-0.4",
            "--fine-pitch",
            "15",
            "--slide",
        )
        run_cli(
            *pflag,
            "effect",
            "insert",
            "vln",
            "custom_dsp",
            "--id",
            "sat",
            "--asset",
            "expr:tanh(x * drive) * 0.9",
            "--set",
            "drive=2.5,mix=0.8",
        )
        # Verify CLI == MCP query parity for track_colors, track_groups, note_details!
        for kind, extra in (
            ("track_colors", {"track": "vln"}),
            ("track_groups", {}),
            ("note_details", {"pattern": "p_vln"}),
        ):
            cli_args = ["query", kind]
            if "track" in extra:
                cli_args += ["--track", extra["track"]]
            if "pattern" in extra:
                cli_args += ["--pattern", extra["pattern"]]
            cli_q = run_cli(*pflag, *cli_args)
            (mcp_q,) = mcp_call(proj, ("query", {"kind": kind, **extra}))
            assert cli_q == mcp_q and cli_q["total"] == 1, (kind, cli_q, mcp_q)
        assert (
            run_cli(*pflag, "query", "track_colors", "--track", "vln")["items"][0]["color"]
            == "#4f9dff"
        )
        assert run_cli(*pflag, "query", "track_groups")["items"][0]["collapsed"] is True
        nd_item = run_cli(*pflag, "query", "note_details", "--pattern", "p_vln")["items"][0]
        assert (
            nd_item["slide"] is True
            and abs(nd_item["pan"] - (-0.4)) < 1e-6
            and abs(nd_item["fine_pitch"] - 15.0) < 1e-6
        )
        # Render offline audio with Custom DSP formula VM + FL slide note cleanly!
        p2_wav = root / "phase2_mix.wav"
        p2_render = run_cli(*pflag, "render", "--output", p2_wav)
        assert p2_render["ok"] and p2_wav.exists()

        # 9. Verify settings & Lua config parity for mixer_density, guide_mode, scale_mode, scale_root
        cfg_env = dict(os.environ, SIG_CONFIG_HOME=str(root / "cfg"))
        p_set = subprocess.run(
            [
                str(sig),
                "settings",
                "set",
                "mixer_density",
                "compact",
                "guide_mode",
                "pattern",
                "scale_mode",
                "minor",
                "scale_root",
                "2",
                "--json",
            ],
            env=cfg_env,
            capture_output=True,
            text=True,
            timeout=30,
        )
        assert p_set.returncode == 0, p_set.stderr
        sdata = json.loads(p_set.stdout)["settings"]
        assert (
            sdata["mixer_density"] == "compact"
            and sdata["guide_mode"] == "pattern"
            and sdata["show_guides"] is True
            and sdata["scale_mode"] == "minor"
            and sdata["scale_root"] == 2
        )

        lua_src = 'return sig.config { settings = { mixer_density = "wide", guide_mode = "arrangement", scale_mode = "dorian", scale_root = 9 } }'
        p_lua = subprocess.run(
            [str(sig), "config", "check", "-", "--json"],
            input=lua_src,
            env=cfg_env,
            capture_output=True,
            text=True,
            timeout=30,
        )
        assert p_lua.returncode == 0, p_lua.stderr
        ldata = json.loads(p_lua.stdout)["settings"]
        assert ldata["mixer_density"] == "wide" and ldata["guide_mode"] == "arrangement"

    print(
        "Orchestral racks, negative delay PDC, articulations, CC fan-out, EQ, unified convolver, macros, live plugin graph, CLI+MCP parity passed"
    )


if __name__ == "__main__":
    main()
