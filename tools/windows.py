"""Build a Windows x64 Sig pair with native MSVC or cross-link with Zig."""

import argparse
import filecmp
import hashlib
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import wave
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OUTPUT = ROOT / "build" / "windows-x64"
CROSS = OUTPUT / "cross"
FIXTURES = OUTPUT / "fixtures"
MODULES = {
    "clap": Path("Sig Test.clap"),
    "vst3": Path("Sig Test.vst3/Contents/x86_64-win/Sig Test.vst3"),
}
LISTEN_TEST = Path("listen-test.exe")
# Replay input without a physical trackpad on the native x64 runner.
# Use the same names for the local rehearsal. Keep the SDL tests serial.
DESKTOP_CASES = (
    "listen_release",
    "plugin_source_print",
    "palette_batched_first_flick",
    "palette_cross_axis_burst",
    "navigation_cross_axis_burst",
    "wheel_ambiguous_first_paint",
    "palette_flick_cadence",
    "palette_modifier_grip",
    "palette_retina_keyboard",
    "list_retina_keyboard",
    "scroll_unphased_surface",
    "scroll_unphased_boundaries",
    "navigation_clipped_rows",
    "controller_lane_pixels",
    "point_editor_keyboard",
)
DESKTOP_FILTER = "-define:ODIN_TEST_NAMES=" + ",".join("main." + name for name in DESKTOP_CASES)
FIXTURE_FILES = (*MODULES.values(), LISTEN_TEST)
APPS = {"apps/cli": "sig.exe", "apps/desktop": "sig-editor.exe"}
SUITES = (
    "files",
    "ipc",
    "library",
    "luavm",
    "blocks",
    "config",
    "midiin",
    "preferences",
    "plugins",
    "vst3host",
)
# System imports used by the Windows 10/11 x64 release. Check the DLLs as
# well as the executables so a vendor runtime cannot add a silent prerequisite.
SYNC_DLL = "api-ms-win-core-synch-l1-2-0.dll"
SYSTEM_DLLS = {
    SYNC_DLL,
    "advapi32.dll",
    "bcrypt.dll",
    "dwmapi.dll",
    "gdi32.dll",
    "imm32.dll",
    "kernel32.dll",
    "ntdll.dll",
    "ole32.dll",
    "oleaut32.dll",
    "rpcrt4.dll",
    "setupapi.dll",
    "shell32.dll",
    "user32.dll",
    "usp10.dll",
    "version.dll",
    "winmm.dll",
}
LUA_DLL = "lua/5.4/windows/lua54.dll"
LUA_LIB = "lua/5.4/windows/lua54dll.lib"
DLLS = (LUA_DLL, "sdl3/SDL3.dll", "sdl3/ttf/SDL3_ttf.dll")
LIBS = (
    LUA_LIB,
    "sdl3/SDL3.lib",
    "sdl3/ttf/SDL3_ttf.lib",
    "miniaudio/lib/miniaudio.lib",
    "portmidi/portmidi_s.lib",
)
TARGET = "-target:windows_amd64"
GUI, CONSOLE = 2, 3
WORKER = "sig-worker.exe"
STACK = 16 * 1024 * 1024
STACK_FLAG = f"-extra-linker-flags:/STACK:{STACK}"
MIDI_SOURCES = (
    "pm_common/portmidi.c",
    "pm_common/pmutil.c",
    "porttime/porttime.c",
    "porttime/ptwinmm.c",
    "pm_win/pmwin.c",
    "pm_win/pmwinmm.c",
)
GNU_FLAGS = (
    "-target",
    "x86_64-windows-gnu",
    "-O",
    "ReleaseFast",
    "-j1",
    "-fstrip",
    "-lc",
    "-lntdll",
    "-ladvapi32",
    "-lbcrypt",
    "-lkernel32",
    "-luser32",
)


def run(*args, env=None):
    print("+", subprocess.list2cmdline(args), flush=True)
    subprocess.run(args, cwd=ROOT, env=env, check=True)


def check_pe(path, subsystem=None):
    with path.open("rb") as f:
        dos = f.read(64)
        if len(dos) != 64 or dos[:2] != b"MZ":
            raise SystemExit(f"Missing executable header at {path}")
        f.seek(struct.unpack_from("<I", dos, 60)[0])
        header = f.read(104)
    if (
        len(header) != 104
        or header[:6] != b"PE\0\0\x64\x86"
        or struct.unpack_from("<H", header, 24)[0] != 0x20B
    ):
        raise SystemExit(f"Expected an x64 PE32+ file at {path}")
    if subsystem is not None and struct.unpack_from("<H", header, 24 + 68)[0] != subsystem:
        raise SystemExit(f"Wrong Windows subsystem at {path}, expected {subsystem}")
    if path.suffix == ".exe" and struct.unpack_from("<Q", header, 24 + 72)[0] < STACK:
        raise SystemExit(f"Expected at least {STACK} bytes of stack reserve at {path}")


