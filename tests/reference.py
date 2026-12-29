"""Full-length project import, using only generated nonmusical PCM impulses."""

import filecmp
import json
import struct
import subprocess
import tempfile
import wave
from pathlib import Path

from mixer_cli import cli


def write_wave(path, frames, rate=48_000, *, channels=2, width=2, before=b"", after=b"", taps=()):
    """Sparse RIFF with independent little-endian PCM and optional extra chunks."""
    stride = channels * width
    size = frames * stride
    fmt = struct.pack("<HHIIHH", 1, channels, rate, stride * rate, stride, width * 8)
    prefix = (
        b"WAVE"
        + before
        + b"fmt "
        + struct.pack("<I", len(fmt))
        + fmt
        + b"data"
        + struct.pack("<I", size)
    )
    with path.open("wb") as f:
        f.write(b"RIFF" + struct.pack("<I", len(prefix) + size + len(after)) + prefix)
        start = f.tell()
        f.truncate(start + size)
        for index, left, right in taps:
            assert 0 <= index < frames and channels == 2 and width >= 2
            f.seek(start + index * stride)
            for sample in (left, right):
                f.write((sample << (8 * (width - 2))).to_bytes(width, "little", signed=True))
        f.seek(start + size)
        f.write(after)


def linear_reference(tmp):
    source = tmp / "Reference with tail.wav"
    project = tmp / "Linear.sigproj"
    rate, frames = 44_100, 44_119
    write_wave(source, frames, rate, taps=[(0, -512, 1), (frames - 1, -3, 512)])
    cli("reference", source, project, "--linear", "--bpm", "137.231")
    p = ("--project", project)
    result = cli(*p, "inspect")
    assert len(result["audio_clips"]) == 1 and result["revision"] == 1
    region = result["audio_clips"][0]
    assert (region["start_frame"], region["end_frame"], region["rate"]) == (0, frames, rate)
    out = tmp / "Linear.wav"
    assert cli(*p, "render", "--rate", rate, "--output", out)["frames"] == frames
    assert filecmp.cmp(source, out, shallow=False)
    midi = tmp / "No score.mid"
    failed = cli(*p, "midi", "export", "--output", midi, "--notes-only", exit_code=2)
    assert failed["error"]["message"] == "no MIDI notes to export"
    assert not midi.exists()
    cli(*p, "inspect", "--linear", exit_code=2)


