"""Optional Apple silicon smoke test for two trusted packages from flake.lock."""

import hashlib
import json
import platform
import struct
import subprocess
import sys
import tempfile
import wave
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SANDBOX = "/usr/bin/sandbox-exec"
POLICY = """
(version 1)
(allow default)
(deny network*)
(deny file-write*)
(deny file-read* (subpath "/Users"))
(allow file-read* (literal (param "SIG")) (subpath (param "WORK")))
(allow file-write* (subpath (param "WORK")) (literal "/dev/null"))
"""


def pinned(package):
    path = subprocess.check_output(
        [
            "nix",
            "build",
            "--no-link",
            "--no-write-lock-file",
            "--print-out-paths",
            "--impure",
            "--expr",
            "(builtins.getFlake (toString ./.)).inputs.nixpkgs.legacyPackages.aarch64-darwin."
            + package,
        ],
        cwd=ROOT,
        text=True,
    )
    return Path(path.strip()) / "Library/Audio/Plug-Ins"


def impulses(path, frames, positions):
    with wave.open(str(path), "wb") as wav:
        wav.setparams((2, 2, 48000, frames, "NONE", ""))
        wav.writeframes(
            b"".join(
                struct.pack("<hh", 16384, -8192) if i in positions else bytes(4)
                for i in range(frames)
            )
        )


