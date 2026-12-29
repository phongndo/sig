"""Inspect a Windows release ZIP on the cross-compiling host without executing it."""

import hashlib
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import release_windows as release
import windows


def test(path):
    checksum = hashlib.sha256(path.read_bytes()).hexdigest()
    assert path.with_suffix(".zip.sha256").read_text().strip() == f"{checksum}  {path.name}"
    with tempfile.TemporaryDirectory() as temp, zipfile.ZipFile(path) as archive:
        release.contents(archive, path.stem)
        archive.extractall(temp)
        root = Path(temp) / path.stem
        for name in ("LICENSE", "THIRD_PARTY.md"):
            assert (root / name).read_bytes() == (windows.ROOT / name).read_bytes()
        assert (root / "Inter.ttc").read_bytes().startswith(b"ttcf")
        for name in release.NOTICES:
            assert (root / f"licenses/{name}.txt").stat().st_size > 500, name
        for binary in (*root.glob("*.exe"), *root.glob("*.dll")):
            subsystem = None
            if binary.suffix == ".exe":
                subsystem = windows.CONSOLE if binary.name == "sig.exe" else windows.GUI
            windows.check_pe(binary, subsystem)
            data = binary.read_bytes()
            assert b"/nix/store/" not in data and bytes(windows.ROOT) not in data, binary
        windows.check_cross_runtime(root, portable=True)
        resources = subprocess.check_output(
            ["llvm-readobj", "--coff-resources", root / "sig-editor.exe"], text=True
        )
        assert "Type: GROUP_ICON" in resources and "Type: VERSIONINFO" in resources
    print(f"Windows x64 release checks passed for {path.name}")


if __name__ == "__main__":
    test(Path(sys.argv[1]))
