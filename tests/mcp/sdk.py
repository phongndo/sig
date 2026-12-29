"""Optional integration with the official Python MCP SDK 2.3 (see docs/agent-protocol.md)."""

import asyncio
import json
import struct
import subprocess
import sys
import tempfile
import wave
from importlib.metadata import version
from pathlib import Path

from jsonschema import Draft202012Validator

from mcp import Client, MCPError, StdioServerParameters

SIG = str(Path(sys.argv[1]).resolve())
MODERN = "2026-07-28"
LEGACY = "2025-11-25"


async def exercise(root):
    project = root / "SDK project.sigproj"
    source = root / "tap.wav"
    subprocess.run([SIG, "fixture", source], check=True, capture_output=True)
    server = StdioServerParameters(
        command=SIG,
        args=["mcp", "--project", str(project), "--allow-new", "--import-dir", str(root)],
    )

    async with Client(server, read_timeout_seconds=10) as client:
        assert client.protocol_version == MODERN and client.server_info.name == "sig"
        assert client.server_capabilities.tools is not None
        offered = "2099-01-01"
        try:
            await client.session.send_discover(offered)
        except MCPError as e:
            assert e.code == -32022 and e.data["requested"] == offered
            assert {MODERN, LEGACY} <= set(e.data["supported"])
        else:
            raise AssertionError("unsupported version accepted")

        listing = (await client.list_tools()).tools
        tools = {tool.name: tool for tool in listing}
        assert len(tools) == len(listing)
        assert {"sig_new", "sig_inspect", "sig_audio_import"} <= tools.keys()
        assert not {"sig_transport", "sig_midi_import", "sig_library_use"} & tools.keys()
        for tool in listing:
            Draft202012Validator.check_schema(tool.input_schema)
            if tool.output_schema is not None:
                Draft202012Validator.check_schema(tool.output_schema)

        async def call(method, *, ok=True, **args):
            tool = tools["sig_" + method]
            Draft202012Validator(tool.input_schema).validate(args)
            result = await client.call_tool(tool.name, args)
            data = result.structured_content
            assert data == json.loads(result.content[0].text) and data["ok"] == ok
            assert result.is_error != ok
            if tool.output_schema is not None:
                Draft202012Validator(tool.output_schema).validate(data)
            return data

        await call("new", name="SDK")
        await call("audio_import", path=source.name, expected_revision=0, id="tap")
        overview = await call("inspect", limit=1)
        assert overview["revision"] == 1 and overview["duration_ticks"] > 0
        manifest = project / "project.json"
        before = manifest.read_bytes()
        schema = await call("schema")
        assert schema["commands"]["track.midi_channel"] == dict(id="string", channel="integer")
        assert "midi_channel" in schema["queries"]["tracks"]["fields"]
        assert schema["sound_kinds"] == ["keys-v1", "midi"]
        sound = dict(op="sound.create", id="score", name="Score", kind="midi")
        assert schema["commands"]["sound.create"] == dict.fromkeys(("id", "name", "kind"), "string")
        edits = dict(version=1, expected_revision=1, commands=[sound])
        diff = await call("diff", edits=edits)
        assert diff["items"][0]["after"]["kind"] == "midi"
        await call("apply", **edits, dry_run=True)
        assert manifest.read_bytes() == before
        columns = schema["queries"]["clips"]["fields"]
        clips = await call("query", kind="clips", fields=",".join(columns))
        assert clips["items"][0]["audio"] == overview["audio_clips"][0]
        await call("inspect", pattern="unknown", ok=False)
        proposal = {
            "version": 1,
            "expected_revision": 1,
            "commands": [{"op": "clip.fade", "id": "tap", "fade_in": 100, "fade_out": 200}],
        }
        history = await call("history_list", expected_revision=1)
        assert history["undo"][0]["steps"] == 1 and history["redo"] == []
        draft = await call("diff", edits=proposal, expected_revision=1)
        assert draft["summary"]["audio_clip"]["updated"] == 1
        assert draft["items"][0]["after"]["fade_in"] == 100
        await call("apply", dry_run=True, **proposal)
        preview = await call("render", edits=proposal, output="preview.wav", expected_revision=1)
        meter = await call("analyze", edits=proposal, expected_revision=1)
        assert preview["audition"] and meter["audition"] and preview["peak"] == meter["peak"] > 0
        report = await call("loudness", edits=proposal, expected_revision=1)
        assert meter.items() <= report.items() and report["true_peak_dbtp"] is not None
        assert report["short_term_max_lufs"] is None
        await call("loudness", edits=proposal, expected_revision=0, ok=False)
        wav = project / preview["output"]
        with wave.open(str(wav)) as stream:
            assert stream.getnchannels() == 2 and stream.getnframes() == preview["frames"]
        assert manifest.read_bytes() == before
        await call("apply", **proposal)
        reverse = await call("diff", undo=1, expected_revision=2)
        assert reverse["items"][0]["after"] == draft["items"][0]["before"]
        await call("diff", undo=1, expected_revision=1, ok=False)
        stale = await call("render", edits=proposal, output="stale.wav", ok=False)
        assert stale["error"]["code"] == "conflict" and not (wav.parent / "stale.wav").exists()
        committed = await call("render", output="saved.wav", expected_revision=2)
        assert (project / committed["output"]).read_bytes() == wav.read_bytes()

        # Validate the nested envelope values in the official SDK too.
        track = overview["tracks"][0]["id"]
        curve = dict(
            op="automation.set",
            track=track,
            parameter="pan",
            points=[
                dict(tick=0, value=-1, shape="linear"),
                dict(tick=960, value=0.5, shape="step"),
            ],
        )
        edits = dict(version=1, expected_revision=2, commands=[curve])
        draft = await call("diff", edits=edits)
        assert [row["kind"] for row in draft["items"]] == [
            "automation",
            "automation_point",
            "automation_point",
        ]
        await call("apply", **edits)
        automated = await call("inspect")
        assert automated["automation"][0]["points"] == 2
        points = await call(
            "query", kind="automation", track=track, parameter="pan", fields="tick,value,shape"
        )
        assert points["items"] == curve["points"]

    # A new process must negotiate again and see only its own grants.
    plain = StdioServerParameters(command=SIG, args=["mcp", "--project", str(project)])
    async with Client(plain, mode="legacy", read_timeout_seconds=10) as client:
        assert client.protocol_version == LEGACY and client.server_info.name == "sig"
        names = {t.name for t in (await client.list_tools()).tools}
        assert names == tools.keys() - {"sig_new", "sig_import", "sig_audio_import"}
        info = (await client.call_tool("sig_inspect")).structured_content
        assert info["revision"] == 3 and info["automation"] == automated["automation"]
        assert info["audio_clips"][0]["fade_in"] == 100

    # Only grant MIDI for this client. Add a muted note beside the audio and
    # verify the published schema, the receipt and the resulting projection.
    note = root / "take.mid"
    note.write_bytes(
        bytes.fromhex(
            "4d546864 00000006 0000 0001 0060 4d54726b 0000000c 00903c5a 60803c00 00ff2f00"
        )
    )
    granted = StdioServerParameters(
        command=SIG, args=["mcp", "--project", str(project), "--midi-dir", str(root)]
    )
    async with Client(granted, read_timeout_seconds=10) as client:
        midi = {t.name: t for t in (await client.list_tools()).tools}
        assert midi.keys() == names | {"sig_midi_import"}
        spec = midi["sig_midi_import"].input_schema
        Draft202012Validator.check_schema(spec)
        output_schema = midi["sig_midi_import"].output_schema
        Draft202012Validator.check_schema(output_schema)
        check_import = Draft202012Validator(output_schema)
        data = dict(
            path=note.name,
            sample="tap",
            track=track,
            tick=73,
            muted=True,
            expected_revision=3,
            source_track=1,
            channel=1,
        )
        validator = Draft202012Validator(spec)
        validator.validate(data)
        assert not validator.is_valid(dict(data, instrument="midi"))
        assert not validator.is_valid(dict(data, channel=0))
        assert not validator.is_valid(dict(data, source_track=130))
        invalid = await client.call_tool("sig_midi_import", dict(data, source_track=2))
        assert invalid.is_error
        check_import.validate(invalid.structured_content)
        assert not validator.is_valid(dict(path=note.name))
        assert not validator.is_valid(dict(path=note.name, instrument="wav"))
        before = manifest.read_bytes()
        draft = await client.call_tool("sig_midi_import", dict(data, dry_run=True))
        assert not draft.is_error and manifest.read_bytes() == before
        added = await client.call_tool("sig_midi_import", data)
        check_import.validate(added.structured_content)
        assert added.structured_content["revision"] == 4
        assert added.structured_content["parts"] == draft.structured_content["parts"]
        (part,) = added.structured_content["parts"]
        assert part["export_channel"] == 1 and not part["channel_mismatch"]
        assert part["track"] == track and part["sample"] == "tap" and part["clip"] != "tap"
        assert (
            part["source_track"] == part["channel"] == 1
            and added.structured_content["source_ppq"] == 96
        )
        result = await client.call_tool("sig_query", dict(kind="clips", fields="tick,muted"))
        assert dict(tick=73, muted=True) in result.structured_content["items"]

        # A mixed project requires an explicit opt-in to skip the recording.
        before = manifest.read_bytes()
        output = project / "renders" / "score.mid"
        args = dict(output=output.name, expected_revision=4)
        blocked = await client.call_tool("sig_midi_export", args)
        assert blocked.is_error and blocked.structured_content["error"]["code"] == "invalid"
        assert not output.exists()
        args["notes_only"] = True
        Draft202012Validator(midi["sig_midi_export"].input_schema).validate(args)
        saved = await client.call_tool("sig_midi_export", args)
        assert not saved.is_error and saved.structured_content["skipped_audio_clips"] == 1
        assert manifest.read_bytes() == before

        # Read the SMF directly. Skip the conductor and both short names.
        # The muted part starts at 73 and lasts 960 ticks (VLQ 87 40).
        raw = output.read_bytes()
        assert struct.unpack_from(">4sIHHH", raw) == (b"MThd", 6, 1, 2, 960)
        pos = 22 + struct.unpack_from(">I", raw, 18)[0]
        assert struct.unpack_from(">4sI", raw, pos) == (b"MTrk", len(raw) - pos - 8)
        pos += 8
        for tag in (3, 4):
            assert raw[pos : pos + 3] == bytes([0, 255, tag]) and raw[pos + 3] < 128
            pos += 4 + raw[pos + 3]
        assert raw[pos:] == bytes.fromhex("49 903c5a 8740 803c00 00ff2f00")

        args = dict(path=note.name, instrument="keys-v1", track=track, expected_revision=4)
        validator.validate(args)
        created = (await client.call_tool("sig_midi_import", args)).structured_content
        check_import.validate(created)
        assert created["revision"] == 5 and created["commands"] == 4
        assert (
            created["parts"][0]["track"] == track
            and created["parts"][0]["sample"] == created["sample"]
        )
        current = await client.call_tool("sig_inspect")
        assert current.structured_content["tracks"] == info["tracks"]
        assert current.structured_content["audio_clips"] == info["audio_clips"]
        query = dict(kind="samples", fields="id,kind,notes", expected_revision=5)
        result = await client.call_tool("sig_query", query)
        assert (
            dict(id=created["sample"], kind="keys-v1", notes=1)
            in result.structured_content["items"]
        )

        # Select the imported sound by note onset, key and velocity.
        pattern = (
            await client.call_tool("sig_query", dict(kind="notes", sample=created["sample"]))
        ).structured_content["items"][0]["pattern"]
        selection = dict(
            pattern=pattern,
            sample=created["sample"],
            start_tick=0,
            end_tick=960,
            min_key=60,
            max_key=60,
            min_velocity=90,
            max_velocity=90,
        )
        validate = Draft202012Validator(midi["sig_query"].input_schema)
        validate.validate(dict(kind="notes", **selection))
        assert not validate.is_valid(dict(kind="notes", min_key=60))
        assert not validate.is_valid(dict(kind="clips", **selection))
        page = await client.call_tool("sig_query", dict(kind="notes", **selection))
        assert page.structured_content["total"] == 1
        command = dict(op="note.phrase", mode="transpose", amount=1, **selection)
        edits = dict(version=1, expected_revision=5, commands=[command])
        changed = await client.call_tool("sig_diff", dict(edits=edits))
        assert changed.structured_content["items"][0]["after"]["key"] == 61
        before = manifest.read_bytes()
        preview = await client.call_tool("sig_apply", dict(**edits, dry_run=True))
        assert not preview.is_error and manifest.read_bytes() == before

        command = dict(op="track.midi_channel", id=track, channel=16)
        edits = dict(version=1, expected_revision=5, commands=[command])
        for invalid in (None, True, "1", 1.5, -1, 17):
            bad = dict(edits, commands=[dict(command, channel=invalid)])
            assert (await client.call_tool("sig_apply", bad)).is_error
        diff = await client.call_tool("sig_diff", dict(edits=edits))
        (item,) = diff.structured_content["items"]
        assert item["kind"] == "track" and item["before"]["midi_channel"] == 0
        assert item["after"]["midi_channel"] == 16 and manifest.read_bytes() == before
        assert not (await client.call_tool("sig_apply", edits)).is_error
        query = dict(kind="tracks", fields="id,midi_channel", expected_revision=6)
        page = await client.call_tool("sig_query", query)
        assert dict(id=track, midi_channel=16) in page.structured_content["items"]
        reuse = dict(data, dry_run=True, expected_revision=6)
        draft = await client.call_tool("sig_midi_import", reuse)
        check_import.validate(draft.structured_content)
        (part,) = draft.structured_content["parts"]
        assert part["channel"] == 1 and part["export_channel"] == 16 and part["channel_mismatch"]

        # Use a separate channel to avoid the existing layered track.
        note.write_bytes(
            bytes.fromhex(
                "4d546864 00000006 0000 0001 0060 4d54726b 00000010 00b10140 00913c5a 60813c00 00ff2f00"
            )
        )
        args = dict(path=note.name, instrument="midi", expression=True, expected_revision=6)
        validator.validate(args)
        assert not validator.is_valid(dict(args, expression=1))
        assert (await client.call_tool("sig_midi_import", dict(args, expression="true"))).is_error
        result = (await client.call_tool("sig_midi_import", args)).structured_content
        check_import.validate(result)
        assert result["expression_events"] == 1 and result["revision"] == 7
        pattern = result["parts"][0]["pattern"]
        request = dict(kind="expression", pattern=pattern, expected_revision=7)
        values = (await client.call_tool("sig_query", request)).structured_content
        event = dict(pattern=pattern, id="e0", kind="mod", value=64, tick=0, phase="before")
        assert values["items"] == [dict(event, index=0)]
        cmd = dict(event, op="expression.update", value=17)
        edits = dict(version=1, expected_revision=7, commands=[cmd])
        diff = await client.call_tool("sig_diff", dict(edits=edits))
        (changed,) = diff.structured_content["items"]
        assert changed["kind"] == "expression" and changed["pattern"] == pattern
        assert dict(changed["before"], pattern=pattern) == event
        assert dict(changed["after"], pattern=pattern) == dict(event, value=17)
        assert not (await client.call_tool("sig_apply", edits)).is_error
        args = dict(output="wheel.mid", notes_only=True, expected_revision=8)
        assert not (await client.call_tool("sig_midi_export", args)).is_error
        assert (
            bytes.fromhex("00b10111 00913c5a") in (project / "renders" / "wheel.mid").read_bytes()
        )


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="sig-sdk-") as tmp:
        asyncio.run(exercise(Path(tmp)))
    print(f"Official Python MCP SDK {version('mcp')} passed {MODERN} and {LEGACY} over stdio")
