"""Build the shared app skeleton for the watcher, Nix and portable releases."""

import plistlib
import shutil
import struct
import subprocess
import sys
import tempfile
from pathlib import Path


def chunk(kind, payload):
    return kind + struct.pack(">I", len(payload) + 8) + payload


def bundle(binary, dest):
    version = subprocess.check_output([binary.with_name("sig").absolute(), "--version"], text=True)
    version = version.strip().removeprefix("Sig ")
    contents = dest / "Contents"
    resources = contents / "Resources"
    executable = contents / "MacOS" / "sig-editor"
    resources.mkdir(parents=True, exist_ok=True)
    executable.parent.mkdir(exist_ok=True)
    # Replace by rename so a running version keeps its mapped executable.
    for source, target in [
        (binary, executable),
        (binary.with_name("sig"), executable.with_name("sig")),
    ]:
        temporary = target.with_suffix(".new")
        shutil.copyfile(source, temporary)
        temporary.chmod(0o755)
        temporary.replace(target)
    with tempfile.TemporaryDirectory() as scratch:
        subprocess.run([binary.absolute(), "--iconset", scratch], check=True)
        icons = b"".join(
            chunk(tag, (Path(scratch) / f"{size}.png").read_bytes())
            for size, tag in [
                (16, b"icp4"),
                (32, b"icp5"),
                (64, b"icp6"),
                (128, b"ic07"),
                (256, b"ic08"),
                (512, b"ic09"),
                (1024, b"ic10"),
            ]
        )
    (resources / "Sig.icns").write_bytes(chunk(b"icns", icons))
    info = dict(
        CFBundleExecutable="sig-editor",
        CFBundleName="Sig",
        CFBundleDisplayName="Sig",
        CFBundleIconFile="Sig.icns",
        CFBundlePackageType="APPL",
        CFBundleIdentifier="local.sig.workstation",
        CFBundleShortVersionString=version,
        CFBundleVersion=version,
        LSMinimumSystemVersion="14.0",
        NSHighResolutionCapable=True,
        NSMicrophoneUsageDescription="Record audio into the current Sig project when you start a take.",
        LSApplicationCategoryType="public.app-category.music",
    )
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    return version


if __name__ == "__main__":
    bundle(*map(Path, sys.argv[1:]))
