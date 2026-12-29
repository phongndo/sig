"""Framed Unix socket mock integration and CLI syntax tests for `sig transport`."""

import json
import os
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import threading
from contextlib import contextmanager
from pathlib import Path
from unittest.mock import patch

SIG = str(Path(sys.argv[1]).resolve())


def cli(*args, machine=True, exit_code=0):
    cmd = [SIG, *(str(a) for a in args)]
    if machine:
        cmd.append("--json")
    p = subprocess.run(cmd, capture_output=True, text=True, timeout=15)
    assert p.returncode == exit_code, (cmd, p.returncode, p.stdout, p.stderr)
    if machine:
        assert p.stderr == "", p.stderr
        obj = json.loads(p.stdout)
        assert obj["ok"] is (exit_code == 0), obj
        return obj
    if exit_code == 0:
        assert p.stderr == "", p.stderr
    return p.stdout, p.stderr


@contextmanager
def mock_runtime():
    # Give the client and mock the same private, short endpoint on Linux,
    # independent of the workstation's active desktop session.
    if sys.platform == "darwin":
        yield
        return
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="sig-ipc-") as tmp:
        with patch.dict(os.environ, {"XDG_RUNTIME_DIR": tmp}):
            yield


class MockTransportServer:
    """Minimal framed Unix stream server matching src/ipc/ipc.odin + transport.odin."""

    def __init__(self, project_dir: Path, revision=3):
        self.project_dir = project_dir
        self.revision = revision
        self.playing = False
        self.tick = 0
        self.range = None
        self.looping = False
        self.grid = None
        self.bar = None
        self.click = {"enabled": False, "db": -18}
        self.received = []
        self.stop_ev = threading.Event()

        st = os.stat(project_dir)
        dev = (st.st_dev & 0xFFFFFFFF) if sys.platform == "darwin" else st.st_dev
        base = "/private/tmp" if sys.platform == "darwin" else os.environ["XDG_RUNTIME_DIR"]
        run_dir = Path(f"{base}/sig-{os.geteuid()}")
        run_dir.mkdir(mode=0o700, exist_ok=True)
        info = run_dir.lstat()
        assert (
            stat.S_ISDIR(info.st_mode)
            and info.st_uid == os.geteuid()
            and stat.S_IMODE(info.st_mode) == 0o700
        )
        self.sock_path = run_dir / f"{dev:x}-{st.st_ino:x}.s"
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.bind(str(self.sock_path))
        os.chmod(self.sock_path, 0o600)
        self.sock.listen(8)
        self.sock.settimeout(0.05)
        self.thread = threading.Thread(target=self._serve, daemon=True)

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *_):
        self.stop_ev.set()
        self.thread.join(timeout=2)
        self.sock.close()
        if self.sock_path.exists():
            self.sock_path.unlink()

    def _recv_exact(self, conn, n):
        buf = bytearray()
        while len(buf) < n:
            chunk = conn.recv(n - len(buf))
            if not chunk:
                raise EOFError("short read")
            buf.extend(chunk)
        return bytes(buf)

    def _handle(self, req):
        self.received.append(req)
        rid = req["request_id"]
        exp = req.get("expected_revision")
        if exp is not None and exp != self.revision:
            return {
                "version": 1,
                "request_id": rid,
                "revision": self.revision,
                "ok": False,
                "error": f"expected revision {exp}, found {self.revision}",
            }
        op = req["op"]
        if op == "play":
            self.playing = True
        elif op == "pause":
            self.playing = False
        elif op == "stop":
            self.playing = False
            self.tick = 0
        elif op == "seek":
            self.tick = req["tick"]
        elif op == "loop":
            self.range = {"start_tick": req["start_tick"], "end_tick": req["end_tick"]}
            self.looping = True
        elif op == "clear":
            self.range = None
            self.looping = False
        elif op == "click":
            self.click.update({k: req[k] for k in ("enabled", "db") if k in req})
        elif op != "status":
            return {
                "version": 1,
                "request_id": rid,
                "revision": self.revision,
                "ok": False,
                "error": f"unknown op {op}",
            }
        return {
            "version": 1,
            "request_id": rid,
            "revision": self.revision,
            "ok": True,
            "state": {
                "tick": self.tick,
                "frame": self.tick * 25,
                "playing": self.playing,
                "range": self.range,
                "looping": self.looping,
                "sample_rate": 48000,
                "duration_ticks": 30720,
                "device": "Mock Output",
                **({"grid": self.grid} if self.grid else {}),
                **({"bar": self.bar} if self.bar is not None else {}),
                **({"click": self.click} if op == "click" else {}),
            },
        }

    def _serve(self):
        while not self.stop_ev.is_set():
            try:
                conn, _ = self.sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            with conn:
                conn.settimeout(1.0)
                hdr = self._recv_exact(conn, 2)
                (n,) = struct.unpack(">H", hdr)
                req = json.loads(self._recv_exact(conn, n))
                resp = json.dumps(self._handle(req)).encode()
                conn.sendall(struct.pack(">H", len(resp)) + resp)


