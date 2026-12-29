"""Local dummy-driver run of the Windows Listen release test: python3 -B tests/windows_listen.py build/sig."""

import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


def main():
    if len(sys.argv) != 2 or sys.platform != "darwin":
        raise SystemExit("Usage on macOS: python3 -B tests/windows_listen.py build/sig")
    import pluginhost

    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
    import windows

    with tempfile.TemporaryDirectory(prefix="Sig Listen ") as tmp:
        root = Path(tmp).resolve()
        stage = root / "Listen"
        stage.mkdir()
        for kind in windows.MODULES:
            module = pluginhost.fixture(root, kind, pluginhost.build_fixture(root, kind))
            module.rename(stage / f"Sig Test.{kind}")
        env = {k: v for k, v in os.environ.items() if not k.startswith(("SDL_", "SIG_"))}
        env.update(
            HOME=str(root),
            SIG_CONFIG_HOME=str(root / "config"),
            SIG_PLUGIN_DIR=str(stage),
            SIG_SAMPLE_LIBRARY=str(root / "Samples"),
            SIG_TEST_SONG="1",
            SDL_AUDIODRIVER="dummy",
            SDL_VIDEODRIVER="dummy",
            SDL_RENDER_DRIVER="software",
        )
        shutil.copyfile(os.environ["SIG_FONT"], stage / "Inter.ttc")
        shutil.copy2(pluginhost.sig, stage / "sig")

        def invoke(*args):
            subprocess.run(args, cwd=root, env=env, timeout=20, check=True)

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
        if manifest.read_bytes() != before:
            raise SystemExit("Listen changed the project")


if __name__ == "__main__":
    main()
