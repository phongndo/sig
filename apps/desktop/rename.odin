package main

import "../../src/model"
import "core:strings"
import "core:unicode/utf8"

RENAME_ID_MAX :: 64
RENAME_NAME_MAX :: 128

Rename :: struct {
	active, selected: bool,
	row:              int,
	id:               [RENAME_ID_MAX]byte,
	id_len:           int,
	buf:              [RENAME_NAME_MAX]byte,
	buf_len:          int,
	original:         [RENAME_NAME_MAX]byte,
	original_len:     int,
}

@(private = "file")
has_printable_rune :: proc(text: string) -> bool {
	rest := text
	for len(rest) > 0 {
		r, size := utf8.decode_rune_in_string(rest)
		if size <= 0 {break}
		rest = rest[size:]
		if r == utf8.RUNE_ERROR && size == 1 {continue}
		if r < 32 || r == 127 {continue}
		return true
	}
	return false
}

@(private = "file")
append_utf8 :: proc(dst: []byte, offset: int, src: string) -> int {
	next := clamp(offset, 0, len(dst))
	rest := src
	for len(rest) > 0 {
		r, size := utf8.decode_rune_in_string(rest)
		if size <= 0 {break}
		chunk := rest[:size]
		rest = rest[size:]
		if r == utf8.RUNE_ERROR && size == 1 {continue}
		if r < 32 || r == 127 {continue}
		if next + size > len(dst) {break}
		copy(dst[next:], chunk)
		next += size
	}
	return next
}

// Begin an inline track rename, copying the track ID and name by value so
// subsequent snapshot refreshes cannot invalidate the active edit state.
start_rename :: proc(track: model.Track, row: int) -> Rename {
	if !model.valid_id(track.id) || len(track.id) > RENAME_ID_MAX {return {}}
	r := Rename {
		active = true,
		row    = row,
	}
	r.id_len = copy(r.id[:], track.id)
	r.buf_len = append_utf8(r.buf[:], 0, track.name)
	r.selected = r.buf_len > 0
	if len(track.name) <= len(r.original) {
		r.original_len = copy(r.original[:], track.name)
	} else {
		r.original_len = copy(r.original[:], r.buf[:r.buf_len])
	}
	return r
}

rename_text :: proc(r: ^Rename) -> string {
	if r == nil || !r.active {return ""}
	return string(r.buf[:clamp(r.buf_len, 0, len(r.buf))])
}

rename_input :: proc(r: ^Rename, text: string) {
	if r == nil || !r.active || len(text) == 0 {return}
	if !has_printable_rune(text) {return}
	if r.selected {
		r.buf_len = 0
		r.selected = false
	}
	r.buf_len = append_utf8(r.buf[:], r.buf_len, text)
}

rename_backspace :: proc(r: ^Rename) {
	if r == nil || !r.active {return}
	if r.selected {
		r.buf_len = 0
		r.selected = false
		return
	}
	r.buf_len = clamp(r.buf_len, 0, len(r.buf))
	if r.buf_len == 0 {return}
	_, size := utf8.decode_last_rune_in_bytes(r.buf[:r.buf_len])
	if size <= 0 || size > r.buf_len {
		r.buf_len = 0
		return
	}
	r.buf_len -= size
}

// Build a canonical `track.rename` JSON command on context.temp_allocator.
// Returns ("", "") when inactive or unchanged; returns ("", err) when invalid.
rename_command :: proc(r: ^Rename) -> (command: string, err: string) {
	if r == nil || !r.active {return "", ""}
	if r.id_len <= 0 || r.id_len > len(r.id) {return "", "invalid track ID"}
	id := string(r.id[:r.id_len])
	if !model.valid_id(id) {return "", "invalid track ID"}
	if r.buf_len < 0 || r.buf_len > len(r.buf) {return "", "invalid track name"}
	raw := string(r.buf[:r.buf_len])
	if len(raw) > 0 && !model.valid_name(raw) {return "", "invalid track name"}
	name := strings.trim_space(raw)
	if !model.valid_name(name) {return "", "track name cannot be empty"}
	original := string(r.original[:clamp(r.original_len, 0, len(r.original))])
	if name == original || raw == original {return "", ""}
	return encode(struct {
			op, id, name: string,
		}{"track.rename", id, name}), ""
}
