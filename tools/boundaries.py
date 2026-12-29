"""Check relative imports and keep the audio callback surface small."""

import re
from pathlib import Path

root = Path.cwd()
allowed = {
    "src/model": set(),
    "src/monitor": set(),
    "src/pluginwindow": {"src/pluginhost", "src/monitor"},
    "src/analysis": set(),
    "src/dsp": set(),
    "src/files": set(),
    "src/luavm": set(),
    "src/blocks": {"src/preferences"},
    "src/config": {"src/files", "src/preferences", "src/workspace", "src/blocks", "src/luavm"},
    "src/workspace": {"src/wire"},
    "src/preferences": {"src/files", "src/wire", "src/workspace"},
    "src/plugins": {"src/preferences", "src/config"},
    "src/pluginstate": set(),
    "src/pluginhost/module": set(),
    "src/pluginhost/eventloop": set(),
    "src/claphost": {"src/pluginhost/eventloop", "src/files", "src/pluginhost/module"},
    "src/vst3host": {
        "src/pluginhost/eventloop",
        "src/files",
        "src/pluginhost/module",
        "src/pluginstate",
    },
    "src/pluginhost": {
        "src/pluginstate",
        "src/audio",
        "src/model",
        "src/wire",
        "src/files",
        "src/claphost",
        "src/vst3host",
    },
    "src/audiounit": {"src/audio", "src/files"},
    "src/library": {"src/audio", "src/files", "src/preferences", "src/config"},
    "src/ipc": {"src/files", "src/wire"},
    "src/wire": set(),
    "src/session": {"src/model"},
    "src/store": {"src/files", "src/session", "src/model", "src/wire"},
    "src/recording": {"src/files"},
    "src/audio": {"src/files", "src/model", "src/dsp"},
    "src/midi": {"src/model"},
    "src/midiin": set(),
    "src/api": {
        "src/analysis",
        "src/pluginstate",
        "src/files",
        "src/recording",
        "src/midi",
        "src/session",
        "src/store",
        "src/audio",
        "src/model",
        "src/wire",
        "src/ipc",
        "src/library",
    },
    "src/mcp": {"src/api", "src/wire"},
    "apps/cli": {
        "src/monitor",
        "src/config",
        "src/api",
        "src/mcp",
        "src/files",
        "src/audiounit",
        "src/ipc",
        "src/library",
        "src/plugins",
        "src/pluginhost",
        "src/preferences",
        "src/workspace",
    },
    "apps/desktop": {
        "src/pluginwindow",
        "src/pluginstate",
        "src/monitor",
        "src/config",
        "src/blocks",
        "src/files",
        "src/analysis",
        "src/api",
        "src/model",
        "src/audio",
        "src/ipc",
        "src/midi",
        "src/midiin",
        "src/preferences",
        "src/workspace",
        "src/library",
        "src/plugins",
    },
}
vendor = {
    "src/luavm": {"vendor:lua/5.4"},
    "src/recording": {"vendor:miniaudio"},
    "src/midiin": {"vendor:portmidi"},
    "src/pluginwindow": {"vendor:sdl3"},
    "apps/desktop": {"vendor:miniaudio", "vendor:sdl3", "vendor:sdl3/ttf"},
}
imports = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.MULTILINE)
for tree in ("src", "apps"):
    for path in Path(tree).rglob("*.odin"):
        package = path.parent.as_posix()
        assert package in allowed, f"record the dependency boundary for {package}"
        testing = re.search(r"_test(?:_\w+)?\.odin$", path.name) is not None
        source = path.read_text()
        for name in imports.findall(source):
            if name.startswith(("core:", "base:")):
                if package in ("src/session", "src/model"):
                    assert name not in {"core:os", "core:encoding/json"}, (path, name)
                continue
            if name.startswith("vendor:"):
                if not (testing and package == "apps/desktop" and name == "vendor:portmidi"):
                    assert name in vendor.get(package, ()), (path, name)
                continue
            dependency = (path.parent / name).resolve().relative_to(root)
            if dependency.as_posix() == "src/pluginwindow":
                assert path.as_posix() == "apps/desktop/plugin_window_child.odin", path
            assert dependency.as_posix() in allowed[package], (path, name)
        if package == "apps/desktop" and not testing:
            assert not re.search(r"\b0x[0-9a-fA-F]{6}\b", source), f"use a theme color in {path}"

