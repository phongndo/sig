"""Live developer preview. One foreground editor, one sequential compiler, no server."""

import argparse
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LIVE = ROOT / "build" / "live"
RELOAD = 75
VIEW_LIMIT = 16 << 10
EXT = ".exe" if os.name == "nt" else ""


def status(message):
    print(f"{time.strftime('%H:%M:%S')}  {message}", flush=True)


def sources():
    paths = [
        p
        for base in ("src", "apps")
        for p in (ROOT / base).rglob("*")
        if p.suffix in {".odin", ".json", ".lua"} and "_test" not in p.stem
    ]
    paths.extend((ROOT / "tools" / "bundle.py", ROOT / "examples" / "config.lua"))
    state = {}
    for path in paths:
        try:
            info = path.stat()
            state[str(path.relative_to(ROOT))] = (info.st_mtime_ns, info.st_size)
        except FileNotFoundError:
            pass
    return state


def check_worker_pair(cli, editor, env):
    """Check the actual launch pair before a snapshot or plug-in test."""
    hint = "Rebuild sig and sig-editor from the same checkout."

    def query(binary):
        try:
            result = subprocess.run(
                [binary, "--worker-abi"], capture_output=True, timeout=10, env=env
            )
        except (OSError, subprocess.TimeoutExpired) as err:
            raise RuntimeError(f"Cannot query worker ABI from {binary}. {hint}") from err
        reply = result.stdout.strip()
        if result.returncode or not re.fullmatch(rb"[0-9a-f]{16} [1-9][0-9]*", reply):
            raise RuntimeError(
                f"Cannot query worker ABI from {binary} (exit {result.returncode}). {hint}"
            )
        return reply.decode("ascii")

    worker, host = query(cli), query(editor)
    if worker != host:
        raise RuntimeError(
            f"Worker ABI mismatch between {cli} ({worker}) and {editor} ({host}). {hint}"
        )


def compile_preview(folder, project, env):
    # Build the pair together, never replacing an executable that is in use.
    cli, editor = folder / ("sig" + EXT), folder / ("sig-editor" + EXT)
    linker_flags = []
    if os.name == "nt":
        import windows

        windows.copy_runtime(windows.vendor_root(), folder)
        linker_flags.append(windows.STACK_FLAG)
        env["SIG_FONT"] = windows.native_font().as_posix()
    for target, binary in [("cli", cli), ("desktop", editor)]:
        args = [
            "odin",
            "build",
            f"apps/{target}",
            f"-out:{binary}",
            "-o:minimal",
            "-thread-count:4",
            *linker_flags,
        ]
        if target == "desktop":
            args.extend(["-define:SIG_WATCH=true", "-define:SIG_FONT=" + env.get("SIG_FONT", "")])
        subprocess.run(args, check=True, env=env)
    if sys.platform == "darwin":
        import plistlib

        bundle = folder / "Sig Live.app"
        subprocess.run([sys.executable, "tools/bundle.py", editor, bundle], env=env, check=True)
        info = bundle / "Contents" / "Info.plist"
        props = plistlib.loads(info.read_bytes())
        props.update(
            CFBundleIdentifier="local.sig.live",
            CFBundleName="Sig Live",
            CFBundleDisplayName="Sig Live",
        )
        info.write_bytes(plistlib.dumps(props))
        subprocess.run(
            ["/usr/bin/codesign", "--force", "--sign", "-", bundle],
            check=True,
            stderr=subprocess.PIPE,
        )
        editor = bundle / "Contents" / "MacOS" / "sig-editor"
    cli = editor.with_name(cli.name)
    check_worker_pair(cli, editor, env)
    if not project.exists() and project == LIVE / "Live.sigproj":
        subprocess.run([cli, "studio", project], env=env, check=True)
    if not project.is_dir():
        raise RuntimeError(f"Missing project {project}")
    probe = folder / "frame.png"
    subprocess.run([editor, project, "--snapshot", probe], check=True, env=env, timeout=30)
    probe.unlink()
    return editor


def stop(child):
    if child and child.poll() is None:
        child.terminate()
        try:
            child.wait(5)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()