def vendor_root():
    return Path(subprocess.check_output(["odin", "root"], text=True).strip()) / "vendor"


def copy_runtime(vendor, folder, pair=True):
    for item in DLLS if pair else (LUA_DLL,):
        check_pe(vendor / item)
        shutil.copyfile(vendor / item, folder / Path(item).name)


def check_cross_runtime(folder, pair=True, portable=False):
    """Verify imports against the actual DLL exports without running any PE."""

    def fields(path, option):
        output = subprocess.check_output(["llvm-readobj", option, path], text=True)
        for line in output.splitlines():
            parts = line.split()
            if len(parts) >= 2 and parts[0] in ("Name:", "Symbol:"):
                yield parts[0], parts[1]

    exports = {}
    for item in DLLS if pair else (LUA_DLL,):
        path = folder / Path(item).name
        exports[path.name.lower()] = {name for _, name in fields(path, "--coff-exports")}
    checks = {"sig.exe": {"lua54.dll"}}
    if pair:
        checks.update({"sig-editor.exe": set(exports), "SDL3_ttf.dll": {"sdl3.dll"}})
    if portable:
        checks.update({WORKER: {"lua54.dll"}, "SDL3.dll": set(), "lua54.dll": set()})
    for name, expected in checks.items():
        imported, dll = set(), ""
        for key, value in fields(folder / name, "--coff-imports"):
            if key == "Name:":
                dll = value.lower()
                imported.add(dll)
            elif dll == SYNC_DLL and value not in {"WakeByAddressSingle", "WakeByAddressAll"}:
                raise SystemExit(f"Unexpected Windows synchronization import in {name}: {value}")
            elif dll in exports and value not in exports[dll]:
                raise SystemExit(f"{name} needs {value}, missing in {dll}")
        if portable:
            for dependency in imported - exports.keys():
                if dependency not in SYSTEM_DLLS and not dependency.startswith("api-ms-win-crt-"):
                    raise SystemExit(f"Unbundled dependency in {name}: {dependency}")
        if imported & exports.keys() != expected:
            raise SystemExit(f"Unexpected runtime imports in {name}: {sorted(imported)}")


def native_font():
    font = Path(os.getenv("SIG_FONT") or Path(os.environ["WINDIR"]) / "Fonts" / "segoeui.ttf")
    if not font.is_file():
        raise SystemExit("Set SIG_FONT to a readable font file.")
    return font.resolve()


def check():
    for package in APPS:
        run("odin", "check", package, TARGET, "-vet")
    for suite in (*SUITES, "claphost"):
        run("odin", "check", f"tests/{suite}", TARGET, "-no-entry-point", "-vet")
    for kind in ("clap", "vst3"):
        run("odin", "check", f"tests/{kind}host/fixture", TARGET, "-no-entry-point", "-vet")


def cross_marker(stage):
    # LLVM's MSVC-target object references this floating-point marker.
    marker = stage / "marker.c"
    marker.write_text("int _fltused = 0x9875;\n", encoding="ascii")
    return marker


def sync_import(stage):
    # Odin core:sync links Synchronization.lib for the editor and test runner.
    definition = stage / "sync.def"
    definition.write_text(
        f"LIBRARY {SYNC_DLL}\nEXPORTS\n WakeByAddressSingle\n WakeByAddressAll\n",
        encoding="ascii",
    )
    lib = stage / "sync.lib"
    run("llvm-dlltool", "-m", "i386:x86-64", "-d", definition, "-l", lib)
    return lib


def link_files(zig):
    """Build the standalone NTFS tests for the native release runner."""
    OUTPUT.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=OUTPUT) as work:
        stage = Path(work)
        obj, exe = stage / "files.obj", stage / "files.exe"
        run(
            "odin",
            "test",
            "tests/files",
            TARGET,
            "-build-mode:obj",
            "-use-single-module",
            "-define:ODIN_TEST_THREADS=1",
            "-vet",
            f"-path-prefix-map:{ROOT}=.",
            f"-path-prefix-map:{vendor_root().parent}=odin",
            f"-out:{obj}",
        )
        run(
            zig,
            "build-exe",
            *GNU_FLAGS,
            sync_import(stage),
            "-municode",
            "--subsystem",
            "console",
            "--stack",
            str(STACK),
            cross_marker(stage),
            obj,
            f"-femit-bin={exe}",
        )
        check_pe(exe, CONSOLE)
        exe.replace(OUTPUT / exe.name)


