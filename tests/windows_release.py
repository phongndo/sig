"""Inspect a Windows release ZIP on the cross-compiling host without executing it."""

import hashlib
import subprocess
import sys
import tempfile
import warnings
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import release_windows as release
import windows


def test_fixtures():
    names = [m.as_posix() for m in windows.FIXTURE_FILES]
    assert release.FILES.isdisjoint(names)
    with tempfile.TemporaryDirectory() as temp:
        source = Path(temp) / "fixtures.zip"
        target = Path(temp) / "fixtures"
        with zipfile.ZipFile(source, "w") as archive:
            for name in names:
                archive.writestr(name, name.encode())
        release.unpack_fixtures(source, target)
        for name in names:
            assert (target / name).read_text() == name
        # Exercise the real stage layout even on a host that cannot run the PE files.
        package = Path(temp) / "Release folder"
        package.mkdir()
        shipped = [windows.WORKER, "Inter.ttc", *(Path(lib).name for lib in windows.DLLS)]
        for item in shipped:
            (package / item).write_bytes(item.encode())
        stage = windows.stage_listen(Path(temp), package, target)
        for item in [*names, *shipped]:
            assert (stage / item).read_bytes() == item.encode()
        for members, size, method in (
            (names[:-1], 1, zipfile.ZIP_STORED),
            ([*names, "../unexpected"], 1, zipfile.ZIP_STORED),
            ([*names, names[0]], 1, zipfile.ZIP_STORED),
            (names, 1, zipfile.ZIP_DEFLATED),
            (names, 0, zipfile.ZIP_STORED),
            (names, 16 * 1024 * 1024 + 1, zipfile.ZIP_STORED),
        ):
            with warnings.catch_warnings(), zipfile.ZipFile(source, "w", method) as archive:
                warnings.filterwarnings("ignore", "Duplicate name:")
                for i, name in enumerate(members):
                    archive.writestr(name, bytes(size if i == 0 else 1))
            try:
                release.unpack_fixtures(source, Path(temp) / "bad")
            except SystemExit:
                assert not (Path(temp) / "bad").exists()
            else:
                raise AssertionError(f"Unexpectedly accepted {members!r}, {size}, {method}")
    print("Plug-in fixture archive checks passed")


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
    test_fixtures()
    test(Path(sys.argv[1]))