def handoff_project(scratch, current):
    """Read only the project selected by the exiting editor in this session."""
    path = scratch / "view.json"
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or not 0 < info.st_size <= VIEW_LIMIT:
        raise ValueError("invalid view file")
    with path.open("rb") as stream:
        raw = stream.read(VIEW_LIMIT + 1)
    if len(raw) != info.st_size:
        raise ValueError("view changed while reading")
    view = json.loads(raw.decode("utf-8"))
    if not isinstance(view, dict):
        raise ValueError("invalid view")
    # A legacy editor could only exit with RELOAD on its startup project.
    if "protocol" not in view and "project" not in view:
        return current
    if type(view.get("protocol")) is not int or view["protocol"] != 2:
        raise ValueError("unsupported handoff protocol")
    name = view.get("project")
    if (
        not isinstance(name, str)
        or not 0 < len(name.encode()) <= 4096
        or any(ord(ch) < 32 or ord(ch) == 127 for ch in name)
    ):
        raise ValueError("invalid project path")
    project = Path(name)
    if (
        not project.is_absolute()
        or ".." in project.parts
        or (project != current and project.suffix != ".sigproj")
        or not stat.S_ISDIR(project.lstat().st_mode)
    ):
        raise ValueError("invalid project directory")
    manifest = (project / "project.json").lstat()
    if not stat.S_ISREG(manifest.st_mode) or not 0 < manifest.st_size <= 16 << 20:
        raise ValueError("invalid project manifest")
    return project


def watch(project, scratch, once):
    env = dict(os.environ, SIG_WATCH_DIR=str(scratch), SIG_CONFIG_HOME=str(LIVE / "settings"))
    env.pop("SIG_CLI", None)
    signal = scratch / "reload"
    child = active = pending = None
    version, previous, changed_at = 0, {}, 0
    status(f"Sig Live   ·   {project}")
    status("Close the preview or press Ctrl-C to stop. Save an Odin file to rebuild.")
    try:
        while True:
            current = sources()
            if current != previous:
                files = [
                    k for k in current.keys() | previous.keys() if current.get(k) != previous.get(k)
                ]
                if previous:
                    status(
                        "Changed   "
                        + ", ".join(sorted(files)[:3])
                        + (" …" if len(files) > 3 else "")
                    )
                previous = current
                changed_at = time.monotonic()
            if child is not None and child.poll() is not None:
                if child.returncode != RELOAD or pending is None:
                    status(f"Preview closed   ·   exit {child.returncode}")
                    return child.returncode
                try:
                    project = handoff_project(scratch, project)
                except (OSError, ValueError, RecursionError) as err:
                    status(f"Cannot resume preview   ·   {err}")
                    return 1
                signal.unlink(missing_ok=True)
                child = None
            if child is None and pending:
                if active:
                    shutil.rmtree(active)
                    env["SDL_WINDOW_ACTIVATE_WHEN_SHOWN"] = "0"
                active, editor = pending
                pending = None
                # Only this launcher understands a change of project. An editor
                # built for a still-running legacy launcher must stay open.
                child = subprocess.Popen([editor, project], env=dict(env, SIG_WATCH_PROTOCOL="2"))
                status(f"Live   ·   build {active.name}   ·   PID {child.pid}")
            if changed_at and (not version or time.monotonic() - changed_at > 2.0):
                changed_at = 0
                version += 1
                folder = scratch / f"{version:03d}"
                folder.mkdir()
                start = time.monotonic()
                status(f"Building {folder.name}   ·   CLI, editor, first frame")
                try:
                    editor = compile_preview(folder, project, env)
                except (subprocess.SubprocessError, RuntimeError) as err:
                    shutil.rmtree(folder)
                    status(f"Build failed   ·   {err}   ·   waiting for the next save")
                    if once:
                        return 1
                else:
                    status(f"Verified {folder.name}   ·   {time.monotonic() - start:.1f}s")
                    if once:
                        return 0
                    if pending:
                        shutil.rmtree(pending[0])
                    pending = folder, editor
                    if child is not None:
                        status("Ready to switch   ·   waiting for the editor to be idle")
                        signal.touch()
                    continue
            time.sleep(0.65)
    finally:
        stop(child)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("project", type=Path, nargs="?", default=LIVE / "Live.sigproj")
    parser.add_argument(
        "--once", action="store_true", help="build and render one frame without opening a window"
    )
    args = parser.parse_args()
    project = args.project.resolve()
    os.chdir(ROOT)
    LIVE.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="session-", dir=LIVE) as path:
        try:
            return watch(project, Path(path), args.once)
        except KeyboardInterrupt:
            status("Stopped")
            return 0


if __name__ == "__main__":
    sys.exit(main())
