"""Exercise the installed CLI using only synthetic, locally compiled modules."""

import hashlib
import json
import os
import plistlib
import random
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import wave
import zlib
from pathlib import Path

sig = Path(sys.argv[1]).resolve()


def run(*args, code=0, env=None):
    proc = subprocess.run([sig, *args, "--json"], capture_output=True, timeout=15, env=env)
    assert proc.returncode == code, (args, proc.returncode, proc.stdout, proc.stderr)
    value = json.loads(proc.stdout)
    assert value["ok"] == (code == 0), value
    return value


def build_fixture(root, kind):
    suffix = {"darwin": "dylib", "win32": "dll"}.get(sys.platform, "so")
    binary = root / f"{kind}-test.{suffix}"
    subprocess.run(
        ["odin", "build", f"tests/{kind}host/fixture", "-build-mode:shared", f"-out:{binary}"],
        check=True,
        timeout=60,
    )
    return binary


def fixture(root, kind, binary, *, stem=None):
    # On Linux the inner VST3 .so must match the bundle's final stem.
    if stem is None:
        stem = f"Trusted {kind}"
    plugin = root / f"{stem}.{kind}"
    if sys.platform == "darwin":
        contents = plugin / "Contents"
        (contents / "MacOS").mkdir(parents=True)
        plist = dict(
            CFBundleExecutable="Fixture",
            CFBundlePackageType="BNDL",
            CFBundleIdentifier=f"dev.sig.fixture.{kind}",
            CFBundleVersion="1",
        )
        (contents / "Info.plist").write_bytes(plistlib.dumps(plist))
        shutil.copy2(binary, contents / "MacOS/Fixture")
    elif kind == "vst3":
        import platform

        arm = platform.machine().lower() in ("arm64", "aarch64")
        if sys.platform == "win32":
            # The compiler may target x64 even when Python is native Arm.
            with binary.open("rb") as dll:
                dll.seek(60)
                dll.seek(struct.unpack("<I", dll.read(4))[0] + 4)
                machine = struct.unpack("<H", dll.read(2))[0]
            arch = {0x8664: "x86_64-win", 0xAA64: "arm64-win"}[machine]
            name = plugin.name
        else:
            arch = "aarch64-linux" if arm else "x86_64-linux"
            name = f"{plugin.stem}.so"
        destination = plugin / "Contents" / arch
        destination.mkdir(parents=True)
        shutil.copy2(binary, destination / name)
    else:
        shutil.copy2(binary, plugin)
    return plugin


def read(path, rate, frames):
    with wave.open(str(path), "rb") as wav:
        assert wav.getframerate() == rate and wav.getnframes() == frames
        assert wav.getnchannels() == 2 and wav.getsampwidth() == 2
        return list(struct.iter_unpack("<hh", wav.readframes(frames)))


def initial_timing(root, kind, path, tone_id):
    # The first actual block, including gain and events, must be used
    # exactly once even for a render shorter than the new latency.
    def render(rate, frames, error=""):
        stem = root / f"{kind}-{rate}-{frames}"
        source, out = stem.with_suffix(".wav"), root / f"{stem.name}-out.wav"
        with wave.open(str(source), "wb") as wav:
            wav.setparams((2, 2, rate, frames, "NONE", ""))
            wav.writeframes(
                b"".join(struct.pack("<hh", 2 * i, -4 * i) for i in range(1, frames + 1))
            )
        before = set(root.iterdir())
        result = run(
            kind, "bounce", path, source, "--set", "1=0.5", "--output", out, code=int(bool(error))
        )
        if error:
            assert result["error"]["message"] == error, result
            assert set(root.iterdir()) == before
            return
        tail = {44001: 3, 44007: 440070}.get(rate, 0)
        assert result["tail_frames"] == tail and result["tail_capped"] == (rate == 44007)
        assert result["latency_frames"] == (512 if rate == 44001 else 0)
        assert result["rendered_frames"] == frames + tail
        assert result["peak"] == 2 * frames / 32768 and result["clipped_frames"] == 0
        expected = b"".join(struct.pack("<hh", i, -2 * i) for i in range(1, frames + 1))
        with wave.open(str(out), "rb") as wav:
            assert wav.getframerate() == rate and wav.getnframes() == frames + tail
            assert wav.readframes(frames + tail) == expected + bytes(4 * tail)

    render(44001, 17)
    render(44001, 2051)
    render(44002, 17)
    render(44003, 2051, "plug-in latency changed after the first block")
    render(44004, 2051, "plug-in latency changed after the first block")
    render(44005, 17, "plug-in latency exceeds 10 seconds")
    render(44006, 2051, "plug-in tail changed after the first block")
    render(44007, 17)

    out = root / f"timed-{kind}.wav"
    result = run(
        kind,
        "bounce",
        path,
        "--plugin-id",
        tone_id,
        "--notes",
        "60:127:1:32",
        "--rate",
        "44001",
        "--set",
        "10=0.25",
        "--output",
        out,
    )
    assert result["latency_frames"] == 512 and result["tail_frames"] == 3
    assert read(out, 44001, 1455) == [(0, 0)] * 44 + [(8192, -4096)] * 1408 + [(0, 0)] * 3


def stale_bounce(manifest, folder, args, *, freeze=False):
    # Same length and same revision, but an external editor changed the
    # document after the snapshot. The writer must discard its staged file.
    before = manifest.read_bytes()
    replacement = before.replace(b'"Song"', b'"song"', 1)
    assert before != replacement and len(before) == len(replacement)
    wait = folder / "fixture-wait"
    wait.touch()
    log = folder / "fixture.log"
    if freeze:
        command = [sig, *args, "--json"]
        env = dict(os.environ, SIG_TEST_FREEZE="wait")
    else:
        command = [sig, *args, folder / "stale.wav", "--rate", "44009", "--json"]
        env = None
    with log.open("wb") as stderr:
        child = subprocess.Popen(
            command, stdout=subprocess.PIPE, stderr=stderr, cwd=folder, env=env
        )
        try:
            deadline = time.monotonic() + 5
            while b"Track fixture ready" not in log.read_bytes():
                assert child.poll() is None and time.monotonic() < deadline
                time.sleep(0.01)
            manifest.write_bytes(replacement)
            wait.unlink()
            stdout, _ = child.communicate(timeout=10)
            assert child.returncode == 3 and json.loads(stdout)["error"]["code"] == "conflict"
            assert not (folder / "stale.wav").exists() and manifest.read_bytes() == replacement
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
            manifest.write_bytes(before)


