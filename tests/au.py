"""Offline CLI tests for `sig au list|inspect|bounce` using Apple factory AUs only."""

import json
import math
import struct
import subprocess
import sys
import tempfile
import wave
from pathlib import Path

sig = Path(sys.argv[1]).resolve()


def run_json(*args, exit_code=0):
    proc = subprocess.run([sig, *args, "--json"], capture_output=True, timeout=15)
    assert proc.returncode == exit_code, (args, proc.returncode, proc.stdout, proc.stderr)
    assert proc.stderr == b"", proc.stderr
    obj = json.loads(proc.stdout)
    assert obj["ok"] == (exit_code == 0), obj
    return obj


def run_text(*args, exit_code=0):
    proc = subprocess.run([sig, *args], capture_output=True, timeout=15)
    assert proc.returncode == exit_code, (args, proc.returncode, proc.stdout, proc.stderr)
    return proc.stdout.decode(), proc.stderr.decode()


def write_pcm16_wav(path: Path, rate: int, channels: int, frames: int, sample_fn):
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(channels)
        wf.setsampwidth(2)
        wf.setframerate(rate)
        buf = bytearray(frames * channels * 2)
        pos = 0
        for f in range(frames):
            for ch in range(channels):
                x = sample_fn(f, ch)
                q = max(-32768, min(32767, int(round(x * 32768.0))))
                struct.pack_into("<h", buf, pos, q)
                pos += 2
        wf.writeframes(bytes(buf))


def read_stereo_pcm16(path: Path):
    with wave.open(str(path), "rb") as wf:
        assert wf.getnchannels() == 2
        assert wf.getsampwidth() == 2
        rate = wf.getframerate()
        n = wf.getnframes()
        raw = wf.readframes(n)
    vals = struct.unpack(f"<{n * 2}h", raw)
    left = [vals[2 * i] / 32768.0 for i in range(n)]
    right = [vals[2 * i + 1] / 32768.0 for i in range(n)]
    return rate, left, right