def main():
    with tempfile.TemporaryDirectory(prefix="sig-transport-") as tmp:
        proj = Path(tmp) / "Mock.sigproj"
        proj.mkdir()
        (proj / "project.json").write_text("{}")

        # 1. Strict CLI syntax validation (exit code 2, no socket needed).
        for bad in (
            ("transport",),
            ("transport", "bogus"),
            ("transport", "status", "extra"),
            ("transport", "play", "extra"),
            ("transport", "pause", "extra"),
            ("transport", "stop", "extra"),
            ("transport", "clear", "extra"),
            ("transport", "click", "0"),
            ("transport", "click", "off", "-10"),
            ("transport", "click", "level"),
            ("transport", "click", "level", "-61"),
            ("transport", "click", "on", "1"),
            ("transport", "click", "on", "-10.5"),
            ("transport", "seek"),
            ("transport", "seek", "-1"),
            ("transport", "seek", "abc"),
            ("transport", "seek", "1000000001"),
            ("transport", "seek", "0", "1"),
            ("transport", "loop"),
            ("transport", "loop", "0"),
            ("transport", "loop", "960", "960"),
            ("transport", "loop", "1920", "960"),
            ("transport", "loop", "0", "1000000001"),
            ("transport", "loop", "0", "960", "1"),
            ("transport", "status", "--expected-revision", "-1"),
        ):
            r = cli("--project", proj, *bad, exit_code=2)
            assert r["error"]["code"] == "usage", (bad, r)

        # 2. No active desktop session returns diagnostic error (exit code 1).
        err_j = cli("--project", proj, "transport", "status", exit_code=1)
        assert (
            err_j["error"]["code"] == "transport"
            and "no active desktop session" in err_j["error"]["message"]
        )
        out, err = cli("--project", proj, "transport", "status", machine=False, exit_code=1)
        assert out == "" and "no active desktop session" in err

        # 3. Framed Unix socket mock: status, play, seek, loop, pause, clear, stop, stale conflict.
        with MockTransportServer(proj, revision=3) as srv:
            r = cli("--project", proj, "transport", "status")
            assert r["revision"] == 3 and not r["state"]["playing"] and r["state"]["tick"] == 0

            r = cli("--project", proj, "transport", "play", "--expected-revision", "3")
            assert r["state"]["playing"] is True

            r = cli("--project", proj, "transport", "seek", "960")
            assert r["state"]["tick"] == 960 and r["state"]["frame"] == 24000

            r = cli("--project", proj, "transport", "loop", "0", "3840")
            assert r["state"]["looping"] is True and r["state"]["range"] == {
                "start_tick": 0,
                "end_tick": 3840,
            }

            # Human-readable status output includes state, musical position, loop, device, revision.
            human, _ = cli("--project", proj, "transport", "status", machine=False)
            assert "Playing" in human and "1:2.000" in human and "tick 960 / 30720" in human
            assert "loop [0, 3840)" in human and "Mock Output" in human and "revision 3" in human

            r = cli("--project", proj, "transport", "pause")
            assert r["state"]["playing"] is False
            paused_txt, _ = cli("--project", proj, "transport", "status", machine=False)
            assert paused_txt.startswith("Paused")
            srv.grid = {"beat_ticks": 480, "bar_ticks": 3360}
            now = cli("--project", proj, "transport", "status")
            assert now["state"]["grid"] == srv.grid
            odd, _ = cli("--project", proj, "transport", "status", machine=False)
            assert "1:3.000" in odd and "tick 960 / 30720" in odd
            srv.grid = None

            r = cli("--project", proj, "transport", "clear")
            assert r["state"]["range"] is None and r["state"]["looping"] is False

            r = cli("--project", proj, "transport", "stop")
            assert r["state"]["tick"] == 0 and r["state"]["playing"] is False

            # Stale --expected-revision returns exit code 3 + conflict error.
            conflict = cli(
                "--project", proj, "transport", "play", "--expected-revision", "9", exit_code=3
            )
            assert conflict["error"]["code"] == "conflict" and conflict["revision"] == 3
            _, cerr = cli(
                "--project",
                proj,
                "transport",
                "play",
                "--expected-revision",
                "9",
                machine=False,
                exit_code=3,
            )
            assert "expected revision 9" in cerr

            assert [m["op"] for m in srv.received[:11]] == [
                "status",
                "play",
                "seek",
                "loop",
                "status",
                "pause",
                "status",
                "status",
                "status",
                "clear",
                "stop",
            ]

            def click(*args):
                return cli("--project", proj, "transport", "click", *args)["state"]["click"]

            assert click() == {"enabled": False, "db": -18}
            assert click("on", "-12") == {"enabled": True, "db": -12}
            assert click("off") == {"enabled": False, "db": -12}
            assert click("level", "-60") == {"enabled": False, "db": -60}
            assert click("on") == {"enabled": True, "db": -60}
            human, _ = cli("--project", proj, "transport", "click", machine=False)
            assert "Click on" in human and "-60 dB" in human
            constant = cli("--project", proj, "transport", "status")["state"]
            assert not {"click", "grid", "bar"} & constant.keys()

            # A one-tick pickup moves every later downbeat. End this 7/8
            # bar after its second beat, just past the cursor.
            srv.tick = 960
            srv.grid = {"beat_ticks": 480, "bar_ticks": 3360}
            srv.bar = {"number": 2, "start_tick": 1, "end_tick": 961}
            query = ("--project", proj, "transport", "status")
            state = cli(*query)["state"]
            assert state["bar"] == srv.bar and state["grid"] == srv.grid
            human, _ = cli(*query, machine=False)
            assert "Paused · 2:2.479" in human
            srv.bar["end_tick"] = 960
            assert cli(*query, exit_code=1)["error"]["code"] == "transport"

    print("Transport CLI and mock IPC socket tests passed")


if __name__ == "__main__" and os.name != "nt":
    with mock_runtime():
        main()
