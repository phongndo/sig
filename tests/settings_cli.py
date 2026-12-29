"""User settings, isolated media roots and atomic failure behavior."""

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

sig = Path(sys.argv[1]).resolve()


def run(*args, code=0, **overrides):
    proc = subprocess.run(
        [sig, *args, "--json"],
        capture_output=True,
        text=True,
        timeout=10,
        env=dict(env, **overrides),
    )
    assert proc.returncode == code and not proc.stderr, (args, proc.stdout, proc.stderr)
    data = json.loads(proc.stdout)
    assert data["ok"] == (code == 0), data
    return data


with tempfile.TemporaryDirectory(prefix="sig settings ") as tmp:
    root = Path(tmp).resolve()
    cfg, samples, plugs = root / "cfg", root / "Sounds", root / "Plug-ins"
    env = dict(
        os.environ,
        SIG_CONFIG_HOME=str(cfg),
        SIG_PLUGIN_DIR="",
        SIG_SAMPLE_LIBRARY="",
        HOME=str(root),
        USERPROFILE=str(root),
    )
    first = run("settings", "show")
    path = cfg / "settings.json"
    assert Path(first["path"]) == path and not cfg.exists()
    default = first["settings"]
    run("settings", "set", "on_launch", "unknown", code=2)
    assert not path.exists()
    assert default == dict(
        version=1,
        audio_output="",
        buffer_frames=256,
        recording_count_in_bars=0,
        recording_offset_frames=0,
        midi_input="",
        preview_gain_db=-6,
        new_velocity=108,
        clip_snap="beat",
        wheel_glide="normal",
        on_launch="resume",
        show_guides=False,
        guide_mode="off",
        mixer_density="normal",
        scale_mode="none",
        scale_root=0,
        follow_playhead=False,
        sample_library="",
        plugin_folder="",
    )
    assert Path(first["effective"]["sample_library"]) == root / "Music/Sig/Samples"
    run("settings", "set", "new_velocity", "1", "clip_snap", "wrong", code=2)
    assert not cfg.exists()

    for offset in (-48000, -241, 1, 48000):
        run("settings", "set", "recording_offset_frames", f"{offset:+d}")
        assert run("settings", "show")["effective"]["recording_offset_frames"] == offset
    assert run("settings", "reset", "recording_offset_frames")["settings"] == default
    for bars in (1, 2, 0):
        run("settings", "set", "recording_count_in_bars", str(bars))
        assert run("settings", "show")["effective"]["recording_count_in_bars"] == bars
        assert json.loads(path.read_bytes()).get("recording_count_in_bars", 0) == bars
    for mode in ("short", "off"):
        run("settings", "set", "wheel_glide", mode)
        assert run("settings", "show")["effective"]["wheel_glide"] == mode
    assert run("settings", "reset", "wheel_glide")["settings"] == default
    # Older v1 readers reject unknown fields, even at their defaults.
    stored = json.loads(path.read_bytes())
    assert "recording_count_in_bars" not in stored and "recording_offset_frames" not in stored
    assert "on_launch" not in stored and "wheel_glide" not in stored
    assert "mixer_density" not in stored and "guide_mode" not in stored
    assert "scale_mode" not in stored and "scale_root" not in stored
    assert (
        dict(
            stored,
            recording_count_in_bars=0,
            recording_offset_frames=0,
            on_launch="resume",
            wheel_glide="normal",
            mixer_density="normal",
            guide_mode="off",
            scale_mode="none",
            scale_root=0,
        )
        == default
    )

    run("settings", "set", "sample_library", samples, "plugin_folder", plugs)
    assert not samples.exists() and not plugs.exists()
    # A disconnected library should not redirect to the default.
    run("library", "list", code=1)
    assert not samples.exists()
    samples.mkdir()
    plugs.mkdir()
    run("settings", "set", "audio_output", "@offline", "buffer_frames", "128")
    run(
        "settings",
        "set",
        "on_launch",
        "sketchpad",
        "midi_input",
        "Keys 🎹",
        "show_guides",
        "false",
        "follow_playhead",
        "true",
        "preview_gain_db",
        "-12",
        "recording_count_in_bars",
        "2",
        "recording_offset_frames",
        "-96",
        "new_velocity",
        "127",
        "wheel_glide",
        "short",
        "mixer_density",
        "compact",
        "guide_mode",
        "pattern",
        "scale_mode",
        "minor",
        "scale_root",
        "2",
    )
    saved = run("settings", "show")
    assert saved["sources"] == dict(sample_library="user", plugin_folder="user")
    assert saved["settings"] == dict(
        default,
        on_launch="sketchpad",
        sample_library=str(samples),
        plugin_folder=str(plugs),
        audio_output="@offline",
        buffer_frames=128,
        midi_input="Keys 🎹",
        show_guides=True,
        guide_mode="pattern",
        mixer_density="compact",
        scale_mode="minor",
        scale_root=2,
        follow_playhead=True,
        preview_gain_db=-12,
        recording_count_in_bars=2,
        recording_offset_frames=-96,
        new_velocity=127,
        wheel_glide="short",
    )
    assert json.loads(path.read_bytes()) == saved["settings"]
    original = path.read_bytes()
    for bad in (
        ("set", "audio_output", "Wrong", "recording_count_in_bars", "-1"),
        ("set", "recording_count_in_bars", "3"),
        ("set", "recording_count_in_bars", "1.0"),
        ("set", "recording_count_in_bars", "one"),
        ("set", "recording_offset_frames", "-48001"),
        ("set", "recording_offset_frames", "48001"),
        ("set", "recording_offset_frames", "0.5"),
        ("set", "recording_offset_frames", "+"),
        ("set", "recording_offset_frames", "+-1"),
        ("set", "audio_output", "Wrong", "buffer_frames", "96"),
        ("set", "clip_snap", "step", "clip_snap", "off"),
        ("set", "clip_snap", "step", "wheel_glide", "fast"),
        ("set", "sample_library", "../relative"),
        ("set", "show_guides", "1"),
        ("reset", "unknown"),
        ("reset",),
        ("set", "midi_input", ""),
        ("show", "--project", root),
    ):
        run("settings", *bad, code=2)
        assert path.read_bytes() == original
    run("settings", "reset", "audio_output", "buffer_frames")
    restored = run("settings", "show")["settings"]
    assert restored == dict(saved["settings"], audio_output="", buffer_frames=256)

    # Configuration changes do not authorize plug-ins or link samples into projects.
    fixture = root / "Pulse.wav"
    run("fixture", fixture)
    run("library", "add", fixture)
    assert (samples / fixture.name).read_bytes() == fixture.read_bytes()
    project = root / "Test.sigproj"
    run("new", project)
    run("--project", project, "library", "use", fixture.name, "--id", "hit")
    (samples / fixture.name).unlink()
    assert (project / "assets/hit.wav").read_bytes() == fixture.read_bytes()
    override = root / "Alternate"
    override.mkdir()
    run("library", "add", fixture, SIG_SAMPLE_LIBRARY=str(override))
    assert run("library", "list")["total"] == 0
    assert run("library", "list", SIG_SAMPLE_LIBRARY=str(override))["total"] == 1
    settings = run(
        "settings", "show", SIG_SAMPLE_LIBRARY=str(override), SIG_PLUGIN_DIR=str(override)
    )
    assert settings["sources"] == dict(
        sample_library="SIG_SAMPLE_LIBRARY", plugin_folder="SIG_PLUGIN_DIR"
    )
    assert settings["settings"] == restored and settings["effective"]["plugin_folder"] == str(
        override
    )
    # Never scan installed plug-ins. Use a temporary override or explicit path.
    assert run("plugin", "list", SIG_PLUGIN_DIR=str(override))["roots"] == [str(override)]
    assert run("plugin", "list", plugs, SIG_PLUGIN_DIR=str(override))["roots"] == [str(plugs)]
    run("plugin", "list", code=1, SIG_PLUGIN_DIR="relative")

    if os.name != "nt":
        assert path.stat().st_mode & 0o077 == 0 and cfg.stat().st_mode & 0o077 == 0
        moved = cfg / "held.json"
        path.rename(moved)
        path.symlink_to(moved)
        run("settings", "show", code=1)
        run("settings", "reset", "buffer_frames", code=1)
        assert path.is_symlink() and json.loads(moved.read_bytes()) == restored
        path.unlink()
        moved.rename(path)
        path.chmod(0o666)
        run("settings", "show", code=1)
        path.chmod(0o600)
    assert run("settings", "reset", "recording_count_in_bars")["settings"] == dict(
        restored, recording_count_in_bars=0
    )
    legacy = restored.copy()
    del legacy["recording_count_in_bars"]
    assert json.loads(path.read_bytes()) == legacy
    del legacy["recording_offset_frames"]
    path.write_text(json.dumps(legacy))
    assert run("settings", "show")["settings"] == dict(
        restored, recording_count_in_bars=0, recording_offset_frames=0
    )
    assert json.loads(path.read_bytes()) == legacy
    for bad_count in (-1, 3, 1.5, True, "1"):
        path.write_text(json.dumps(dict(legacy, recording_count_in_bars=bad_count)))
        run("settings", "show", code=1)
    for bad_offset in (48001, -48001, 2.5, True, "-1"):
        path.write_text(json.dumps(dict(legacy, recording_offset_frames=bad_offset)))
        run("settings", "show", code=1)
    path.write_bytes(b'{"version":2}')
    run("settings", "set", "audio_output", "@offline", code=1)
    assert path.read_bytes() == b'{"version":2}'
    assert not list(cfg.glob(".sig-write-*"))

print("Settings, atomic patches, folder overrides and portable import passed")