def long_reference(tmp):
    source, project = tmp / "Two channels.wav", tmp / "Listening.sigproj"
    rate, frames = 44_100, 300 * 44_100 + 13
    taps = (
        (0, -32768, 32767),
        (16383, 1234, -1445),
        (16384, -999, 0),
        (frames // 2, 0, 3072),
        (frames - 1, 1, -1),
    )
    write_wave(source, frames, rate, taps=taps)
    info = cli("reference", source, tmp / "Listening", "--bpm", "127.125")
    assert info["path"] == str(project) and info["revision"] == 1
    assert (info["tempo_milli"], info["frames"], info["rate"], info["bits"]) == (
        127125,
        frames,
        rate,
        16,
    )

    def frame(tick):
        divisor = 127125 * 960
        return (tick * 60_000 * rate + divisor // 2) // divisor

    tick = info["length_ticks"]
    assert frame(tick) <= frames < frame(tick + 1)
    asset = project / "assets" / "reference.wav"
    assert filecmp.cmp(source, asset, shallow=False)
    manifest = (project / "project.json").read_bytes()
    assert str(tmp).encode() not in manifest
    cli("reference", source, project, exit_code=1)
    cli("--project", project, "sample", "import", source, "--id", "new", exit_code=2)
    assert list(asset.parent.iterdir()) == [asset]
    source.unlink()
    project = project.rename(tmp / "Relocated.sigproj")
    p = ("--project", project)
    snapshot = cli(*p, "inspect")
    assert (
        snapshot["revision"] == 1 and snapshot["tempo_milli"] == 127125 and not snapshot["missing"]
    )
    assert (
        len(snapshot["tracks"])
        == len(snapshot["patterns"])
        == len(snapshot["clips"])
        == len(snapshot["samples"])
        == 1
    )
    track = snapshot["tracks"][0]
    assert track["gain_db"] == track["pan"] == track["output_gain_db"] == 0
    assert snapshot["patterns"][0]["length"] == tick and snapshot["clips"][0]["tick"] == 0
    assert cli(*p, "inspect", "--pattern", "reference")["notes"] == [
        {
            "id": "reference",
            "sample": "reference",
            "tick": 0,
            "key": 60,
            "velocity": 127,
            "duration": 0,
        }
    ]
    assert not cli(*p, "query", "effects")["items"]
    assert not cli(*p, "query", "routes")["items"]
    output = tmp / "output.wav"
    render = cli(*p, "render", "--output", output, "--rate", rate)
    assert render["frames"] == frames and render["peak"] == 1
    assert filecmp.cmp(project / "assets" / "reference.wav", output, shallow=False)
    output.unlink()
    analysis = cli(*p, "analyze", "peaks", "--rate", rate)
    for key in ("rate", "frames", "rms", "peak", "clipped_frames"):
        assert analysis[key] == render[key]
    assert cli(*p, "inspect") == snapshot
    assert (project / "project.json").read_bytes() == manifest
    # Seek into the middle of the long one-shot, exercising a nonzero source offset.
    lo, hi = tick // 2 - 20, tick // 2 + 20
    cli(
        *p,
        "render",
        "--output",
        output,
        "--rate",
        rate,
        "--start-tick",
        lo,
        "--end-tick",
        hi,
    )
    with wave.open(str(output)) as w:
        assert w.getnframes() == frame(hi) - frame(lo)
        w.setpos(frames // 2 - frame(lo))
        assert w.readframes(1) == struct.pack("<hh", 0, 3072)
    # Two sources can now exceed the previous 128 MiB aggregate charge.
    extra = tmp / "extra.wav"
    write_wave(extra, 4_000_000)
    cli(*p, "sample", "import", extra, "--id", "extra")
    cli(*p, "note", "insert", "reference", "second", "--sample", "extra", "--tick", 0)
    mixed = tmp / "combined.wav"
    cli(*p, "render", "--output", mixed, "--start-tick", 0, "--end-tick", 50)
    assert mixed.stat().st_size > 44


def chunks(tmp):
    # The format chunk spans the 4 KiB parser window. 24-bit stereo also
    # straddles the decoder's 64 KiB read size. Test signed PCM and the tail.
    source, project = tmp / "padded.wav", tmp / "Mixed.sigproj"
    before = b"JUNK" + struct.pack("<I", 4069) + bytes(4070)
    after = b"LIST" + struct.pack("<I", 4) + b"INFO"
    frames = 100_001
    taps = [(10921, -28000, 2), (10922, 1, -16384), (frames - 1, 123, -789)]
    write_wave(source, frames, width=3, before=before, after=after, taps=taps)
    result = cli("reference", source, project)
    assert result["tempo_milli"] == 120000 and result["bits"] == 24
    assert filecmp.cmp(source, project / "assets" / "reference.wav", shallow=False)
    p = ("--project", project)
    stems = tmp / "tracks"
    cli(*p, "export", "stems", "--output", stems)
    with wave.open(str(stems / "reference.wav")) as w:
        assert w.getnframes() == frames
        for i, left, right in taps:
            w.setpos(i)
            assert w.readframes(1) == struct.pack("<hh", left, right)


def mono_wav(tmp):
    """Preserve mono PCM bytes and render both channels at unity, including EOF."""
    frames = 65_548
    for width, rate in [(1, 8000), (2, 44100), (3, 48000), (4, 192000)]:
        source = tmp / f"single{width}.wav"
        project = tmp / f"Single{width}.sigproj"
        output = tmp / f"render{width}.wav"
        samples = bytearray([128 if width == 1 else 0]) * (frames * width)
        expected = bytearray(4 * frames)
        boundary = 65536 // width
        for at, value in [(0, -32768), (boundary - 1, 32512), (boundary, -256), (frames - 1, 256)]:
            if width == 1:
                samples[at] = 128 + value // 256
            else:
                samples[at * width : (at + 1) * width] = (value << (8 * (width - 2))).to_bytes(
                    width, "little", signed=True
                )
            struct.pack_into("<hh", expected, 4 * at, value, value)
        with wave.open(str(source), "wb") as w:
            w.setparams((1, width, rate, frames, "NONE", ""))
            w.writeframes(samples)
        info = cli("reference", source, project)
        assert (info["rate"], info["frames"], info["bits"]) == (rate, frames, width * 8)
        assert filecmp.cmp(source, project / "assets" / "reference.wav", shallow=False)
        source.unlink()
        cli("--project", project, "render", "--rate", rate, "--output", output)
        with wave.open(str(output)) as w:
            assert w.getparams()[:4] == (2, 2, rate, frames)
            assert w.readframes(frames) == expected


def recording_track(tmp):
    project, source = tmp / "Takes.sigproj", tmp / "Take A.wav"
    cli("new", project)
    write_wave(source, 48013, taps=[(12, 11000, -17000)])
    assets = project / "assets"
    reserved = assets / "take-1.wav"
    reserved.write_bytes(b"reserved by an earlier take")
    p = ("--project", project)
    add = (*p, "audio", "import", source)
    cli(*add, exit_code=2)
    taken = cli(*add, "--expected-revision", 0, "--name", "Voice", "--start-tick", 960)
    assert taken["revision"] == 1 and taken["start_tick"] == 960
    assert {taken[k] for k in ("sample", "track", "pattern", "clip")} == {"take-2"}
    assert reserved.read_bytes() == b"reserved by an earlier take"
    asset = assets / "take-2.wav"
    assert filecmp.cmp(source, asset, shallow=False)
    state = cli(*p, "inspect")
    assert state["tracks"][0]["name"] == "Voice"
    assert state["audio_clips"][0]["end_frame"] == 48013
    assert state["audio_clips"][0]["origin_tick"] == 960
    manifest = (project / "project.json").read_bytes()
    assert str(tmp).encode() not in manifest
    assert cli(*add, "--expected-revision", 0, exit_code=3)["revision"] == 1
    for args in (
        ("--id", "take-2"),
        ("--id", "take-1"),
        ("--id", "../escape"),
        ("--start-tick", 999999999),
        ("--name", "x" * 129),
    ):
        cli(*add, "--expected-revision", 1, *args, exit_code=2)
    blocked = assets / "blocked.wav"
    blocked.symlink_to(source)
    cli(*add, "--expected-revision", 1, "--id", "blocked", exit_code=2)
    assert blocked.is_symlink() and filecmp.cmp(source, asset, shallow=False)
    blocked.unlink()
    # Reject a single recording over the decoded asset ceiling before copying.
    big = tmp / "budget.wav"
    write_wave(big, 32 << 20, 96_000)
    cli(*p, "audio", "import", big, "--expected-revision", 1, exit_code=2)
    big.unlink()
    source.write_bytes(b"broken wave")
    cli(*add, "--expected-revision", 1, exit_code=2)
    assert (project / "project.json").read_bytes() == manifest
    assert set(assets.iterdir()) == {asset, reserved}
    source.unlink()
    assert cli(*p, "undo")["revision"] == 2
    empty = cli(*p, "inspect")
    assert not any(empty[k] for k in ("clips", "tracks", "patterns", "samples", "audio_clips"))
    assert asset.exists()
    assert cli(*p, "redo")["revision"] == 3
    restored = project.rename(tmp / "Portable takes.sigproj")
    output = tmp / "Placed.wav"
    cli("--project", restored, "render", "--output", output)
    with wave.open(str(output)) as w:
        assert w.getnframes() == 24000 + 48013
        assert not any(w.readframes(24012))
        assert struct.unpack("<hh", w.readframes(1)) == (11000, -17000)


def compare_take(source, original):
    project = original.with_name(original.stem + "-take.sigproj")
    cli("new", project)
    result = cli(
        "--project", project, "audio", "import", source, "--id", "dub", "--expected-revision", 0
    )
    assert result["clip"] == "dub"
    assert filecmp.cmp(original / "assets/reference.wav", project / "assets/dub.wav", shallow=False)


def recording_layer(tmp):
    project, source = tmp / "Double.sigproj", tmp / "Double A.wav"
    cli("new", project)
    write_wave(source, 4801, taps=[(12, 2000, -1000)])
    p = ("--project", project)
    add = (*p, "audio", "import", source)
    cli(*add, "--expected-revision", 0, "--id", "lead")
    cli(*p, "track", "add", "vocals")
    cli(*p, "mixer", "output", "lead", "vocals")
    cli(*p, "mixer", "set", "vocals", "--gain", "-6")
    before = cli(*p, "inspect")
    mix = cli(*p, "mixer", "list")["tracks"]
    manifest = project / "project.json"
    saved = manifest.read_bytes()
    take = (*add, "--id", "overdub", "--start-frame", 43)
    cli(*take, "--track", "vocals", "--expected-revision", 1, exit_code=3)
    cli(*take, "--track", "missing", "--expected-revision", 4, exit_code=2)
    assert manifest.read_bytes() == saved
    assert not (project / "assets/overdub.wav").exists()
    placed = cli(*take, "--track", "lead", "--expected-revision", 4, "--name", "Double")
    assert placed["track"] == "lead" and placed["clip"] == "overdub"
    assert placed["start_frame"] == 43 and placed["commands"] == 7
    state = cli(*p, "inspect")
    assert state["tracks"] == before["tracks"] and cli(*p, "mixer", "list")["tracks"] == mix
    assert len(state["clips"]) == 2 and all(c["track"] == "lead" for c in state["clips"])
    output = tmp / "Layered.wav"
    cli(*p, "render", "--output", output)
    with wave.open(str(output)) as w:
        w.setpos(12)
        left, right = struct.unpack("<hh", w.readframes(1))
        assert abs(left - 1002) <= 1 and abs(right + 501) <= 1
        w.setpos(55)
        assert struct.unpack("<hh", w.readframes(1)) == (left, right)
    cli(*p, "undo")
    undone = cli(*p, "inspect")
    for key in ("tracks", "clips", "audio_clips", "patterns", "samples"):
        assert undone[key] == before[key]
    cli(*p, "redo")
    assert cli(*p, "inspect")["clips"] == state["clips"]


def compressed(tmp):
    """SoX and LAME encode only our impulse fixtures, never project media."""
    source = tmp / "impulse.wav"
    frames, midpoint = 48_013, 24_000
    taps = [(64, 16000, -12000), (midpoint, 12288, -18432), (frames - 81, -777, 0)]
    write_wave(source, frames, taps=taps)

    def reject(path):
        dest = tmp / "Broken.sigproj"
        cli("reference", path, dest, exit_code=1)
        assert not dest.exists()

    for name, flags in [
        ("cbr.mp3", ["-b", "192"]),
        ("tagged.MP3", ["-V", "2", "--tt", "Impulse", "--add-id3v2"]),
    ]:
        path = tmp / name
        subprocess.run(
            ["lame", "--silent", "--noreplaygain", *flags, source, path], check=True, timeout=15
        )
        project = tmp / f"{name}.sigproj"
        raw = path.read_bytes()
        info = cli("reference", path, project)
        compare_take(path, project)
        assert (info["frames"], info["rate"], info["bits"]) == (frames, 48000, 24)
        assert path.read_bytes() == raw
        path.write_bytes(raw[:-1])
        reject(path)
        path.unlink()
        out = tmp / f"{name}.wav"
        cli("--project", project, "render", "--output", out)
        with wave.open(str(out)) as w:
            assert (w.getnchannels(), w.getnframes(), w.getframerate()) == (2, frames, 48000)
            # LAME records the delay and padding. The impulse stays on its
            # original sample despite MP3's lossy amplitude changes.
            w.setpos(midpoint)
            left, right = struct.unpack("<hh", w.readframes(1))
            assert left > 4096 and right < -8192

    for width in (2, 3):
        write_wave(source, frames, 44_100, width=width, taps=taps)
        if width == 3:
            # Exercise all 24 bits, including the least significant byte.
            with source.open("r+b") as f:
                f.seek(44 + 6 * midpoint)
                f.write(bytes.fromhex("7b00308100b8"))
        path = tmp / "stereo.flac"
        subprocess.run(["sox", "-D", source, path], check=True, timeout=15)
        project = tmp / f"lossless{width}.sigproj"
        info = cli("reference", path, project)
        compare_take(path, project)
        assert (info["frames"], info["rate"], info["bits"]) == (frames, 44100, width * 8)
        assert filecmp.cmp(source, project / "assets" / "reference.wav", shallow=False)
        path.write_bytes(path.read_bytes()[:-13])
        reject(path)
        path.unlink()

    # A compressed mono source is copied to both speakers at unity.
    write_wave(source, frames, channels=1)
    with source.open("r+b") as f:
        f.seek(44 + 2 * midpoint)
        f.write(struct.pack("<h", -19999))
    mono = tmp / "mono.FLAC"
    subprocess.run(["sox", "-D", source, mono], check=True, timeout=15)
    project = tmp / "Mono.sigproj"
    cli("reference", mono, project)
    with wave.open(str(project / "assets" / "reference.wav")) as w:
        w.setpos(midpoint)
        assert w.readframes(1) == struct.pack("<hh", -19999, -19999)

    # Decoder dispatch is explicit. A disguised WAV or malformed compressed
    # header must not cause fallback to a different decoder.
    write_wave(source, frames)
    for ext, data in [("mp3", b"ID3" + bytes(3) + b"\x7f" * 4), ("flac", b"fLaC" + bytes(42))]:
        path = tmp / f"bad.{ext}"
        path.write_bytes(source.read_bytes())
        reject(path)
        path.write_bytes(data)
        reject(path)
    header = bytearray(mono.read_bytes())
    header[18:26] = (int.from_bytes(header[18:26], "big") | (1 << 35)).to_bytes(8, "big")
    mono.write_bytes(header)
    reject(mono)


def full_capture(tmp):
    # A complete 48 kHz stereo capture used to fail before publication.
    source, project = tmp / "ten.wav", tmp / "Ten.sigproj"
    frames = 600 * 48_000
    write_wave(source, frames, taps=[(frames - 1, 123, -456)])
    cli("new", project)
    args = ("--project", project)
    cli(*args, "audio", "import", source, "--id", "long", "--expected-revision", 0)
    assert cli(*args, "inspect")["audio_clips"][0]["end_frame"] == frames
    source.unlink()
    output = tmp / "tail.wav"
    end = 600 * 2 * 960
    cli(*args, "render", "--output", output, "--start-tick", end - 1, "--end-tick", end)
    with wave.open(str(output)) as wav:
        assert wav.getnframes() == 25
        assert wav.readframes(25)[-4:] == struct.pack("<hh", 123, -456)


def aggregate_limit(tmp):
    # Test metadata preflight without allocating 768 MiB. Three valid
    # sparse mono assets occupy the entire decoded frame budget.
    source, project = tmp / "tiny.wav", tmp / "Budget.sigproj"
    write_wave(source, 4800)
    cli("new", project)
    args = ("--project", project, "audio", "import", source)
    for revision, name in enumerate("abc"):
        cli(*args, "--id", name, "--expected-revision", revision)
    assets = project / "assets"
    for name in "abc":
        write_wave(assets / f"{name}.wav", (32 << 20) - 1, 96_000, channels=1)
    manifest = (project / "project.json").read_bytes()
    result = cli(*args, "--id", "d", "--expected-revision", 3, exit_code=2)
    assert "budget" in str(result), result
    assert (project / "project.json").read_bytes() == manifest and not (assets / "d.wav").exists()


def recording_alignment(tmp):
    """Compare actual rendered frames to a known source at a non-grid offset."""
    for rate in (44_100, 48_000, 96_000):
        alignment_at_rate(tmp, rate)


def alignment_at_rate(tmp, rate):
    project = tmp / f"Sync {rate}.sigproj"
    source = tmp / f"Pulse {rate}.wav"
    taps = [(0, 1234, -5678), (17, -9876, 344), (99, 42, 1)]
    write_wave(source, 100, rate=rate, taps=taps)
    cli("new", project)
    p = ("--project", project)
    args = (*p, "audio", "import", source, "--expected-revision", 0, "--id", "pulse")
    manifest = project / "project.json"
    initial = manifest.read_bytes()
    for flags in (
        ("--start-frame", -100),
        ("--start-frame", 99999999999999),
        ("--start-frame", 0, "--start-tick", 0),
    ):
        cli(*args, *flags, exit_code=2)
        assert manifest.read_bytes() == initial and not list((project / "assets").iterdir())

    def compare(start, cut=0):
        out = tmp / "shift.wav"
        cli(*p, "render", "--rate", rate, "--output", out)
        with wave.open(str(out)) as w:
            assert w.getframerate() == rate
            data = w.readframes(w.getnframes())
        expected = bytearray(4 * (start + 100 - cut))
        for pos, left, right in taps:
            if pos >= cut:
                struct.pack_into("<hh", expected, (start + pos - cut) * 4, left, right)
        assert data == expected, (rate, start, cut, len(data), len(expected))
        out.unlink()

    placed = cli(*args, "--start-frame", 101)
    assert placed["start_frame"] == 101 and placed["source_start"] == 0
    compare(101)
    edit = tmp / "align.json"

    def align(frame, exit_code=0):
        command = dict(op="clip.align", id="pulse", frame=frame)
        edit.write_text(json.dumps(dict(version=1, expected_revision=1, commands=[command])))
        cli(*p, "apply", edit, exit_code=exit_code)

    original = manifest.read_bytes()
    align(-1, 2)
    align(99999999999999, 2)
    assert manifest.read_bytes() == original
    align(1)
    compare(1)
    cli(*p, "undo")
    compare(101)
    cli(*p, "redo")
    compare(1)
    cli(*p, "undo")
    cli(*p, "undo")
    clipped = cli(*p, "audio", "import", source, "--expected-revision", 6, "--start-frame", -17)
    assert clipped["start_frame"] == 0 and clipped["source_start"] == 17
    compare(0, 17)
    assert filecmp.cmp(project / "assets" / (clipped["sample"] + ".wav"), source, shallow=False)


def invalid(tmp):
    source = tmp / "invalid.wav"
    target = tmp / "Rejected.sigproj"

    def reject(*flags, status=1):
        cli("reference", source, target, *flags, exit_code=status)
        assert not target.exists()

    reject()
    source.write_bytes(b"RIFF")
    reject()
    write_wave(source, 8000, channels=3)
    reject()
    # A mono file costs the same as stereo in the decoded playback plan.
    write_wave(source, 32 << 20, 96_000, channels=1, width=1)
    reject()
    write_wave(source, 1)
    reject()
    write_wave(source, 32 << 20, 96_000)  # Stereo float decode plus sentinel exceeds budget.
    reject()
    write_wave(source, 600 * 8_000 + 1, 8_000, width=1)
    reject()
    write_wave(source, 32 << 20, 96_000, width=4)  # Encoded RIFF header takes it over.
    reject()
    write_wave(source, 8000, after=b"data" + struct.pack("<I", 4) + bytes(4))
    reject()
    write_wave(source, 8000, after=b"JUNK" + struct.pack("<I", 1024))
    reject()
    write_wave(source, 8000)
    for bpm in (
        "0",
        "19.999",
        "400.001",
        "3e2",
        "100.0001",
        "90.",
        "nan",
        "-20",
        "1.2.3",
    ):
        reject("--bpm", bpm, status=2)
    reject("--rate", 44100, status=2)
    original = source.rename(tmp / "real.wav")
    source.symlink_to(original)
    reject()
    source.unlink()
    source.mkdir()
    reject()
    target.symlink_to(tmp, target_is_directory=True)
    cli("reference", original, target, exit_code=1)
    assert target.is_symlink() and not (tmp / "project.json").exists()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="sig-reference-") as directory:
        root = Path(directory)
        invalid(root)
        chunks(root)
        mono_wav(root)
        recording_track(root)
        recording_alignment(root)
        recording_layer(root)
        compressed(root)
        linear_reference(root)
        long_reference(root)
        aggregate_limit(root)
        full_capture(root)
    print("Reference import, portable reload, sample-accurate export and limits passed")