def link_listen_test(zig, stage, marker, vendor, destination):
    """Offscreen desktop test only. No runner or fixture is part of APPS."""
    obj, exe = stage / "listen.obj", stage / LISTEN_TEST
    run(
        "odin",
        "test",
        "apps/desktop",
        TARGET,
        "-build-mode:obj",
        "-use-single-module",
        "-define:SIG_LISTEN_SMOKE=true",
        DESKTOP_FILTER,
        "-define:ODIN_TEST_THREADS=1",
        "-define:ODIN_TEST_INLINE=true",
        "-define:ODIN_TEST_FANCY=false",
        "-vet",
        "-o:speed",
        f"-path-prefix-map:{ROOT}=.",
        f"-path-prefix-map:{vendor.parent}=odin",
        f"-out:{obj}",
    )
    run(
        zig,
        "build-exe",
        *GNU_FLAGS,
        "-municode",
        "--subsystem",
        "console",
        "--stack",
        str(STACK),
        marker,
        obj,
        vendor / LUA_LIB,
        *desktop_inputs(stage, vendor),
        f"-femit-bin={exe}",
    )
    check_pe(exe, CONSOLE)
    exe.replace(destination / LISTEN_TEST)


def link_fixtures(zig, destination=FIXTURES):
    """Test-only modules stay separate from the distributable files."""
    run(zig, "version")
    destination.parent.mkdir(parents=True, exist_ok=True)
    vendor = vendor_root()
    with tempfile.TemporaryDirectory(dir=destination.parent) as work:
        stage = Path(work)
        marker = cross_marker(stage)
        for kind, relative in MODULES.items():
            obj, dll = stage / f"{kind}.obj", stage / f"{kind}.dll"
            run(
                "odin",
                "build",
                f"tests/{kind}host/fixture",
                TARGET,
                "-build-mode:obj",
                "-no-entry-point",
                "-use-single-module",
                "-vet",
                f"-path-prefix-map:{ROOT}=.",
                f"-path-prefix-map:{vendor.parent}=odin",
                f"-out:{obj}",
            )
            run(zig, "build-lib", "-dynamic", *GNU_FLAGS, marker, obj, f"-femit-bin={dll}")
            check_pe(dll)
            exports = subprocess.check_output(["llvm-readobj", "--coff-exports", dll], text=True)
            expected = (
                ("clap_entry",) if kind == "clap" else ("InitDll", "ExitDll", "GetPluginFactory")
            )
            if not all(f"Name: {symbol}\n" in exports for symbol in expected):
                raise SystemExit(f"Missing {kind} fixture export")
            (destination / relative).parent.mkdir(parents=True, exist_ok=True)
            dll.replace(destination / relative)
        link_listen_test(zig, stage, marker, vendor, destination)
        bundle = destination.with_suffix(".zip")
        with zipfile.ZipFile(stage / bundle.name, "w") as archive:
            for relative in FIXTURE_FILES:
                archive.writestr(relative.as_posix(), (destination / relative).read_bytes())
        (stage / bundle.name).replace(bundle)
    print(f"Cross-linked test modules and Listen runner in {destination} and {bundle}")


def portable_lua(zig, stage):
    """Use Lua's own DLL exports and the same MinGW runtime as the two apps."""
    src = Path(os.environ["SIG_LUA_SRC"])
    sources = sorted(f for f in src.glob("*.c") if f.name not in ("lua.c", "luac.c"))
    dll = stage / "lua54.dll"
    run(
        zig,
        "build-lib",
        "-dynamic",
        *GNU_FLAGS,
        "-DLUA_BUILD_AS_DLL",
        *sources,
        f"-femit-bin={dll}",
    )
    check_pe(dll)


def desktop_inputs(stage, vendor):
    if not os.getenv("SIG_PORTMIDI_SRC"):
        raise SystemExit("Use the pinned Windows shell with nix develop .#windows")
    midi = Path(os.environ["SIG_PORTMIDI_SRC"]).resolve()
    sources = [midi / f for f in MIDI_SOURCES]
    for path in sources:
        if not path.is_file():
            raise SystemExit(f"Missing required audio dependency source {path}")
    # Odin's shipped static .libs require the Microsoft CRT.
    # Rebuild the same Windows backends using MinGW instead.
    return [
        sync_import(stage),
        "-ldwmapi",
        "-luuid",
        "-lwinmm",
        "-lole32",
        "-lgdi32",
        "-lshell32",
        vendor / "sdl3/SDL3.lib",
        vendor / "sdl3/ttf/SDL3_ttf.lib",
        "-I",
        midi / "pm_common",
        "-I",
        midi / "porttime",
        vendor / "miniaudio/src/miniaudio.c",
        *sources,
    ]