def exercise(sig, work, module, param, value, original, effect=False, listen=False):
    kind = module.suffix[1:]
    print(module)
    assert module.is_dir() and module.resolve().is_relative_to("/nix/store")
    work.mkdir()
    env = {
        "PATH": "/usr/bin:/bin",
        "LC_ALL": "C",
        "HOME": str(work),
        "CFFIXED_USER_HOME": str(work),
        "TMPDIR": str(work) + "/",
        "SIG_CONFIG_HOME": str(work),
        "SDL_AUDIODRIVER": "dummy",
        "SDL_VIDEODRIVER": "dummy",
    }

    def command(binary, *args):
        return [
            SANDBOX,
            "-D",
            f"SIG={sig}",
            "-D",
            f"WORK={work}",
            "-p",
            POLICY,
            binary,
            *args,
        ]

    def run(*args):
        cmd = command(sig, *args, "--json")
        result = subprocess.run(cmd, cwd=work, env=env, capture_output=True, timeout=15)
        assert result.returncode == 0, (args, result.stdout, result.stderr)
        data = json.loads(result.stdout)
        assert data["ok"]
        return data

    project = work / "Test.sigproj"
    preset = ["--project", project, "--preset", "tone", "--expected-revision", "1"]
    state = work / "Tone.sigstate"
    exported = work / "Copy.sigstate"
    flags = ["--set", f"{param}={value}"]
    info = run(kind, "inspect", module)
    assert info["has_audio_input" if effect else "has_note_input"]
    saved = run(kind, "save-state", module, *flags, "--output", state)
    assert saved["state_kind"] == "native" and saved["state_controls"] == 1
    assert saved["component_bytes"] > 0 and saved["id"] == info["id"]
    print("Controls", info["parameter_count"], "component bytes", saved["component_bytes"])
    run("new", project)
    run("preset", "import", state, "--project", project, "--id", "tone")
    run("preset", "export", "tone", "--project", project, "--output", exported)
    assert state.read_bytes() == exported.read_bytes()
    checked = run(kind, "inspect", module, *preset)
    assert checked == run(kind, "inspect", module, "--state", state)
    assert next(x for x in checked["parameters"] if x["id"] == param)["value"] == value

    frames = 12480
    positions = (0, 1600, 7200, frames - 1)
    source = ["--notes", "60:96:0:260", "--rate", "48000"]
    if effect:
        pulse = work / "pulse.wav"
        impulses(pulse, frames, positions)
        source = [pulse]

    def bounce(tag, *settings):
        output = work / (tag + ".wav")
        report = run(kind, "bounce", module, *source, *settings, "--output", output)
        assert report["clipped_frames"] == 0 and 0 < report["peak"] < 1
        assert report["latency_frames"] == (512 if effect else 0)
        with wave.open(str(output), "rb") as wav:
            assert wav.getnframes() == frames and wav.getframerate() == 48000
            assert wav.getnchannels() == 2 and wav.getsampwidth() == 2
            pcm = wav.readframes(frames)
        if effect:
            actual = [i for i, x in enumerate(struct.iter_unpack("<hh", pcm)) if any(x)]
            assert actual == list(positions), (tag, actual[:8])
        return pcm

    plain = bounce("baseline")
    assert plain == bounce("repeat") == bounce("override", *preset, "--set", f"{param}={original}")
    sound = bounce("direct", *flags)
    assert sound != plain and sound == bounce("direct2", *flags)
    assert sound == bounce("file", "--state", state) == bounce("export", "--state", exported)
    assert sound == bounce("project", *preset) == bounce("project2", *preset)
    print(
        "PCM SHA-256 prefixes before and after",
        *(hashlib.sha256(x).hexdigest()[:16] for x in (plain, sound)),
    )
    if effect:
        # The whole input can fit inside the latency discovered after block one.
        frames = 511
        positions = (0, frames - 1)
        impulses(pulse, frames, positions)
        bounce("short")
        # The same signal on a project track must arrive intact. Include
        # adjacent final impulses and recall the effect from that project.
        frames, positions = 500, (0, 124, 498, 499)
        impulses(pulse, frames, positions)
        direct = bounce("dry-file")
        recalled = bounce("preset-file", *preset)
        run(
            "audio",
            "import",
            pulse,
            "--project",
            project,
            "--id",
            "src",
            "--expected-revision",
            "1",
        )
        before = (project / "project.json").read_bytes()
        source = ["--project", project, "--track", "src", "--expected-revision", "2"]
        assert direct == bounce("track")
        assert recalled == bounce("preset-track", "--preset", "tone")
        if listen:
            probe = work / "probe"
            subprocess.run(
                ["odin", "build", "benchmarks/listen", "-o:speed", "-vet", f"-out:{probe}"],
                cwd=ROOT,
                check=True,
                timeout=120,
            )

            def check_mix(song, track, revision):
                for mode in ("wet", "dry"):
                    reference = work / f"{track}-{mode}.wav"
                    if mode == "dry":
                        run("--project", song, "render", "--output", reference)
                    else:
                        run(
                            kind,
                            "bounce",
                            module,
                            "--project",
                            song,
                            "--track",
                            track,
                            "--expected-revision",
                            revision,
                            "--in-mix",
                            "--output",
                            reference,
                        )
                    subprocess.run(
                        command(probe, song, track, module, info["id"], reference, mode),
                        cwd=work,
                        env=env,
                        check=True,
                        timeout=30,
                    )

            check_mix(project, "src", "2")
            full = work / "Studio.sigproj"
            run("studio", full, "--style", "hyperhouse")
            check_mix(full, "hats", "1")
        assert (project / "project.json").read_bytes() == before

        # The portable print reopens on its own. A private effect audition
        # must start from the original voices even when it is already active.
        def source_print(song, track, revision):
            target = ["--project", song]
            dry, wet = [work / f"source-{track}-{x}.wav" for x in ("dry", "wet")]
            run(*target, "render", "--output", dry)
            row = run(
                *target,
                kind,
                "bounce",
                module,
                "--track",
                track,
                "--preset",
                "tone",
                "--expected-revision",
                revision,
                "--print-effect",
            )
            assert row["track"] == track and row["preset"] == "tone"
            output = song / "assets" / f"{row['wav_sha256']}.freeze.wav"
            assert hashlib.sha256(output.read_bytes()).hexdigest() == row["wav_sha256"]
            run(*target, "render", "--output", wet)
            assert dry.read_bytes() != wet.read_bytes()
            if listen:
                for mode, file in (("dry", dry), ("wet", wet)):
                    subprocess.run(
                        command(probe, song, track, module, info["id"], file, mode, state),
                        cwd=work,
                        env=env,
                        check=True,
                        timeout=30,
                    )
            run(*target, "print", "bypass", track)
            check = work / f"bypassed-{track}.wav"
            run(*target, "render", "--output", check)
            assert dry.read_bytes() == check.read_bytes()
            return output

        printed = source_print(project, "src", "2")
        with wave.open(str(printed), "rb") as result:
            assert result.readframes(frames + 1) == recalled
        if listen:
            run("--project", full, "preset", "import", state, "--id", "tone")
            source_print(full, "hats", "2")
    return plain, sound


def main():
    if sys.platform != "darwin" or platform.machine() != "arm64" or not Path(SANDBOX).is_file():
        raise SystemExit("Requires Apple silicon macOS and sandbox-exec")
    if len(sys.argv) < 2 or sys.argv[2:] not in ([], ["--listen"]) or not __debug__:
        raise SystemExit("Run python3 tests/pluginhost_real.py build/sig [--listen]")
    sig = Path(sys.argv[1]).resolve(strict=True)
    dexed = pinned("dexed")
    nebula = pinned("nebula-de-esser")
    with tempfile.TemporaryDirectory(prefix="sig-real-") as tmp:
        root = Path(tmp).resolve()
        outputs = []
        for kind in ("clap", "vst3"):
            module = dexed / kind.upper() / f"Dexed.{kind}"
            outputs.append(exercise(sig, root / kind, module, 2029770765, 0.2, 1))
        assert outputs[0] == outputs[1]
        module = nebula / "VST3/Nebula De-Esser.vst3"
        exercise(
            sig,
            root / "effect",
            module,
            205427398,
            0.25,
            0.5,
            effect=True,
            listen=len(sys.argv) == 3,
        )


if __name__ == "__main__":
    main()
