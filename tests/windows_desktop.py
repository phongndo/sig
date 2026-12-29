"""Exercise a trusted ZIP on Windows, with a disposable profile and offline output."""

import argparse
import ctypes
import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from release_contract import verify_release

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
from release_windows import unpack


def check_lock(project, apply):
    """Hold an exclusive write share like src/files/files_windows.odin."""
    from ctypes import wintypes as w

    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel.CreateFileW.restype = w.HANDLE
    # FILE_ADD_FILE, share read and delete, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS.
    handle = kernel.CreateFileW(project, 2, 5, None, 3, 0x02000000, None)
    if handle == w.HANDLE(-1).value:
        raise ctypes.WinError(ctypes.get_last_error())
    try:
        refused = apply()
        if refused["ok"] or refused["error"]["code"] != "busy":
            raise SystemExit(f"Concurrent writer was not rejected as busy: {refused}")
    finally:
        kernel.CloseHandle(w.HANDLE(handle))
    print("Windows directory writer lock passed")


def exercise_window(process, commands, check, project_name="Afterglow"):
    """Address only this editor's HWND, without moving the cursor or taking focus."""
    from ctypes import wintypes as w

    user = ctypes.WinDLL("user32", use_last_error=True)
    user.GetMenu.restype = user.GetSubMenu.restype = w.HMENU
    user.PostMessageW.argtypes = (w.HWND, w.UINT, w.WPARAM, w.LPARAM)
    callback = ctypes.WINFUNCTYPE(w.BOOL, w.HWND, w.LPARAM)
    seen = []

    @callback
    def visit(handle, _):
        hwnd = w.HWND(handle)
        owner = w.DWORD()
        user.GetWindowThreadProcessId(hwnd, ctypes.byref(owner))
        if owner.value == process.pid and user.IsWindowVisible(hwnd):
            text = ctypes.create_unicode_buffer(256)
            user.GetWindowTextW(hwnd, text, len(text))
            if project_name in text.value:
                if user.GetMenu(hwnd):
                    seen.append(hwnd)
        return True

    # The pipe can answer before the first menu is installed.
    deadline = time.monotonic() + 10
    while process.poll() is None and time.monotonic() < deadline:
        seen.clear()
        if user.EnumWindows(visit, 0) and len(seen) == 1:
            break
        time.sleep(0.025)
    else:
        raise SystemExit(f"Expected one visible {project_name} editor with a native menu")
    # menubar_windows.odin maps WM_COMMAND to a base plus Key_Command ordinal.
    # 'keys list' enumerates the same catalog as the packaged GUI.
    ids = [entry["id"] for entry in commands]
    hwnd = seen[0]
    menu = w.HMENU(user.GetMenu(hwnd))
    groups = [w.HMENU(user.GetSubMenu(menu, i)) for i in range(user.GetMenuItemCount(menu))]

    def post(message, word=0, param=0):
        if not user.PostMessageW(hwnd, message, word, param):
            raise ctypes.WinError(ctypes.get_last_error())

    def key(vk):
        scan = user.MapVirtualKeyW(vk, 0)
        if not scan:
            raise SystemExit(f"No scan code for virtual key {vk:#x}")
        param = 1 | (scan << 16) | (0x01000000 if 0x21 <= vk <= 0x28 else 0)
        post(0x0100, vk, param)  # WM_KEYDOWN
        post(0x0101, vk, param | 0xC0000000)  # WM_KEYUP

    def wait_menu(name, *, enabled=True, checked=False):
        # native_sync mirrors modal state and the selected view in the menu.
        # GetMenuState returns -1 for groups which do not contain the command.
        command = 0x4000 + ids.index(name)
        deadline = time.monotonic() + 10
        flags = []
        while process.poll() is None and time.monotonic() < deadline:
            flags = [user.GetMenuState(group, command, 0) for group in groups]
            # MF_DISABLED | MF_GRAYED = 3, MF_CHECKED = 8
            if any(f != -1 and (f & 3 == 0) == enabled and bool(f & 8) == checked for f in flags):
                return
            time.sleep(0.025)
        raise SystemExit(
            f"Menu timeout: {name} {enabled=} {checked=} {flags=} exit={process.poll()}"
        )

    if project_name == "Sketchpad":
        wait_menu("sounds.add_keys")
        post(0x0111, 0x4000 + ids.index("sounds.add_keys"))
        check(1, 120000)
        wait_menu("file.open_recent")
        post(0x0111, 0x4000 + ids.index("file.open_recent"))
        wait_menu("file.open_recent", enabled=False)
        key(0x1B)
        wait_menu("file.open_recent")
        post(0x0010)
        return

    for offset, (name, tempo) in enumerate((("edit.undo", 121000), ("edit.redo", 137000)), 1):
        post(0x0111, 0x4000 + ids.index(name))  # WM_COMMAND
        check(offset, tempo)

    # Keep hover outside the list. A fractional packet scrolls immediately
    # to 1/4 row before Mixer, independent of viewport height, DPI or easing.
    # Down skips the clipped row to avoid scrolling the list backwards.
    post(0x0200, 0, (1 << 16) | 1)  # WM_MOUSEMOVE, client (1, 1)
    post(0x0111, 0x4000 + ids.index("view.commands"))
    wait_menu("view.commands", enabled=False)
    delta = -120 * ids.index("view.mixer") + 30
    post(0x020A, (delta & 0xFFFF) << 16)  # WM_MOUSEWHEEL
    check(2, 137000)  # round trip through the UI loop before keyboard selection
    key(0x28)  # Down
    key(0x0D)  # Enter
    wait_menu("view.mixer", checked=True)
    print("Windows palette wheel and mixer selection passed")

    key(0x27)  # Right from Afterglow's initial kit channel to bass
    key(ord("A"))
    wait_menu("view.automation", checked=True)
    key(0x24)  # Home selects the first point
    key(0x26)  # Up nudges gain by 0.1 dB
    check(3, 137000)
    key(ord("A"))
    wait_menu("view.automation")
    for shortcut, name in [("2", "view.roll"), ("1", "view.sequencer")]:
        key(ord(shortcut))
        wait_menu(name, checked=True)
    post(0x0111, 0x4000 + ids.index("file.save_template"))
    wait_menu("file.save_template", enabled=False)
    key(0x0D)  # Save under the project's default name in our isolated profile
    wait_menu("file.save_template")
    post(0x0010)  # WM_CLOSE
    print("Windows automation keyboard edit, navigation and template save passed")