def cross_link(zig, pair, portable=None, resource=None):
    """Use MinGW's wide entry point and CRT for all objects in the final link."""
    run(zig, "version")
    vendor = vendor_root()
    decoder = vendor / "miniaudio/src/miniaudio.c"
    if not decoder.is_file():
        raise SystemExit(f"Missing decoder source {decoder}")
    output = portable.parent if portable else OUTPUT
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output) as work:
        stage = Path(work)
        marker = cross_marker(stage)
        for package, name in APPS.items():
            desktop = package == "apps/desktop"
            if desktop and not pair:
                continue
            obj, exe = stage / (name + ".obj"), stage / name
            options = []
            # Use the pinned file decoders without audio device code in the CLI.
            extra = ["-DMA_NO_DEVICE_IO", "-DMA_NO_ENGINE", "-DMA_NO_RESOURCE_MANAGER", decoder]
            if desktop:
                options = ["-define:SIG_FONT=C:/Windows/Fonts/segoeui.ttf"]
                extra = desktop_inputs(stage, vendor)
            run(
                "odin",
                "build",
                package,
                TARGET,
                "-build-mode:obj",
                "-use-single-module",
                "-vet",
                "-o:speed",
                f"-path-prefix-map:{ROOT}=.",
                f"-path-prefix-map:{vendor.parent}=odin",
                f"-out:{obj}",
                *options,
            )
            # The desktop and its private worker must never open a console.
            # Both CLI links use the same wmain object and argument handling.
            targets = [exe]
            if portable and not desktop:
                targets.append(stage / WORKER)
            for target in targets:
                gui = desktop or target.name == WORKER
                assets = [resource] if desktop and resource else []
                run(
                    zig,
                    "build-exe",
                    *GNU_FLAGS,
                    "-municode",
                    "--subsystem",
                    "windows" if gui else "console",
                    "--stack",
                    str(STACK),
                    marker,
                    obj,
                    vendor / LUA_LIB,
                    *extra,
                    *assets,
                    f"-femit-bin={target}",
                )
                check_pe(target, GUI if gui else CONSOLE)
        copy_runtime(vendor, stage, pair)
        if portable:
            portable_lua(zig, stage)
        check_cross_runtime(stage, pair, portable=bool(portable))
        if pair:
            dest = portable or CROSS
            dest.mkdir(exist_ok=True)
            files = [*APPS.values(), *(Path(dll).name for dll in DLLS)]
            if portable:
                files.append(WORKER)
            for name in files:
                (stage / name).replace(dest / name)
            print(f"Cross-linked x64 application pair in {dest}")
        else:
            (stage / "lua54.dll").replace(OUTPUT / "lua54.dll")
            (stage / "sig.exe").replace(OUTPUT / "sig-cross.exe")


def check_snapshot(path, width, height):
    with path.open("rb") as f:
        header = f.read(24)
    if (
        header[:8] != b"\x89PNG\r\n\x1a\n"
        or len(header) != 24
        or struct.unpack_from(">II", header, 16) != (width, height)
    ):
        raise SystemExit(f"Unexpected snapshot header in {path}")


def stage_listen(root, release, fixtures):
    stage = root / "Listen"
    stage.mkdir()
    for name in (WORKER, "Inter.ttc", *(Path(dll).name for dll in DLLS)):
        shutil.copyfile(release / name, stage / name)
    for name in FIXTURE_FILES:
        (stage / name).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(fixtures / name, stage / name)
    return stage


def listen_project(stage, cli, invoke):
    with wave.open(str(stage / "input.wav"), "wb") as source:
        source.setparams((2, 2, 48000, 48000, "NONE", ""))
        source.writeframes(struct.pack("<hh", 8192, -4096) * 48000)
    project = "Listen/Listen.sigproj"
    invoke(cli, "new", project, "--json")
    invoke(
        cli,
        "--project",
        project,
        "audio",
        "import",
        "Listen/input.wav",
        "--id",
        "src",
        "--expected-revision",
        "0",
        "--json",
    )
    return stage / "Listen.sigproj" / "project.json"