def lane_print(root, kind, path, tone_id):
    folder = root / f"Lane {kind}"
    folder.mkdir()
    project = folder / "Song.sigproj"
    p = ["--project", project]
    run("new", project)
    manifest = project / "project.json"

    def edit(*commands):
        edits = folder / "edit.json"
        edits.write_text(json.dumps(dict(version=1, commands=commands)))
        return run(*p, "apply", edits)["revision"]

    def note(key, tick, duration):
        return dict(
            op="note.insert",
            pattern="part",
            sample="lane",
            id=f"n{key}",
            key=key,
            velocity=127,
            tick=tick,
            duration=duration,
        )

    def gesture(kind, tick, value):
        return dict(
            op="expression.insert",
            pattern="part",
            kind=kind,
            tick=tick,
            id=f"e{tick}",
            value=value,
            phase="before",
        )

    edit(
        dict(op="project.meter", numerator=5, denominator=8),
        dict(op="track.create", id="src", name="Source"),
        dict(op="track.midi_channel", id="src", channel=16),
        dict(op="mixer.set", track="src", gain_db=-6.020599913279624, pan=0),
        dict(op="sound.create", id="lane", name="MIDI", kind="midi"),
        dict(op="pattern.create", id="part", name="Pulse", bars=1),
        dict(op="pattern.resize", id="part", length=10),
        note(60, 0, 2),
        note(63, 6, 4),
        note(65, 6, 4),
        gesture("sustain", 2, 127),
        gesture("bend", 3, 8192),
        gesture("sustain", 4, 0),
        gesture("bend", 6, 16383),
        dict(op="clip.insert", id="clip", track="src", pattern="part", tick=2),
        dict(op="clip.insert", id="mute", track="src", pattern="part", tick=20, muted=True),
    )
    select = ["--plugin-id", tone_id]
    state = folder / "Quarter.sigstate"
    run(kind, "save-state", path, *select, "--set", "10=0.25", "--output", state)
    rev = run(*p, "preset", "import", state, "--id", "quarter")["revision"]
    before = manifest.read_bytes()
    cmd = [kind, "bounce", path, *p, "--track", "src", "--lane", "lane"]
    pin = ["--expected-revision", str(rev)]
    preset = ["--preset", "quarter"]
    dest = folder / "solo.wav"
    info = run(*cmd, *pin, *preset, "--output", dest)
    assert (info["id"], info["revision"], info["track"], info["lane"], info["tap"]) == (
        tone_id,
        rev,
        "src",
        "lane",
        "pre-fader",
    )
    assert info["output"] == str(dest) and info["sample_rate"] == 48000 and "in_mix" not in info
    assert info["rendered_frames"] == info["input_frames"] == 300
    assert info["latency_frames"] == info["tail_frames"] == 0 and not info["tail_capped"]
    assert info["peak"] == 2 and info["clipped_frames"] == 100

    # First two ticks silent. The pedal defers the first release until
    # tick four. The chord clips only when heard before the strip fader.
    raw = [0] * 50 + [8192] * 75 + [16384] * 25 + [0] * 50 + [65536] * 100
    assert read(dest, 48000, 300) == [(min(x, 32767), -x // 2) for x in raw]
    solo = dest.read_bytes()
    mixed = folder / "mix.wav"
    info = run(*cmd, *pin, "--state", state, "--in-mix", "--output", mixed)
    assert info["in_mix"] and info["peak"] == 1 and info["clipped_frames"] == 0
    assert info["mix_tail_frames"] == info["mix_latency_frames"] == 0
    assert info["rendered_frames"] == info["input_frames"] == 750
    assert read(mixed, 48000, 750) == [(min(x // 2, 32767), -x // 4) for x in raw] + [(0, 0)] * 450
    lane_freeze(folder, kind, path, tone_id)
    quiet = folder / "override.wav"
    run(*cmd, *pin, *preset, "--set", "10=0.125", "--output", quiet)
    assert read(quiet, 48000, 300)[50] == (4096, -2048)

    run(*cmd, *pin, *preset, "--output", dest, code=1)
    assert dest.read_bytes() == solo
    run(*cmd, *preset, "--output", dest, code=2)
    run(*cmd, *pin, "--notes", "60:127:0:5", "--output", dest, code=2)
    run(*cmd, *pin, "--lane", "lane", "--output", dest, code=2)
    run(*cmd[:-1], "", *pin, "--output", dest, code=2)
    run(kind, "bounce", path, "--lane", "lane", "--output", dest, code=2)
    run(*p, "render", "--track", "src", "--lane", "lane", "--output", dest, code=2)
    bad = folder / "bad.wav"
    missing = [kind, "bounce", folder / "missing", *cmd[3:]]
    assert (
        run(*missing, "--expected-revision", "0", "--output", bad, code=3)["error"]["code"]
        == "conflict"
    )
    assert (
        run(*missing[:-1], "unknown", *pin, "--output", bad, code=1)["error"]["message"]
        == "Select a MIDI-only sound"
    )
    for rate, reason in [
        (44003, "latency changed"),
        (44005, "latency exceeds"),
        (44006, "tail changed"),
    ]:
        result = run(*cmd, *select, *pin, "--rate", str(rate), "--output", bad, code=1)
        assert reason in result["error"]["message"], result
    for rate in [8000, 192000, 44007]:
        dest = folder / f"rate-{rate}.wav"
        result = run(*cmd, *select, *pin, "--rate", str(rate), "--output", dest)
        tail = 10 * rate if rate == 44007 else 0
        assert result["tail_capped"] == bool(tail) and result["tail_frames"] == tail
        assert result["rendered_frames"] == round(rate / 160) + tail
        with wave.open(str(dest), "rb") as wav:
            assert wav.getframerate() == rate and wav.getnframes() == result["rendered_frames"]
    stale_bounce(manifest, folder, [*cmd, *select, *pin, "--output"])
    assert not bad.exists() and not list(folder.glob(".sig-render-*"))
    assert manifest.read_bytes() == before

    rev = edit(dict(op="mixer.mute", track="src", value=True))
    pin = ["--expected-revision", str(rev)]
    muted = folder / "muted.wav"
    run(*cmd, *pin, *preset, "--output", muted)
    assert muted.read_bytes() == solo
    assert (
        "muted" in run(*cmd, *pin, *preset, "--in-mix", "--output", bad, code=1)["error"]["message"]
    )
    # The last placement fits exactly, but its reported tail would overflow.
    rev = edit(dict(op="clip.move", id="clip", track="src", tick=1151990))
    result = run(
        *cmd, *select, "--expected-revision", str(rev), "--rate", "44007", "--output", bad, code=1
    )
    assert result["error"]["message"] == "render with tail exceeds 10 minutes" and not bad.exists()
    rev = edit(dict(op="clip.move", id="clip", track="src", tick=1152000))
    result = run(*missing, "--expected-revision", str(rev), "--output", bad, code=1)
    assert "10 minutes" in result["error"]["message"] and not bad.exists()


def meter_score(folder, kind, path, tone_id, doc):
    # A v4 score can use a constant tempo. At 128 BPM one tick lasts
    # 375/16 frames. Tick 1 is frame 23 and tick 9 is frame 211. At
    # tick 3 a release and 511 attacks land on a one-tick bar together.
    src, out = folder / "chord.json", folder / "chord.wav"
    notes = [dict(tick=1, duration=1, key=65, velocity=127)]
    notes += [dict(tick=2, duration=1, key=60, velocity=127)] * 511
    score = dict(doc, tempo_milli=128000, length=8, notes=notes)
    del score["tempo_points"]
    cmd = [
        kind,
        "bounce",
        path,
        "--plugin-id",
        tone_id,
        "--set",
        "10=0.001953125",
        "--score",
        src,
        "--rate",
        "48000",
        "--output",
        out,
    ]
    points = score["meter_points"]
    for bad in (
        dict(doc, version=3),
        dict(score, meter_points=[]),
        dict(score, meter_points=[points[0], points[0]]),
        dict(score, meter_points=[dict(points[0], denominator=3)]),
        dict(score, meter_points=[dict(points[0], tick=i + 1) for i in range(4097)]),
    ):
        src.write_text(json.dumps(bad))
        run(*cmd, code=1)
        assert not out.exists()
    src.write_text(json.dumps(score))
    run(*cmd)
    amplitudes = [0] * 24 + [64] * 23 + [32704] * 24 + [0] * 117
    assert read(out, 48000, 188) == [(v, -v // 2) for v in amplitudes]


def tempo_song(root, kind, path, tone_id, *, mixed=False):
    from query import mcp

    # At 48 kHz these reserved fixtures check the host's meter, beat,
    # bar position and tempo on every call. Both processors delay by 512
    # frames, longer than the first two spans together, and add 3 silent frames.
    folder = root / f"Mixed {kind}" if mixed else root / f"Mapped {kind}"
    folder.mkdir()
    project = folder / "Song.sigproj"
    run("new", project)
    env = dict(os.environ, SIG_TEST_FREEZE="delay")

    def call(*args, code=0):
        return run("--project", project, *args, env=env, code=code)

    def edit(*commands):
        return mcp(project, "apply", version=1, commands=list(commands))["revision"]

    def pin(rev):
        return "--expected-revision", str(rev)

    def note(key, tick, duration):
        return dict(
            op="note.insert",
            pattern="p",
            sample="m",
            id=f"n{key}",
            key=key,
            velocity=127,
            tick=tick,
            duration=duration,
        )

    for preset, plugin, setting in [
        ("soft", tone_id, "10=0.25"),
        ("half", run(kind, "inspect", path)["id"], "1=0.5"),
    ]:
        state = folder / f"{preset}.sigstate"
        run(kind, "save-state", path, "--plugin-id", plugin, "--set", setting, "--output", state)
        call("preset", "import", state, "--id", preset)

    points = [dict(tick=t, tempo_milli=b) for t, b in [(3, 60000), (7, 150000), (5280, 120000)]]
    meter = dict(numerator=13 if mixed else 11, denominator=8)
    changes = []
    if mixed:
        changes = [
            dict(tick=t, numerator=n, denominator=d)
            for t, n, d in [(3, 9, 16), (4, 15, 4), (7, 13, 16), (5280, 9, 8)]
        ]
    rev = edit(
        *[dict(op="meter.set", **item) for item in changes],
        dict(op="project.meter", **meter),
        dict(op="project.tempo", tempo_milli=120000),
        *(dict(op="tempo.set", **point) for point in points),
        dict(op="track.create", id="src", name="Source"),
        dict(op="sound.create", id="m", name="MIDI", kind="midi"),
        dict(op="sound.preset", sample="m", preset="soft"),
        dict(op="pattern.create", id="p", name="Pulse", bars=1),
        dict(op="pattern.resize", id="p", length=5279),
        note(60, 0, 10),
        note(67, 2, 4),
        note(62, 5278, 1),
        note(69, 5278, 1),
        dict(op="clip.insert", id="a", track="src", pattern="p", tick=1),
        dict(op="clip.insert", id="b", track="src", pattern="p", tick=5280),
    )
    # Count 25 frames/tick to tick 3, 50 to tick 7,
    # 20 to the bar line (also the clip join), then 25 for the repeated part.
    tempos = call("query", "tempos")
    assert tempos == mcp(project, "query", kind="tempos")
    assert [p["frame_48k"] for p in tempos["items"]] == [0, 75, 275, 105735]
    score, part = folder / "part.json", folder / "part.wav"
    call("sample", "score", "a", "--sample", "m", "--output", score)
    doc = json.loads(score.read_bytes())
    assert doc["meter"] == meter and doc["tempo_points"] == points
    if mixed:
        assert doc["version"] == 4 and doc["meter_points"] == changes
        meter_score(folder, kind, path, tone_id, doc)
    else:
        assert doc["version"] == 3 and "meter_points" not in doc
    bounce = [kind, "bounce", path]
    report = call(
        *bounce, "--preset", "soft", "--score", score, "--rate", "48000", "--output", part
    )
    assert (report["latency_frames"], report["tail_frames"]) == (512, 3)
    # The pickup lasts 105710 frames, shorter than the 131975 frames
    # suggested by the base tempo. Sample freeze must accept this score too.
    call("sample", "freeze", "a", part, "--sample", "m", "--id", "take", *pin(rev))
    assert (project / "assets" / "take.wav").read_bytes() == part.read_bytes()
    rev = call("undo")["revision"]
    track = [*bounce, "--track", "src"]
    frozen = call(*track, "--lane", "m", "--preset", "soft", "--freeze", *pin(rev))
    printed = call(*track, "--preset", "half", "--print-effect", *pin(frozen["revision"]))

    def asset(receipt):
        return project / "assets" / (receipt["wav_sha256"] + ".freeze.wav")

    def check(path, level, counts):
        expected = b"".join(
            struct.pack("<hh", n * level, -n * level // 2) * count for n, count in counts
        )
        with wave.open(str(path), "rb") as f:
            assert f.getframerate() == 48000 and f.getnchannels() == 2 and f.getsampwidth() == 2
            frames = len(expected) // 4
            assert f.getnframes() == frames, (path.name, f.getnframes(), frames)
            assert f.readframes(frames) == expected, path.name

    # Each pair gives active voices and duration in frames. One gate spans
    # both early changes. The last chord drops to one voice on the next bar.
    first = [(1, 50), (2, 200), (1, 80), (0, 105360), (2, 20)]
    second = [(1, 50), (2, 100), (1, 100), (0, 131700), (2, 25)]
    full = [(0, 25), *first, *second]
    check(part, 8192, [*first, (0, 3)])
    check(asset(frozen), 8192, [*full, (0, 3)])
    check(asset(printed), 4096, [*full, (0, 6)])

    def status(state):
        overview = call("inspect")
        for table in ("freezes", "prints"):
            rows = mcp(project, "query", kind=table)["items"]
            assert rows == call("query", table)["items"]
            assert len(rows) == 1 and rows[0]["state"] == state, rows
            assert rows[0]["current"] == (state == "ready")
            assert overview[table][0]["state"] == state

    status("ready")
    edits = (
        [dict(op="meter.remove", tick=4)]
        if mixed
        else [
            dict(op="tempo.remove", tick=7),
            dict(note(67, 2, 5), op="note.update"),
        ]
    )
    for change in edits:
        edit(change)
        status("stale")
        rejected = folder / "rejected.wav"
        call("render", "--output", rejected, code=1)
        assert not rejected.exists()
        call("undo")
        status("ready")
    mcp(project, "render", output="mix.wav", rate=48000)
    assert (project / "renders" / "mix.wav").read_bytes() == asset(printed).read_bytes()


def lane_freeze(folder, kind, path, tone_id):
    # Keep the ordinary lane bounce fixture untouched. This branch uses the
    # same expressive part at a level low enough to stay exact through PCM16.
    work = folder / "Freeze"
    work.mkdir()
    project = work / "Song.sigproj"
    shutil.copytree(folder / project.name, project)
    env = dict(os.environ, SIG_CONFIG_HOME=str(work / "config"), SIG_TEST_FREEZE="delay")
    manifest = project / "project.json"
    p = ["--project", project]
    lane = ["--track", "src", "--lane", "lane"]

    def call(*args, code=0):
        return run(*p, *args, env=env, code=code)

    def edit(*commands):
        batch = work / "edit.json"
        batch.write_text(json.dumps(dict(version=1, commands=commands)))
        return call("apply", batch)["revision"]

    def pin(rev):
        return ["--expected-revision", str(rev)]

    synth = work / "Soft.sigstate"
    run(kind, "save-state", path, "--plugin-id", tone_id, "--set", "10=0.0625", "--output", synth)
    rev = call("preset", "import", synth, "--id", "soft")["revision"]
    cmd = [kind, "bounce", path, *lane]
    print_lane = [*cmd, "--preset", "soft"]
    commit = [*print_lane, "--freeze"]
    call(*commit, *pin(rev), code=2)  # not linked yet
    rev = edit(
        dict(op="clip.remove", id="mute"),
        dict(op="sound.create", id="other", name="Other", kind="midi"),
        dict(op="sound.preset", sample="lane", preset="soft"),
        dict(
            op="expression.update",
            pattern="part",
            id="e6",
            kind="bend",
            tick=6,
            value=2048,
            phase="before",
        ),
        dict(op="effect.insert", track="src", id="guard", kind="limiter", asset=""),
        dict(op="parameter.set", effect="guard", name="lookahead_ms", value=2),
    )
    before = manifest.read_bytes()
    files = set(project.rglob("*"))
    rejected = work / "unexpected.wav"
    call(*commit, code=2)
    call(*commit, *pin(rev - 1), code=3)
    call(*cmd, "--freeze", *pin(rev), code=2)
    call(*cmd, "--freeze", "--preset", "quarter", *pin(rev), code=2)
    for flags in [
        ("--set", "10=0.5"),
        ("--state", synth),
        ("--rate", "48000"),
        ("--output", rejected),
        ("--in-mix",),
        ("--dry-run",),
    ]:
        call(*commit, *pin(rev), *flags, code=2)
    wrong_class = run(kind, "inspect", path)["id"]
    call(*commit, *pin(rev), "--plugin-id", wrong_class, code=1)
    stale_bounce(manifest, work, [*p, *commit, *pin(rev)], freeze=True)
    assert manifest.read_bytes() == before and set(project.rglob("*")) == files
    assert not rejected.exists()

    # A three-frame tail follows a 300-frame note sequence. Neither the
    # 512-frame plug-in delay nor the 96-frame strip lookahead may move it.
    dry, mix = work / "dry.wav", work / "mix.wav"
    dry_info = call(*print_lane, *pin(rev), "--output", dry)
    assert dry_info["latency_frames"] == 512 and dry_info["tail_frames"] == 3
    # On channel 16 each bend replaces Level. The last chord has two voices.
    raw = [0] * 50 + [2048] * 75 + [16384] * 25 + [0] * 50 + [8192] * 100
    assert read(dry, 48000, 303) == [(x, -x // 2) for x in raw] + [(0, 0)] * 3
    mix_info = call(*print_lane, *pin(rev), "--in-mix", "--output", mix)
    assert mix_info["mix_latency_frames"] == 96
    assert read(mix, 48000, 303) == [(x // 2, -x // 4) for x in raw] + [(0, 0)] * 3
    receipt = call(*commit, *pin(rev))
    assert receipt["commands"] == 1 and receipt["revision"] == rev + 1
    assert (receipt["track"], receipt["sample"], receipt["frames"]) == ("src", "lane", 303)
    digest = hashlib.sha256(dry.read_bytes()).hexdigest()
    assert receipt["wav_sha256"] == digest
    asset = project / "assets" / f"{digest}.freeze.wav"
    assert set(project.rglob("*")) == files | {asset} and asset.read_bytes() == dry.read_bytes()
    rev = receipt["revision"]
    frozen_mcp(project, work, mix, rev)
    after = manifest.read_bytes()
    doc = json.loads(after)
    assert doc["undo"][-1]["project"] == json.loads(before)["project"]
    original = dict(doc["project"])
    (frozen,) = original.pop("freezes")
    assert dict(original, freezes=[]) == doc["undo"][-1]["project"]
    assert frozen["source_sha256"] == receipt["source_sha256"] and frozen["wav_sha256"] == digest

    def status(state, current=True):
        row = dict(
            track="src",
            sample="lane",
            state=state,
            frames=303,
            bypassed=state == "bypassed",
            current=current,
        )
        assert call("query", "freezes", "--track", "src", "--sample", "lane")["items"] == [row]
        assert call("inspect")["freezes"] == [dict(row, missing=False)]

    status("ready")
    assert call("query", "freezes", "--fields", "wav_sha256,source_sha256")["items"] == [
        dict(wav_sha256=digest, source_sha256=receipt["source_sha256"])
    ]
    assert call("query", "freezes", "--sample", "other")["items"] == []
    stems = work / "feeds"
    call("export", "stems", "--tap", "pre-master", "--output", stems)
    assert (stems / "src.wav").read_bytes() == mix.read_bytes()
    rendered = work / "frozen.wav"
    call("render", "--output", rendered)
    assert rendered.read_bytes() == mix.read_bytes()
    # A new in-mix preview must replace the freeze, never double it.
    rerun = work / "again.wav"
    call(*print_lane, *pin(rev), "--in-mix", "--output", rerun)
    assert rerun.read_bytes() == mix.read_bytes()
    assert call("analyze", "peaks", "--mute-lanes", "src/lane")["peak"] == 0
    for verb in ("bypass", "thaw"):
        assert call("lane", verb, "src", "lane", *pin(rev), "--dry-run")["dry_run"]
    assert manifest.read_bytes() == after

    # Use an independent template copy for both portability and damage
    # tests. A bad file with the right length and name must not be adopted.
    copy = work / "Recalled.sigproj"
    call("template", "save", "Frozen", *pin(rev))
    run("template", "new", "Frozen", copy, env=env)
    other = ["--project", copy]
    portable = work / "portable.wav"
    run(*other, "render", "--output", portable, env=env)
    assert portable.read_bytes() == mix.read_bytes()
    broken = copy / "assets" / asset.name
    corrupt = bytearray(broken.read_bytes())
    corrupt[-1] ^= 1
    broken.write_bytes(corrupt)
    run(*other, "render", "--output", rejected, env=env, code=1)
    run(*other, *commit, *pin(0), env=env, code=2)
    assert broken.read_bytes() == corrupt and asset.read_bytes() == dry.read_bytes()
    assert (
        not rejected.exists() and json.loads((copy / "project.json").read_bytes())["revision"] == 0
    )
    broken.unlink()
    assert run(*other, "inspect", env=env)["freezes"][0]["missing"]

    def control(verb, rev, code=0):
        return call("lane", verb, "src", "lane", *pin(rev), code=code)["revision"]

    def silent():
        return call("analyze", "peaks")["peak"] == 0

    rev = control("bypass", rev)
    status("bypassed")
    assert silent()
    rev = control("enable", rev)
    status("ready")
    assert not silent()
    rev = control("thaw", rev)
    assert not call("query", "freezes")["items"] and silent() and asset.is_file()
    rev = call("undo", *pin(rev))["revision"]
    status("ready")
    rev = call("redo", *pin(rev))["revision"]
    assert not call("query", "freezes")["items"] and silent()
    call("undo", *pin(rev))

    # Mixer edits are post-print. A change to note placement invalidates
    # the source even when the linked preset and project tempo are stable.
    edit(dict(op="mixer.mute", track="src", value=True))
    status("ready")
    assert silent()
    edit(
        dict(op="mixer.mute", track="src", value=False),
        dict(op="mixer.set", track="src", gain_db=0, pan=0),
    )
    status("ready")
    assert call("analyze", "peaks")["peak"] == 0.5
    rev = edit(dict(op="clip.move", id="clip", track="src", tick=3))
    status("stale", False)
    for args in [("render",), ("export", "stems")]:
        result = call(*args, "--output", rejected, code=1)
        assert "stale" in result["error"]["message"] and not rejected.exists()
    rev = control("bypass", rev)
    status("bypassed", False)
    assert silent()
    control("enable", rev, code=2)
    assert call("inspect")["revision"] == rev
    latest = call(*commit, *pin(rev))
    assert latest["source_sha256"] != receipt["source_sha256"] and latest["wav_sha256"] != digest
    assert latest["frames"] == 328 and asset.read_bytes() == dry.read_bytes()
    assert not silent()

    # A master limiter cannot undo a clipped pre-fader conversion.
    # The linked synth maps the wheel to 16,383/16,384 on each note.
    rev = edit(
        dict(
            op="expression.update",
            pattern="part",
            id="e6",
            kind="bend",
            tick=6,
            value=16383,
            phase="before",
        )
    )
    before = manifest.read_bytes()
    files = set(project.rglob("*"))
    refused = call(*commit, *pin(rev), code=1)
    assert "clipped" in refused["error"]["message"]
    assert before == manifest.read_bytes() and set(project.rglob("*")) == files


def frozen_mcp(project, work, mix, rev):
    """Take the verified project to a host with no preset or module."""
    from query import mcp, mcp_raw

    target = work / "Portable.sigproj"
    shutil.copytree(project, target, ignore=shutil.ignore_patterns("*.sigstate"))
    manifest = target / "project.json"
    before = manifest.read_bytes()
    docs = mcp(target, "schema")["commands"]
    assert docs["lane.bypass"] == {"track": "string", "sample": "string", "bypassed": "boolean"}
    assert "lane.thaw" in docs and "lane.freeze" not in docs
    assert not any(t["name"] == "sig_lane_freeze" for t in mcp_raw(target, "tools/list")["tools"])
    assert mcp(target, "inspect")["missing_presets"]
    fields = "track,sample,state,current,source_sha256,wav_sha256"
    q = mcp(target, "query", kind="freezes", fields=fields, sample="lane", track="src")
    assert q == run(
        "--project",
        target,
        "query",
        "freezes",
        "--fields",
        fields,
        "--sample",
        "lane",
        "--track",
        "src",
    )
    assert q["total"] == 1 and q["items"][0]["state"] == "ready"
    mcp(target, "render", output="agent.wav", rate=48000)
    assert (target / "renders" / "agent.wav").read_bytes() == mix.read_bytes()

    def apply(*commands, ok=True, dry=False):
        return mcp(
            target,
            "apply",
            ok=ok,
            version=1,
            expected_revision=rev,
            dry_run=dry,
            commands=list(commands),
        )

    lane = dict(track="src", sample="lane")
    bypass = dict(op="lane.bypass", bypassed=True, **lane)
    thaw = dict(op="lane.thaw", **lane)
    apply(dict(op="lane.freeze", path="agent.wav", **lane), ok=False)
    apply(bypass, dict(op="lane.thaw", track="missing", sample="lane"), ok=False)
    assert apply(thaw, dry=True)["dry_run"] and manifest.read_bytes() == before
    rev = apply(bypass)["revision"]
    assert run("--project", target, "analyze", "peaks")["peak"] == 0
    printed = target / "assets" / (q["items"][0]["wav_sha256"] + ".freeze.wav")
    trusted = printed.read_bytes()
    disabled = manifest.read_bytes()
    printed.write_bytes(trusted[:-1] + bytes([trusted[-1] ^ 1]))
    apply(dict(op="lane.bypass", bypassed=False, **lane), ok=False)
    assert manifest.read_bytes() == disabled
    printed.write_bytes(trusted)
    rev = run("--project", target, "lane", "enable", "src", "lane")["revision"]
    assert mcp(target, "query", kind="freezes")["items"][0]["state"] == "ready"
    rev = apply(dict(op="clip.mute", id="clip", value=True))["revision"]
    assert mcp(target, "query", kind="freezes")["items"][0]["state"] == "muted"
    assert run("--project", target, "analyze", "peaks")["peak"] == 0
    unmute = dict(op="clip.mute", id="clip", value=False)
    muted = manifest.read_bytes()
    printed.unlink()
    apply(unmute, dry=True, ok=False)
    apply(unmute, ok=False)
    assert manifest.read_bytes() == muted
    # Only the final state of an atomic batch matters. Keep working even
    # with a missing print if the lane remains inaudible after the batch.
    assert apply(unmute, bypass, dry=True)["dry_run"]
    printed.write_bytes(trusted)
    rev = apply(unmute)["revision"]
    assert mcp(target, "query", kind="freezes")["items"][0]["current"]
    rev = apply(dict(op="clip.remove", id="clip"))["revision"]
    assert not mcp(target, "inspect")["freezes"]
    rev = mcp(target, "history", action="undo", expected_revision=rev)["revision"]
    assert mcp(target, "query", kind="freezes")["items"][0]["current"]
    rev = apply(thaw)["revision"]
    assert mcp(target, "diff", undo=1)["items"][0]["kind"] == "freeze"
    assert not mcp(target, "inspect")["freezes"]


def track_print(root, kind, path, tone_id):
    folder = root / f"Track {kind}"
    folder.mkdir()
    project = folder / "Song.sigproj"
    p = ["--project", project]
    run("new", project)
    manifest = project / "project.json"
    source = folder / "dry.wav"
    with wave.open(str(source), "wb") as wav:
        wav.setparams((2, 2, 48000, 24001, "NONE", ""))
        wav.writeframes(struct.pack("<hh", 24577, -15001) * 24001)
    run(*p, "sample", "import", source, "--id", "note")

    def edit(*commands):
        edits = folder / "edit.json"
        edits.write_text(json.dumps(dict(version=1, commands=commands)))
        return run(*p, "apply", edits)["revision"]

    rev = edit(
        dict(op="track.create", id="src", name="Source"),
        dict(op="mixer.set", track="src", gain_db=6.020599913279624, pan=0),
        dict(op="pattern.create", id="pat", name="Pulse", bars=1),
        dict(op="note.insert", id="n", pattern="pat", tick=0, key=60, velocity=127, sample="note"),
        dict(op="clip.insert", id="clip", track="src", pattern="pat", tick=0),
    )
    state = folder / "Half.sigstate"
    run(kind, "save-state", path, "--set", "1=0.5", "--output", state)
    rev = run(*p, "preset", "import", state, "--id", "half")["revision"]

    def bounce(track, dest, *flags, code=0, module=path):
        before = manifest.read_bytes()
        result = run(
            kind,
            "bounce",
            module,
            *p,
            "--track",
            track,
            "--expected-revision",
            str(rev),
            "--output",
            folder / dest,
            *flags,
            code=code,
        )
        assert manifest.read_bytes() == before
        if code == 0:
            assert (
                result["revision"] == rev
                and result["track"] == track
                and result["tap"] == "post-fader"
            )
        else:
            assert not (folder / dest).exists()
        return result

    # The source peaks above +1.0. A PCM16 intermediate would clip and lose
    # odd sample values before the external gain brings it back below unity.
    dry = bounce("src", "half.wav", "--preset", "half")
    assert dry["input_frames"] == dry["rendered_frames"] == 96000 and dry["clipped_frames"] == 0
    assert read(folder / "half.wav", 48000, 96000) == [(24577, -15001)] * 24001 + [(0, 0)] * 71999
    mixed = bounce("src", "mix.wav", "--in-mix", "--preset", "half")
    assert mixed["in_mix"] is True and mixed["mix_latency_frames"] == mixed["mix_tail_frames"] == 0
    assert not {"in_mix", "mix_latency_frames", "mix_tail_frames"}.intersection(dry)
    assert (folder / "mix.wav").read_bytes() == (folder / "half.wav").read_bytes()
    bounce("src", "state.wav", "--state", state)
    assert (folder / "state.wav").read_bytes() == (folder / "half.wav").read_bytes()
    loud = bounce("src", "loud.wav", "--preset", "half", "--set", "1=1")
    assert loud["clipped_frames"] == 24001 and loud["peak"] == 24577 / 16384
    before = source.read_bytes()
    args = [kind, "bounce", path, *p, "--track", "src", "--output", source]
    pin = ["--expected-revision", str(rev)]
    run(*args, code=2)
    run(*args, *pin, code=1)
    run(*args, *pin, "--in-mix", code=1)
    run(*args, *pin, "--in-mix", "--in-mix", code=2)
    run(kind, "bounce", path, source, "--in-mix", "--output", source, code=2)
    run(kind, "bounce", path, "--notes", "60:127:0:1", "--in-mix", "--output", source, code=2)
    run(kind, "inspect", path, "--in-mix", code=2)
    run(*p, "render", "--track", "src", "--in-mix", "--output", source, code=2)
    unstable = bounce("src", "unstable.wav", "--rate", "44003", "--in-mix", code=1)
    assert unstable["error"]["message"] == "plug-in latency changed after the first block"
    run(*args, *pin, source, code=2)
    run(*args, *pin, "--notes", "60:127:0:100", code=2)
    run(*args, *pin, "--score", source, code=2)
    run(*args, *pin, "--state", state, "--preset", "half", code=2)
    run(kind, "inspect", path, *p, "--track", "src", *pin, code=2)
    assert source.read_bytes() == before
    absent = folder / f"absent.{kind}"
    error = run(
        kind,
        "bounce",
        absent,
        *p,
        "--track",
        "src",
        "--expected-revision",
        "0",
        "--output",
        source,
        code=3,
    )
    assert error["error"]["code"] == "conflict" and error["revision"] == rev
    assert (
        bounce("src", "wrong.wav", "--plugin-id", tone_id, code=1)["error"]["message"]
        == "plug-in has no stereo audio input"
    )
    assert (
        bounce("missing", "none.wav", code=1, module=absent)["error"]["message"] == "unknown track"
    )

    stale_bounce(manifest, folder, [*args[:-2], *pin, "--output"])

    rev = edit(
        dict(op="project.tempo", tempo_milli=100000),
        *[dict(op="track.create", id=x, name=x) for x in ("bus", "space", "empty")],
        dict(op="mixer.route", track="src", output="bus"),
        dict(op="mixer.output_gain", track="src", gain_db=-12),
        dict(op="mixer.send", track="src", output="space", gain_db=-9),
        dict(op="mixer.send", track="bus", output="space", gain_db=-12),
        dict(
            op="automation.set",
            track="src",
            parameter="pan",
            points=[dict(tick=0, value=-1, shape="linear"), dict(tick=960, value=1, shape="step")],
        ),
        dict(
            op="automation.set",
            track="bus",
            parameter="gain_db",
            points=[
                dict(tick=0, value=-18, shape="linear"),
                dict(tick=480, value=-4, shape="step"),
            ],
        ),
        dict(op="effect.insert", track="bus", id="look", kind="limiter", asset=""),
        dict(op="parameter.set", effect="look", name="lookahead_ms", value=2),
        dict(op="effect.insert", track="space", id="room", kind="convolver", asset=":studio"),
        dict(op="parameter.set", effect="room", name="wet", value=1),
        dict(op="effect.insert", track="", id="master", kind="convolver", asset=":studio"),
        dict(op="effect.insert", track="", id="guard", kind="limiter", asset=""),
        dict(op="parameter.set", effect="guard", name="lookahead_ms", value=5),
        dict(op="parameter.set", effect="guard", name="ceiling_db", value=-18),
    )
    # A routed track is available before its independent primary trim.
    source_report = bounce("src", "row.wav", "--set", "1=0.5")
    row = read(folder / "row.wav", 48000, source_report["rendered_frames"])
    assert row[0] == (24577, 0) and row[14400] == (24577, -15001) and row[21600] == (12289, -15001)
    assert not any(x or y for x, y in row[24001:])
    assert bounce("empty", "silent.wav")["peak"] == 0
    # The fixtures check absolute clock, 100 BPM and 7/8 throughout.
    # A delayed bus runs in parallel with a direct send to the same return.
    rev = edit(
        dict(op="project.meter", numerator=7, denominator=8),
        dict(
            op="note.insert",
            id="last",
            pattern="pat",
            tick=3800,
            key=60,
            velocity=127,
            sample="note",
        ),
    )
    stems = folder / "feeds"
    report = run(*p, "export", "stems", "--tap", "pre-master", "--rate", "44008", "--output", stems)
    for row_id in ("bus", "space"):
        out = bounce(row_id, row_id + ".wav", "--rate", "44008", "--set", "1=1")
        n = report["frames"]
        assert n > round((3800 / 960 * 0.6 + 24001 / 48000) * 44008)
        assert out["input_frames"] == n and out["latency_frames"] == 512 and out["tail_frames"] == 3
        expected = read(stems / (row_id + ".wav"), 44008, n)
        assert out["peak"] > 0
        assert read(folder / (row_id + ".wav"), 44008, n + 3) == expected + [(0, 0)] * 3

    # Unity through the effect should null against the ordinary render.
    # Non-unity on the source is equivalent to a gain edit before both
    # output trims. Zero on a bus should keep the other parallel path.
    def compare_mix(row_id, label, controls, edit=None, *, tolerance=0):
        reference = folder / f"{label}-ref.wav"
        flags = []
        if edit:
            edits = folder / "compare.json"
            edits.write_text(json.dumps(dict(version=1, commands=[edit])))
            flags = ["--edits", edits]
        native = run(*p, "render", "--rate", "44008", "--output", reference, *flags)
        name = label + "-mix.wav"
        out = bounce(row_id, name, "--rate", "44008", "--in-mix", *controls)
        assert out["latency_frames"] == 512 and out["tail_frames"] == 3
        assert out["input_frames"] == n and out["in_mix"] is True
        assert out["mix_latency_frames"] == 88 + 220 and out["mix_tail_frames"] > 0
        assert out["rendered_frames"] == n + 3 + out["mix_tail_frames"]
        assert out["clipped_frames"] == 0 and 0 < out["peak"] <= 0.126
        frames = native["frames"]
        assert out["rendered_frames"] >= frames
        samples = read(folder / name, 44008, out["rendered_frames"])
        expected = read(reference, 44008, frames)
        if tolerance:
            for actual, wanted in zip(samples[:frames], expected, strict=True):
                assert all(abs(x - y) <= tolerance for x, y in zip(actual, wanted, strict=True))
        else:
            assert samples[:frames] == expected, label
        assert not any(x or y for x, y in samples[frames:])
        return out

    direct = compare_mix("src", "unity", ["--set", "1=1"])
    compare_mix(
        "src", "half", ["--preset", "half"], dict(op="mixer.set", track="src", gain_db=0, pan=0)
    )
    compare_mix("bus", "bus-unity", ["--set", "1=1"])
    # Muting removes the lookahead branch from the reference graph, so
    # float accumulation can differ by a PCM unit. Compare unity exactly.
    compare_mix(
        "bus",
        "no-bus",
        ["--set", "1=0"],
        dict(op="mixer.mute", track="bus", value=True),
        tolerance=1,
    )
    returned = compare_mix("space", "return", ["--set", "1=1"])
    assert direct["mix_tail_frames"] == 2 * returned["mix_tail_frames"]
    # Processing a connected silent row leaves other tracks audible.
    compare_mix("empty", "unchanged", ["--set", "1=0"])
    rev = run(*p, "mixer", "solo", "space", "on")["revision"]
    bounce("bus", "upstream.wav", "--rate", "44008")
    assert "excluded" in bounce("empty", "excluded.wav", code=1, module=absent)["error"]["message"]
    # This clip starts at 596s. The pre-master mix fits in ten minutes,
    # but the extra downstream and Master tails would push it over.
    rev = edit(dict(op="clip.insert", id="near", track="src", pattern="pat", tick=953600))
    over = bounce("src", "over.wav", "--rate", "44008", "--in-mix", code=1)
    assert over["error"]["message"] == "mix with tails exceeds 10 minutes"
    rev = run(*p, "mixer", "mute", "space", "on")["revision"]
    assert "muted" in bounce("space", "muted.wav", code=1, module=absent)["error"]["message"]
    muted = bounce("space", "muted-mix.wav", "--in-mix", code=1, module=absent)
    assert "muted" in muted["error"]["message"]
    assert "no active path" in bounce("src", "dead.wav", code=1, module=absent)["error"]["message"]
    rev = edit(
        dict(op="mixer.mute", track="space", value=False),
        dict(op="clip.insert", id="far", track="src", pattern="pat", tick=1000000),
    )
    too_long = bounce("src", "long.wav", code=1, module=absent)
    assert too_long["error"]["message"] == "track render exceeds 10 minutes"


def short_mix(root, kind, path):
    # The entire song is shorter than either stage's lookahead. No valid
    # output appears until the dry input and the effect have both drained.
    project = root / f"{kind}-short.sigproj"
    p = ["--project", project]
    run("new", project)
    short = root / f"{kind}-tiny.wav"
    samples = [(i + 1, -10 * i) for i in range(92)]
    with wave.open(str(short), "wb") as wav:
        wav.setparams((2, 2, 44001, len(samples), "NONE", ""))
        wav.writeframes(b"".join(struct.pack("<hh", *s) for s in samples))
    run(*p, "audio", "import", short, "--id", "src", "--expected-revision", "0")
    rev = run(*p, "effect", "insert", "@master", "limiter", "--id", "guard")["revision"]
    target = root / f"{kind}-tiny-mix.wav"
    out = run(
        *p,
        kind,
        "bounce",
        path,
        "--track",
        "src",
        "--expected-revision",
        str(rev),
        "--rate",
        "44001",
        "--in-mix",
        "--set",
        "1=1",
        "--output",
        target,
    )
    assert out["input_frames"] == len(samples) and out["rendered_frames"] == len(samples) + 3
    assert out["latency_frames"] == 512 and out["tail_frames"] == 3
    assert out["mix_latency_frames"] == 176 and out["mix_tail_frames"] == 0
    assert read(target, 44001, 95) == samples + [(0, 0)] * 3


def exercise(root, kind, path):
    info = run(kind, "inspect", path)
    assert info["format"] == kind and info["has_audio_input"] and not info["has_note_input"]
    assert info["parameter_count"] == len(info["parameters"]) == 1
    gain = info["parameters"][0]
    assert gain["id"] == 1 and gain["writable"] and gain["name"] == "Gain"
    tone_id = info["classes"][1]["id"]
    tone = run(kind, "inspect", path, "--plugin-id", tone_id)
    assert tone["has_note_input"] and not tone["has_audio_input"]
    assert tone["parameters"][0]["id"] == 10
    run(kind, "inspect", path, "--plugin-id", "unknown", code=1)
    run(kind, "inspect", path, "--set", "1=0.5", code=2)
    run(kind, "inspect", path, "--project", root, code=2)
    if sys.platform != "win32":
        link = root / f"alias.{kind}"
        link.symlink_to(path)
        run(kind, "inspect", link, code=1)

    source = root / "input.wav"
    count = 2051
    with wave.open(str(source), "wb") as wav:
        wav.setparams((2, 2, 44100, count, "NONE", ""))
        wav.writeframes(b"".join(struct.pack("<hh", 2 * i, -4 * i) for i in range(count)))
    output = root / f"result-{kind}.wav"
    fx = [kind, "bounce", path, source, "--output", output, "--set", "1=0.5"]
    result = run(*fx)
    assert result["input_frames"] == count and result["sample_rate"] == 44100
    assert result["clipped_frames"] == 0 and result["peak"] == 4100 / 32768
    assert read(output, 44100, count) == [(i, -2 * i) for i in range(count)]
    before = output.read_bytes()
    run(*fx[:-1], "1=0", code=1)
    assert output.read_bytes() == before

    notes = root / f"notes-{kind}.wav"
    synth = [
        kind,
        "bounce",
        path,
        "--plugin-id",
        tone_id,
        "--rate",
        "32000",
        "--set",
        "10=0.25",
        "--output",
        notes,
        "--notes",
    ]
    result = run(*synth, "72:127:47:37,60:127:5:33")
    assert result["input_frames"] == 84 * 32
    assert read(notes, 32000, 84 * 32) == [
        (8192, -4096) if 5 * 32 <= i < 38 * 32 or i >= 47 * 32 else (0, 0) for i in range(84 * 32)
    ]
    bad = root / "bad.wav"
    bounce = [kind, "bounce", path, "--output", bad]
    for arg in ("", "1=nan", "1=inf", "1=1,1=0", "2=", "1=1,", "4294967296=1"):
        run(*bounce, source, "--set", arg, code=2)
    for arg in ("1=-1", "1=3", "999=1"):
        run(*bounce, source, "--set", arg, code=1)
    run(*bounce, "--notes", "63:127:1:15", code=1)
    run(*bounce, source, "--plugin-id", tone_id, code=1)
    run(*bounce, source, "--rate", "48000", code=2)
    run(*bounce, "--notes", "60:0:5:10", code=1)
    run(*bounce, "--notes", "60:88:0:600001", code=1)
    run(*bounce, "--notes", "60:99:0", code=2)
    if kind == "clap":
        delayed = root / "delayed.wav"
        result = run(
            kind,
            "bounce",
            path,
            source,
            "--output",
            delayed,
            "--set",
            "1=0.5",
            "--plugin-id",
            "dev.sig.test.separate",
        )
        assert result["latency_frames"] == 1025 and result["tail_frames"] == 3
        assert read(delayed, 44100, count + 3) == read(output, 44100, count) + [(0, 0)] * 3
        run(kind, "inspect", path, "--plugin-id", "dev.sig.test.fail_init", code=1)
    else:
        run(kind, "inspect", path, "--plugin-id", info["classes"][2]["id"], code=1)
        error = run(*bounce, source, "--plugin-id", info["classes"][3]["id"], code=1)
        assert "non-finite" in error["error"]["message"]
    assert not bad.exists() and not list(root.glob(".sig-render-*"))
    state_roundtrip(root, kind, path, info, source)
    track_print(root, kind, path, tone_id)
    lane_print(root, kind, path, tone_id)
    tempo_song(root, kind, path, tone_id)
    tempo_song(root, kind, path, tone_id, mixed=True)
    short_mix(root, kind, path)
    initial_timing(root, kind, path, tone_id)
    dense_scores(root, kind, path, tone_id)
    project_preset(root, kind, path, info)
    freeze(root, kind, path, tone_id)
    print(f"{kind} inspection, stereo WAV, timed notes, saved state and clip freeze passed")


def state_roundtrip(root, kind, path, info, source):
    save = [kind, "save-state", path]
    first, second = [root / f"{kind}-{name}.sigstate" for name in ("first", "second")]
    tone = info["classes"][1]["id"]
    report = run(*save, "--output", first, "--plugin-id", tone, "--set", "10=0.25")
    assert report["state_kind"] == "native" and report["state_controls"] == 1
    assert report["component_bytes"] == (8 if kind == "vst3" else 12)
    assert report["controller_bytes"] == (4 if kind == "vst3" else 0)
    if kind == "clap":
        # Keep malformed modules out of the separate desktop test's catalog.
        with tempfile.TemporaryDirectory() as tmp:
            for name, message in [
                ("Ambiguous", "duplicate CLAP class ID"),
                ("Wrong", "CLAP factory returned the wrong class"),
            ]:
                malformed = Path(tmp).resolve() / f"{name}.clap"
                (shutil.copytree if path.is_dir() else shutil.copy2)(path, malformed)
                error = run("clap", "inspect", malformed, "--state", first, code=1)
                assert error["error"]["message"] == message, error
    before = first.read_bytes()
    assert str(path).encode() not in before
    run(*save, "--state", first, "--output", second, "--set", "10=0.75")
    run(*save, "--state", first, "--output", first, code=1)
    assert first.read_bytes() == before
    inspect = [kind, "inspect", path, "--state"]
    for index, (state, level) in enumerate(((first, 0.25), (second, 0.75), (first, 0.25))):
        loaded = run(*inspect, state)
        assert loaded["id"] == tone and loaded["parameters"][0]["value"] == level
        assert loaded["state_kind"] == "native"
        result = run(
            kind,
            "bounce",
            path,
            "--notes",
            "59:127:0:8",
            "--state",
            state,
            "--output",
            root / f"roundtrip-{kind}-{index}.wav",
        )
        assert result["peak"] == level
    result = run(
        kind,
        "bounce",
        path,
        "--notes",
        "59:127:0:8",
        "--state",
        second,
        "--set",
        "10=0.125",
        "--output",
        root / f"override-{kind}.wav",
    )
    assert result["peak"] == 0.125
    assert run(*inspect, second)["parameters"][0]["value"] == 0.75
    run(*inspect, first, "--plugin-id", info["id"], code=1)
    other = "clap" if kind == "vst3" else "vst3"
    wrong = run(other, "inspect", path, "--state", first, code=1)
    assert "format" in wrong["error"]["message"]
    bad = root / f"bad-{kind}.sigstate"
    run(*save, "--output", bad, "--set", "999=0", code=1)
    run(*save, source, "--output", bad, code=2)
    run(*save, "--rate", "48000", "--output", bad, code=2)
    assert not bad.exists()
    for raw in (b"", before[:20], before[:-1], before + b"!", bytes(29) + before[29:]):
        bad.write_bytes(raw)
        run(*inspect, bad, code=1)

    def write_checked():
        struct.pack_into("<I", raw, len(raw) - 4, zlib.crc32(raw[:-4]))
        bad.write_bytes(raw)

    # Even with a correct checksum, refuse malformed lengths, classes and controls.
    control = 28 + len(tone.encode())
    for offset, data in [
        (9, b"\x02"),
        (10, b"\x01"),
        (28, b"\x00"),
        (control, struct.pack("<I", 999)),
        (control + 4, struct.pack("<d", float("nan"))),
        (control + 4, struct.pack("<d", 1e30)),
    ]:
        raw = bytearray(before)
        raw[offset : offset + len(data)] = data
        write_checked()
        run(*inspect, bad, code=1)
    raw = bytearray(before[:control] + before[control : control + 12] + before[control:])
    struct.pack_into("<I", raw, 16, 2)
    write_checked()
    run(*inspect, bad, code=1)

    # Independently modify our fixture's native bytes with no host-level
    # overrides. Only correct component restore and re-query can expose 0.5.
    clean = root / f"{kind}-clean.sigstate"
    original = run(*save, "--output", clean)
    assert original["state_controls"] == 0
    raw = bytearray(clean.read_bytes())
    offset = 28 + struct.unpack_from("<I", raw, 12)[0]
    assert raw[offset : offset + 4] == (b"CLP1" if kind == "clap" else b"VST1")
    assert struct.unpack_from("<I", raw, len(raw) - 4)[0] == zlib.crc32(raw[:-4])

    struct.pack_into("<d" if kind == "clap" else "<f", raw, offset + 4, 0.5)
    write_checked()
    assert run(*inspect, bad)["parameters"][0]["value"] == 0.5
    wet = root / f"{kind}-restored.wav"
    run(kind, "bounce", path, source, "--state", bad, "--output", wet)
    assert read(wet, 44100, 2051) == [(i, -2 * i) for i in range(2051)]
    raw[offset] ^= 1
    write_checked()
    run(*inspect, bad, code=1)
    raw[offset] ^= 1
    if kind == "vst3":
        raw[offset + 8] ^= 1
        write_checked()
        run(*inspect, bad, code=1)
    struct.pack_into("<I", raw, 20, 0xFFFFFFFF)
    write_checked()
    run(*inspect, bad, code=1)
    if kind == "clap":
        fallback = root / "controls-only.sigstate"
        report = run(
            *save, "--plugin-id", "dev.sig.test.separate", "--set", "1=0.375", "--output", fallback
        )
        assert report["state_kind"] == "parameters" and report["component_bytes"] == 0
        assert run(*inspect, fallback)["parameters"][0]["value"] == 0.375

    # A distinct native instrument level with zero host overrides lets the
    # live child test detect a skipped restore even when inspection worked.
    native = root / f"{kind}-instrument.sigstate"
    record = run(*save, "--plugin-id", tone, "--output", native)
    assert record["state_kind"] == "native" and record["state_controls"] == 0
    raw = bytearray(native.read_bytes())
    assert raw[control : control + 4] == (b"CLP1" if kind == "clap" else b"VST1")
    struct.pack_into("<d" if kind == "clap" else "<f", raw, control + 4, 0.375)
    struct.pack_into("<I", raw, len(raw) - 4, zlib.crc32(raw[:-4]))
    native.write_bytes(raw)
    loaded = run(*inspect, native)
    assert loaded["state_controls"] == 0 and loaded["parameters"][0]["value"] == 0.375


def project_preset(root, kind, path, info):
    project = root / f"Presets {kind}.sigproj"
    native = root / f"{kind}-instrument.sigstate"
    run("new", project)
    run("--project", project, "preset", "import", native, "--id", "lead")
    manifest = project / "project.json"
    before = manifest.read_bytes()
    flags = ["--project", project, "--preset", "lead"]
    pinned = [*flags, "--expected-revision", "1"]
    inspect = [kind, "inspect", path]
    tone = info["classes"][1]["id"]
    match = tone.lower() if kind == "vst3" else tone
    loaded = run(*inspect, *pinned, "--plugin-id", match)
    assert loaded == run(*inspect, "--state", native) and loaded["id"] == tone
    help_flags = run("help", kind)["flags"]
    assert any("--preset" in f for f in help_flags)
    assert any("--track" in f for f in help_flags)
    assert any("--in-mix" in f for f in help_flags)

    bounce = root / f"Preset {kind}.wav"
    saved = root / f"Edited {kind}.sigstate"
    rendered = run(*flags, kind, "bounce", path, "--notes", "59:127:0:8", "--output", bounce)
    assert rendered["id"] == tone and rendered["peak"] == 0.375
    run(kind, "save-state", path, *pinned, "--set", "10=0.125", "--output", saved)
    assert run(*inspect, "--state", saved)["parameters"][0]["value"] == 0.125
    assert run(*inspect, *flags) == loaded

    run(*inspect, "--preset", "lead", code=2)
    run(*inspect, "--expected-revision", "1", code=2)
    run(*inspect, *flags, "--state", native, code=2)
    run(*inspect, *flags, "--expected-revision", "-1", code=2)
    run(*inspect, "--project", project, "--preset", "unknown", code=2)

    # A nonexistent module makes any attempt to open it distinguishable from
    # revision, identity and asset errors that must precede native execution.
    absent = root / f"Absent.{kind}"
    check = [kind, "inspect", absent, *flags]
    conflict = run(*check, "--expected-revision", "0", code=3)
    assert conflict["revision"] == 1 and conflict["error"]["code"] == "conflict"
    wrong = run(*check, "--plugin-id", info["id"], code=1)
    assert "class ID mismatch" in wrong["error"]["message"]
    other = "vst3" if kind == "clap" else "clap"
    assert "format mismatch" in run(other, *check[1:], code=1)["error"]["message"]
    (asset,) = (project / "assets").glob("*.sigstate")
    asset.write_bytes(bytes(asset.stat().st_size))
    assert run(*check, code=1)["error"]["code"] == "asset"
    asset.unlink()
    assert run(*check, code=1)["error"]["code"] == "asset"
    assert manifest.read_bytes() == before


def dense_scores(root, kind, path, tone_id):
    # A 7/8 score at the fastest tempo and lowest rate: 5/4 frames per tick.
    # The pickup lands a quarter frame after the rounded project origin.
    # One sustained voice shares the same pitch with 32767 short gates.
    count = 32768
    notes = [dict(tick=i, duration=1, key=60, velocity=1 + i % 126) for i in range(count - 1)]
    random.Random(81).shuffle(notes)
    notes.append(dict(tick=0, duration=count, key=60, velocity=1))
    part = dict(
        version=2,
        revision=1,
        whole_pattern=True,
        clip="dense",
        sample="",
        tempo_milli=400000,
        meter=dict(numerator=7, denominator=8),
        start_tick=1,
        length=count,
        notes=notes,
    )
    score = root / f"{kind}-dense.json"
    out = root / f"{kind}-dense.wav"
    args = [kind, "bounce", path, "--plugin-id", tone_id, "--set", "10=0.25", "--output", out]
    raw = json.dumps(part).encode()
    limit = 8 << 20
    assert 65536 < len(raw) < limit

    def frame(tick):
        return (5 * (tick + 1) + 2) // 4 - 1

    expected = []
    for tick in range(count):
        level = 1 + (1 + tick % 126 if tick < count - 1 else 0)
        pair = (round(8192 * level / 127), -round(4096 * level / 127))
        expected.extend([pair] * (frame(tick + 1) - frame(tick)))
    for data in (raw, raw.ljust(limit)):
        score.write_bytes(data)
        report = run(*args, "--rate", "8000", "--score", score)
        assert report["input_frames"] == report["rendered_frames"] == 40960
        assert read(out, 8000, 40960) == expected
        out.unlink()

    # A full buffer of attacks, then one frame with 512 releases,
    # followed immediately by a solo gate. No release may be lost.
    chord = [dict(tick=0, duration=1, key=60, velocity=1)] * 512
    chord.append(dict(tick=2, duration=1, key=60, velocity=127))
    score.write_text(json.dumps(dict(part, notes=chord, length=3)))
    report = run(*args, "--rate", "8000", "--score", score)
    assert report["clipped_frames"] == 2
    assert read(out, 8000, 4) == [(32767, -16513)] * 2 + [(0, 0), (8192, -4096)]
    out.unlink()

    # 256 releases and 256 attacks meet at frame 44. The shortened first
    # block also discovers 512 frames of latency and three frames of tail.
    timed = ["60:1:0:1"] * 256 + ["60:2:1:1", "60:1:1:1"] * 128
    report = run(*args, "--rate", "44001", "--notes", ",".join(timed))
    assert report["latency_frames"] == 512 and report["tail_frames"] == 3
    assert read(out, 44001, 91) == [
        (round(8192 * level / 127), -round(4096 * level / 127))
        for level in [256] * 44 + [384] * 44 + [0] * 3
    ]

    # The exact error must precede opening the absent module and touching
    # an existing WAV, even if the only excess group is the last release.
    before = out.read_bytes()
    args[2] = root / "missing"
    for events, at in (
        (timed + ["61:2:1:1"], 44),
        (["60:1:0:2"] * 256 + ["60:1:1:1"] * 257, 88),
    ):
        bad = run(*args, "--rate", "44001", "--notes", ",".join(events), code=1)
        assert bad["error"]["message"] == f"more than 512 note events at frame {at}"
    for data, message in (
        (raw.ljust(limit + 1), "1..8388608 bytes"),
        (
            json.dumps(dict(part, notes=notes + notes + notes[:1])).encode(),
            "expected 1 to 65536 notes",
        ),
        (json.dumps(dict(part, notes=[notes[-1]] * 513)).encode(), "512 note events at frame 0"),
        (
            json.dumps(dict(part, notes=notes[:-1] + [dict(notes[-1], key=128)])).encode(),
            "invalid score note",
        ),
    ):
        score.write_bytes(data)
        bad = run(*args, "--rate", "8000", "--score", score, code=1)
        assert message in bad["error"]["message"], bad
    assert out.read_bytes() == before and not list(root.glob(".sig-render-*"))


def score_clocks(root, project, kind, synth, part, output):
    # The original v1 score omitted meter. It must still render identically.
    legacy = dict(part, version=1)
    del legacy["meter"]
    old = root / f"{kind}-v1.json"
    old.write_text(json.dumps(legacy))
    bounced = root / f"{kind}-v1.wav"
    args = synth.copy()
    args[args.index("--output") + 1] = bounced
    run(*args, old)
    assert bounced.read_bytes() == output.read_bytes()

    # Keep the existing notes and clip location. Both native fixtures
    # independently verify position, bar start, and signature each block.
    edited = root / f"{kind}-meter.sigproj"
    shutil.copytree(project, edited)
    change = root / f"{kind}-clock.json"
    change.write_text(
        json.dumps(
            dict(
                version=1,
                request_id="change-meter",
                expected_revision=1,
                commands=[
                    dict(op="project.meter", numerator=7, denominator=8),
                    dict(op="project.tempo", tempo_milli=120000),
                ],
            )
        )
    )
    run("--project", edited, "apply", change)
    score = root / f"{kind}-7-8.json"
    run("--project", edited, "sample", "score", "call-5", "--sample", "pluck", "--output", score)
    assert json.loads(score.read_bytes()) == dict(
        part, revision=2, tempo_milli=120000, meter=dict(numerator=7, denominator=8)
    )
    # Start at quarter 20. Quarter 21 is a 7/8 downbeat. At frame
    # 16,384, the block begins one frame after, on, or before that beat.
    for rate in (32766, 32768, 32770):
        bounce = root / f"{kind}-{rate}.wav"
        args[args.index("--output") + 1] = bounce
        args[args.index("--rate") + 1] = str(rate)
        run(*args, score)
        read(bounce, rate, rate * 2)

    # At 66.1 BPM and 31,728 Hz, a tick takes exactly 30 frames. The
    # downbeat lands on block 45. Summing rounded 1.9 + 1.6 separately
    # can put the block in the previous bar.
    fractional = root / f"{kind}-fractional.json"
    fractional.write_text(
        json.dumps(dict(json.loads(score.read_bytes()), start_tick=1824, tempo_milli=66100))
    )
    bounce = root / f"{kind}-fractional.wav"
    args[args.index("--output") + 1] = bounce
    args[args.index("--rate") + 1] = "31728"
    run(*args, fractional)
    read(bounce, 31728, 3840 * 30)


def freeze(root, kind, path, tone_id):
    project = root / f"{kind}.sigproj"
    run("studio", project)
    score = root / f"{kind}-part.json"
    output = root / f"{kind}-part.wav"
    cmd = ["--project", project, "sample"]
    export = [*cmd, "score", "call-5", "--sample", "pluck", "--output", score]
    run(*export, "--expected-revision", "0", code=3)
    assert not score.exists()
    run(*export, "--expected-revision", "1")
    part = json.loads(score.read_bytes())
    assert part["version"] == 2 and part["meter"] == dict(numerator=4, denominator=4)
    assert part["revision"] == 1 and part["tempo_milli"] == 106000
    assert part["start_tick"] == 19200 and part["length"] == 3840 and len(part["notes"]) == 5
    synth = [
        kind,
        "bounce",
        path,
        "--plugin-id",
        tone_id,
        "--rate",
        "32000",
        "--state",
        root / f"{kind}-first.sigstate",
        "--output",
        output,
        "--score",
    ]
    bad = root / "malformed.json"
    for bad_data in [
        b"[]",
        b"[" * 128,
        b"",
        json.dumps(dict(part, path="x")).encode(),
        json.dumps(dict(part, version=3)).encode(),
        json.dumps(dict(part, version=1, meter=dict(numerator=7, denominator=8))).encode(),
        json.dumps({k: v for k, v in part.items() if k != "meter"}).encode(),
        json.dumps(dict(part, meter=dict(numerator=7, denominator=3))).encode(),
        json.dumps(dict(part, meter=dict(numerator=16, denominator=2))).encode(),
        json.dumps(dict(part, start_tick=10**9)).encode(),
    ]:
        bad.write_bytes(bad_data)
        run(*synth, bad, code=1)
        assert not output.exists()
    run(*synth, score, "--notes", "60:127:0:100", code=2)
    report = run(*synth, score)
    assert report["clip"] == "call-5" and report["sample"] == "pluck" and report["revision"] == 1

    def frame(tick):
        return (tick * 32000 * 60 + 106 * 480) // (106 * 960)

    start = frame(19200)
    pcm = read(output, 32000, frame(19200 + 3840) - start)
    active = [False] * len(pcm)
    for tick in (480, 1200, 1920, 2640, 3360):
        for i in range(frame(19200 + tick) - start, frame(19200 + tick + 480) - start):
            active[i] = True
    assert all(
        (left > 0 and right < 0) if on else (left == right == 0)
        for (left, right), on in zip(pcm, active)
    )
    score_clocks(root, project, kind, synth, part, output)
    edit = [*cmd, "freeze", "call-5", output, "--id", "take", "--sample", "pluck"]
    asset = project / "assets/take.wav"
    run(*edit, code=2)
    run(*edit, "--expected-revision", "0", code=3)
    assert not asset.exists()
    receipt = run(*edit, "--expected-revision", "1")
    assert receipt["origin"] == "cli" and receipt["revision"] == 2
    assert asset.read_bytes() == output.read_bytes()
    copy = root / f"Portable-{kind}.sigproj"
    shutil.copytree(project, copy)
    output.unlink()
    score.unlink()
    clips = {c["id"]: c for c in run("--project", copy, "inspect")["clips"]}
    assert clips["call-5"]["pattern"] == "take" and clips["call-1"]["pattern"] == "call"
    run("--project", copy, "analyze", "peaks")
    run("--project", copy, "undo")
    assert not any(s["id"] == "take" for s in run("--project", copy, "inspect")["samples"])
    run("--project", copy, "redo")
    assert any(s["id"] == "take" for s in run("--project", copy, "inspect")["samples"])


def build_editor(root):
    exe = ".exe" if sys.platform == "win32" else ""
    if sys.platform == "win32":
        # The hidden editor test runs outside the installation folder.
        for dll in ("SDL3.dll", "SDL3_ttf.dll"):
            shutil.copy2(sig.parent / dll, root)
    child = root / f"window-child{exe}"
    subprocess.run(
        [
            "odin",
            "build",
            "apps/desktop",
            "-define:SIG_WINDOW_FIXTURE=true",
            f"-out:{child}",
        ],
        check=True,
        timeout=120,
    )
    return child


def desktop(root, clap, vst, child):
    exe = ".exe" if sys.platform == "win32" else ""
    flags = ["-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FANCY=false"]
    if sys.platform == "win32":
        flags.append("-extra-linker-flags:/STACK:16777216")
    env = dict(
        os.environ,
        SIG_CLI=str(sig),
        SIG_LISTEN_TEST_CLI=str(sig),
        SIG_PLUGIN_DIR=str(root),
        SIG_CONFIG_HOME=str(root / "cfg"),
        SIG_SAMPLE_LIBRARY=str(root / "Samples"),
        SIG_CLAP_FIXTURE=str(clap),
        SIG_VST3_FIXTURE=str(vst),
    )
    subprocess.run(
        ["odin", "test", "tests/claphost", *flags, f"-out:{root}/clap-tests{exe}"],
        check=True,
        timeout=120,
        env=env,
    )
    subprocess.run(
        [
            "odin",
            "test",
            "apps/desktop",
            *flags,
            "-define:SIG_PLUGIN_TEST=true",
            f"-define:SIG_TEST_WINDOW_CHILD={child}",
            "-define:ODIN_TEST_NAMES=main.plugin_desktop,main.plugin_source_print",
            f"-out:{root}/desktop-tests{exe}",
        ],
        check=True,
        timeout=120,
        env=env,
    )


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp).resolve()
        child = None
        if "--desktop" in sys.argv[2:]:
            sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
            from tools.watch import check_worker_pair

            child = build_editor(root)
            try:
                check_worker_pair(sig, child, os.environ)
            except RuntimeError as err:
                raise SystemExit(str(err)) from err
        clap = build_fixture(root, "clap")
        vst = build_fixture(root, "vst3")
        for kind, binary in [("clap", clap), ("vst3", vst)]:
            exercise(root, kind, fixture(root, kind, binary))
        if child is not None:
            desktop(root, clap, root / "Trusted vst3.vst3", child)
