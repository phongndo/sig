// Bounded, user-only atomic storage for named workspace presets.
//
// Ownership contract:
// - root() allocates the returned path string with context.allocator (caller frees
//   with delete when non-empty).
// - list() allocates both the returned []string slice and each name element with
//   context.allocator (caller frees each element then the slice).
// - save(), load(), and remove() free all internal I/O buffers before returning;
//   returned error strings are static literals requiring no deallocation, and
//   workspace.Workspace is a pure value type with no lifetime strings.
package preferences

import "../workspace"
import "core:fmt"
import "core:strings"

MAX_PRESETS :: 32
MAX_SLUG :: 64

@(private)
MAX_DIR_SCAN :: 1024

@(private)
Slug_Entry :: struct {
	buf: [MAX_SLUG]byte,
	len: int,
}

@(private)
slug_str :: proc(e: ^Slug_Entry) -> string {
	return string(e.buf[:e.len])
}

@(private)
insert_sorted_slug :: proc(out: ^[MAX_PRESETS]Slug_Entry, kept: ^int, stem: string) {
	pos := kept^
	for pos > 0 && stem < slug_str(&out[pos - 1]) {
		pos -= 1
	}
	if pos >= MAX_PRESETS {return}
	limit := min(kept^, MAX_PRESETS - 1)
	for j := limit; j > pos; j -= 1 {
		out[j] = out[j - 1]
	}
	copy(out[pos].buf[:], stem)
	out[pos].len = len(stem)
	if kept^ < MAX_PRESETS {kept^ += 1}
}

@(private = "file")
is_windows_reserved :: proc(name: string) -> bool {
	switch name {
	case "con", "prn", "aux", "nul":
		return true
	}
	if len(name) == 4 {
		prefix := name[:3]
		last := name[3]
		if (prefix == "com" || prefix == "lpt") && last >= '0' && last <= '9' {
			return true
		}
	}
	return false
}

// Strict portable lowercase slug safe on POSIX and Windows filesystems.
valid_slug :: proc(name: string) -> bool {
	if len(name) < 1 || len(name) > MAX_SLUG {return false}
	first := name[0]
	if !((first >= 'a' && first <= 'z') || (first >= '0' && first <= '9')) {return false}
	for i in 1 ..< len(name) {
		c := name[i]
		if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '_') {
			return false
		}
	}
	if is_windows_reserved(name) {return false}
	return true
}

@(private)
preset_leaf :: proc(name: string, buf: ^[MAX_SLUG + 6]byte) -> (string, cstring, bool) {
	if !valid_slug(name) {return "", nil, false}
	suffix :: ".json"
	n := len(name)
	copy(buf[:n], name)
	copy(buf[n:n + len(suffix)], suffix)
	total := n + len(suffix)
	buf[total] = 0
	return string(buf[:total]), cstring(raw_data(buf[:])), true
}

@(private)
valid_posix_abs_dir :: proc(path: string) -> (string, bool) {
	if path == "" || strings.index_byte(path, 0) >= 0 {return "", false}
	s := path
	for {
		for len(s) > 1 && s[len(s) - 1] == '/' {s = s[:len(s) - 1]}
		if len(s) >= 2 && s[len(s) - 2] == '/' && s[len(s) - 1] == '.' {
			s = s[:len(s) - 2]
			if s == "" {return "", false}
			continue
		}
		break
	}
	if len(s) <= 1 || s[0] != '/' {return "", false}
	rest := s[1:]
	for len(rest) > 0 {
		sep := strings.index_byte(rest, '/')
		seg := rest if sep < 0 else rest[:sep]
		if seg == "" || seg == "." || seg == ".." {return "", false}
		if sep < 0 {break}
		rest = rest[sep + 1:]
	}
	return s, true
}

