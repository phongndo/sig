package main

import "../../src/api"
import "../../src/model"
import "core:encoding/json"
import "core:fmt"
import vm "core:mem/virtual"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

@(private = "file")
decode_rename_command :: proc(
	t: ^testing.T,
	command: string,
) -> (
	id: string,
	name: string,
	ok: bool,
) {
	payload := fmt.tprint(`{"version":1,"commands":[`, command, `]}`, sep = "")
	val, parse_err := json.parse(transmute([]byte)payload, .JSON, true, context.temp_allocator)
	if !testing.expectf(
		t,
		parse_err == nil,
		"invalid JSON command: %v in %s",
		parse_err,
		payload,
	) {
		return "", "", false
	}
	obj, is_obj := val.(json.Object)
	if !testing.expect(t, is_obj, "expected JSON object") {return "", "", false}
	{
		context.allocator = context.temp_allocator
		_, batch_err := api.batch(obj, "desktop", false)
		if !testing.expect_value(t, batch_err, "") {return "", "", false}
	}
	arr, is_arr := obj["commands"].(json.Array)
	if !testing.expect(t, is_arr && len(arr) == 1, "expected single command") {
		return "", "", false
	}
	item, is_item := arr[0].(json.Object)
	if !testing.expect(t, is_item, "expected command object") {return "", "", false}
	testing.expect_value(t, item["op"].(string), "track.rename")
	return item["id"].(string), item["name"].(string), true
}

@(test)
rename_lifecycle_and_command :: proc(t: ^testing.T) {
	r := start_rename(model.Track{id = "drums", name = "Drums"}, 2)
	testing.expect(t, r.active)
	testing.expect(t, r.selected)
	testing.expect_value(t, r.row, 2)
	testing.expect_value(t, rename_text(&r), "Drums")

	// Unchanged name emits no command and no error.
	cmd, err := rename_command(&r)
	testing.expect_value(t, cmd, "")
	testing.expect_value(t, err, "")

	// First input replaces the initial selection; subsequent input appends.
	rename_input(&r, "P")
	testing.expect(t, !r.selected)
	testing.expect_value(t, rename_text(&r), "P")
	rename_input(&r, "ercussion")
	testing.expect_value(t, rename_text(&r), "Percussion")

	cmd, err = rename_command(&r)
	testing.expect_value(t, err, "")
	testing.expect_value(t, cmd, `{"op":"track.rename","id":"drums","name":"Percussion"}`)
	id, name, ok := decode_rename_command(t, cmd)
	testing.expect(t, ok)
	testing.expect_value(t, id, "drums")
	testing.expect_value(t, name, "Percussion")

	// Editing back to the original name is a no-op again.
	r2 := start_rename(model.Track{id = "drums", name = "Drums"}, 0)
	rename_input(&r2, "  Drums  ")
	testing.expect_value(t, rename_text(&r2), "  Drums  ")
	cmd, err = rename_command(&r2)
	testing.expect_value(t, cmd, "")
	testing.expect_value(t, err, "")

	// Surrounding spaces are preserved while typing and trimmed on command generation.
	r3 := start_rename(model.Track{id = "lead_1", name = "Lead"}, 1)
	rename_input(&r3, `  Lead "A" \ 1  `)
	testing.expect_value(t, rename_text(&r3), `  Lead "A" \ 1  `)
	cmd, err = rename_command(&r3)
	testing.expect_value(t, err, "")
	id, name, ok = decode_rename_command(t, cmd)
	testing.expect(t, ok)
	testing.expect_value(t, id, "lead_1")
	testing.expect_value(t, name, `Lead "A" \ 1`)
}

