"""Local Lua profiles, checked replacement, and portable native snapshots."""

import hashlib
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

sig = Path(sys.argv[1]).resolve()


def revision(source):
    return hashlib.sha256(source.encode()).hexdigest()


def exercise(root):
    home = root / "user"
    other = root / "new user"
    path = home / "config.lua"
    # Project and working-directory code must never be discovered.
    (root / "config.lua").write_text("error('wrong file')")

    def cli(*args, user=home, code=0, source=None, machine=True):
        env = dict(
            os.environ,
            HOME=str(root),
            USERPROFILE=str(root),
            SIG_CONFIG_HOME=str(user),
            SIG_SAMPLE_LIBRARY="",
            SIG_PLUGIN_DIR="",
        )
        cmd = [sig, *args] + (["--json"] if machine else [])
        result = subprocess.run(
            cmd, input=source, env=env, cwd=root, text=True, capture_output=True, timeout=12
        )
        assert result.returncode == code and not result.stderr, (cmd, result)
        return json.loads(result.stdout) if machine else result.stdout

    def config(*args, **kwargs):
        return cli("config", *args, **kwargs)

    assert Path(config("path", machine=False).strip()) == path
    assert config("path") == dict(ok=True, installed=False, path=str(path), revision="none")
    assert config("show")["revision"] == "none"
    schema = config("schema")
    assert "track.gain" in schema["sources"]["control"]
    assert set(schema["sources"]["meter"]) == {"master", "track"}
    assert "panel" in schema["helpers"]["sig.ui"] and "tabs" in schema["helpers"]["sig.layout"]
    assert "graphite" in schema["theme"]["bases"] and "accent" in schema["theme"]["fields"]
    assert "mixer" in schema["panels"] and "Studio" in schema["workspaces"]
    assert "transport.play" in [a["id"] for a in schema["actions"]]
    assert not schema["settings"]["show_guides"] and schema["limits"]["custom_panels"] == 8
    assert schema["settings"]["mixer_density"] == "normal"
    assert schema["constraints"]["mixer_density"] == ["normal", "compact", "wide"]
    assert schema["settings"]["guide_mode"] == "off"
    assert schema["constraints"]["guide_mode"] == ["off", "pattern", "arrangement"]
    assert schema["settings"]["scale_mode"] == "none"
    assert "minor" in schema["constraints"]["scale_mode"]
    assert schema["settings"]["scale_root"] == 0
    assert schema["settings"]["recording_count_in_bars"] == 0
    assert schema["constraints"]["recording_count_in_bars"] == [0, 1, 2]
    assert schema["settings"]["wheel_glide"] == "normal"
    assert schema["constraints"]["wheel_glide"] == ["normal", "short", "off"]
    glide = 'return sig.config {settings={wheel_glide="short"}}'
    assert config("check", "-", source=glide)["settings"]["wheel_glide"] == "short"
    assert schema["settings"]["on_launch"] == "resume"
    assert schema["constraints"]["on_launch"] == ["resume", "sketchpad", "example"]
    launch = 'return sig.config {settings={on_launch="sketchpad"}}'
    assert config("check", "-", source=launch)["settings"]["on_launch"] == "sketchpad"
    count_in = "return sig.config {settings={recording_count_in_bars=2}}"
    assert config("check", "-", source=count_in)["settings"]["recording_count_in_bars"] == 2
    example = config("example")
    source = config("example", machine=False)
    assert source == example["source"] and revision(source) == example["revision"]
    preview = config("check", "-", source=source)
    assert preview["workspace"] == "produce" and preview["panels"][0]["id"] == "deck"
    assert preview["keys"]["notes.legato"] == "Mod+Shift+Y"
    listen = Path(__file__).resolve().parents[1] / "examples" / "listen.lua"
    focus = config("check", str(listen))
    assert focus["workspace"] == "listen" and focus["panels"][0]["id"] == "cue"
    assert {"view.fit_song", "view.fit_selection"} <= {a["id"] for a in schema["actions"]}
    assert config("install", "-", "--dry-run", source=source)["dry_run"]
    assert not path.exists()
    assert config("install", "-", "--expect", "0" * 64, source=source, code=3)["revision"] == "none"
    assert not home.exists()
    for args in (
        ("show", "--dry-run"),
        ("install", "-", "--expect", "abcd"),
        ("check", "-", "--expect", "none"),
        ("export", "out"),
        ("install",),
    ):
        assert config(*args, code=2)["error"]["code"] == "usage"
    cli("--project", "unused", "config", "show", code=2)
    for bad in (
        "return {}",
        "return sig.config {bogus=true}",
        'return sig.config {settings={buffer_frames="256"}}',
        'return sig.config {settings={recording_count_in_bars="2"}}',
        "return sig.config {settings={recording_count_in_bars=3}}",
        "return sig.config {settings={recording_count_in_bars=true}}",
        "return sig.config {settings={wheel_glide=false}}",
        'return sig.config {settings={wheel_glide="smooth"}}',
        'return sig.config {keys={["notes.legato"]="Mod+N"}}',
        'return sig.config {panels={test=sig.ui.panel("X",sig.ui.control("master"))}}',
        'return sig.config {workspaces={x=sig.layout.tabs({"mixer","mixer"})}}',
        "return io.open('file')",
        "while true do end",
    ):
        assert config("check", "-", code=2, source=bad)["error"]["message"]
    assert not path.exists()

    # Pre-Lua native values are the base for omitted fields.
    cli("settings", "set", "preview_gain_db", "-14", "recording_count_in_bars", "1")
    script = root / "Studio.lua"
    script.write_text(source)
    installed = config("install", script)
    assert installed["previous_revision"] == "none" and installed["revision"] == revision(source)
    assert installed["settings"]["preview_gain_db"] == -14
    assert installed["settings"]["recording_count_in_bars"] == 1
    assert path.read_text() == source and config("check")["revision"] == revision(source)
    assert config("install", script, code=3)["error"]["code"] == "conflict"
    config("install", "-", "--expect", revision(source), source="return false", code=2)
    assert path.read_text() == source

    # Native per-revision edits must export without modifying the installed code.
    device = 'Keys "North" \\ rig {1} – ✓'
    # An explicit reset must win over a nonzero inherited value.
    cli("settings", "reset", "recording_count_in_bars")
    assert config("show")["settings"]["recording_count_in_bars"] == 0
    zero = config("export")["source"]
    assert config("check", "-", source=zero)["settings"]["recording_count_in_bars"] == 0
    cli("settings", "set", "recording_count_in_bars", "2", "wheel_glide", "off")
    cli("settings", "set", "audio_output", device, "new_velocity", "70")
    cli("theme", "set", "accent", "#c49aff")
    cli("theme", "set", "track8", "#ffbbee")
    cli("keys", "set", "notes.legato", "F6")
    cli("keys", "clear", "file.new")
    layout = cli("workspace", "show", "produce")
    layout["layout"]["ratio"] = 4251
    cli("workspace", "save", "editor", "-", source=json.dumps(layout))
    cli("workspace", "use", "editor")
    assert path.read_text() == source
    effective = config("show")
    assert effective["workspace"] == "editor"
    assert effective["settings"]["audio_output"] == device
    assert effective["settings"]["recording_count_in_bars"] == 2
    assert effective["settings"]["wheel_glide"] == "off"
    assert effective["theme"]["accent"].lower() == "#c49aff"
    assert effective["keys"]["file.new"] == "" and effective["keys"]["notes.legato"] == "F6"
    snapshot = config("export")
    exported = snapshot["source"]
    assert snapshot["revision"] == revision(exported)
    assert config("export", machine=False) == exported
    assert "dock.horizontal(0.4251" in exported and "ui.control(" in exported
    for key in ("workspace", "workspaces", "panels", "settings", "keys", "theme"):
        assert config("check", "-", source=exported, user=other)[key] == effective[key]
    config("install", "-", source=exported, user=other)
    assert config("export", user=other)["source"] == exported
    assert cli("workspace", "show", user=other) == layout
    for name in effective["workspaces"]:
        assert cli("workspace", "show", name) == cli("workspace", "show", name, user=other)
    cli("workspace", "remove", "editor")
    assert config("export")["source"] == exported  # unsaved active dock survives too

    # Every block kind, optional field, array and valid string must survive recompile.
    custom = r"""local u = sig.ui
return sig.config {
  panels = {
    ["cut-1"] = u.panel("Room", u.row({
      u.heading("Wide", {tone="accent", height=22}),
      u.label('A "quoted" path \\ 台', {tone="muted", weight=3}),
      u.button("transport.play", {text="Play", weight=2}),
      u.divider({height=2}), u.space(8, {weight=4}),
      u.readout("time", "Time"), u.meter("track"), u.control("track.pan"),
    }, {gap=0}), {padding=0}),
  },
  workspaces = {routing=sig.layout.tabs({"mixer", "cut-1"}, "cut-1")},
  workspace = "routing",
}"""
    config("install", "-", "--expect", revision(source), source=custom)
    next_export = config("export")["source"]
    assert "weight = 3" in next_export and "gap = 0" in next_export
    assert config("check", "-", source=next_export, user=other)["workspace"] == "routing"
    conflict = config("install", "-", "--expect", revision(source), source=source, code=3)
    assert conflict["revision"] == revision(custom) and path.read_text() == custom
    restored = config("install", "-", "--expect", revision(custom), source=source)
    assert restored["keys"]["notes.legato"] == "F6"
    assert restored["settings"]["audio_output"] == device

    # Invalid code can still be identified and replaced with an explicit guard.
    path.write_text("error('broken profile')")
    config("show", code=2)
    broken = config("path")["revision"]
    config("install", "-", "--expect", broken, source=source)
    if os.name != "nt":
        link = root / "linked.lua"
        link.symlink_to(script)
        config("check", link, code=1)
        path.unlink()
        path.symlink_to(script)
        config("install", "-", source=custom, code=1)
        assert script.read_text() == source and path.is_symlink()


with tempfile.TemporaryDirectory(prefix="sig-config-test-") as tmp:
    exercise(Path(tmp).resolve())
