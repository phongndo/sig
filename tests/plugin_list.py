"""Deterministic offline tests for `sig plugin list [DIRECTORY]`."""

import json
import subprocess
import sys
import tempfile
from pathlib import Path

sig = Path(sys.argv[1]).resolve()


def run_json(*args, exit_code=0):
    proc = subprocess.run([sig, *args, "--json"], capture_output=True, timeout=15)
    assert proc.returncode == exit_code, (args, proc.returncode, proc.stdout, proc.stderr)
    assert proc.stderr == b"", proc.stderr
    obj = json.loads(proc.stdout)
    assert obj["ok"] == (exit_code == 0), obj
    return obj


def run_text(*args, exit_code=0):
    proc = subprocess.run([sig, *args], capture_output=True, timeout=15)
    assert proc.returncode == exit_code, (args, proc.returncode, proc.stdout, proc.stderr)
    return proc.stdout.decode(), proc.stderr.decode()


def make_macos_bundle(bundle_dir: Path, binary_name: str):
    macos = bundle_dir / "Contents" / "MacOS"
    macos.mkdir(parents=True)
    (bundle_dir / "Contents" / "Info.plist").write_text("stub")
    # Empty 0-byte dummy binary: discovery must never dlopen or execute it.
    (macos / binary_name).write_bytes(b"")


def make_linux_vst3_bundle(bundle_dir: Path, binary_name: str):
    arch = bundle_dir / "Contents" / "x86_64-linux"
    arch.mkdir(parents=True)
    (arch / binary_name).write_bytes(b"")


def main():
    with tempfile.TemporaryDirectory(prefix="sig plugin list ") as tmp_str:
        tmp = Path(tmp_str)
        scan_dir = tmp / "plugins"
        outside_dir = tmp / "outside"
        scan_dir.mkdir()
        outside_dir.mkdir()

        # Valid plugin outside scan_dir to prove hostile symlinks cannot escape.
        make_macos_bundle(outside_dir / "Escaped.vst3", "Escaped")

        # Valid fake bundles and Linux flat CLAP file inside scan_dir.
        make_macos_bundle(scan_dir / "Alpha Synth.component", "Alpha Synth")
        vendor = scan_dir / "Vendor"
        vendor.mkdir()
        make_macos_bundle(vendor / "Klavier.vst3", "Klavier")
        make_linux_vst3_bundle(vendor / "LinuxVerb.vst3", "LinuxVerb.so")
        make_macos_bundle(scan_dir / "BundleClap.clap", "BundleClap")
        (vendor / "FlatClap.clap").write_bytes(b"stub-clap")
        # Unrelated file ignored quietly.
        (scan_dir / "notes.txt").write_text("ignore")

        # Hostile symlinks inside scan_dir.
        (scan_dir / "link-outside").symlink_to(outside_dir, target_is_directory=True)
        (scan_dir / "Symlinked.vst3").symlink_to(
            outside_dir / "Escaped.vst3", target_is_directory=True
        )

        # Malformed plugin entries inside scan_dir.
        (scan_dir / "FakeFile.vst3").write_bytes(b"not-a-bundle")
        (scan_dir / "FakeFile.component").write_bytes(b"not-a-bundle")
        (scan_dir / "Empty.clap").write_bytes(b"")
        (scan_dir / "MissingContents.vst3").mkdir()
        (scan_dir / "MissingPlist.component" / "Contents" / "MacOS").mkdir(parents=True)
        sym_bundle = scan_dir / "SymContents.vst3"
        sym_bundle.mkdir()
        (sym_bundle / "Contents").symlink_to(
            outside_dir / "Escaped.vst3" / "Contents", target_is_directory=True
        )

        # 1. Structured JSON scan of custom directory.
        res = run_json("plugin", "list", str(scan_dir))
        assert res["count"] == 5, res
        assert res["diagnostic_count"] == 8, res
        assert len(res["diagnostics"]) == 8, res
        assert res["truncated"] is False
        assert res["scanned"] >= 14
        assert res["roots"] == [str(scan_dir)]

        items = res["plugins"]
        assert [(x["format"], x["kind"], x["name"]) for x in items] == [
            ("au", "bundle", "Alpha Synth"),
            ("vst3", "bundle", "Klavier"),
            ("vst3", "bundle", "LinuxVerb"),
            ("clap", "bundle", "BundleClap"),
            ("clap", "file", "FlatClap"),
        ], items
        # Explicit filesystem metadata only (no inferred vendor/version/uid).
        expected_keys = {"format", "kind", "name", "basename", "extension", "path", "root"}
        for item in items:
            assert set(item.keys()) == expected_keys, item
            assert "Escaped" not in item["path"]

        diag_kinds = [d["kind"] for d in res["diagnostics"]]
        assert diag_kinds.count("symlink_skipped") == 2, res["diagnostics"]
        assert diag_kinds.count("malformed_bundle") == 6, res["diagnostics"]

        # 2. Tasteful human output grouped by format.
        out, err = run_text("plugin", "list", str(scan_dir))
        assert err == ""
        assert "Plugins · 5 found · 8 diagnostics" in out, out
        assert "AU (1)" in out and "VST3 (2)" in out and "CLAP (2)" in out, out
        assert "Alpha Synth" in out and str(scan_dir / "Alpha Synth.component") in out, out
        assert "Klavier" in out and str(vendor / "Klavier.vst3") in out, out
        assert "FlatClap" in out and str(vendor / "FlatClap.clap") in out, out
        assert "Diagnostics (8)" in out, out
        assert "Escaped" not in out, out
        assert out.index("AU (1)") < out.index("VST3 (2)") < out.index("CLAP (2)")

        # 3. Hostile symlinked root and missing explicit directory fail with exit 1.
        sym_root = tmp / "sym-root"
        sym_root.symlink_to(outside_dir, target_is_directory=True)
        sym_err = run_json("plugin", "list", str(sym_root), exit_code=1)
        assert "symlink" in sym_err["error"]["message"].lower(), sym_err
        miss_err = run_json("plugin", "list", str(tmp / "does-not-exist"), exit_code=1)
        assert "exist" in miss_err["error"]["message"].lower(), miss_err

        # 4. Empty directory produces clean 0-plugin summary.
        empty_dir = tmp / "empty"
        empty_dir.mkdir()
        empty_res = run_json("plugin", "list", str(empty_dir))
        assert empty_res["count"] == 0 and empty_res["diagnostic_count"] == 0
        empty_out, empty_err = run_text("plugin", "list", str(empty_dir))
        assert empty_err == "" and "(no plugins found)" in empty_out

        # 5. Syntax validation & disallowed flags/project (exit 2).
        for bad in [
            ("plugin",),
            ("plugin", "unknown"),
            ("plugin", "list", str(scan_dir), "extra"),
            ("plugin", "list", str(scan_dir), "--rate", "48000"),
            ("--project", str(tmp / "Nope.sigproj"), "plugin", "list", str(scan_dir)),
        ]:
            run_json(*bad, exit_code=2)

    print("CLI plugin list tests passed")


if __name__ == "__main__":
    main()
