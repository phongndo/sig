"""Audit both macOS release archives, then exercise an extracted app in isolation."""

import json
import plistlib
import re
import subprocess
import sys
import tempfile
import wave
import zipfile
from pathlib import Path

from release_contract import verify_release


def inspect(path, frameworks):
    data = path.read_bytes()
    assert b"/nix/store/" not in data and b"/Users/" not in data, path
    assert subprocess.check_output(["/usr/bin/lipo", "-archs", path]).strip() == b"arm64", path
    commands = subprocess.check_output(["/usr/bin/otool", "-l", path], text=True)
    minimum = re.search(r"\bminos (\d+\.\d+)", commands)
    assert minimum and float(minimum[1]) <= 14, path
    prefix = "@loader_path/" if path.parent == frameworks else "@loader_path/../Frameworks/"
    deps = subprocess.check_output(["/usr/bin/otool", "-L", path], text=True)
    for line in deps.splitlines()[1:]:
        name = line.strip().split(" (")[0]
        if name.startswith(("/System/Library/", "/usr/lib/")):
            continue
        assert name == prefix + Path(name).name, (path, name)
        assert (frameworks / Path(name).name).is_file(), (path, name)


def test(archive, source, dest):
    with zipfile.ZipFile(source) as sources:
        assert sources.testzip() is None
        files = {Path(p).name for p in sources.namelist()}
        for pattern in (
            "glib-*.tar.xz",
            "gettext-*.tar.gz",
            "*.patch",
            "release_macos.py",
            "NIXPKGS-LICENSE",
        ):
            assert any(Path(p).match(pattern) for p in files), pattern
    subprocess.run(["/usr/bin/ditto", "-x", "-k", archive, dest], check=True)
    app = dest / "Sig.app"
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app], check=True)
    contents = app / "Contents"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    version = info["CFBundleShortVersionString"]
    assert archive.name == f"Sig-{version}-macos-arm64.zip"
    assert source.stem == archive.stem + "-sources"
    resources = contents / "Resources"
    for rel in (
        "LICENSE",
        "THIRD_PARTY.md",
        "macos.md",
        "licenses/sources.txt",
        "licenses/inter/LICENSE.txt",
        "licenses/glib/LGPL-2.1-or-later.txt",
        "licenses/gettext/COPYING.LIB",
    ):
        assert (resources / rel).stat().st_size > 0, rel
    assert (resources / "Inter.ttc").read_bytes().startswith(b"ttcf")
    assert (resources / info["CFBundleIconFile"]).read_bytes().startswith(b"icns")
    frameworks = contents / "Frameworks"
    binaries = contents / "MacOS"
    for binary in [*binaries.iterdir(), *frameworks.iterdir()]:
        inspect(binary, frameworks)
    for binary in binaries.iterdir():
        assert b"sig-coreaudio-buffer-readback-v1" in binary.read_bytes(), binary

    home = dest / "Fresh Home"
    home.mkdir()
    env = {
        "HOME": str(home),
        "TMPDIR": str(home),
        "PATH": "/usr/bin:/bin",
        "DYLD_PRINT_LIBRARIES": "1",
    }

    def run(*args):
        result = subprocess.run(args, cwd=home, env=env, timeout=60, capture_output=True)
        assert result.returncode == 0, (args, result.stdout, result.stderr)
        assert b"/nix/store/" not in result.stderr, result.stderr
        return result.stdout

    sig, editor = binaries / "sig", binaries / info["CFBundleExecutable"]
    assert run(sig, "--version").decode().strip() == f"Sig {version}"
    project, wav, png = home / "Smoke.sigproj", home / "song.wav", home / "editor.png"
    run(sig, "studio", project)
    assert json.loads(run(sig, "--project", project, "inspect", "--json"))["ok"]
    run(sig, "--project", project, "render", "--output", wav, "--rate", "48000")
    with wave.open(str(wav)) as audio:
        assert audio.getnchannels() == 2 and audio.getframerate() == 48000
        assert any(audio.readframes(48000))
    run(editor, project, "--snapshot", png)
    assert png.read_bytes().startswith(b"\x89PNG\r\n\x1a\n")
    verify_release(sig, home, env)
    print(f"Sig {version}: signed arm64 app, CLI, audio, editor and source archives verified")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="Sig release ") as tmp:
        test(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), Path(tmp))