def mcp_edits(command, options, revision):
    """Negotiate the initialize handshake and check state after each mutation."""
    protocol = "2025-11-25"
    messages = [
        {
            "jsonrpc": "2.0",
            "id": 0,
            "method": "initialize",
            "params": {
                "protocolVersion": protocol,
                "capabilities": {},
                "clientInfo": {"name": "sig-test", "version": "1"},
            },
        },
        {"jsonrpc": "2.0", "method": "notifications/initialized"},
    ]
    for n, (name, arguments) in enumerate(
        [
            (
                "apply",
                {
                    "version": 1,
                    "expected_revision": revision,
                    "commands": [{"op": "project.tempo", "tempo_milli": 137000}],
                },
            ),
            ("inspect", {}),
            ("history", {"action": "undo", "expected_revision": revision + 1}),
            ("inspect", {}),
            ("history", {"action": "redo", "expected_revision": revision + 2}),
            ("inspect", {}),
        ],
        1,
    ):
        messages.append(
            {
                "jsonrpc": "2.0",
                "id": n,
                "method": "tools/call",
                "params": {"name": "sig_" + name, "arguments": arguments},
            }
        )
    payload = b"".join(json.dumps(m).encode() + b"\n" for m in messages)
    result = subprocess.run(command, input=payload, **options, check=True)
    replies = [json.loads(line) for line in result.stdout.splitlines()]
    if [r["id"] for r in replies] != list(range(7)) or replies[0]["result"][
        "protocolVersion"
    ] != protocol:
        raise SystemExit("Invalid MCP initialization or response IDs")
    for i, reply in enumerate(replies[1:], 1):
        body = reply["result"]["structuredContent"]
        if reply["result"]["isError"] or not body["ok"]:
            raise SystemExit(f"MCP edit failed: {body}")
        if i % 2 == 0:
            expected = (revision + i // 2, 121000 if i == 4 else 137000)
            if (body["revision"], body["tempo_milli"]) != expected:
                raise SystemExit(f"Unexpected MCP state after edit {i // 2}")
    print("MCP initialize, apply, undo and redo passed")


def exercise(folder, root, env, wine):
    launcher = [wine] if wine else []
    cli = [*launcher, folder / "sig.exe"]
    editor = [*launcher, folder / "sig-editor.exe"]
    options = dict(env=env, cwd=root, stdout=subprocess.PIPE, timeout=35)

    def invoke(*args, data=None, required=True):
        response = subprocess.run([*cli, *args, "--json"], input=data, **options)
        value = json.loads(response.stdout)
        if required and (response.returncode or not value["ok"]):
            raise SystemExit(f"{args} failed: {value}")
        return value

    invoke("settings", "set", "audio_output", "@offline")
    if invoke("settings", "show")["settings"]["audio_output"] != "@offline":
        raise SystemExit("Cannot confirm offline audio setting")
    profile = env["USERPROFILE"]
    if wine:
        # Wine sets USERPROFILE itself, within the fresh private prefix.
        profile = (
            subprocess.run([wine, "cmd", "/c", "echo %USERPROFILE%"], check=True, **options)
            .stdout.decode()
            .strip()
        )

    def status(revision=None):
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            if process.poll() is not None:
                raise SystemExit(f"Editor exited early: {process.returncode}")
            reply = invoke(*prefix, "transport", "status", required=False)
            if reply["ok"] and (revision is None or reply["revision"] == revision):
                if reply["state"]["device"] != "offline" or reply["state"]["playing"]:
                    raise SystemExit("Expected stopped, offline transport")
                return reply["revision"]
            time.sleep(0.25)
        raise SystemExit(f"Editor did not answer named pipe at revision {revision}: {reply}")

    if not wine:
        # A pristine packaged launch should work for a musician with no media.
        prefix = ("--project", profile + r"\Music\Sig\Sketchpad.sigproj")
        process = subprocess.Popen(editor, cwd=root, env=env, stdin=subprocess.DEVNULL)
        try:
            status(0)
            initial = invoke(*prefix, "inspect")
            if initial["tracks"] or initial["samples"] or initial["clips"]:
                raise SystemExit("Expected an empty sketchpad")

            def check_first(revision, tempo):
                status(revision)
                current = invoke(*prefix, "inspect")
                if (
                    current["tempo_milli"] != tempo
                    or len(current["tracks"]) != 1
                    or len(current["samples"]) != 1
                    or current["samples"][0]["kind"] != "keys-v1"
                ):
                    raise SystemExit("The blank project failed to create its keyboard")

            exercise_window(process, invoke("keys", "list")["items"], check_first, "Sketchpad")
            if process.wait(timeout=15) != 0:
                raise SystemExit("The blank editor failed to exit")
            print("First launch, native keys and recent project chooser passed")
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=10)

    invoke("settings", "set", "on_launch", "example")
    project = profile + r"\Music\Sig\Afterglow.sigproj"
    prefix = ("--project", project)
    process = subprocess.Popen(editor, cwd=root, env=env, stdin=subprocess.DEVNULL)
    try:
        revision = status()
        batch = json.dumps(
            {
                "version": 1,
                "expected_revision": revision,
                "commands": [
                    {"op": "project.tempo", "tempo_milli": 121000},
                    dict(
                        op="automation.set",
                        track="bass",
                        parameter="gain_db",
                        points=[dict(tick=0, value=-11, shape="linear")],
                    ),
                ],
            }
        ).encode()
        if not wine:
            check_lock(
                project, lambda: invoke(*prefix, "apply", "--stdin", data=batch, required=False)
            )
        invoke(*prefix, "apply", "--stdin", data=batch)
        status(revision + 1)
        stale = invoke(*prefix, "apply", "--stdin", data=batch, required=False)
        if (
            stale["ok"]
            or stale["error"]["code"] != "conflict"
            or invoke(*prefix, "inspect")["tempo_milli"] != 121000
        ):
            raise SystemExit("CLI edit or stale-revision guard failed")
        print("Example launch, offline named pipe, CLI edit and revision conflict passed")
        mcp_edits([*cli, "mcp", *prefix], options, revision + 1)
        status(revision + 4)
        if wine:
            # This disposable prefix has just one editor. No forced termination.
            subprocess.run([wine, "taskkill", "/IM", "sig-editor.exe"], check=True, **options)
        else:

            def check_editor(offset, tempo):
                status(revision + 4 + offset)
                actual = invoke(*prefix, "inspect")["tempo_milli"]
                if actual != tempo:
                    raise SystemExit(f"Expected tempo {tempo} after editor action, got {actual}")

            exercise_window(process, invoke("keys", "list")["items"], check_editor)
        if process.wait(timeout=15) != 0:
            raise SystemExit(f"Unclean editor exit: {process.returncode}")
        if invoke(*prefix, "transport", "status", required=False)["ok"]:
            raise SystemExit("Named pipe still active after exit")
        if invoke(*prefix, "inspect")["tempo_milli"] != 137000:
            raise SystemExit("Saved edits changed on exit")
        if not wine:
            copy = invoke("template", "new", "Afterglow", "Recall")["path"]
            for path in (project, copy):
                points = invoke(
                    "--project",
                    path,
                    "query",
                    "automation",
                    "--fields",
                    "track,parameter,tick,value,shape",
                )["items"]
                if points != [
                    dict(track="bass", parameter="gain_db", tick=0, value=-10.9, shape="linear")
                ]:
                    raise SystemExit(f"Unexpected automation in {path}: {points}")
        print("Clean editor exit and persistent edits passed")
    finally:
        if process.poll() is None:
            process.kill()
            process.wait(timeout=10)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("zip", type=Path)
    parser.add_argument("--wine", help="Wine executable for Linux/Xvfb")
    args = parser.parse_args()
    if (os.name == "nt") == bool(args.wine):
        parser.error("Run natively on Windows or use --wine wine on Linux")
    with unpack(args.zip) as (folder, _), tempfile.TemporaryDirectory(prefix="Sig profile ") as tmp:
        root = Path(tmp).resolve()
        env = {k: v for k, v in os.environ.items() if not k.startswith(("SIG_", "SDL_"))}
        profile = root / "Écho 音楽"
        profile.mkdir()
        config = r"C:\SigTest" if args.wine else str(profile / "config")
        env.update(
            USERPROFILE=str(profile),
            HOME=str(profile),
            APPDATA=str(profile / "AppData" / "Roaming"),
            LOCALAPPDATA=str(profile / "AppData" / "Local"),
            SIG_CONFIG_HOME=config,
            SIG_SAMPLE_LIBRARY=config + r"\Samples",
            SIG_PLUGIN_DIR=config + r"\Plugins",
            SDL_RENDER_DRIVER="software",
        )
        if args.wine:
            env.update(
                WINEPREFIX=str(root / "prefix"),
                WINEDEBUG="-all",
                WINEDLLOVERRIDES="mscoree,mshtml=",
            )
        else:
            # Test the ordinary Windows config lookup under a private AppData.
            del env["SIG_CONFIG_HOME"]
            for key in ("APPDATA", "LOCALAPPDATA"):
                Path(env[key]).mkdir(parents=True)
        try:
            exercise(folder, root, env, args.wine)
            verify_release(folder / "sig.exe", root, env, args.wine)
        finally:
            if args.wine and (root / "prefix").is_dir():
                subprocess.run(["wineserver", "-k"], env=env, timeout=10)
                subprocess.run(["wineserver", "-w"], env=env, timeout=20, check=True)


if __name__ == "__main__":
    main()
