"""Build a portable x64 ZIP or smoke-test that exact ZIP on Windows or Wine."""

import argparse
import hashlib
import os
import re
import shutil
import struct
import tempfile
import zipfile
from contextlib import contextmanager
from pathlib import Path

import windows

ROOT = windows.ROOT
OUTPUT = ROOT / "build" / "windows-release"
VERSION = r"[0-9]+\.[0-9]+\.[0-9]+"
FONT_DEPS = ("freetype", "harfbuzz", "plutosvg", "plutovg")
NOTICES = ("inter", "lua", "mingw-w64", "zig", "stb-vorbis", *FONT_DEPS)
FILES = {
    *windows.APPS.values(),
    windows.WORKER,
    *(Path(dll).name for dll in windows.DLLS),
    "Inter.ttc",
    "START HERE.txt",
    "LICENSE",
    "THIRD_PARTY.md",
    *(f"licenses/{name}.txt" for name in NOTICES),
}


def app_resources(stage, editor, version):
    icons = stage / "icons"
    icons.mkdir()
    windows.run(editor, "--iconset", icons)
    sizes = (16, 32, 64, 128, 256)
    entries = bytearray(struct.pack("<HHH", 0, 1, len(sizes)))
    pixels = bytearray()
    for size in sizes:
        data = (icons / f"{size}.png").read_bytes()
        if struct.unpack_from(">II", data, 16) != (size, size):
            raise SystemExit(f"Wrong dimensions in {size}.png")
        offset = 6 + 16 * len(sizes) + len(pixels)
        entries += struct.pack("<BBBBHHII", size % 256, size % 256, 0, 0, 1, 32, len(data), offset)
        pixels += data
    icon = stage / "Sig.ico"
    icon.write_bytes(entries + pixels)
    source = stage / "Sig.rc"
    result = stage / "Sig.res"
    numeric = version.replace(".", ",") + ",0"
    source.write_text(
        f"""1 ICON "{icon}"
1 VERSIONINFO
FILEVERSION {numeric}
PRODUCTVERSION {numeric}
FILEOS 0x40004
FILETYPE 1
BEGIN
    BLOCK "StringFileInfo"
    BEGIN
        BLOCK "040904b0"
        BEGIN
            VALUE "ProductName", "Sig"
            VALUE "FileDescription", "Sig music editor"
            VALUE "ProductVersion", "{version}"
            VALUE "FileVersion", "{version}"
            VALUE "OriginalFilename", "sig-editor.exe"
        END
    END
    BLOCK "VarFileInfo"
    BEGIN
        VALUE "Translation", 0x0409, 1200
    END
END
""",
        encoding="utf-8",
    )
    windows.run("zig", "rc", "/:no-preprocess", "/n", "--", source, result)
    return result


def extras(folder, version):
    for name in ("LICENSE", "THIRD_PARTY.md"):
        shutil.copyfile(ROOT / name, folder / name)
    shutil.copyfile(os.environ["SIG_FONT"], folder / "Inter.ttc")
    (folder / "START HERE.txt").write_text(
        f"""Sig {version} for Windows 10/11 x64

Extract the entire ZIP to a folder. Keep the files together.
Double-click sig-editor.exe to start making music.
Use sig.exe --help from a terminal for command-line tools.
Sig runs sig-worker.exe privately for plug-ins.

This build uses the Windows Universal C Runtime. All other required
runtime libraries and the Inter font are included in this folder.
Sig is distributed under the MIT License. See LICENSE, THIRD_PARTY.md
and licenses for terms and credits. This software is based in part
on the work of the FreeType Team (https://freetype.org/).
""",
        encoding="utf-8",
        newline="\r\n",
    )
    licenses = folder / "licenses"
    licenses.mkdir()
    vendor = windows.vendor_root()
    for name in FONT_DEPS:
        shutil.copyfile(vendor / f"sdl3/ttf/LICENSE.{name}.txt", licenses / f"{name}.txt")
    shutil.copyfile(Path(os.environ["SIG_INTER_SRC"]) / "LICENSE.txt", licenses / "inter.txt")
    shutil.copyfile(os.environ["SIG_MINGW_NOTICE"], licenses / "mingw-w64.txt")
    shutil.copyfile(os.environ["SIG_ZIG_NOTICE"], licenses / "zig.txt")
    header = (Path(os.environ["SIG_LUA_SRC"]) / "lua.h").read_text(encoding="utf-8")
    lua = header[header.rindex("* Copyright (C)") :].split("\n**********")[0]
    (licenses / "lua.txt").write_text(lua + "\n", encoding="utf-8")
    vorbis = (vendor / "stb/src/stb_vorbis.c").read_text(encoding="utf-8")
    mit = vorbis[vorbis.rindex("ALTERNATIVE A - MIT License") :].split("\n-------")[0]
    (licenses / "stb-vorbis.txt").write_text(mit + "\n", encoding="utf-8")


