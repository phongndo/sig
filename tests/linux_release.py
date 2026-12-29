"""Audit a Linux x64 release and run the extracted programs outside their directory."""

import re
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

from release_contract import verify_release

LOADER = "/lib64/ld-linux-x86-64.so.2"
SYSTEM = {
    Path(LOADER).name,
    "libc.so.6",
    "libdl.so.2",
    "libm.so.6",
    "libpthread.so.0",
    "libasound.so.2",
    "libfreetype.so.6",
    "libharfbuzz.so.0",
}
BUNDLED = {"libSDL3.so.0", "libSDL3_ttf.so.0", "libportmidi.so.2"}


def inspect(path, app):
    def elf(flag):
        return subprocess.check_output(["patchelf", flag, path], text=True).strip()

    assert elf("--print-rpath") == ("$ORIGIN/lib" if app else "$ORIGIN"), path
    if app:
        assert elf("--print-interpreter") == LOADER, path
    else:
        assert elf("--print-soname") == path.name, path
    assert b"/nix/store/" not in path.read_bytes(), path
    needed = set(elf("--print-needed").splitlines())
    assert needed <= SYSTEM | BUNDLED, (path, needed - SYSTEM - BUNDLED)
    versions = subprocess.check_output(["readelf", "--version-info", path], text=True)
    glibc = max(tuple(map(int, v.split("."))) for v in re.findall(r"GLIBC_([\d.]+)", versions))
    assert glibc <= (2, 38), (path, glibc)
    print(path.name, glibc, sorted(needed), flush=True)


def test(archive, dest, loader=None, library_path=None):
    with tarfile.open(archive) as bundle:
        assert all(m.isfile() or m.isdir() for m in bundle)
        bundle.extractall(dest, filter="data")

    root = dest / archive.name.removesuffix(".tar.gz")
    for name in ["LICENSE", "THIRD_PARTY.md", "linux.md", "Inter.ttc"]:
        assert (root / name).stat().st_size > 0
    for notice in ["Inter", "SDL3", "SDL3_ttf", "PortMidi", "Lua", "VST3"]:
        assert (root / "licenses" / f"{notice}.txt").stat().st_size > 0
    assert {p.name for p in (root / "lib").iterdir()} == BUNDLED
    for lib in sorted(BUNDLED):
        inspect(root / "lib" / lib, False)
    sig, editor = root / "sig", root / "sig-editor"
    env = {"HOME": str(dest)}
    for app in (sig, editor):
        inspect(app, True)
        if loader:
            # A Nix sandbox has no /lib64. Only rewrite the test copy,
            # preserving the executable identity used to locate the font.
            subprocess.run(["patchelf", "--set-interpreter", loader, app], check=True)
            env["LD_LIBRARY_PATH"] = library_path

    project = dest / "Test.sigproj"
    wav = dest / "Song.wav"
    png = dest / "Editor.png"
    for cmd in (
        [sig, "studio", project],
        [sig, "render", "--project", project, "--output", wav],
        [editor, project, "--snapshot", png],
    ):
        subprocess.run(cmd, env=env, cwd=dest, timeout=60, check=True)
    assert wav.stat().st_size > 44
    assert png.read_bytes().startswith(b"\x89PNG\r\n\x1a\n")
    verify_release(sig, dest, env)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="Sig release ") as tmp:
        test(Path(sys.argv[1]), Path(tmp), *sys.argv[2:])