def main():
    if sys.platform != "darwin":
        err = run_json("au", "list", exit_code=1)
        assert err["error"]["code"] == "unsupported", err
        run_json("au", "unknown", exit_code=2)
        print("CLI au unavailable-platform tests passed")
        return

    with tempfile.TemporaryDirectory(prefix="sig-au-cli-") as tmp_str:
        tmp = Path(tmp_str)

        # 1. `sig au list` discovers Apple LowPass & Delay without instantiation.
        listed = run_json("au", "list")
        assert listed["platform"] == "darwin" and listed["available"] is True
        assert listed["count"] > 0 and listed["total"] >= listed["count"]
        pairs = {(e["type"], e["manufacturer"], e["subtype"]) for e in listed["effects"]}
        assert ("aufx", "appl", "lpas") in pairs, listed
        assert ("aufx", "appl", "dely") in pairs, listed
        for e in listed["effects"]:
            assert e["name"], e

        txt_out, txt_err = run_text("au", "list")
        assert txt_err == "" and "lpas" in txt_out and "dely" in txt_out

        # 2. `sig au inspect appl lpas` reports parameters, latency, and tail.
        insp = run_json("au", "inspect", "appl", "lpas")
        assert (
            insp["type"] == "aufx" and insp["manufacturer"] == "appl" and insp["subtype"] == "lpas"
        )
        assert insp["latency_frames"] >= 0 and insp["tail_frames"] >= 0
        assert insp["parameter_count"] >= 2
        by_id = {p["id"]: p for p in insp["parameters"]}
        assert 0 in by_id and 1 in by_id and by_id[0]["writable"] and by_id[0]["name"]

        itxt, ierr = run_text("au", "inspect", "appl", "lpas")
        assert ierr == "" and "appl/lpas" in itxt and "[0]" in itxt

        # 3. `sig au bounce appl lpas` filters stereo 100 Hz L / 6 kHz R and refuses overwrite.
        lp_in = tmp / "lp_in.wav"
        lp_out = tmp / "lp_out.wav"
        write_pcm16_wav(
            lp_in,
            48000,
            2,
            4096,
            lambda f, ch: (
                0.75 * math.sin(2.0 * math.pi * (100.0 if ch == 0 else 6000.0) * f / 48000.0)
            ),
        )
        rep = run_json(
            "au",
            "bounce",
            "appl",
            "lpas",
            str(lp_in),
            "--output",
            str(lp_out),
            "--set",
            "0=300,1=0",
        )
        assert rep["manufacturer"] == "appl" and rep["subtype"] == "lpas"
        assert rep["sample_rate"] == 48000 and rep["input_frames"] == 4096
        assert rep["rendered_frames"] >= 4096 and rep["tail_cap_seconds"] == 10.0
        assert 0.3 < rep["peak"] <= 1.0 and rep["clipped_frames"] == 0

        rate, left, right = read_stereo_pcm16(lp_out)
        assert rate == 48000 and len(left) == rep["rendered_frames"]
        rms_l = math.sqrt(sum(x * x for x in left[2048:4096]) / 2048.0)
        rms_r = math.sqrt(sum(x * x for x in right[2048:4096]) / 2048.0)
        assert rms_l > 0.35 and rms_r < rms_l * 0.05, (rms_l, rms_r)

        orig_bytes = lp_out.read_bytes()
        run_json(
            "au",
            "bounce",
            "appl",
            "lpas",
            str(lp_in),
            "--output",
            str(lp_out),
            "--set",
            "0=300",
            exit_code=1,
        )
        assert lp_out.read_bytes() == orig_bytes

        # 4. `sig au bounce appl dely` delays mono impulse by 10ms (480 frames) to stereo.
        dly_in = tmp / "dly_in.wav"
        dly_out = tmp / "dly_out.wav"
        write_pcm16_wav(dly_in, 48000, 1, 2048, lambda f, ch: 0.75 if f == 0 else 0.0)
        bout, berr = run_text(
            "au",
            "bounce",
            "appl",
            "dely",
            str(dly_in),
            "--output",
            str(dly_out),
            "--set",
            "0=100,1=0.01,2=0,3=20000",
        )
        assert berr == "" and "appl/dely" in bout
        drate, dl, dr = read_stereo_pcm16(dly_out)
        assert drate == 48000 and len(dl) >= 2048
        early = max(max(abs(x) for x in dl[:450]), max(abs(x) for x in dr[:450]))
        peak_idx = max(range(min(len(dl), 1536)), key=lambda i: abs(dl[i]))
        assert (
            early < 1e-3
            and abs(peak_idx - 480) <= 4
            and abs(dl[peak_idx]) > 0.3
            and abs(dr[peak_idx]) > 0.3
        )

        # 5. Strict syntax errors (exit 2).
        for bad in [
            ("au",),
            ("au", "unknown"),
            ("au", "list", "extra"),
            ("au", "list", "--rate", "48000"),
            ("au", "inspect", "appl"),
            ("au", "inspect", "bad", "lpas"),
            ("au", "inspect", "appl", "bad"),
            ("au", "bounce", "appl", "lpas", str(lp_in)),
            (
                "au",
                "bounce",
                "appl",
                "lpas",
                str(lp_in),
                "--output",
                str(tmp / "x.wav"),
                "--set",
                "bad",
            ),
            (
                "au",
                "bounce",
                "appl",
                "lpas",
                str(lp_in),
                "--output",
                str(tmp / "x.wav"),
                "--set",
                "0=nan",
            ),
            (
                "au",
                "bounce",
                "appl",
                "lpas",
                str(lp_in),
                "--output",
                str(tmp / "x.wav"),
                "--set",
                "0=300,0=400",
            ),
            (
                "au",
                "bounce",
                "appl",
                "lpas",
                str(lp_in),
                "--output",
                str(tmp / "x.wav"),
                "--set",
                "0=300,",
            ),
            (
                "au",
                "bounce",
                "appl",
                "lpas",
                str(lp_in),
                "--output",
                str(tmp / "x.wav"),
                "--rate",
                "48000",
            ),
        ]:
            run_json(*bad, exit_code=2)

        # 6. Strict file and component errors (exit 1).
        bad_wav = tmp / "bad.wav"
        bad_wav.write_bytes(b"NOT_A_WAV")
        sym_wav = tmp / "sym.wav"
        sym_wav.symlink_to(lp_in)
        for fail_args in [
            ("au", "inspect", "appl", "zzzz"),
            ("au", "bounce", "appl", "zzzz", str(lp_in), "--output", str(tmp / "f1.wav")),
            (
                "au",
                "bounce",
                "appl",
                "lpas",
                str(tmp / "missing.wav"),
                "--output",
                str(tmp / "f2.wav"),
            ),
            ("au", "bounce", "appl", "lpas", str(bad_wav), "--output", str(tmp / "f3.wav")),
            ("au", "bounce", "appl", "lpas", str(sym_wav), "--output", str(tmp / "f4.wav")),
            ("au", "bounce", "appl", "lpas", str(lp_in), "--output", str(tmp / "nodir" / "f5.wav")),
        ]:
            run_json(*fail_args, exit_code=1)

    print("CLI au tests passed")


if __name__ == "__main__":
    main()