def contents(archive, prefix):
    members = archive.infolist()
    expected = {f"{prefix}/{name}" for name in FILES}
    if len(members) != len(expected) or set(archive.namelist()) != expected:
        raise SystemExit("Missing, repeated or unexpected file in Windows archive")
    if any(m.file_size == 0 for m in members) or sum(m.file_size for m in members) > 128 << 20:
        raise SystemExit("Invalid size in Windows archive")


def build(editor):
    api = (ROOT / "src/api/api.odin").read_text(encoding="utf-8")
    version = re.search(rf'^VERSION :: "({VERSION})"$', api, re.MULTILINE)[1]
    prefix = f"Sig-{version}-windows-x64"
    OUTPUT.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=OUTPUT) as temp:
        stage = Path(temp)
        folder = stage / prefix
        resource = app_resources(stage, editor.resolve(strict=True), version)
        windows.cross_link("zig", True, portable=folder, resource=resource)
        extras(folder, version)
        path = stage / f"{prefix}.zip"
        with zipfile.ZipFile(path, "w") as archive:
            for name in sorted(FILES):
                info = zipfile.ZipInfo(f"{prefix}/{name}")
                archive.writestr(info, (folder / name).read_bytes(), zipfile.ZIP_DEFLATED)
            contents(archive, prefix)
        checksum = f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.name}\n"
        path.replace(OUTPUT / path.name)
        (OUTPUT / f"{path.name}.sha256").write_text(checksum, encoding="ascii")
        print(OUTPUT / path.name)
        print(checksum, end="")


@contextmanager
def unpack(path):
    match = re.fullmatch(rf"Sig-({VERSION})-windows-x64\.zip", path.name)
    if not match:
        raise SystemExit("Expected Sig-X.Y.Z-windows-x64.zip")
    with tempfile.TemporaryDirectory(prefix="Sig écho 音楽 ") as temp:
        with zipfile.ZipFile(path) as archive:
            contents(archive, path.stem)
            archive.extractall(temp)
        yield Path(temp) / path.stem, match[1]


def unpack_fixtures(path, destination):
    """Only the test modules and Listen runner, never archive-supplied paths."""
    limit = 16 * 1024 * 1024
    if path.stat().st_size > len(windows.FIXTURE_FILES) * limit + 4096:
        raise SystemExit("Unexpected fixture archive size")
    with zipfile.ZipFile(path) as archive:
        modules = windows.FIXTURE_FILES
        if sorted(archive.namelist()) != sorted(m.as_posix() for m in modules):
            raise SystemExit("Unexpected plug-in fixtures")
        for info in archive.infolist():
            if info.compress_type != zipfile.ZIP_STORED or not 0 < info.file_size <= limit:
                raise SystemExit("Unexpected fixture encoding or size")
        for module in modules:
            target = destination / module
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(archive.read(module.as_posix()))


def verify(path, wine, fixtures):
    with unpack(path) as (folder, version):
        if fixtures and not fixtures.is_dir():
            unpack_fixtures(fixtures, folder.parent / "fixtures")
            fixtures = folder.parent / "fixtures"
        windows.smoke(folder, wine=wine, fixtures=fixtures, version=version)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--editor", type=Path, default=ROOT / "build/sig-editor", help="Native icon renderer"
    )
    parser.add_argument(
        "--verify", type=Path, help="Smoke-test a trusted release ZIP instead of building"
    )
    parser.add_argument("--wine", help="Wine executable for verification on Linux")
    parser.add_argument(
        "--fixtures",
        type=Path,
        help="Trusted link-fixtures folder or ZIP with modules and test runner",
    )
    args = parser.parse_args()
    if args.verify:
        verify(args.verify, args.wine, args.fixtures)
    else:
        build(args.editor)