def check_song(stage, kind):
    """Inspect all three WAVs made by the hidden editor, including Add audio."""
    files = list((stage / f"Song-{kind}.sigproj" / "renders").glob("*.wav"))
    if len(files) != 3:
        raise SystemExit(f"Expected stem, mix and placement renders for {kind}")

    # First four eighth notes have no backing. The track gain halves
    # the stem in the mix. Each fixture halves key 116 on channel 16.
    def prefix(divisor):
        runs = [
            (120, 4096),
            (240, 16384),
            (120, 0),
            (240, 8192),
            (240, 0),
            (27840, 16384),
            (28800, 0),
        ]
        return b"".join(struct.pack("<hh", x // divisor, -x // (2 * divisor)) * n for n, x in runs)

    dry, mix = prefix(1), prefix(2)
    stems = 0
    for path in files:
        with wave.open(str(path), "rb") as wav:
            if (wav.getframerate(), wav.getnchannels(), wav.getsampwidth()) != (48000, 2, 2):
                raise SystemExit(f"Invalid lane print format in {path}")
            head = wav.readframes(57600)
            if wav.getnframes() != 72003:
                raise SystemExit(f"Incorrect print duration in {path}")
            if head == dry:
                tail = bytes(14400 * 4) + struct.pack("<hh", 2048, -1024) * 3
                if wav.readframes(14403) != tail:
                    raise SystemExit(f"Invalid stem timing or tail in {path}")
                stems += 1
            elif head != mix or not any(wav.readframes(14400)):
                raise SystemExit(f"Missing expression or Keys backing in {path}")
            elif wav.readframes(3) != struct.pack("<hh", 1024, -512) * 3:
                raise SystemExit(f"Missing mix tail in {path}")
    if stems != 2:
        raise SystemExit(f"Expected two identical dry renders and one full mix for {kind}")


def check_frozen(stage, cli, invoke):
    """Verify both editor prints independently, then exercise the CLI staging handle."""
    for kind, relative in MODULES.items():
        project = stage / f"Freeze-{kind}.sigproj"
        saved = json.loads((project / "project.json").read_bytes())
        head = saved["project"]
        (row,) = head["freezes"]
        if (row["track"], row["sample"], row["frames"], row["bypassed"]) != (
            "lead",
            "part",
            72003,
            False,
        ):
            raise SystemExit(f"Invalid frozen lane in {project}")
        if head["audio_clips"] or saved["redo"][-1]["project"]["freezes"]:
            raise SystemExit(f"Thaw and undo did not restore just the print in {project}")
        original = edited = None
        prints = list((project / "renders").glob("*.wav"))
        if len(prints) != 2 or len(list((project / "assets").glob("*.freeze.wav"))) != 2:
            raise SystemExit(f"Expected exactly two freeze captures in {project}")
        for path in prints:
            data = path.read_bytes()
            digest = hashlib.sha256(data).hexdigest()
            if (project / "assets" / f"{digest}.freeze.wav").read_bytes() != data:
                raise SystemExit(f"Instrument print changed during publication in {project}")
            with wave.open(str(path), "rb") as wav:
                if (
                    wav.getframerate(),
                    wav.getnchannels(),
                    wav.getsampwidth(),
                    wav.getnframes(),
                ) != (48000, 2, 2, 72003):
                    raise SystemExit(f"Invalid instrument print {path}")
                wav.setpos(960)
                held = wav.readframes(27840)
                if held == struct.pack("<hh", 16384, -8192) * 27840:
                    original = digest
                elif held == struct.pack("<hh", 13288, -6644) * 27840:
                    edited = digest
        if not original or not edited or row["wav_sha256"] != edited:
            raise SystemExit(f"Expected two distinct velocity levels in {project}")
        preset = next(s["preset"] for s in head["samples"] if s["id"] == "part")
        prefix = ("--project", f"{stage.name}/{project.name}")
        result = invoke(
            cli,
            *prefix,
            kind,
            "bounce",
            f"{stage.name}/{relative.parts[0]}",
            "--track",
            "lead",
            "--lane",
            "part",
            "--preset",
            preset,
            "--freeze",
            "--expected-revision",
            str(saved["revision"]),
            "--json",
        )
        if (
            result["revision"] != saved["revision"] + 1
            or result["wav_sha256"] != edited
            or result["source_sha256"] != row["source_sha256"]
        ):
            raise SystemExit(f"CLI differs from desktop in {project}")
        if len(list((project / "assets").glob("*.freeze.wav"))) != 2 or list(
            project.glob(".sig-write-*")
        ):
            raise SystemExit(f"Duplicate or unfinished print found in {project}")
    print("CLAP/VST3 desktop freeze, reprint, thaw, undo and CLI equivalence passed")


def check_channel_print(stage):
    check_snapshot(stage / "clap-source-print.png", 1060, 680)
    check_snapshot(stage / "vst3-source-print.png", 2880, 1800)
    print("CLAP/VST3 reversible pre-insert prints and mixer checks passed")


def check_listen(stage, song):
    # Require both images so a filtered-out Odin test cannot look successful.
    check_snapshot(stage / "clap-listen.png", 1060, 680)
    check_snapshot(stage / "vst3-listen.png", 2120, 1360)
    if song:
        for kind in MODULES:
            check_song(stage, kind)
        print(
            "Hidden channel 16 CLAP/VST3 rehearsal, expression, stem, mix, placement and undo passed"
        )


def smoke_listen(root, launcher, cli, env, fixtures, invoke, version):
    """Test the matching desktop code with the release's worker, font and DLLs."""
    check_pe(fixtures / LISTEN_TEST, CONSOLE)
    stage = stage_listen(root, cli.parent, fixtures)
    release = tuple(map(int, version.split(".")))
    song = release >= (0, 9, 0)
    frozen = release >= (0, 10, 0)
    channel_print = release >= (0, 11, 0)
    manifest = listen_project(stage, cli, invoke)
    before = manifest.read_bytes()
    plugins = "Z:" + str(stage).replace("/", "\\") if launcher else str(stage)
    subprocess.run(
        [*launcher, stage / LISTEN_TEST],
        cwd=stage,
        env=dict(
            env,
            SIG_PLUGIN_DIR=plugins,
            SIG_TEST_SONG="1" if song else "0",
            SIG_TEST_FROZEN="1" if frozen else "0",
            SIG_TEST_PRINT="1" if channel_print else "0",
        ),
        timeout=120,
        check=True,
    )
    check_listen(stage, song)
    if frozen:
        check_frozen(stage, cli, invoke)
    if channel_print:
        check_channel_print(stage)
    if manifest.read_bytes() != before:
        raise SystemExit("Listen changed the project")
    print("Hidden desktop CLAP/VST3 Track, In mix, Listen, Bypass and Stop passed")


def smoke_in(root, launcher, cli, editor, env, fixtures=None, version=None):
    """Use only private data and the hidden software renderer."""

    def invoke(exe, *args, settings=False, status=0):
        command = [*launcher, exe, *args]
        print("+", subprocess.list2cmdline(command), flush=True)
        active = dict(env, SIG_SNAPSHOT_SETTINGS="audio") if settings else env
        result = subprocess.run(
            command,
            cwd=root,
            env=active,
            timeout=120,
            stdout=subprocess.PIPE if exe != editor else None,
        )
        if result.returncode != status:
            raise SystemExit(
                f"Unexpected exit code {result.returncode} from {exe.name}: {result.stdout!r}"
            )
        if exe != editor:
            return json.loads(result.stdout)

    about = invoke(cli, "version", "--json")
    if version and about["version"] != version:
        raise SystemExit(f"Wrong version: expected {version}, found {about['version']}")
    worker = cli.with_name(WORKER)
    if worker.is_file():
        if invoke(worker, "version", "--json") != about:
            raise SystemExit("Worker and console CLI versions do not match")
        if invoke(worker, "version", "bad", "--json", status=2)["ok"]:
            raise SystemExit("Worker ignored invalid request")
        print("Hidden worker stdout and exit codes passed")

    project = "Piano écho.sigproj"
    invoke(cli, "settings", "set", "audio_output", "@offline", "buffer_frames", "128", "--json")
    saved = invoke(cli, "settings", "show", "--json")["settings"]
    if saved["audio_output"] != "@offline" or saved["buffer_frames"] != 128:
        raise SystemExit("Settings did not survive a process restart")
    # A second transaction must replace the existing manifest while the
    # directory is locked, preserving the previous unrelated field.
    invoke(cli, "settings", "set", "buffer_frames", "256", "--json")
    saved = invoke(cli, "settings", "show", "--json")["settings"]
    if saved["audio_output"] != "@offline" or saved["buffer_frames"] != 256:
        raise SystemExit("Replacing existing settings did not preserve the offline output")
    source = invoke(cli, "config", "example", "--json")
    (root / "Workspace.lua").write_text(source["source"], encoding="utf-8", newline="")
    configured = invoke(cli, "config", "install", "Workspace.lua", "--json")
    restored = invoke(cli, "config", "show", "--json")
    if (
        configured["revision"] != source["revision"]
        or restored["workspace"] != "produce"
        or restored["settings"]["new_velocity"] != 103
        or restored["settings"]["audio_output"] != "@offline"
    ):
        raise SystemExit("Lua workspace failed to inherit the local audio preferences")
    invoke(cli, "studio", project, "--style", "hyperhouse", "--json")
    if not (root / project / "project.json").is_file():
        raise SystemExit("Missing Unicode project path")
    report = invoke(cli, "--project", project, "render", "--output", "render.wav", "--json")
    with wave.open(str(root / "render.wav"), "rb") as wav:
        if (
            wav.getnchannels() != 2
            or wav.getsampwidth() != 2
            or wav.getframerate() != report["rate"]
            or wav.getnframes() != report["frames"]
            or not 0 < report["rms"] <= report["peak"]
        ):
            raise SystemExit("Unexpected render result")
    print(f"Rendered {report['frames']} frames, peak {report['peak']}, RMS {report['rms']}")
    invoke(cli, "--project", project, "template", "save", "Mix A", "--json")
    invoke(cli, "template", "new", "Mix A", "Another", "--json")
    invoke(cli, "--project", "Another.sigproj", "render", "--output", "copy.wav", "--json")
    if not filecmp.cmp(root / "render.wav", root / "copy.wav", shallow=False):
        raise SystemExit("Template audio changed")
    copied = invoke(cli, "reference", "copy.wav", "Reference", "--json")
    if copied["frames"] != report["frames"]:
        raise SystemExit("Reference duration changed")
    invoke(cli, "--project", "Reference.sigproj", "render", "--output", "check.wav", "--json")
    if not filecmp.cmp(root / "render.wav", root / "check.wav", shallow=False):
        raise SystemExit("Recording changed at its native rate")
    print("Lua profile, template and reference audio round trips passed")
    for image in ("editor.png", "settings.png"):
        invoke(editor, project, "--snapshot", image, settings=image == "settings.png")
        check_snapshot(root / image, 1440, 900)
    if filecmp.cmp(root / "editor.png", root / "settings.png", shallow=False):
        raise SystemExit("Settings snapshot did not change the editor")
    print("Settings, Unicode project, stereo WAV and two 1440 × 900 snapshots passed")
    if fixtures:
        for kind, relative in MODULES.items():
            check_pe(fixtures / relative)
            target = root / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(fixtures / relative, target)
            module = relative.parts[0]
            desc = invoke(cli, kind, "inspect", module, "--json")
            tone = desc["classes"][1]["id"]
            state, dry, wet = f"{kind}.sigstate", f"{kind}-dry.wav", f"{kind}-wet.wav"
            saved = invoke(
                cli,
                kind,
                "save-state",
                module,
                "--plugin-id",
                tone,
                "--set",
                "10=0.25",
                "--output",
                state,
                "--json",
            )
            synth = invoke(
                cli,
                kind,
                "bounce",
                module,
                "--state",
                state,
                "--notes",
                "60:127:0:100",
                # At this rate the fixtures learn their real timing on the first block.
                "--rate",
                "44001",
                "--output",
                dry,
                "--json",
            )
            effect = invoke(
                cli, kind, "bounce", module, dry, "--set", "1=0.5", "--output", wet, "--json"
            )
            if (
                saved["state_kind"] != "native"
                or synth["id"] != tone
                or synth["peak"] != 0.25
                or effect["peak"] != 0.125
            ):
                raise SystemExit(f"Unexpected {kind} state or render result")
            for path, result, amplitude, silence in ((dry, synth, 8192, 3), (wet, effect, 4096, 6)):
                expected = struct.pack("<hh", amplitude, -amplitude // 2) * 4400 + bytes(
                    4 * silence
                )
                with wave.open(str(root / path), "rb") as wav:
                    if (
                        result["latency_frames"] != 512
                        or result["tail_frames"] != 3
                        or result["rendered_frames"] != 4400 + silence
                        or wav.getframerate() != 44001
                        or wav.getnframes() != 4400 + silence
                        or wav.getnchannels() != 2
                        or wav.getsampwidth() != 2
                        or wav.readframes(4400 + silence) != expected
                    ):
                        raise SystemExit(f"Incorrect {kind} timing or samples in {path}")
            print(f"{kind} native state, instrument, effect and latency compensation passed")
        if version:
            smoke_listen(root, launcher, cli, env, fixtures, invoke, version)


def smoke(folder, wine=None, font=None, fixtures=None, version=None):
    """No compiler required. A Wine run gets a disposable, private prefix."""
    if os.name != "nt" and not wine:
        raise SystemExit("Use --wine wine on a Linux machine or run smoke on Windows")
    check_pe(folder / "sig.exe", CONSOLE)
    check_pe(folder / "sig-editor.exe", GUI)
    for dll in DLLS:
        check_pe(folder / Path(dll).name)
    bundled = (folder / "Inter.ttc").is_file()
    if version:
        check_pe(folder / WORKER, GUI)
        if not bundled:
            raise SystemExit("Portable release is missing Inter.ttc")
    with tempfile.TemporaryDirectory(prefix="sig-smoke-") as tmp:
        root = Path(tmp).resolve()
        env = {k: v for k, v in os.environ.items() if not k.startswith(("SIG_", "SDL_"))}
        launch, server = [], None
        config = str(root / "config")
        selected = font or (None if bundled else os.getenv("SIG_FONT"))
        if selected:
            env["SIG_FONT"] = str(Path(selected).resolve(strict=True))
        if wine:
            binary = shutil.which(wine)
            if not binary or not (selected or bundled):
                raise SystemExit("Supply a Wine binary and a host font with --font or SIG_FONT")
            server = shutil.which("wineserver", path=str(Path(binary).parent)) or shutil.which(
                "wineserver"
            )
            if not server:
                raise SystemExit("Wine smoke requires wineserver for prefix cleanup")
            launch = [binary]
            config = r"C:\sig-test"
            if selected:
                title = "Smoke" + Path(selected).suffix
                shutil.copyfile(env["SIG_FONT"], root / title)
                env["SIG_FONT"] = title
            env.update(
                WINEPREFIX=str(root / "prefix"),
                WINEDEBUG="-all",
                WINEDLLOVERRIDES="mscoree,mshtml=",
            )
        env.update(
            SIG_CONFIG_HOME=config,
            SIG_SAMPLE_LIBRARY=config + r"\Samples",
            SIG_PLUGIN_DIR=config + r"\Plugins",
        )
        try:
            smoke_in(
                root, launch, folder / "sig.exe", folder / "sig-editor.exe", env, fixtures, version
            )
        finally:
            if server and (root / "prefix").is_dir():
                subprocess.run([server, "-k"], env=env, timeout=10)
                subprocess.run([server, "-w"], env=env, timeout=20, check=True)


def native(test):
    if os.name != "nt":
        raise SystemExit(
            "Use build and test in Windows x64. Use check, link-cli or link-pair here."
        )
    vendor = vendor_root()
    for item in (*LIBS, *DLLS):
        if not (vendor / item).is_file():
            raise SystemExit(f"Missing {item} in {vendor}. Use a complete Windows Odin release.")
    font = native_font()
    OUTPUT.mkdir(parents=True, exist_ok=True)
    copy_runtime(vendor, OUTPUT)
    for package, name in APPS.items():
        desktop = name == "sig-editor.exe"
        # MSVC otherwise expects wWinMain for a GUI. Odin supplies wmain.
        linker = STACK_FLAG + (" /SUBSYSTEM:WINDOWS /ENTRY:wmainCRTStartup" if desktop else "")
        args = [f"-define:SIG_FONT={font.resolve().as_posix()}"] if desktop else []
        run(
            "odin",
            "build",
            package,
            TARGET,
            "-vet",
            "-o:speed",
            f"-out:{OUTPUT / name}",
            linker,
            *args,
        )
        check_pe(OUTPUT / name, GUI if desktop else CONSOLE)
    if not test:
        return
    with tempfile.TemporaryDirectory(prefix="sig-windows-") as tmp:
        root = Path(tmp)
        # Fixture tests also spawn temporary executables outside OUTPUT.
        env = dict(
            os.environ,
            PATH=str(OUTPUT) + os.pathsep + os.environ["PATH"],
            SIG_CONFIG_HOME=str(root / "config"),
            SIG_SAMPLE_LIBRARY=str(root / "samples"),
            SIG_FONT=str(font),
            SIG_PLUGIN_DIR=str(root / "plugins"),
            PYTHONUTF8="1",
        )
        (root / "plugins").mkdir()
        for suite in (*SUITES, "desktop"):
            package = "apps/desktop" if suite == "desktop" else f"tests/{suite}"
            run(
                "odin",
                "test",
                package,
                f"-out:{OUTPUT / suite}-tests.exe",
                "-define:ODIN_TEST_THREADS=1",
                STACK_FLAG,
                env=env,
            )
        cli = OUTPUT / "sig.exe"
        for suite in ("library_cli", "effect_cli", "keys_cli", "settings_cli"):
            run(sys.executable, ROOT / "tests" / f"{suite}.py", cli, env=env)
        run(sys.executable, ROOT / "tests/pluginhost.py", cli, "--desktop", env=env)
        run(sys.executable, ROOT / "tests/track_print.py", cli, env=env)
    smoke(OUTPUT, font=font)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "command",
        choices=(
            "check",
            "build",
            "test",
            "smoke",
            "link-cli",
            "link-pair",
            "link-fixtures",
            "link-files",
        ),
    )
    parser.add_argument("--zig", default="zig", help="Zig binary for cross-linking")
    parser.add_argument(
        "--folder", type=Path, help="Directory containing both executables and their DLLs"
    )
    parser.add_argument("--wine", help="Run smoke under this Wine binary in a temporary prefix")
    parser.add_argument(
        "--font", type=Path, help="Host TTF or TTC file for smoke (defaults to SIG_FONT)"
    )
    parser.add_argument(
        "--fixtures", type=Path, help="Execute trusted link-fixtures modules in this folder"
    )
    args = parser.parse_args()
    if args.command == "smoke":
        folder = args.folder or (CROSS if args.wine else OUTPUT)
        smoke(folder.resolve(), args.wine, args.font, args.fixtures)
        return
    run("odin", "version")
    if args.command == "check":
        check()
    elif args.command == "link-files":
        link_files(args.zig)
    elif args.command == "link-fixtures":
        link_fixtures(args.zig)
    elif args.command in ("link-cli", "link-pair"):
        cross_link(args.zig, pair=args.command == "link-pair")
    else:
        native(args.command == "test")


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as error:
        if error.stdout:
            sys.stderr.buffer.write(error.stdout)
        sys.exit(error.returncode)
    except subprocess.TimeoutExpired as error:
        sys.exit(str(error))
    except OSError as error:
        sys.exit(str(error))