@(private)
valid_windows_abs_dir :: proc(path: string, buf: ^[512]byte) -> (string, bool) {
	if len(path) < 4 || len(path) > len(buf) || strings.index_byte(path, 0) >= 0 {return "", false}
	drive := path[0]
	is_drive := (drive >= 'A' && drive <= 'Z') || (drive >= 'a' && drive <= 'z')
	if !is_drive || path[1] != ':' || (path[2] != '\\' && path[2] != '/') {return "", false}

	// Reject trailing separators and normalize '/' to '\\'.
	end := len(path)
	for end > 3 && (path[end - 1] == '\\' || path[end - 1] == '/') {end -= 1}
	if end <= 3 {return "", false}

	buf[0] = drive
	buf[1] = ':'
	buf[2] = '\\'
	n := 3
	i := 3
	for i < end {
		seg_start := i
		for i < end && path[i] != '\\' && path[i] != '/' {
			c := path[i]
			if c < 32 ||
			   c == '<' ||
			   c == '>' ||
			   c == ':' ||
			   c == '"' ||
			   c == '|' ||
			   c == '?' ||
			   c == '*' {
				return "", false
			}
			i += 1
		}
		seg := path[seg_start:i]
		if len(seg) == 0 || seg == "." || seg == ".." {return "", false}
		last := seg[len(seg) - 1]
		if last == '.' || last == ' ' {return "", false}
		if n > 3 {
			if n >= len(buf) {return "", false}
			buf[n] = '\\'
			n += 1
		}
		if n + len(seg) > len(buf) {return "", false}
		copy(buf[n:], seg)
		n += len(seg)
		if i < end {i += 1}
	}
	if n <= 3 {return "", false}
	return string(buf[:n]), true
}

@(private)
resolve_posix_root :: proc(sig_config_home, xdg_config_home, home: string) -> string {
	if sig_config_home != "" {
		base, ok := valid_posix_abs_dir(sig_config_home)
		if !ok {return ""}
		return fmt.aprintf("%s/workspaces", base)
	}
	if xdg_config_home != "" {
		if base, ok := valid_posix_abs_dir(xdg_config_home); ok {
			return fmt.aprintf("%s/sig/workspaces", base)
		}
	}
	if home != "" {
		if base, ok := valid_posix_abs_dir(home); ok {
			return fmt.aprintf("%s/.config/sig/workspaces", base)
		}
	}
	return ""
}

@(private)
resolve_windows_root :: proc(sig_config_home, local_appdata, appdata: string) -> string {
	buf: [512]byte
	if sig_config_home != "" {
		base, ok := valid_windows_abs_dir(sig_config_home, &buf)
		if !ok {return ""}
		return fmt.aprintf(`%s\workspaces`, base)
	}
	if local_appdata != "" {
		if base, ok := valid_windows_abs_dir(local_appdata, &buf); ok {
			return fmt.aprintf(`%s\Sig\workspaces`, base)
		}
	}
	if appdata != "" {
		if base, ok := valid_windows_abs_dir(appdata, &buf); ok {
			return fmt.aprintf(`%s\Sig\workspaces`, base)
		}
	}
	return ""
}

// Resolve the user-only workspace presets directory.
// Caller owns the returned non-empty string (allocated with context.allocator).
root :: proc() -> string {
	return platform_root()
}

// Atomically save a named workspace preset to dir/<name>.json.
// Returns "" on success or a static error message.
save :: proc(dir, name: string, w: ^workspace.Workspace) -> string {
	if w == nil || !workspace.valid(w) {return "invalid workspace"}
	leaf_buf: [MAX_SLUG + 6]byte
	leaf, cleaf, ok := preset_leaf(name, &leaf_buf)
	if !ok {return "invalid workspace preset name"}

	data, enc_err := workspace.encode(w)
	if enc_err != "" {return enc_err}
	defer delete(data)

	return platform_save(dir, leaf, cleaf, data)
}

// Load and strictly validate a named workspace preset from dir/<name>.json.
// Returns a value-type Workspace and a static error string.
load :: proc(dir, name: string) -> (workspace.Workspace, string) {
	empty := workspace.Workspace {
		root = workspace.NONE,
	}
	leaf_buf: [MAX_SLUG + 6]byte
	leaf, _, ok := preset_leaf(name, &leaf_buf)
	if !ok {return empty, "invalid workspace preset name"}
	return platform_load(dir, leaf)
}

// List up to MAX_PRESETS (32) sorted preset names in dir.
// Missing dir returns nil, "". Caller owns the returned slice and every string element.
list :: proc(dir: string) -> ([]string, string) {
	return platform_list(dir)
}

// Remove a regular preset file dir/<name>.json without following symlinks/reparse points.
// Returns "" on success or a static error message.
remove :: proc(dir, name: string) -> string {
	leaf_buf: [MAX_SLUG + 6]byte
	leaf, cleaf, ok := preset_leaf(name, &leaf_buf)
	if !ok {return "invalid workspace preset name"}
	return platform_remove(dir, leaf, cleaf)
}