# This intentionally narrow heuristic supplements callback review.
engine = Path("src/audio/engine.odin").read_text()
assert not imports.search(engine)
region = Path("src/audio/region.odin").read_text()
assert imports.findall(region) == ["../model"]
playback = Path("apps/desktop/playback.odin").read_text()
hot = (
    engine
    + region
    + playback[playback.index("transport_consume :: proc") : playback.index("start_device :: proc")]
)
hot += Path("src/model/clock.odin").read_text()
hot += Path("src/model/meters.odin").read_text()
plugin_tempo = Path("src/pluginhost/tempo.odin").read_text()
hot += plugin_tempo[plugin_tempo.index("tempo_span :: proc") :]
hot += Path("apps/desktop/click.odin").read_text()
count_in = Path("apps/desktop/count_in.odin").read_text()
hot += count_in[count_in.index("count_activate :: proc") :]
primer = Path("apps/desktop/primer.odin").read_text()
hot += primer[primer.index("prime_frame :: proc") :]
hot += Path("src/audio/rack_engine.odin").read_text()
hot += Path("src/audio/compensation.odin").read_text()
hot += Path("src/audio/routes.odin").read_text()
automation = Path("src/audio/automation.odin").read_text()
hot += automation[automation.index("segment :: proc") :]
hot += Path("src/monitor/stream.odin").read_text()
hot += Path("src/monitor/transport.odin").read_text()
hot += Path("src/monitor/notes.odin").read_text()
hot += Path("src/monitor/expression.odin").read_text()
hot += Path("src/monitor/performance.odin").read_text()
hot += Path("src/monitor/played_expression.odin").read_text()
capture = Path("apps/desktop/capture.odin").read_text()
hot += capture[capture.index("capture_data :: proc") : capture.index("capture_drain :: proc")]
instrument = Path("apps/desktop/instrument_capture.odin").read_text()
hot += instrument[instrument.index("instrument_tap_acquire :: proc") :]
live_mixer = Path("src/audio/live.odin").read_text()
hot += live_mixer[live_mixer.index("process_live :: proc") :]
rack = Path("src/audio/rack.odin").read_text()
hot += rack[rack.index("rack_reset :: proc") :]
controller = Path("src/audio/controller.odin").read_text()
hot += controller[
    controller.index("controller_push :: proc") : controller.index("destroy_controller :: proc")
]
hot += controller[controller.index("next_performance :: proc") :]
device = Path("apps/desktop/midi_device.odin").read_text()
hot += device[device.index("midi_sink :: proc") : device.index("free_midi_devices :: proc")]
keys = Path("src/audio/keys.odin").read_text()
hot += keys[keys.index("partial ::") :]
bend = Path("src/audio/keys_bend.odin").read_text()
hot += bend[bend.index("bend_frame ::") : bend.index("place_bends ::")]
hot += bend[bend.index("bend_position ::") : bend.index("bend_note ::")]
live = Path("apps/desktop/live.odin").read_text()
hot += live[live.index("mix_keys :: proc") : live.index("forget_keys :: proc")]
scope = Path("apps/desktop/spectrum.odin").read_text()
hot += scope[scope.index("spectrum_publish :: proc") : scope.index("spectrum_init_ui :: proc")]
probe = Path("apps/desktop/probe.odin").read_text()
hot += probe[probe.index("probe_audio :: proc") : probe.index("percentiles :: proc")]
for line in hot.splitlines():
    code = line.split("//")[0]
    assert not re.search(
        r"\b(?:new|make|free|delete|append|resize|lock|print)\s*\(|\b(?:fmt|os|json|mem)\.", code
    ), line
print("Package boundaries and callback source checks passed")
