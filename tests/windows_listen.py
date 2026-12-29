"""Rehearse the hidden Windows desktop tests with a native macOS or Linux CLI."""

import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


def main():
    if len(sys.argv) != 2 or sys.platform not in ("darwin", "linux"):
        raise SystemExit("Usage on macOS or Linux: python3 -B tests/windows_listen.py build/sig")
    import pluginhost

    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
    import windows

    with tempfile.TemporaryDirectory(prefix="Sig Listen ") as tmp:
        root = Path(tmp).resolve()
        stage = root / "Listen"
        stage.mkdir()
        for kind in windows.MODULES:
            binary = pluginhost.build_fixture(root, kind)
            pluginhost.fixture(stage, kind, binary, stem="Sig Test")
        env = {k: v for k, v in os.environ.items() if not k.startswith(("SDL_", "SIG_"))}
        env.update(
            HOME=str(root),
            SIG_CONFIG_HOME=str(root / "config"),
            SIG_PLUGIN_DIR=str(stage),
            SIG_SAMPLE_LIBRARY=str(root / "Samples"),
            SIG_TEST_SONG="1",
            SIG_TEST_FROZEN="1",
            SIG_TEST_PRINT="1",
            SDL_AUDIODRIVER="dummy",
            SDL_VIDEODRIVER="dummy",
            SDL_RENDER_DRIVER="software",
        )
        shutil.copyfile(os.environ["SIG_FONT"], stage / "Inter.ttc")
        shutil.copy2(pluginhost.sig, stage / "sig")

        def invoke(*args):
            result = subprocess.run(
                args, cwd=root, env=env, timeout=20, check=True, capture_output=True
            )
            return json.loads(result.stdout)

        manifest = windows.listen_project(stage, pluginhost.sig, invoke)
        before = manifest.read_bytes()
        subprocess.run(
            [
                "odin",
                "test",
                "apps/desktop",
                "-vet",
                "-define:SIG_LISTEN_SMOKE=true",
                windows.DESKTOP_FILTER,
                "-define:ODIN_TEST_THREADS=1",
                "-define:ODIN_TEST_INLINE=true",
                "-define:ODIN_TEST_FANCY=false",
                f"-out:{stage / 'listen-test'}",
            ],
            check=True,
            env=env,
            timeout=120,
        )
        windows.check_listen(stage, True)
        windows.check_frozen(stage, pluginhost.sig, invoke)
        windows.check_channel_print(stage)
        if manifest.read_bytes() != before:
            raise SystemExit("Listen changed the project")


if __name__ == "__main__":
    main()
