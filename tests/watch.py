"""Private launcher harness. No actual editor, watch session or build."""

import json
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase, main, mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools import watch


class WorkerPair(TestCase):
    def test_pair(self):
        cli, editor = Path("test-cli"), Path("test-editor")
        env = {"SIG_CONFIG_HOME": "test"}
        worker = b"0123456789abcdef 12345\n"
        for reply, code, error in [
            (worker.replace(b"\n", b"\r\n"), 0, ""),
            (b"0123456789abcdee 12345", 0, "ABI mismatch"),
            (b"0123456789abcdef 12346", 0, "ABI mismatch"),
            (b"", 2, "Cannot query"),
            (b"usage", 0, "Cannot query"),
        ]:
            with self.subTest(reply=reply), mock.patch.object(watch.subprocess, "run") as run:
                run.side_effect = [
                    mock.Mock(returncode=0, stdout=worker),
                    mock.Mock(returncode=code, stdout=reply),
                ]
                if error:
                    with self.assertRaisesRegex(RuntimeError, error + ".*test-editor.*Rebuild"):
                        watch.check_worker_pair(cli, editor, env)
                else:
                    watch.check_worker_pair(cli, editor, env)
                self.assertEqual(
                    run.call_args_list,
                    [
                        mock.call([path, "--worker-abi"], capture_output=True, timeout=10, env=env)
                        for path in (cli, editor)
                    ],
                )

    def test_missing_or_stalled_worker(self):
        for issue in [FileNotFoundError(), watch.subprocess.TimeoutExpired("test-cli", 10)]:
            with mock.patch.object(watch.subprocess, "run", side_effect=issue) as run:
                with self.assertRaisesRegex(RuntimeError, "Cannot query.*test-cli.*Rebuild"):
                    watch.check_worker_pair(Path("test-cli"), Path("test-editor"), {})
                self.assertEqual(run.call_count, 1)


class Handoff(TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        self.scratch = self.home / "session"
        self.scratch.mkdir()
        self.view = self.scratch / "view.json"
        self.start = self.home / "Live.sigproj"
        self.selected = self.home / "New recording 🎚.sigproj"
        for project in [self.start, self.selected]:
            project.mkdir()
            (project / "project.json").write_text("{}", encoding="utf-8")

    def transfer(self, **fields):
        self.view.write_text(json.dumps(fields), encoding="utf-8")
        return watch.handoff_project(self.scratch, self.start)

    def test_legacy_and_current(self):
        self.assertEqual(self.transfer(clip="first", bars=4), self.start)
        self.assertEqual(self.transfer(protocol=2, project=str(self.selected)), self.selected)
        with self.assertRaises(ValueError):
            self.transfer(protocol=3, project=str(self.start))
        with self.assertRaises(ValueError):
            self.transfer(project=str(self.selected))

    def test_invalid_project(self):
        wrong = self.home / "wrong.bundle"
        wrong.mkdir()
        (wrong / "project.json").write_text("{}", encoding="utf-8")
        for path in [
            None,
            "",
            10,
            "relative.sigproj",
            "bad\0name",
            str(wrong),
            str(self.scratch / ".." / self.start.name),
            str(self.start / "project.json"),
            str(self.selected) + "\n",
            str(self.home / "missing.sigproj"),
            "x" * 4097,
        ]:
            with self.subTest(path=path), self.assertRaises((ValueError, OSError)):
                self.transfer(protocol=2, project=path)
        (self.selected / "project.json").write_bytes(b"")
        with self.assertRaises(ValueError):
            self.transfer(protocol=2, project=str(self.selected))

    def test_invalid_view(self):
        for raw in [b"{", b"[]", b"\xff", b"{}" + b" " * watch.VIEW_LIMIT]:
            self.view.write_bytes(raw)
            with self.assertRaises(ValueError):
                watch.handoff_project(self.scratch, self.start)

    def test_symlinks(self):
        link = self.home / "alias.sigproj"
        try:
            link.symlink_to(self.selected, target_is_directory=True)
        except OSError:
            self.skipTest("symbolic links unavailable")
        with self.assertRaises(ValueError):
            self.transfer(protocol=2, project=str(link))
        self.view.unlink()
        self.view.symlink_to(self.start / "project.json")
        with self.assertRaises(ValueError):
            watch.handoff_project(self.scratch, self.start)
        self.view.unlink()
        manifest = self.selected / "project.json"
        manifest.unlink()
        manifest.symlink_to(self.start / "project.json")
        with self.assertRaises(ValueError):
            self.transfer(protocol=2, project=str(self.selected))

    def test_rebuild_uses_selected_project(self):
        # Stage two changes, with a project change during the first build.
        # The second launch and all following probes must use the new path.
        source_states = [{"x": n} for n in (1, 2, 2, 3, 3)]
        clock = iter(range(10, 500, 10))
        launches, probes = [], []

        def build(folder, project, env):
            probes.append(project)
            return folder / "fake-editor"

        def launch(args, env):
            self.assertEqual(env["SIG_WATCH_PROTOCOL"], "2")
            launches.append(args[1])
            child = mock.Mock(returncode=None)

            def poll():
                if (self.scratch / "reload").exists():
                    if len(launches) == 1:
                        self.transfer(protocol=2, project=str(self.selected))
                        child.returncode = watch.RELOAD
                    else:
                        child.returncode = 0
                return child.returncode

            child.poll.side_effect = poll
            return child

        with (
            mock.patch.object(watch, "LIVE", self.home),
            mock.patch.object(watch, "status"),
            mock.patch.object(watch, "sources", side_effect=source_states),
            mock.patch.object(watch, "compile_preview", side_effect=build),
            mock.patch.object(watch.subprocess, "Popen", side_effect=launch),
            mock.patch.object(watch.time, "monotonic", side_effect=lambda: next(clock)),
            mock.patch.object(watch.time, "sleep"),
        ):
            self.assertEqual(watch.watch(self.start, self.scratch, False), 0)
        self.assertEqual(launches, [self.start, self.selected])
        self.assertEqual(probes, [self.start, self.start, self.selected])


if __name__ == "__main__":
    main()