@(test)
rename_utf8_and_backspace :: proc(t: ^testing.T) {
	r := start_rename(model.Track{id = "vox", name = "Vocals"}, 1)

	// Empty, control-only, or invalid-UTF-8 input does not clear the initial selection.
	rename_input(&r, "")
	rename_input(&r, "\n\r\t\x00\x1f\x7f")
	invalid_bytes := [?]byte{0xff, 0x80, 0xf0, 0x9f}
	rename_input(&r, string(invalid_bytes[:]))
	testing.expect(t, r.selected)
	testing.expect_value(t, rename_text(&r), "Vocals")

	// Backspace on the initial selection clears the whole buffer.
	rename_backspace(&r)
	testing.expect(t, !r.selected)
	testing.expect_value(t, rename_text(&r), "")
	rename_backspace(&r)
	testing.expect_value(t, rename_text(&r), "")

	// Mixed printable UTF-8, control chars, invalid bytes, and U+FFFD.
	mixed_bytes := [?]byte {
		'C',
		'a',
		'f',
		0xc3,
		0xa9,
		'\n',
		0xff,
		' ',
		0xe9,
		0x9f,
		0xb3,
		0xf0,
		0x9f,
		0xa5,
		0x81,
		0xef,
		0xbf,
		0xbd,
	}
	rename_input(&r, string(mixed_bytes[:]))
	testing.expect_value(t, rename_text(&r), "Café 音🥁\uFFFD")

	cmd, err := rename_command(&r)
	testing.expect_value(t, err, "")
	id, name, ok := decode_rename_command(t, cmd)
	testing.expect(t, ok)
	testing.expect_value(t, id, "vox")
	testing.expect_value(t, name, "Café 音🥁\uFFFD")

	// Backspace removes one complete UTF-8 rune at a time (3, 4, 3, 1, 2, 1, 1, 1 bytes).
	expected := []string{"Café 音🥁", "Café 音", "Café ", "Café", "Caf", "Ca", "C", "", ""}
	for want in expected {
		rename_backspace(&r)
		got := rename_text(&r)
		testing.expect(t, utf8.valid_string(got), "buffer must stay valid UTF-8")
		testing.expect_value(t, got, want)
	}
}

@(test)
rename_length_limit_and_boundaries :: proc(t: ^testing.T) {
	r := start_rename(model.Track{id = "t-0", name = "Old"}, 0)
	prefix := strings.repeat("a", 126, context.temp_allocator)
	rename_input(&r, prefix)
	testing.expect_value(t, len(rename_text(&r)), 126)

	// A 4-byte emoji does not fit in 2 remaining bytes; must stop rather than split or skip ahead.
	rename_input(&r, "🥁x")
	testing.expect_value(t, len(rename_text(&r)), 126)
	testing.expect(t, utf8.valid_string(rename_text(&r)))

	// A 2-byte UTF-8 rune fits the exact remaining 2 bytes.
	rename_input(&r, "é")
	testing.expect_value(t, len(rename_text(&r)), RENAME_NAME_MAX)
	testing.expect(t, model.valid_name(rename_text(&r)))
	cmd, err := rename_command(&r)
	testing.expect_value(t, err, "")
	_, name, ok := decode_rename_command(t, cmd)
	testing.expect(t, ok)
	testing.expect_value(t, name, fmt.tprintf("%sé", prefix))

	// Replacing a full 128-byte initial selection with new input succeeds.
	full_id := strings.repeat("z", RENAME_ID_MAX, context.temp_allocator)
	full_name := strings.repeat("b", RENAME_NAME_MAX, context.temp_allocator)
	r_full := start_rename(model.Track{id = full_id, name = full_name}, 4)
	testing.expect(t, r_full.active && r_full.selected)
	testing.expect_value(t, len(rename_text(&r_full)), RENAME_NAME_MAX)
	rename_input(&r_full, "🥁")
	testing.expect_value(t, rename_text(&r_full), "🥁")
	cmd, err = rename_command(&r_full)
	testing.expect_value(t, err, "")
	id: string
	id, name, ok = decode_rename_command(t, cmd)
	testing.expect(t, ok)
	testing.expect_value(t, id, full_id)
	testing.expect_value(t, name, "🥁")

	// Overlong or invalid track IDs refuse to start a rename.
	too_long_id := strings.repeat("a", RENAME_ID_MAX + 1, context.temp_allocator)
	for bad_id in ([]string{"", "BadID", "has space", "../escape", too_long_id}) {
		bad := start_rename(model.Track{id = bad_id, name = "Track"}, 0)
		testing.expect(t, !bad.active)
	}
}

@(test)
rename_value_copy_and_lifetime :: proc(t: ^testing.T) {
	// Source track strings live in an arena that is destroyed before rename completes.
	arena: vm.Arena
	track: model.Track
	{
		context.allocator = vm.arena_allocator(&arena)
		track = model.Track {
			id   = strings.clone("track-7"),
			name = strings.clone("Original"),
		}
	}
	r := start_rename(track, 3)
	vm.arena_destroy(&arena)

	// Also verify direct mutation of backing buffers cannot alias Rename storage.
	id_buf := [6]byte{'s', 'y', 'n', 't', 'h', '1'}
	name_buf := [4]byte{'P', 'a', 'd', 's'}
	r_mut := start_rename(model.Track{id = string(id_buf[:]), name = string(name_buf[:])}, 1)
	for &b in id_buf {b = 'x'}
	for &b in name_buf {b = 'y'}
	testing.expect_value(t, rename_text(&r_mut), "Pads")

	rename_input(&r, "Renamed")
	cmd, err := rename_command(&r)
	testing.expect_value(t, err, "")
	// Command lives in context.temp_allocator even after clearing r.
	r = {}
	id, name, ok := decode_rename_command(t, cmd)
	testing.expect(t, ok)
	testing.expect_value(t, id, "track-7")
	testing.expect_value(t, name, "Renamed")

	rename_input(&r_mut, "Keys")
	cmd, err = rename_command(&r_mut)
	testing.expect_value(t, err, "")
	id, name, ok = decode_rename_command(t, cmd)
	testing.expect(t, ok)
	testing.expect_value(t, id, "synth1")
	testing.expect_value(t, name, "Keys")
}

@(test)
rename_guards_and_errors :: proc(t: ^testing.T) {
	// Nil and inactive states are safe no-ops.
	testing.expect_value(t, rename_text(nil), "")
	rename_input(nil, "abc")
	rename_backspace(nil)
	cmd, err := rename_command(nil)
	testing.expect_value(t, cmd, "")
	testing.expect_value(t, err, "")

	inactive: Rename
	testing.expect_value(t, rename_text(&inactive), "")
	rename_input(&inactive, "abc")
	rename_backspace(&inactive)
	cmd, err = rename_command(&inactive)
	testing.expect_value(t, cmd, "")
	testing.expect_value(t, err, "")

	// Empty and whitespace-only names fail validation.
	r := start_rename(model.Track{id = "bass", name = "Bass"}, 0)
	rename_backspace(&r)
	cmd, err = rename_command(&r)
	testing.expect_value(t, cmd, "")
	testing.expect(t, err != "")

	rename_input(&r, "   ")
	cmd, err = rename_command(&r)
	testing.expect_value(t, cmd, "")
	testing.expect(t, err != "")

	// Starting from an empty track name still allows typing a valid name.
	empty_track := start_rename(model.Track{id = "bass", name = ""}, 0)
	testing.expect(t, empty_track.active && !empty_track.selected)
	cmd, err = rename_command(&empty_track)
	testing.expect_value(t, cmd, "")
	testing.expect(t, err != "")
	rename_input(&empty_track, "Sub")
	cmd, err = rename_command(&empty_track)
	testing.expect_value(t, err, "")
	testing.expect_value(t, cmd, `{"op":"track.rename","id":"bass","name":"Sub"}`)

	// Manually corrupted buffers are caught by model.valid_name / model.valid_id.
	bad_ctrl := start_rename(model.Track{id = "bass", name = "Bass"}, 0)
	bad_ctrl.buf_len = copy(bad_ctrl.buf[:], "\nBass")
	cmd, err = rename_command(&bad_ctrl)
	testing.expect_value(t, cmd, "")
	testing.expect(t, err != "")

	bad_utf8 := start_rename(model.Track{id = "bass", name = "Bass"}, 0)
	bad_utf8.buf[0] = 0xff
	bad_utf8.buf_len = 1
	cmd, err = rename_command(&bad_utf8)
	testing.expect_value(t, cmd, "")
	testing.expect(t, err != "")

	bad_id := start_rename(model.Track{id = "bass", name = "Bass"}, 0)
	bad_id.id_len = copy(bad_id.id[:], "INVALID")
	cmd, err = rename_command(&bad_id)
	testing.expect_value(t, cmd, "")
	testing.expect(t, err != "")

	bad_len := start_rename(model.Track{id = "bass", name = "Bass"}, 0)
	bad_len.buf_len = RENAME_NAME_MAX + 5
	cmd, err = rename_command(&bad_len)
	testing.expect_value(t, cmd, "")
	testing.expect(t, err != "")
}
